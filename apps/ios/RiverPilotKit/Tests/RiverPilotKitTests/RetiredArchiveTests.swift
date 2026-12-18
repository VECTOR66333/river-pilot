import Foundation
import Testing

@testable import RiverPilotKit

/// The archive at the thread list's foot: what a computer's snapshot says of
/// its retired threads, grouped by when each was last used.
struct RetiredArchiveTests {
    private let now = Date(timeIntervalSince1970: 1_797_000_000) // 11 December 2026, UTC

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }

    private func thread(_ id: String, daysAgo: Double? = nil, placement: Placement = .retired) -> RiverPilotThread {
        RiverPilotThread(
            id: id, title: "Thread \(id)", placement: placement,
            lastUsedAt: daysAgo.map { now.addingTimeInterval(-$0 * 86_400).ISO8601Format() })
    }

    private func host(
        _ id: String = "mac", threads: [RiverPilotThread] = [], titles: [String: String]? = nil, online: Bool = true
    ) -> HostState {
        var snapshot = Snapshot(threads: threads)
        snapshot.retiredTitles = titles
        return HostState(id: id, name: id == "mac" ? "MacBook" : "Studio", online: online, lastSeen: now, snapshot: snapshot)
    }

    private func archive(_ hosts: [HostState], orderingHost: String? = nil, limit: Int = RetiredArchive.page) -> RetiredArchive {
        ThreadGrouping.retired(hosts: hosts, orderingHost: orderingHost, limit: limit, now: now, calendar: calendar)
    }

    @Test func countsRowsAndTitlesOnceEach() {
        let mac = host(threads: [thread("live", daysAgo: 1, placement: .active), thread("full", daysAgo: 2), thread("both", daysAgo: 3)],
                       titles: ["both": "Thread both", "t1": "One", "t2": "Two"])
        #expect(ThreadGrouping.retiredCount(hosts: [mac]) == 4)
        #expect(archive([mac]).total == 4)
        #expect(archive([mac]).groups.flatMap(\.rows).map(\.thread.id).sorted() == ["both", "full", "t1", "t2"])
    }

    @Test func aComputerWithNoRetiredThreadsHasNoArchive() {
        let mac = host(threads: [thread("live", daysAgo: 1, placement: .active)])
        #expect(ThreadGrouping.retiredCount(hosts: [mac]) == 0)
        #expect(archive([mac]) == RetiredArchive())
        #expect(!archive([mac]).hasMore)
    }

    @Test func groupsByTheLastSevenDaysThenByMonthNewestFirst() {
        let mac = host(threads: [
            thread("october", daysAgo: 60), thread("week", daysAgo: 2), thread("november-b", daysAgo: 25),
            thread("november-a", daysAgo: 20), thread("today", daysAgo: 0.1),
        ])
        let groups = archive([mac]).groups
        #expect(groups.map(\.heading) == ["Last 7 days", "November 2026", "October 2026"])
        #expect(groups.map { $0.rows.map(\.thread.id) } == [["today", "week"], ["november-a", "november-b"], ["october"]])
    }

    @Test func filesATitleAloneLastUnderEarlierByTitle() {
        let mac = host(threads: [thread("dated", daysAgo: 40), thread("undated")], titles: ["z": "Alpha", "a": "Beta"])
        let groups = archive([mac]).groups
        #expect(groups.map(\.heading) == ["November 2026", "Earlier"])
        #expect(groups[1].rows.map(\.thread.title) == ["Alpha", "Beta", "Thread undated"])
        #expect(groups[1].rows.allSatisfy { $0.thread.placement == .retired && $0.attention == .idle })
    }

    @Test func showsOnlyTheLimitAndSaysThereIsMore() {
        let titles = Dictionary(uniqueKeysWithValues: (0..<120).map { ("t\($0)", String(format: "Title %03d", $0)) })
        let mac = host(threads: [thread("dated", daysAgo: 1)], titles: titles)
        let first = archive([mac])
        #expect(first.total == 121)
        #expect(first.shown == RetiredArchive.page)
        #expect(first.hasMore)
        #expect(first.groups.first?.rows.map(\.thread.id) == ["dated"])
        #expect(first.groups.last?.rows.last?.thread.title == "Title 048")
        let all = archive([mac], limit: 150)
        #expect(all.shown == 121)
        #expect(!all.hasMore)
    }

    @Test func aDatedThreadPastTheLimitIsNotShownBeforeAnUndatedOne() {
        let mac = host(threads: [thread("a", daysAgo: 1), thread("b", daysAgo: 2), thread("c", daysAgo: 3)], titles: ["t": "Title"])
        #expect(archive([mac], limit: 2).groups.flatMap(\.rows).map(\.thread.id) == ["a", "b"])
        #expect(archive([mac], limit: 2).hasMore)
    }

    @Test func showsOneComputerOrAllOfThem() {
        let mac = host("mac", threads: [thread("m", daysAgo: 1)])
        let studio = host("studio", threads: [thread("s", daysAgo: 2)], titles: ["t": "Title"], online: false)
        #expect(ThreadGrouping.retiredCount(hosts: [mac, studio], orderingHost: "mac") == 1)
        #expect(archive([mac, studio], orderingHost: "mac").groups.flatMap(\.rows).map(\.id) == ["mac/m"])
        let both = archive([mac, studio], orderingHost: ThreadGrouping.allHosts)
        #expect(both.total == 3)
        #expect(both.groups.flatMap(\.rows).map(\.id) == ["mac/m", "studio/s", "studio/t"])
        #expect(both.groups.flatMap(\.rows).map(\.hostOnline) == [true, false, false])
        #expect(both.groups.flatMap(\.rows).map(\.hostName) == ["MacBook", "Studio", "Studio"])
    }

    @Test func aComputerWithoutASnapshotAddsNothing() {
        let bare = HostState(id: "vm", name: "VM", online: false, lastSeen: now)
        #expect(ThreadGrouping.retiredCount(hosts: [bare]) == 0)
        #expect(archive([bare]).groups.isEmpty)
    }

    @Test func activeAndBacklogListsLeaveRetiredThreadsOut() {
        let mac = host(threads: [thread("live", daysAgo: 1, placement: .active), thread("gone", daysAgo: 2)], titles: ["t": "Title"])
        #expect(ThreadGrouping.byWarp(hosts: [mac]).flatMap(\.rows).map(\.thread.id) == ["live"])
    }

    @Test func saysWhichComputerIsOfflineSinceWhenAndWhatIsCached() {
        let line = ThreadGrouping.offlineLine(name: "Studio", since: now.addingTimeInterval(-5 * 60), cached: 12, now: now)
        #expect(line == "Studio offline · 5m ago · 12 cached")
        #expect(ThreadGrouping.offlineLine(name: "Studio", since: .distantPast, cached: 0, now: now) == "Studio offline")
        #expect(ThreadGrouping.offlineLine(name: nil, since: nil, cached: 1, now: now) == "A computer offline · 1 cached")
    }
}
