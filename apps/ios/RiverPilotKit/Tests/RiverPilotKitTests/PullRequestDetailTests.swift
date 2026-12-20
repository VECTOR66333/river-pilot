import Foundation
import Testing

@testable import RiverPilotKit

/// A pull request's page: what the host's rows and replies read as, and what
/// a merge changes before any host is asked again.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PullRequestDetailTests {
    private func pull(_ json: JSONValue) throws -> DashboardPR { try json.decode(DashboardPR.self) }

    private func row(_ extra: [String: JSONValue] = [:]) -> JSONValue {
        var row: [String: JSONValue] = [
            "id": "https://github.com/acme/widgets/pull/7", "url": "https://github.com/acme/widgets/pull/7", "number": 7,
            "threadId": "t1", "threadHost": "h1", "threadTitle": "Thread", "title": "Change", "state": "OPEN", "isDraft": false,
            "checks": "failed", "reviewDecision": "APPROVED", "mergeQueue": nil, "autoMerge": false, "lastCheckedAt": "2026-01-01T00:00:00Z",
        ]
        row.merge(extra) { _, new in new }
        return .object(row)
    }

    @Test func aRowWithoutCheckDetailsStillReads() throws {
        let pr = try pull(row())
        #expect(pr.checkDetails == nil)
        #expect(pr.checkSummary == nil)
        #expect(pr.repository == "acme/widgets")
        #expect(pr.stateBadge.text == "Open")
    }

    @Test func checksReadTheHostsWordsAndSurviveOddRows() throws {
        let pr = try pull(row(["checkDetails": [
            ["name": "build", "state": "passed", "link": "", "required": true],
            ["name": "lint", "state": "failed", "link": "https://github.com/acme/widgets/actions/runs/1/job/2", "required": true],
            ["name": "e2e", "state": "pending", "link": "", "required": false],
            ["name": "docs", "state": "skipped"],
            ["name": 4, "required": "yes"],
            "not a check",
        ]]))
        let checks = try #require(pr.checkDetails)
        #expect(checks.map(\.result) == [.passed, .failed, .pending, .skipped, .pending, .pending])
        #expect(checks.map(\.required) == [true, true, false, false, false, false])
        #expect(checks[0].link == nil)
        #expect(checks[1].link?.hasSuffix("/job/2") == true)
        #expect(checks[4].name == "Check")
        #expect(pr.checkSummary == "1 passed · 1 failed · 3 pending · 1 skipped")
    }

    @Test func repositoryAndStateComeFromTheRow() throws {
        #expect(try pull(row(["url": "https://example.com/training/pull/128"])).repository == "training")
        #expect(try pull(row(["url": "not a url"])).repository == nil)
        #expect(try pull(row(["state": "MERGED"])).stateBadge == PullRequestBadge(tone: .good, text: "Merged"))
        #expect(try pull(row(["state": "CLOSED"])).stateBadge.text == "Closed")
        #expect(try pull(row(["isDraft": true])).stateBadge.text == "Draft")
    }

    @Test func unavailableOrConflictingPRsCannotBeReadyEvenWithPassingChecks() throws {
        let legacy = try pull(row(["checks": "passed"]))
        #expect(legacy.stage == .ready && legacy.mergeObstacle == nil)
        let unavailable = try pull(row(["checks": "passed", "checkUnavailable": true]))
        let conflicting = try pull(row(["checks": "passed", "mergeable": "CONFLICTING"]))
        for (pr, reason) in [(unavailable, "Status unavailable"), (conflicting, "Conflicts")] {
            #expect(pr.stage == .blocked)
            #expect(pr.statusLabel == reason && pr.mergeObstacle == reason)
            #expect(pr.badges.map(\.text) == [reason])
        }
    }

    @Test func aPullRequestSaysWhyItTakesNoMerge() throws {
        #expect(try pull(row()).mergeObstacle == nil)
        #expect(try pull(row(["isDraft": true])).mergeObstacle == "A draft cannot be merged.")
        #expect(try pull(row(["state": "MERGED"])).mergeObstacle == "Already merged.")
        #expect(try pull(row(["state": "CLOSED"])).mergeObstacle == "This pull request is closed.")
        #expect(try pull(row(["mergeQueue": "queued"])).mergeObstacle == "Already in the merge queue.")
        #expect(try pull(row(["autoMerge": true])).mergeObstacle == "Auto-merge is already on.")
    }

    @Test func mergeRepliesReadEachOutcome() throws {
        #expect(try MergeReply(["outcome": "merged", "summary": "Merged #7", "pr": [:]]) == MergeReply(outcome: .merged, summary: "Merged #7"))
        #expect(try MergeReply(["outcome": "queued", "summary": ""]) == MergeReply(outcome: .queued))
        #expect(try MergeReply("armed").outcome == .armed)
        #expect(try MergeReply(["merged": true]).outcome == .merged)
        #expect(throws: DashboardError.self) { try MergeReply(["outcome": "exploded"]) }
        #expect(throws: DashboardError.self) { try MergeReply([:]) }
        #expect(MergeMethod.allCases.map(\.rawValue) == ["squash", "rebase", "merge"])
    }

    @Test func aLogReadsAsPlainLinesAndFindsText() {
        #expect(PullRequestCheckLog.text(from: ["check": "lint", "head": "abc", "log": "one"]) == "one")
        #expect(PullRequestCheckLog.text(from: "bare") == "bare")
        #expect(PullRequestCheckLog.text(from: ["head": "abc"]) == nil)
        let lines = PullRequestCheckLog.lines("\u{1B}[31mError:\u{1B}[0m failed\r\nstep two\r\n\nERROR again\n\n")
        #expect(lines == ["Error: failed", "step two", "", "ERROR again"])
        #expect(PullRequestCheckLog.matches(" error ", in: lines) == [0, 3])
        #expect(PullRequestCheckLog.matches("  ", in: lines).isEmpty)
        #expect(PullRequestCheckLog.matches("absent", in: lines).isEmpty)
        #expect(PullRequestCheckLog.step(0, by: 1, count: 2) == 1)
        #expect(PullRequestCheckLog.step(1, by: 1, count: 2) == 0)
        #expect(PullRequestCheckLog.step(0, by: -1, count: 2) == 1)
        #expect(PullRequestCheckLog.step(3, by: 1, count: 0) == 0)
    }

    @Test func aMergeChangesTheOpenPullRequestsAtOnce() throws {
        let dashboard = DashboardStore()
        let one = try pull(row())
        let two = try pull(row(["id": "https://github.com/acme/widgets/pull/8", "url": "https://github.com/acme/widgets/pull/8", "number": 8]))
        let seeded = MobileDashboard(prs: [one, two], history: [], totalPRs: 2, moreHistory: false, truncated: false)
        dashboard.seed(seeded, host: "h1")
        dashboard.seed(seeded, host: "h2")

        dashboard.apply(.armed, to: two.url)
        #expect(dashboard.snapshots["h1"]?.prs.last?.autoMerge == true)
        dashboard.apply(.queued, to: two.url)
        #expect(dashboard.snapshots["h2"]?.prs.last?.mergeQueue == "queued")

        dashboard.apply(.merged, to: one.url)
        for host in ["h1", "h2"] {
            let snapshot = try #require(dashboard.snapshots[host])
            #expect(snapshot.prs.map(\.url) == [two.url])
            #expect(snapshot.totalPRs == 1)
            // A copy another host still lists as open, checked before the merge, stays retired.
            #expect(snapshot.settled?.contains { $0.settles(one) } == true)
        }
    }

    @Test func aHostsRefusalIsShownWithoutTheCallAroundIt() {
        #expect(DashboardStore.message(RelayError.hostError(call: "merge_pr", host: "h1", message: "Checks are failing")) == "Checks are failing")
        #expect(DashboardStore.message(DashboardError.unexpectedReply("Odd")) == "Odd")
    }

    // MARK: - The sample computer

    private func sample() async throws -> ThreadStore {
        let computer = SampleComputer(name: "Sample computer", replyDelay: .milliseconds(20))
        let wss = try #require(computer.pairing.wss)
        let opener = try DirectOpener(url: wss.url, transport: computer.opener, key: SoftwareDeviceKey(), pin: wss.pin)
        let store = ThreadStore(relay: RelayClient(connector: opener, timing: storeTiming))
        store.start()
        try #require(await eventually { store.host(SampleComputer.hostId)?.syncGeneration == 1 })
        return store
    }

    @Test func theSampleListsChecksReadsALogAndMerges() async throws {
        let store = try await sample()
        defer { store.stop() }
        let dashboard = DashboardStore()
        await dashboard.refresh(store: store)
        let rows = dashboard.pullRequests(store: store)
        #expect(rows.count == 3)
        #expect(rows.allSatisfy { $0.pr.checkDetails?.count == 4 })

        let running = try #require(rows.first { $0.pr.checks == "pending" })
        let failed = try #require(running.pr.checkDetails?.first { $0.result == .failed })
        #expect(dashboard.canReadLogs(for: running, store: store))
        let log = try await dashboard.checkLog(for: running, check: failed.name, store: store)
        #expect(PullRequestCheckLog.matches("broken link", in: PullRequestCheckLog.lines(log)).count == 2)
        await #expect(throws: RelayError.self) { try await dashboard.checkLog(for: running, check: "Build", store: store) }

        // A merge the computer refuses is said, and nothing changes.
        #expect(dashboard.mergeObstacle(for: running, store: store) == nil)
        dashboard.merge(running, method: .squash, store: store)
        #expect(dashboard.merges[running.pr.url] == .merging)
        #expect(await eventually { dashboard.merges[running.pr.url] == .failed("Required check “Unit tests” is still running.") })
        dashboard.clearMergeFailure(running.pr.url)
        #expect(dashboard.merges[running.pr.url] == nil)
        #expect(dashboard.pullRequests(store: store).count == 3)

        let ready = try #require(rows.first { $0.pr.checks == "passed" })
        dashboard.merge(ready, method: .rebase, store: store)
        #expect(dashboard.merges[ready.pr.url] == .merging)
        #expect(await eventually {
            if case .done(let reply) = dashboard.merges[ready.pr.url] { return reply.outcome == .merged }
            return false
        })
        #expect(await eventually { dashboard.pullRequests(store: store).count == 2 })
        await dashboard.refresh(store: store)
        #expect(!dashboard.pullRequests(store: store).contains { $0.pr.url == ready.pr.url })
    }
}
