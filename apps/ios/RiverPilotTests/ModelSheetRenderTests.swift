import RiverPilotKit
import SwiftUI
import Testing

@testable import RiverPilot

@MainActor
struct ModelSheetRenderTests {
    private let model = AppModel(
        keys: InMemoryDeviceKeyStore(), pairings: InMemoryDirectPairingStore(), transportKeys: InMemoryTransportKeyStore(),
        removals: InMemoryPendingRemovalStore())

    private var sampleCatalog: ModelList {
        ModelList(
            models: [
                ModelOption(
                    id: "claude-opus-5", owner: "anthropic",
                    efforts: ["low", "medium", "high", "xhigh"],
                    contextWindows: [200_000, 1_000_000]
                ),
                ModelOption(
                    id: "glm-5.3", owner: "zhipu",
                    efforts: ["low", "high", "max"],
                    contextWindows: [262_144]
                ),
                ModelOption(
                    id: "gpt-6-astra", owner: "openai",
                    efforts: ["low", "medium", "high", "xhigh"],
                    contextWindows: [400_000, 1_000_000]
                ),
            ],
            defaultModel: "gpt-6-astra",
            defaultEffort: "medium"
        )
    }

    @Test func rendersModelSheetForIdleAndBusyThreads() throws {
        let catalog = sampleCatalog
        let key = ThreadKey(host: "h", thread: "t")
        let idle = RiverPilotThread(
            id: "t", title: "Refund rounding bug", cwd: "/tmp", model: "claude-opus-5", effort: "high",
            contextWindow: 1_000_000, status: .idle
        )
        #expect(catalog.settings(for: idle) == ModelSettings(model: "claude-opus-5", effort: "high", contextWindow: 1_000_000))
        #expect(catalog.listed(current: idle.model).map(\.id) == ["claude-opus-5", "gpt-6-astra", "glm-5.3"])
        #expect(ModelSheet.initialCatalog(preloaded: catalog) == .loaded(catalog))
        #expect(ModelSheet.initialCatalog(preloaded: nil) == .loading)
        let idleSheet = ModelSheet(store: model.store, key: key, thread: idle, preloaded: catalog)
        try RenderPreview.write("model-sheet") {
            idleSheet.frame(height: 620)
        }

        let busy = RiverPilotThread(
            id: "t", title: "Profile cold start", cwd: "/tmp", model: "claude-opus-5", effort: "medium",
            status: .running
        )
        #expect(busy.hasActiveTurn)
        let busySheet = ModelSheet(store: model.store, key: key, thread: busy, preloaded: catalog)
        try RenderPreview.write("model-sheet-busy") {
            busySheet.frame(height: 640)
        }
    }

    @Test func rendersCollapsedAndExpandedComposerLayout() throws {
        try RenderPreview.write("composer-states") {
            VStack(alignment: .leading, spacing: 18) {
                // Collapsed 1-line state (unfocused & empty).
                ComposerLayout(expanded: false) {
                    Text("Message…")
                        .foregroundStyle(Theme.Palette.subtle)
                        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                        .layoutValue(key: ComposerSlotKey.self, value: .input)
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 40, height: 40)
                        .layoutValue(key: ComposerSlotKey.self, value: .attach)
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 40, height: 40)
                        Image(systemName: "arrow.up")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(Theme.Palette.subtle)
                            .frame(width: 40, height: 40)
                            .background(Color.primary.opacity(0.07), in: Circle())
                    }
                    .layoutValue(key: ComposerSlotKey.self, value: .trailing)
                }
                .riverPilotGlass(RoundedRectangle(cornerRadius: 25, style: .continuous), interactive: true)

                // Expanded 2-row state (full-width multi-line text above borderless model selector + Stop/Send).
                ComposerLayout(expanded: true) {
                    Text(
                        "Focus on the sidebar cache first and skip image prefetch — notice how the input spans the entire width above both left and right controls."
                    )
                    .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                    .layoutValue(key: ComposerSlotKey.self, value: .input)
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 36, height: 36)
                        .layoutValue(key: ComposerSlotKey.self, value: .attach)
                    Text("claude-opus-5 · high")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Theme.Palette.muted)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .frame(minHeight: 36)
                        .layoutValue(key: ComposerSlotKey.self, value: .model)
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 34, height: 34)
                            .background(Theme.Palette.surface, in: Circle())
                            .overlay(Circle().stroke(Theme.Palette.border, lineWidth: 0.5))
                        Image(systemName: "arrow.up")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(Theme.Palette.page)
                            .frame(width: 34, height: 34)
                            .background(Theme.Palette.accent, in: Circle())
                    }
                    .layoutValue(key: ComposerSlotKey.self, value: .trailing)
                }
                .riverPilotGlass(RoundedRectangle(cornerRadius: 22, style: .continuous), interactive: true)
            }
            .padding(16)
            .background(Theme.Palette.page)
        }
    }
}
