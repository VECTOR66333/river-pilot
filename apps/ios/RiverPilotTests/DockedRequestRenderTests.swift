import RiverPilotKit
import SwiftUI
import Testing
import UIKit

@testable import RiverPilot

/// Renders Design A (one-line collapsed pill, expanded card, multi-request
/// stepper, approval card, and keyboard-up states) across light/dark and
/// iPhone 17 (402 pt) / iPhone SE (375 pt) widths.
@MainActor
struct DockedRequestRenderTests {
    private let model = AppModel(
        keys: InMemoryDeviceKeyStore(), pairings: InMemoryDirectPairingStore(), transportKeys: InMemoryTransportKeyStore(),
        removals: InMemoryPendingRemovalStore())

    private func decodeItem(_ value: JSONValue) throws -> Item {
        try value.decode()
    }

    private func sampleRequests() throws -> [Item] {
        let singleQuestion = try decodeItem([
            "id": "q-ckpt", "threadId": "t", "kind": "question", "text": "", "state": "pending",
            "at": "2026-12-16T10:00:00Z",
            "request": [
                "id": "q-ckpt", "question": true,
                "questions": [[
                    "id": "q1",
                    "question": "Which checkpoint should the run restart from now that the shard-counter fix in `#481` is merged? Step 48,000 saves ~6 hours over Step 46,000.",
                    "options": [
                        "Step 48,000 (40 min to redo)",
                        "Step 46,000, to be safe (7 hours)",
                        "Wait until evals on 48,000 finish",
                    ],
                ]],
            ],
        ])
        let approval = try decodeItem([
            "id": "ap-pub", "threadId": "t", "kind": "approval",
            "text": "python tools/publish.py reports/step-48000.html --channel evals",
            "state": "pending", "at": "2026-12-16T10:01:00Z",
            "request": ["id": "req-ap", "question": false],
        ])
        let multiQuestion = try decodeItem([
            "id": "q-multi", "threadId": "t", "kind": "question", "text": "", "state": "pending",
            "at": "2026-12-16T10:02:00Z",
            "request": [
                "id": "q-multi", "question": true,
                "questions": [
                    [
                        "id": "m1",
                        "question": "Which warmup length should the resumed run use?",
                        "options": ["Keep 1,000 steps", "Extend to 2,000 steps"],
                    ],
                    [
                        "id": "m2",
                        "question": "Which diagnostics should stay enabled?",
                        "options": ["Per-shard read counters", "Gradient norm histogram"],
                        "multiple": true,
                    ],
                ],
            ],
        ])
        return [singleQuestion, approval, multiQuestion]
    }

    private func samplePR() throws -> DashboardPR {
        let url = JSONValue.string("https://github.com/o/r/pull/481")
        let value: JSONValue = [
            "id": url, "url": url, "number": 481, "threadId": "t", "threadTitle": "Restart from last good checkpoint",
            "title": "Restore shard counter on resume", "state": "OPEN", "isDraft": false,
            "checks": "passed", "reviewDecision": "APPROVED", "autoMerge": false,
        ]
        return try value.decode()
    }

