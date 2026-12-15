import Foundation
import Testing

@testable import RiverPilotKit

struct SidebarOrderingTests {
    private func host(_ id: String = "desktop", threads: [RiverPilotThread], sidebar: Bool = true) -> HostState {
        HostState(
            id: id, name: id, online: true, lastSeen: .distantPast,
            snapshot: Snapshot(
                threads: threads, capabilities: Capabilities(sidebarOrder: sidebar),
                sidebarThreads: sidebar ? threads.filter { $0.placement != .retired }.map { SidebarThread(thread: $0, host: id) } : nil),
            warps: [Warp(id: "w", name: "Warp", color: 0)], questionBatches: false, error: nil, syncGeneration: 1)
    }

    @Test func rows_in_sidebar_order_keep_the_owners_last_used_time_for_folding() {
        let threads = [
            RiverPilotThread(id: "recent", title: "Recent", position: 0, lastUsedAt: "2099-01-01T00:00:00Z", warp: "w"),
            RiverPilotThread(id: "never", title: "Never", position: 1, warp: "w"),
        ]
        let rows = ThreadGrouping.byWarp(hosts: [host(threads: threads)]).flatMap(\.rows)
        #expect(rows.map(\.thread.id) == ["recent", "never"], "the sidebar's order holds")
        #expect(rows.map(\.thread.lastUsedAt) == ["2099-01-01T00:00:00Z", nil])
    }

    @Test func activity_titles_and_timestamps_never_reorder_threads_or_warps() {
        var threads = [
            RiverPilotThread(id: "first", title: "Z", position: 0, warp: "w"),
            RiverPilotThread(id: "second", title: "A", position: 1, status: .waiting, unread: true, warp: "w"),
            RiverPilotThread(id: "loose", title: "A", position: 2, lastUsedAt: "2099-01-01T00:00:00Z", status: .running),
        ]
        let before = ThreadGrouping.byWarp(hosts: [host(threads: threads, sidebar: false)])
        threads[0].status = .running
        threads[1].status = .idle
        threads[0].lastUsedAt = "2100-01-01T00:00:00Z"
        threads[0].title = "Renamed"
        let after = ThreadGrouping.byWarp(hosts: [host(threads: Array(threads.reversed()), sidebar: false)])
        #expect(before.flatMap(\.rows).map(\.thread.id) == ["first", "second", "loose"])
        #expect(after.map(\.id) == before.map(\.id))
        #expect(after.flatMap(\.rows).map(\.thread.id) == before.flatMap(\.rows).map(\.thread.id))
    }

