import Foundation
import Testing

@testable import RiverPilotKit

/// What Docs decides without a computer: which briefs are unread, when a plan
/// can be built, and what a rich brief's page may do.
struct BriefAndPlanTests {
    // MARK: - Marks

    @Test func aBriefIsUnreadUntilOpenedAndAgainWhenItChanges() {
        var marks = BriefMarkState()
        #expect(marks.isUnread(host: "h", id: "b", revision: 1))
        marks.setRead(true, host: "h", id: "b", revision: 1)
        #expect(!marks.isUnread(host: "h", id: "b", revision: 1))
        #expect(marks.isUnread(host: "h", id: "b", revision: 2), "a newer revision is new to read")
        #expect(marks.isUnread(host: "other", id: "b", revision: 1), "another computer's brief is its own")
        marks.setRead(false, host: "h", id: "b", revision: 1)
        #expect(marks.isUnread(host: "h", id: "b", revision: 1))
        // A brief its computer gives no revision is read once opened.
        marks.setRead(true, host: "h", id: "plain", revision: nil)
        #expect(!marks.isUnread(host: "h", id: "plain", revision: nil))
    }

    @Test func filtersShowArchivedBriefsOnlyUnderArchived() {
        var marks = BriefMarkState()
        marks.setRead(true, host: "h", id: "read", revision: 1)
        marks.setArchived(true, host: "h", id: "away")
        func shown(_ filter: BriefMarkState.Filter) -> [String] {
            ["new", "read", "away"].filter { marks.shows(filter, host: "h", id: $0, revision: 1) }
        }
        #expect(shown(.all) == ["new", "read"])
        #expect(shown(.unread) == ["new"])
        #expect(shown(.archived) == ["away"])
        marks.setArchived(false, host: "h", id: "away")
        #expect(shown(.archived).isEmpty)
        #expect(shown(.unread) == ["new", "away"])
    }

    @Test func marksSurviveARelaunchAndForgetBriefsThatAreGone() throws {
        let suite = "brief-marks-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var marks = BriefMarkState(defaults: defaults)
        #expect(marks == BriefMarkState())
        marks.setRead(true, host: "h", id: "kept", revision: 3)
        marks.setRead(true, host: "h", id: "gone", revision: 1)
        marks.setArchived(true, host: "h", id: "gone")
        marks.setArchived(true, host: "other", id: "gone")
        marks.save(to: defaults)
        var loaded = BriefMarkState(defaults: defaults)
        #expect(loaded == marks)
        loaded.prune(host: "h", keeping: ["kept"])
        #expect(loaded.read == [BriefMarkState.key(host: "h", id: "kept"): 3])
        #expect(loaded.archived == [BriefMarkState.key(host: "other", id: "gone")], "another computer's marks stay")
    }

    // MARK: - Building a plan

    @Test func aPlanBuildsOnlyWhileItIsActive() {
        #expect(PlanBuild.stage(state: "active", revision: 2, builtRevision: nil, threadRunning: true) == "active")
        #expect(PlanBuild.stage(state: "active", revision: 2, builtRevision: 2, threadRunning: true) == "building")
        #expect(PlanBuild.stage(state: "active", revision: 3, builtRevision: 2, threadRunning: true) == "active", "a newer revision is not built yet")
        #expect(PlanBuild.stage(state: "active", revision: 2, builtRevision: 2, threadRunning: false) == "active")
        #expect(PlanBuild.stage(state: "active", revision: 2, builtRevision: nil, threadRunning: false, justBuilt: true) == "building")
        #expect(PlanBuild.stage(state: "completed", revision: 2, builtRevision: 2, threadRunning: true, justBuilt: true) == "completed")
        #expect(PlanBuild.stage(state: nil, revision: nil, builtRevision: nil, threadRunning: false) == "active")

        #expect(PlanBuild.availability(stage: "active", online: true, capable: true) == .ready)
        #expect(PlanBuild.availability(stage: "active", online: false, capable: true) == .unavailable(PlanBuild.offlineCaption))
        #expect(PlanBuild.availability(stage: "active", online: true, capable: false) == .unavailable(PlanBuild.outdatedCaption))
        #expect(PlanBuild.availability(stage: "building", online: true, capable: true) == .hidden)
        #expect(PlanBuild.availability(stage: "completed", online: false, capable: false) == .hidden)

        #expect(PlanBuild.arguments(id: "p", revision: 3, threadId: "t") == ["id": "p", "revision": 3, "threadId": "t"])
        #expect(PlanBuild.arguments(id: "p", revision: 3, threadId: nil) == ["id": "p", "revision": 3])
        #expect(PlanBuild.label("in_review") == "In review")
    }

    // MARK: - A rich brief's page

    private let theme = BriefSandbox.Theme(
        dark: true, canvas: "#101010", text: "#FFFFFF", muted: "#999999", border: "#333333", ink: "#FFFFFF", onInk: "#000000")