    private func connectedSampleModel() async throws -> AppModel {
        let computer = SampleComputer(name: "Studio Mac")
        let opener = computer.opener
        let sample = AppModel(
            keys: InMemoryDeviceKeyStore(), pairings: InMemoryDirectPairingStore(computer.pairing),
            transportKeys: InMemoryTransportKeyStore(), removals: InMemoryPendingRemovalStore(),
            transport: { _ in opener }, isSample: true, autoDirectPair: false)
        sample.start()
        for _ in 0..<300 {
            if sample.store.hasCurrentSnapshot(SampleComputer.hostId) { return sample }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return sample
    }

    private func previewShell(
        selection: DockedSelection,
        height: CGFloat,
        hostId: String = "h",
        store: ThreadStore? = nil,
        composerFocused: Bool = false,
        draftText: String = "",
        keyboardHeight: CGFloat = 0,
        pr: DashboardPR? = nil
    ) -> some View {
        let resolvedStore = store ?? model.store
        let answersSingle = selection.composerTarget?.singleQuestion != nil
        let expandedComposer = composerFocused || !draftText.isEmpty
        return VStack(spacing: 0) {
            VStack(spacing: 1) {
                Text("Restart from last good checkpoint")
                    .font(.headline)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    StatusMark(mark: ThreadMark(status: .waiting, unread: false))
                        .scaleEffect(0.75)
                        .frame(width: 12, height: 12)
                    Text("Needs you · Training run")
                        .font(.caption)
                        .foregroundStyle(Theme.Palette.muted)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .overlay(alignment: .bottom) {
                Rectangle().fill(Theme.Palette.border).frame(height: 0.5)
            }

            if let pr {
                PullRequestStrip(pr: pr)
                    .padding(.horizontal, Theme.Metrics.margin)
                    .padding(.vertical, 6)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Metrics.entryGap) {
                    UserBubble(text: "Loss jumped around step 48,200 last night. Find out why.")
                    MarkdownView(
                        text: "Shard `0412` was read **nine times** in a row because `resume.py` skipped `state.shard`. The fix is merged in `#481`."
                    )
                    UserBubble(text: "Once the loader fix is in, restart the run.")
                    MarkdownView(
                        text: "Two clean checkpoints exist before the spike:\n\n| Checkpoint | Loss | To redo |\n| --- | --- | --- |\n| Step 48,000 | 2.31 | 40 min |\n| Step 46,000 | 2.34 | 7 hours |\n\nI would take **Step 48,000**."
                    )
                }
                .font(Theme.Typeface.reading)
                .padding(.horizontal, Theme.Metrics.margin)
                .padding(.vertical, 10)
            }
            .defaultScrollAnchor(.bottom)
            .fadesTowardFoot(height: 48)
            .frame(maxHeight: .infinity)

            VStack(spacing: 8) {
                DockedRequestPanel(
                    selection: selection,
                    hostId: hostId,
                    store: resolvedStore,
                    written: .constant(draftText),
                    composerFocused: composerFocused,
                    onClearWritten: { _ in },
                    onCollapse: {},
                    onExpand: {},
                    onStep: { _ in }
                )

                composerPreview(
                    answersSingle: answersSingle,
                    expanded: expandedComposer,
                    draftText: draftText
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            if keyboardHeight > 0 {
                simulatedKeyboard(height: keyboardHeight)
            }
        }
        .frame(height: height)
        .background(Theme.Palette.page)
        .clipShape(Theme.shape(18))
        .overlay(Theme.shape(18).stroke(Theme.Palette.border, lineWidth: 1))
    }

    private func composerPreview(answersSingle: Bool, expanded: Bool, draftText: String) -> some View {
        let placeholder = answersSingle ? "Or answer in your own words…" : "Message…"
        let hasText = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return ComposerLayout(expanded: expanded) {
            Text(hasText ? draftText : placeholder)
                .foregroundStyle(hasText ? Color.primary : Theme.Palette.subtle)
                .frame(maxWidth: .infinity, minHeight: expanded ? 24 : 40, alignment: .leading)
                .layoutValue(key: ComposerSlotKey.self, value: .input)

            if !answersSingle {
                Image(systemName: "plus")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: expanded ? 36 : 40, height: expanded ? 36 : 40)
                    .layoutValue(key: ComposerSlotKey.self, value: .attach)
            }

            if expanded && !answersSingle {
                Text("gpt-6-astra · high")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.Palette.muted)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .frame(minHeight: 36)
                    .layoutValue(key: ComposerSlotKey.self, value: .model)
            }

            HStack(spacing: 4) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 40, height: 40)
                Image(systemName: "arrow.up")
                    .font(.system(size: expanded ? 15 : 16, weight: .bold))
                    .foregroundStyle(hasText ? Theme.Palette.page : Theme.Palette.subtle)
                    .frame(width: expanded ? 34 : 40, height: expanded ? 34 : 40)
                    .background(hasText ? Theme.Palette.accent : Color.primary.opacity(0.07), in: Circle())
            }
            .layoutValue(key: ComposerSlotKey.self, value: .trailing)
        }
        .riverPilotGlass(RoundedRectangle(cornerRadius: expanded ? 22 : 25, style: .continuous), interactive: true)
    }

    private func simulatedKeyboard(height: CGFloat) -> some View {
        VStack(spacing: 6) {
            HStack {
                Text("Keyboard")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.Palette.muted)
                Spacer()
                Text("Done")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.Palette.unread)
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            ForEach(["Q W E R T Y U I O P", "A S D F G H J K L", "Z X C V B N M"], id: \.self) { row in
                HStack(spacing: 4) {
                    ForEach(row.split(separator: " "), id: \.self) { key in
                        Text(key)
                            .font(.subheadline)
                            .frame(maxWidth: .infinity, minHeight: 32)
                            .background(Theme.Palette.card, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                }
                .padding(.horizontal, 6)
            }
            Spacer(minLength: 0)
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .background(Theme.Palette.inset)
    }

    @Test func collapsedPillIsCompactComparedToExpandedCard() throws {
        let requests = try sampleRequests()
        let single = [requests[0]]
        let expanded = DockedSelection(requests: single, index: 0, isCollapsed: false)
        let collapsed = DockedSelection(requests: single, index: 0, isCollapsed: true)

        func measuredHeight(_ selection: DockedSelection, width: CGFloat) -> CGFloat {
            let controller = UIHostingController(
                rootView: DockedRequestPanel(
                    selection: selection,
                    hostId: "h",
                    store: model.store,
                    written: .constant(""),
                    composerFocused: false,
                    onClearWritten: { _ in },
                    onCollapse: {},
                    onExpand: {},
                    onStep: { _ in }
                )
            )
            controller.safeAreaRegions = []
            return controller.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        }

        for width: CGFloat in [402, 375] {
            let pillH = measuredHeight(collapsed, width: width - 24)
            let cardH = measuredHeight(expanded, width: width - 24)
            #expect(pillH >= 44 && pillH <= 56, "collapsed pill stays a compact single-line 44pt capsule at width \(width)")
            #expect(cardH > pillH * 4, "collapsing recovers substantial vertical space at width \(width)")
        }
    }

    @Test func rendersOneDecisionOnIPhone17AndSE() throws {
        let requests = try sampleRequests()
        let single = [requests[0]]
        let pr = try samplePR()

        // RenderPreview adds 16pt outer padding on each side, so pass deviceWidth + 32
        // to lay out the inner thread shell at exact iPhone 17 (402pt) and SE (375pt) widths.
        try RenderPreview.write("docked-1-expanded-iphone17", width: 434) {
            previewShell(
                selection: DockedSelection(requests: single, index: 0, isCollapsed: false),
                height: 760,
                pr: pr
            )
        }
        try RenderPreview.write("docked-1-collapsed-iphone17", width: 434) {
            previewShell(
                selection: DockedSelection(requests: single, index: 0, isCollapsed: true),
                height: 760,
                pr: pr
            )
        }
        try RenderPreview.write("docked-1-expanded-iphonese", width: 407) {
            previewShell(
                selection: DockedSelection(requests: single, index: 0, isCollapsed: false),
                height: 600,
                pr: pr
            )
        }
        try RenderPreview.write("docked-1-collapsed-iphonese", width: 407) {
            previewShell(
                selection: DockedSelection(requests: single, index: 0, isCollapsed: true),
                height: 600,
                pr: pr
            )
        }
    }

    @Test func rendersThreePendingRequestsAndApprovalStepper() async throws {
        let sample = try await connectedSampleModel()
        defer { sample.store.stop() }
        let requests = try sampleRequests()
        let pr = try samplePR()

        try RenderPreview.write("docked-3-expanded-iphone17", width: 434) {
            previewShell(
                selection: DockedSelection(requests: requests, index: 0, isCollapsed: false),
                height: 760,
                hostId: SampleComputer.hostId,
                store: sample.store,
                pr: pr
            )
        }
        try RenderPreview.write("docked-3-collapsed-iphone17", width: 434) {
            previewShell(
                selection: DockedSelection(requests: requests, index: 0, isCollapsed: true),
                height: 760,
                hostId: SampleComputer.hostId,
                store: sample.store,
                pr: pr
            )
        }
        try RenderPreview.write("docked-3-approval-iphone17", width: 434) {
            previewShell(
                selection: DockedSelection(requests: requests, index: 1, isCollapsed: false),
                height: 760,
                hostId: SampleComputer.hostId,
                store: sample.store,
                pr: pr
            )
        }
    }

    @Test func rendersKeyboardUpCollapsedAndAnsweringStatesOnIPhoneSE() throws {
        let requests = try sampleRequests()
        let pr = try samplePR()
        let key = ThreadKey(host: "h", thread: "t")
        model.store.editComposer(key).setAnswers(
            ["q1": Answer(selected: ["Step 48,000 (40 min to redo)"])],
            for: requests[0].id
        )

        // Keyboard up while collapsed: pill sits above expanded normal "Message…" composer with + attach & model picker.
        try RenderPreview.write("docked-keyboard-collapsed-iphonese", width: 407) {
            previewShell(
                selection: DockedSelection(requests: requests, index: 0, isCollapsed: true),
                height: 600,
                composerFocused: true,
                draftText: "Check the shard logs before restarting",
                keyboardHeight: 170,
                pr: pr
            )
        }

        // Keyboard up while expanded on single question: compacts to DockedCompactAnswerBar so transcript stays visible.
        try RenderPreview.write("docked-keyboard-answering-iphonese", width: 407) {
            previewShell(
                selection: DockedSelection(requests: requests, index: 0, isCollapsed: false),
                height: 600,
                composerFocused: true,
                draftText: "Also verify shard 0412 checksum",
                keyboardHeight: 170,
                pr: pr
            )
        }
    }

    @Test func longApprovalCommandRemainsBoundedAndDynamicTypePillFitsSEWidth() throws {
        let longCommand = (1...30).map { "step_\($0) --verify-shard /data/checkpoints/step-48000/shard-\($0).bin \\" }.joined(separator: "\n")
        let longApproval = try decodeItem([
            "id": "ap-long", "threadId": "t", "kind": "approval",
            "text": .string(longCommand),
            "state": "pending", "at": "2026-12-16T10:05:00Z",
            "request": ["id": "req-long", "question": false],
        ])
        let selection = DockedSelection(requests: [longApproval], index: 0, isCollapsed: false)
        let approvalController = UIHostingController(
            rootView: DockedRequestPanel(
                selection: selection,
                hostId: "h",
                store: model.store,
                written: .constant(""),
                composerFocused: false,
                actionsDisabled: true,
                onClearWritten: { _ in },
                onCollapse: {},
                onExpand: {},
                onStep: { _ in }
            )
        )
        approvalController.safeAreaRegions = []
        let approvalSize = approvalController.sizeThatFits(in: CGSize(width: CGFloat(351), height: CGFloat.greatestFiniteMagnitude))
        #expect(approvalSize.height < 380, "long approval command scrolls internally without blowing past the docked budget")

        let requests = try sampleRequests()
        let largeTypePill = UIHostingController(
            rootView: DockedRequestPill(
                selection: DockedSelection(requests: requests, index: 0, isCollapsed: true),
                onExpand: {}
            )
            .environment(\.dynamicTypeSize, .xxxLarge)
        )
        largeTypePill.safeAreaRegions = []
        let pillSize = largeTypePill.sizeThatFits(in: CGSize(width: CGFloat(351), height: CGFloat.greatestFiniteMagnitude))
        #expect(pillSize.width <= 351.5)
        #expect(pillSize.height >= 44 && pillSize.height <= 80, "collapsed pill stays single-line under xxxLarge Dynamic Type")
    }
}