    @Test(arguments: [false, true])
    func child_before_parent_and_interleaved_replicas_follow_root_positions(reversedArrival: Bool) throws {
        let fixture = try Fixtures.decode("sidebar_order.json", as: SidebarOrderFixture.self)
        var display = host(fixture.host, threads: [])
        display.warps = [Warp(id: try #require(fixture.sidebarThreads.first?.warp), name: "Together", color: 0)]
        let arrivals = reversedArrival ? Array(fixture.sidebarThreads.reversed()) : fixture.sidebarThreads
        for row in arrivals {
            let update = RuntimeEvent(kind: "sidebar", threadId: "", sidebar: [SidebarUpdate(id: row.id, thread: row)])
            display.snapshot = SnapshotReducer.apply(try #require(display.snapshot), event: update)
        }
        let rows = ThreadGrouping.byWarp(hosts: [display], orderingHost: display.id).flatMap(\.rows)
        #expect(rows.map(\.thread.id) == fixture.expectedOrder)
        let owners = Dictionary(uniqueKeysWithValues: fixture.sidebarThreads.map { ($0.id, $0.host) })
        #expect(rows.allSatisfy { $0.hostId == owners[$0.thread.id] })
        #expect(display.snapshot?.threads.isEmpty == true)
        display.snapshot?.sidebarThreads = arrivals.map { row in
            var placed = row
            placed.position = fixture.arrangedOrder.firstIndex(of: row.id)
            return placed
        }
        #expect(SidebarOrdering.threads(on: display).map(\.id) == fixture.arrangedOrder)
    }

    private struct SidebarOrderFixture: Decodable {
        var host: String
        var sidebarThreads: [SidebarThread]
        var expectedOrder: [String]
        var arrangedOrder: [String]
    }

    @Test func desktopFamiliesSetWarpOrderBeforeFilteringOrFolding() throws {
        struct Orders: Decodable {
            var active, backlog, retiredOrder: [[String]]
            var folded, needs: [String]
        }
        let expected = try Fixtures.decode("sidebar_parity.json", as: Orders.self)
        let snapshot = try Fixtures.decode("sidebar_parity.json", as: Snapshot.self)
        var mac = host(threads: snapshot.threads, sidebar: false)
        mac.warps = snapshot.warps ?? []
        func sections(_ place: Placement) -> [WarpSection] {
            ThreadGrouping.byWarp(hosts: [mac], orderingHost: mac.id, placement: place)
        }
        func order(_ place: Placement) -> [[String]] { sections(place).map { $0.rows.map(\.thread.id) } }
        #expect(order(.active) == expected.active)
        #expect(order(.backlog) == expected.backlog)
        #expect(order(.retired) == expected.retiredOrder)
        #expect(Fleet.threads(hosts: [mac], backlog: true).map(\.thread.id) == (expected.active + expected.backlog).flatMap { $0 })
        let group = try #require(sections(.active).last)
        func visible(_ focus: ThreadFocus) -> [ThreadFamily.Member] {
            SidebarFocus.arrange(SidebarFocus.families(group.rows), focus: focus, unfolded: false, settledBefore: nil).shown.flatMap(\.members)
        }
        #expect(visible(.needsYou).prefix(4).map(\.depth) == [0, 1, 2, 1])
        #expect(visible(.all).map(\.row.thread.id) == expected.folded)
        #expect(visible(.needsYou).map(\.row.thread.id) == expected.needs)
    }

    @Test func personalPeerWithoutSidebarOrderUsesTheNextDisplayedRoot() {
        let warps = ["A", "B", "C"].map { Warp(id: $0, name: $0, color: 0) }
        for (ids, moved, before) in [
            (["B", "C", "A"], "A", "C"), (["child", "B", "A", "Q", "P"], "B", "Q"),
            (["child", "B", "A", "P"], "B", "P"), (["B", "A", "P", "child"], "B", "P"),
        ] {
            var peer = host("vm", threads: ids.enumerated().map { i, id in
                RiverPilotThread(id: id, title: id, position: i, warp: warps.first { $0.id == id }?.id, parent: ["child": "P", "C": "B"][id])
            }, sidebar: false)
            peer.warps = warps
            peer.snapshot?.capabilities?.warpEdits = true
            #expect(!peer.canMoveWarps)
            peer.snapshot?.capabilities?.rootWarpMoves = true
            #expect(peer.canMoveWarps)
            let sections = ThreadGrouping.byWarp(hosts: [host("hub", threads: []), peer], orderingHost: peer.id, placement: .active)
            var blocks = WarpBlocks(sections: sections)
            #expect(blocks.move(moved, toWarpIndex: 1) == before)
            #expect(blocks.warps[1] == moved)
        }
    }

    @Test(arguments: [false, true])
    func pickerAndSearchFollowTheSelectedDisplaysWarpEvenWhenTheOwnerHasChanged(backlog: Bool) {
        let rows = ["a", "b", "c"].enumerated().map { RiverPilotThread(id: $1, title: $1, position: $0) }
        let vm = host("vm", threads: rows)
        var mac = host("mac", threads: [])
        mac.snapshot?.sidebarThreads = rows.map { row in
            var replica = row
            if row.id != "b" { replica.warp = "w" }
            return SidebarThread(thread: replica, host: vm.id)
        }
        func order(_ selected: String) -> [String] {
            Fleet.threads(hosts: [vm, mac], backlog: backlog, orderingHost: selected, preferredOrderingHost: mac.id).map(\.thread.id)
        }
        #expect(order(mac.id) == ["a", "c", "b"])
        #expect(order(ThreadGrouping.allHosts) == ["a", "b", "c"])
    }

    @Test(arguments: [false, true])
    func pickerAndSearchAppendUnlinkedComputersInSidebarOrder(backlog: Bool) {
        let vm = host("a", threads: [
            RiverPilotThread(id: "child", title: "Child", position: 0, parent: "root"),
            RiverPilotThread(id: "root", title: "Root", position: 1),
        ])
        let mac = host("b", threads: [RiverPilotThread(id: "selected", title: "Selected", position: 0)])
        let rows = Fleet.threads(hosts: [vm, mac], backlog: backlog, orderingHost: mac.id)
        #expect(rows.map(\.thread.id) == ["selected", "root", "child"])
    }

    @Test func moveBetweenRootsWhenTargetChildArrivedFirst() {
        let rows = ["child", "C", "B", "A"].enumerated().map { i, id in
            RiverPilotThread(id: id, title: id, position: i, warp: i == 0 ? "B" : id, parent: i == 0 ? "B" : nil)
        }
        var mac = host(threads: rows)
        mac.warps = ["A", "B", "C"].map { Warp(id: $0, name: $0, color: 0) }
        let sections = ThreadGrouping.byWarp(hosts: [mac], orderingHost: mac.id, placement: .active)
        var blocks = WarpBlocks(sections: sections)
        #expect(blocks.warps == ["C", "B", "A"])
        #expect(blocks.move("A", toWarpIndex: 1) == "B")
        #expect(blocks.warps == ["C", "A", "B"])
    }

    @Test func movingPastAnEarlyLooseChildTargetsTheParent() {
        func blocks(_ ids: [String]) -> WarpBlocks {
            var mac = host(threads: ids.enumerated().map { i, id in
                RiverPilotThread(id: id, title: id, position: i, warp: ["A", "B"].contains(id) ? id : nil, parent: id == "child" ? "P" : nil)
            })
            mac.warps = ["A", "B"].map { Warp(id: $0, name: $0, color: 0) }
            return WarpBlocks(sections: ThreadGrouping.byWarp(hosts: [mac], orderingHost: mac.id, placement: .active))
        }
        var sheet = blocks(["child", "B", "A", "P"])
        #expect(sheet.move("B", toWarpIndex: 1) == "P")
        #expect(sheet.blocks.map(\.first) == ["A", "B", "P"])
    }

    @Test func preferredDisplayOwnsPositionsAndMissingPositionsFallBackToId() throws {
        let vm = host("vm", threads: [RiverPilotThread(id: "a", title: "A"), RiverPilotThread(id: "b", title: "B", position: 1)])
        var mac = host("mac", threads: [])
        let row: JSONValue = ["id": "y", "host": "vm", "title": "Y", "placement": "active", "status": "idle", "unread": false, "cwd": "", "model": ""]
        let missing = try row.decode(SidebarThread.self)
        #expect(try row.decode(RiverPilotThread.self).position == nil)
        var x = missing
        x.id = "x"
        mac.snapshot?.sidebarThreads = [missing, SidebarThread(thread: RiverPilotThread(id: "a", title: "A", position: 1), host: "vm"), x,
                                       SidebarThread(thread: RiverPilotThread(id: "b", title: "B"), host: "vm")]
        let hosts = [vm, mac]
        func order(_ preferred: String) -> [String] {
            ThreadGrouping.byWarp(hosts: hosts, placement: .active, preferredOrderingHost: preferred).flatMap(\.rows).map(\.thread.id)
        }
        #expect(order(mac.id) == ["b", "a", "x", "y"])
        #expect(order(vm.id) == ["a", "b", "x", "y"])
        #expect(Fleet.threads(hosts: hosts, preferredOrderingHost: mac.id).map(\.thread.id) == ["b", "a"])
    }

    @Test func nested_and_orphan_families_use_the_same_traversal() throws {
        let desktop = host(threads: [
            RiverPilotThread(id: "a", title: "Root", position: 0, warp: "w"),
            RiverPilotThread(id: "orphan", title: "Orphan", position: 1, warp: "w", parent: "missing"),
            RiverPilotThread(id: "sibling", title: "Sibling", position: 2, warp: "w", parent: "a"),
            RiverPilotThread(id: "child", title: "Child", position: 3, warp: "w", parent: "a"),
            RiverPilotThread(id: "grandchild", title: "Grandchild", position: 4, warp: "w", parent: "child"),
        ])
        let section = try #require(ThreadGrouping.byWarp(hosts: [desktop]).first)
        #expect(section.rows.map(\.thread.id) == ["a", "sibling", "child", "grandchild", "orphan"])
        #expect(section.rows.last?.thread.parent == "missing")
    }

    @Test func cyclic_parent_metadata_emits_each_row_once() {
        let desktop = host(threads: [
            RiverPilotThread(id: "a", title: "A", position: 0, warp: "w", parent: "b"),
            RiverPilotThread(id: "b", title: "B", position: 1, warp: "w", parent: "a"),
            RiverPilotThread(id: "c", title: "C", position: 2, warp: "w", parent: "a"),
        ])
        let ids = ThreadGrouping.byWarp(hosts: [desktop]).flatMap(\.rows).map(\.thread.id)
        #expect(ids.count == 3 && Set(ids) == ["a", "b", "c"])
    }

    @Test func the_same_warp_on_two_hosts_keeps_each_desktops_order() {
        let first = RiverPilotThread(id: "first", title: "First", position: 0, warp: "w")
        let second = RiverPilotThread(id: "second", title: "Second", position: 1, warp: "w")
        let mac = host("mac", threads: [first, second])
        var vm = host("vm", threads: [first, second])
        vm.snapshot?.threads = []
        vm.snapshot?.sidebarThreads?[0].host = "mac"
        vm.snapshot?.sidebarThreads?[1].host = "mac"
        vm.snapshot?.sidebarThreads?[0].position = 1
        vm.snapshot?.sidebarThreads?[1].position = 0
        let macSections = ThreadGrouping.byWarp(hosts: [vm, mac], orderingHost: "mac")
        let vmSections = ThreadGrouping.byWarp(hosts: [mac, vm], orderingHost: "vm")
        #expect(macSections.flatMap(\.rows).map(\.thread.id) == ["first", "second"])
        #expect(vmSections.flatMap(\.rows).map(\.thread.id) == ["second", "first"])
        #expect(macSections.first?.id != vmSections.first?.id)
        #expect(vmSections.flatMap(\.rows).allSatisfy { $0.hostId == "mac" })
        #expect(vmSections.allSatisfy { $0.hostId == "vm" })
    }

    @Test func active_and_backlog_warps_are_separate_and_retired_stays_hidden() {
        let desktop = host(threads: [
            RiverPilotThread(id: "active", title: "Active", placement: .active, position: 5, warp: "w"),
            RiverPilotThread(id: "backlog", title: "Backlog", placement: .backlog, position: 0, warp: "w"),
            RiverPilotThread(id: "retired", title: "Retired", placement: .retired, position: 0, warp: "w"),
        ])
        let sections = ThreadGrouping.byWarp(hosts: [desktop])
        #expect(sections.map(\.placement) == [.active, .backlog])
        #expect(Set(sections.map(\.id)).count == 2)
        #expect(sections.flatMap(\.rows).map(\.thread.id) == ["active", "backlog"])
    }

    @Test func an_unwarped_thread_stays_between_warp_blocks() {
        let desktop = host(threads: [
            RiverPilotThread(id: "a", title: "A", position: 0, warp: "w"),
            RiverPilotThread(id: "loose", title: "Loose", position: 1),
            RiverPilotThread(id: "b", title: "B", position: 2, warp: "another"),
        ])
        #expect(ThreadGrouping.byWarp(hosts: [desktop]).flatMap(\.rows).map(\.thread.id) == ["a", "loose", "b"])
    }

    @Test func unwarped_threads_in_a_row_share_one_section_and_keep_their_families() {
        let desktop = host(threads: [
            RiverPilotThread(id: "a", title: "A", position: 0),
            RiverPilotThread(id: "b", title: "B", position: 1),
            RiverPilotThread(id: "b-child", title: "B's subthread", position: 2, parent: "b"),
            RiverPilotThread(id: "in-warp", title: "In a warp", position: 3, warp: "w"),
            RiverPilotThread(id: "c", title: "C", position: 4),
            RiverPilotThread(id: "later", title: "Backlog", placement: .backlog, position: 5),
        ])
        let sections = ThreadGrouping.byWarp(hosts: [desktop])
        #expect(sections.map { $0.rows.map(\.thread.id) } == [["a", "b", "b-child"], ["in-warp"], ["c"], ["later"]])
        #expect(Set(sections.map(\.id)).count == 4)
    }

    @Test func old_and_offline_hosts_keep_their_cached_order() {
        let threads = [RiverPilotThread(id: "a", title: "A", position: 0), RiverPilotThread(id: "b", title: "B", position: 1)]
        let old = host(threads: threads, sidebar: false)
        var offline = host(threads: threads)
        offline.online = false
        #expect(ThreadGrouping.byWarp(hosts: [old]).flatMap(\.rows).map(\.thread.id) == ["a", "b"])
        #expect(ThreadGrouping.byWarp(hosts: [offline]).flatMap(\.rows).map(\.thread.id) == ["a", "b"])
    }

    @Test func released_ios_decoder_accepts_new_snapshots_and_ignores_sidebar_batches() throws {
        let frame = try Fixtures.json("result_snapshot.json")
        let oldSnapshot = try #require(frame["result"]).decode(SnapshotBeforeSidebar.self)
        let currentSnapshot = try Fixtures.snapshot()
        #expect(oldSnapshot.threads == currentSnapshot.threads)
        #expect(oldSnapshot.items == currentSnapshot.items)
        let event = try #require(Fixtures.json("sidebar_events.json").arrayValue?.first?["payload"])
        let oldEvent = try event.decode(RuntimeEventBeforeSidebar.self)
        #expect(oldEvent.kind == "sidebar" && oldEvent.threadId.isEmpty)
        #expect(oldEvent.thread == nil && oldEvent.item == nil)
        let decodedWithoutUnknownFields = try JSONValue(encoding: oldEvent).decode(RuntimeEvent.self)
        #expect(SnapshotReducer.apply(currentSnapshot, metadataEvent: decodedWithoutUnknownFields) == currentSnapshot)
    }

    private struct SnapshotBeforeSidebar: Decodable {
        var threads: [RiverPilotThread]
        var items: [Item]
        var queued: [QueuedMessage]
        var alerts: [String: Int]
    }

    private struct RuntimeEventBeforeSidebar: Codable {
        var kind: String
        var threadId: String
        var thread: RiverPilotThread?
        var item: Item?
    }

    @Test func rust_sidebar_batch_updates_only_sidebar_rows() throws {
        let snapshot = try Fixtures.snapshot()
        let frames = try Fixtures.decode("sidebar_events.json", as: [RelayToClient].self)
        guard case .event(_, "river-pilot-event", let payload) = frames.first else { Issue.record("sidebar frame"); return }
        let event = try payload.decode(RuntimeEvent.self)
        let updated = SnapshotReducer.apply(snapshot, metadataEvent: event)
        #expect(updated.threads == snapshot.threads)
        #expect(updated.items == snapshot.items)
        #expect(updated.sidebarThreads?.first { $0.id == Fixtures.ship }?.status == .idle)
        #expect(updated.sidebarThreads?.contains { $0.placement == .retired } == false)
        let legacy = Snapshot(threads: snapshot.threads, items: snapshot.items, queued: snapshot.queued, alerts: snapshot.alerts)
        #expect(SnapshotReducer.apply(legacy, metadataEvent: event) == legacy)
    }

    @Test func sidebar_batches_remove_retired_and_deleted_rows_without_rewriting_owned_metadata() {
        let first = RiverPilotThread(id: "a", title: "A")
        let second = RiverPilotThread(id: "b", title: "B")
        let snapshot = host(threads: [first, second]).snapshot!
        var retired = SidebarThread(thread: first, host: "desktop")
        retired.placement = .retired
        let event = RuntimeEvent(kind: "sidebar", threadId: "", sidebar: [
            SidebarUpdate(id: "a", thread: retired), SidebarUpdate(id: "b", deleted: true),
        ])
        let updated = SidebarReducer.apply(snapshot, event: event)
        #expect(updated.sidebarThreads?.isEmpty == true)
        #expect(updated.threads == snapshot.threads)
    }
}