    @Test func thePolicyComesBeforeAnythingTheAgentWrote() throws {
        let authored = """
            <!DOCTYPE html><!-- <head> --><meta http-equiv="Content-Security-Policy" content="default-src *">
            <html><head><script src="https://example.com/x.js"></script></head><body>Hello</body></html>
            """
        let page = BriefSandbox.document(html: authored, theme: theme)
        let policy = try #require(page.range(of: BriefSandbox.contentSecurityPolicy))
        let first = try #require(page.range(of: "<!-- <head> -->"))
        #expect(policy.upperBound < first.lowerBound)
        #expect(!page.contains("default-src *"), "the page's own policy is dropped")
        #expect(page.hasPrefix("<!DOCTYPE html><html data-theme=\"dark\">"))
        #expect(page.components(separatedBy: "<!DOCTYPE").count == 2)
        // Nothing loads, no script of the page's runs, and nothing is sent anywhere.
        let directives = BriefSandbox.contentSecurityPolicy
        #expect(directives.contains("default-src 'none'"))
        #expect(!directives.contains("script-src"))
        #expect(!directives.contains("connect-src"))
        #expect(!directives.contains("http"))
        #expect(directives.contains("form-action 'none'"))
    }

    @Test func aColourThatIsNotOneNeverReachesThePage() {
        var odd = theme
        odd.canvas = "red; } </style><script>alert(1)</script>"
        let page = BriefSandbox.document(html: "<body></body>", theme: odd)
        #expect(!page.contains("alert(1)"))
        #expect(page.contains("--rp-canvas: inherit"))
    }

    @Test func aBriefsDecisionsAreItsThreadsOpenQuestions() throws {
        func item(_ id: String, thread: String, kind: ItemKind = .question, state: ItemState = .pending, seq: Int) -> Item {
            Item(
                id: id, seq: seq, threadId: thread, kind: kind, text: "", state: state,
                request: ItemRequest(id: id, question: kind == .question, questions: [Question(id: "q", question: "Which \"one\"?", options: ["A", "B"], multiple: true)]))
        }
        let items = [
            item("later", thread: "t", seq: 9), item("first", thread: "t", seq: 2), item("other", thread: "u", seq: 1),
            item("done", thread: "t", state: .resolved, seq: 3), item("approval", thread: "t", kind: .approval, seq: 4),
        ]
        let decisions = BriefSandbox.decisions(thread: "t", in: items)
        #expect(decisions.map(\.id) == ["first", "later"])
        #expect(BriefSandbox.decisions(thread: nil, in: items).isEmpty)

        let script = BriefSandbox.syncScript(decisions)
        #expect(script.hasPrefix("window.__briefSync(["))
        let json = String(script.dropFirst("window.__briefSync(".count).dropLast(2))
        let sent = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        #expect(sent.arrayValue?.first?["requestId"] == "first")
        #expect(sent.arrayValue?.first?["questions"]?.arrayValue?.first == ["id": "q", "question": "Which \"one\"?", "options": ["A", "B"], "multiple": true])
        #expect(BriefSandbox.failedScript(requestId: "a\"b", message: "No\nline") == "window.__briefFailed([\"a\\\"b\",\"No\\nline\"]);")
    }

    @Test func aCardsMessageBecomesTheThreadsOwnAnswer() {
        let send: [String: Any] = [
            "action": "send", "requestId": "r",
            "answers": [
                ["questionId": "one", "selected": ["A"], "text": "  because  "],
                ["questionId": "two", "selected": [String](), "text": " "],
            ],
        ]
        #expect(BriefSandbox.message(send) == .send(requestId: "r", answers: ["one": Answer(selected: ["A"], text: "because"), "two": Answer(skipped: true)]))
        // Nothing chosen and nothing written is no answer.
        #expect(BriefSandbox.message(["action": "send", "requestId": "r", "answers": [["questionId": "one", "selected": [String](), "text": ""]]]) == nil)
        #expect(BriefSandbox.message(["action": "ignore", "requestId": "r"]) == .ignore(requestId: "r"))
        #expect(BriefSandbox.message(["action": "explain", "requestId": "r", "question": "Why?"]) == .explain(requestId: "r", question: "Why?"))
        #expect(BriefSandbox.message(["action": "send"]) == nil)
        #expect(BriefSandbox.message(["action": "open", "requestId": "r"]) == nil)
        #expect(BriefSandbox.message("send") == nil)
        #expect(BriefSandbox.explainPrompt(" Why? ").contains("“Why?”"))
    }

    @Test func aLinkOpensInTheAppAndThePageGoesNowhere() throws {
        #expect(BriefSandbox.link(try #require(URL(string: "thread:abc"))) == .thread("abc"))
        #expect(BriefSandbox.link(try #require(URL(string: "plan://p-1#step"))) == .plan("p-1"))
        #expect(BriefSandbox.link(try #require(URL(string: "brief:b%201"))) == .brief("b 1"))
        let web = try #require(URL(string: "https://example.com/a"))
        #expect(BriefSandbox.link(web) == .web(web))
        for refused in ["data:text/html,hi", "javascript:alert(1)", "file:///etc/hosts", "about:blank", "thread:"] {
            #expect(BriefSandbox.link(try #require(URL(string: refused))) == nil, "\(refused)")
        }
        #expect(BriefSandbox.isOwnPage(try #require(URL(string: "about:blank"))))
        #expect(BriefSandbox.isOwnPage(try #require(URL(string: "about:blank#results"))))
        #expect(!BriefSandbox.isOwnPage(try #require(URL(string: "about:srcdoc"))))
        #expect(!BriefSandbox.isOwnPage(web))
    }

    @Test func theBridgeWritesTextAndActsOnlyOnTheUsersTaps() {
        let script = BriefSandbox.bridgeScript
        #expect(script.contains("messageHandlers.\(BriefSandbox.bridgeName).postMessage"))
        #expect(!script.contains("innerHTML"))
        #expect(!script.contains("eval("))
        #expect(script.components(separatedBy: "addEventListener").count - 1 == script.components(separatedBy: "isTrusted !== true").count - 1)
    }
}

/// The sample computer builds a plan and holds a rich brief with a decision.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SampleDocsTests {
    @Test func theSampleBuildsAPlanOnceForItsNewestRevision() throws {
        var host = SampleHost(now: Date())
        let listed = try #require(try host.answer("plans", [:]).result["plans"]?.arrayValue)
        let plan = try #require(listed.first { $0["id"] == "plan-warmup" })
        #expect(plan["todos"] == nil && plan["tasks"]?["total"] == 3, "a list holds counts, not steps")
        #expect(try host.answer("plan", ["id": "plan-warmup"]).result["builtRevision"] == nil)

        #expect(throws: SampleHost.Refusal.self) { try host.answer("build_plan", ["id": "plan-warmup", "revision": 9]) }
        #expect(throws: SampleHost.Refusal.self) { try host.answer("build_plan", ["id": "plan-warmup"]) }
        #expect(throws: SampleHost.Refusal.self) { try host.answer("build_plan", ["id": "nope", "revision": 1]) }
        #expect(throws: SampleHost.Refusal.self) {
            try host.answer("build_plan", ["id": "plan-warmup", "revision": 1, "threadId": .string(SampleContent.notes)])
        }

        let reply = try host.answer("build_plan", PlanBuild.arguments(id: "plan-warmup", revision: 1, threadId: SampleContent.warmup))
        #expect(reply.result["threadId"] == .string(SampleContent.warmup))
        #expect(reply.result["builtRevision"] == 1)
        #expect(reply.events.contains { $0.kind == "status" && $0.status == .running })
        #expect(reply.later?.thread == SampleContent.warmup)
        let built = try host.answer("plan", ["id": "plan-warmup"]).result
        #expect(built["builtRevision"] == 1)
        #expect(built["buildRequest"] == reply.result["buildRequest"])
        #expect(
            PlanBuild.stage(
                state: built["state"]?.stringValue, revision: built["revision"]?.numberValue,
                builtRevision: built["builtRevision"]?.numberValue, threadRunning: true) == "building")
    }

    @Test func theSampleHoldsARichBriefWhoseDecisionIsItsThreadsQuestion() throws {
        var host = SampleHost(now: Date())
        let listed = try #require(try host.answer("read_brief", [:]).result["briefs"]?.arrayValue)
        #expect(listed.count == 3)
        let brief = try host.answer("read_brief", ["id": .string(SampleContent.restartBrief)]).result
        let html = try #require(brief["html"]?.stringValue)
        #expect(html.contains("data-rp-questions"))
        #expect(brief["text"]?.stringValue?.isEmpty == false, "the same brief reads as Markdown")
        #expect(brief["threadId"] == .string(SampleContent.restart))

        let snapshot = try host.answer("snapshot", [:]).result.decode(Snapshot.self)
        let decisions = BriefSandbox.decisions(thread: brief["threadId"]?.stringValue, in: snapshot.items)
        #expect(decisions.map(\.id) == [SampleContent.restartQuestion])
        let question = try #require(decisions.first?.request?.questions?.first)
        #expect(html.contains(question.question), "the page's own section is the question the thread asked")

        // Answering from the brief is the thread's own answer.
        let answered = try host.answer(
            "answer_question",
            ["threadId": .string(SampleContent.restart), "id": .string(SampleContent.restartQuestion),
             "answers": try JSONValue(encoding: [question.id: Answer(selected: ["Step 48,000"])])])
        #expect(answered.later?.text.contains("Step 48,000") == true)
        let after = try host.answer("snapshot", [:]).result.decode(Snapshot.self)
        #expect(BriefSandbox.decisions(thread: SampleContent.restart, in: after.items).isEmpty)
    }
}
