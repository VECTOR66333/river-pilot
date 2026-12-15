import RiverPilotKit
import SwiftUI

/// The thread's model, reasoning effort and context window, as the desktop's
/// and Android's pickers offer them. Choices come from the thread's owning
/// computer when the sheet opens; Apply sends all three together via
/// `set_model` and applies from the next turn without stopping a running turn.
struct ModelSheet: View {
    let store: ThreadStore
    let key: ThreadKey
    let thread: RiverPilotThread
    var preloaded: ModelList?
    var previewChangeState: ModelChangeState?

    @Environment(\.dismiss) private var dismiss
    @State private var catalog: Catalog
    @State private var attempt = 0
    @State private var chosen: ModelSettings?
    @State private var query = ""

    init(
        store: ThreadStore,
        key: ThreadKey,
        thread: RiverPilotThread,
        preloaded: ModelList? = nil,
        previewChangeState: ModelChangeState? = nil
    ) {
        self.store = store
        self.key = key
        self.thread = thread
        self.preloaded = preloaded
        self.previewChangeState = previewChangeState
        _catalog = State(initialValue: Self.initialCatalog(preloaded: preloaded))
    }

    enum Catalog: Equatable {
        case loading
        case failed(String)
        case loaded(ModelList)
    }

    static func initialCatalog(preloaded: ModelList?) -> Catalog {
        preloaded.map { .loaded($0) } ?? .loading
    }

    private var changeState: ModelChangeState? {
        previewChangeState ?? store.modelChanges[key]
    }

    private var isSaving: Bool {
        switch changeState {
        case .saving, .unconfirmed: true
        case .refused, .none: false
        }
    }

    private var refusalMessage: String? {
        if case .refused(_, let message) = changeState { return message }
        return nil
    }

    private var canApplyHost: Bool {
        preloaded != nil || store.canSetModel(host: key.host, threadId: key.thread)
    }

    /// True once the host has a live synced snapshot that no longer allows
    /// changing this thread's model (e.g. fell back to a proxy route or dropped the full row).
    private var prerequisitesLost: Bool {
        preloaded == nil && store.hasCurrentSnapshot(key.host) && !store.canSetModel(host: key.host, threadId: key.thread)
    }

    var body: some View {
        NavigationStack {
            Group {
                switch catalog {
                case .loading:
                    loadingView
                case .failed(let reason):
                    failedView(reason: reason)
                case .loaded(let list):
                    loadedView(list: list)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.Palette.page)
            .navigationTitle("Model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("model-cancel")
                }
            }
        }
        .accessibilityIdentifier("model-sheet")
        .task(id: attempt) {
            if let preloaded {
                catalog = .loaded(preloaded)
                return
            }
            catalog = .loading
            do {
                let list = try await store.models(host: key.host)
                catalog = .loaded(list)
            } catch is CancellationError {
                return
            } catch {
                store.error = error.localizedDescription
                catalog = .failed(error.localizedDescription)
            }
        }
        .onChange(of: changeState) { _, state in
            if case .refused = state {
                chosen = nil
            }
        }
        .onChange(of: prerequisitesLost) { _, lost in
            if lost { dismiss() }
        }
        .onAppear {
            if prerequisitesLost { dismiss() }
        }
    }

    private var loadingView: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text("Loading models…")
                .font(Theme.Typeface.body)
                .foregroundStyle(Theme.Palette.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("model-loading")
    }

    private func failedView(reason: String) -> some View {
        VStack(spacing: 14) {
            Text("Couldn’t load the models: \(reason)")
                .font(Theme.Typeface.body)
                .foregroundStyle(Theme.Palette.error)
                .multilineTextAlignment(.center)
            Button("Try again") { attempt += 1 }
                .buttonStyle(OutlineButtonStyle())
                .accessibilityIdentifier("model-retry")
        }
        .padding(Theme.Metrics.margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func loadedView(list: ModelList) -> some View {
        let current = list.settings(for: thread)
        let picked = chosen ?? current
        let option = list.option(picked.model)
        let rows = list.listed(current: current.model, query: query)
        let efforts = option?.efforts ?? []
        let windows = option?.contextWindows ?? []

        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                if case .saving(_, let requested) = changeState {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(
                            "Saving \(ModelSelectionPresentation.shortLabel(model: requested.model, effort: requested.effort, contextWindow: requested.contextWindow))…"
                        )
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Theme.Palette.muted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Theme.Palette.surface, in: Theme.shape(Theme.Radius.control))
                    .accessibilityIdentifier("model-sheet-saving")
                } else if case .unconfirmed = changeState {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Refreshing model settings…")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Theme.Palette.muted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Theme.Palette.surface, in: Theme.shape(Theme.Radius.control))
                    .accessibilityIdentifier("model-sheet-refreshing")
                } else if thread.hasActiveTurn {
                    Text("Changes apply to the next turn. The running turn keeps its current settings.")
                        .font(.footnote)
                        .foregroundStyle(Theme.Palette.muted)
                        .accessibilityIdentifier("model-sheet-busy-note")
                }

                searchField
            }
            .padding(.horizontal, Theme.Metrics.margin)
            .padding(.top, 10)
            .padding(.bottom, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if rows.isEmpty {
                        Text("No model matches.")
                            .font(Theme.Typeface.body)
                            .foregroundStyle(Theme.Palette.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 14)
                    } else {
                        ForEach(rows) { row in
                            RowDivider(first: row.id == rows.first?.id, inset: 42)
                            modelRow(row, selected: row.id == picked.model, list: list, picked: picked)
                        }
                    }
                }
                .riverPilotCard()
                .padding(.horizontal, Theme.Metrics.margin)
                .padding(.bottom, 12)
            }
            .scrollDismissesKeyboard(.interactively)

            VStack(alignment: .leading, spacing: 12) {
                if !efforts.isEmpty {
                    choiceGroup(title: "Reasoning effort") {
                        ForEach(efforts, id: \.self) { effort in
                            ModelChoicePill(
                                label: effort,
                                selected: effort == picked.effort,
                                identifier: "effort-\(effort)"
                            ) {
                                store.clearModelChangeNotice(key)
                                chosen = ModelSettings(
                                    model: picked.model,
                                    effort: effort,
                                    contextWindow: picked.contextWindow
                                )
                            }
                            .disabled(isSaving)
                        }
                    }
                }

                if windows.count > 1 {
                    choiceGroup(title: "Context window") {
                        ModelChoicePill(
                            label: "Default (\(ModelList.windowLabel(windows[0])))",
                            selected: picked.contextWindow == nil || picked.contextWindow == windows[0],
                            identifier: "window-default"
                        ) {
                            store.clearModelChangeNotice(key)
                            chosen = ModelSettings(
                                model: picked.model,
                                effort: picked.effort,
                                contextWindow: nil
                            )
                        }
                        .disabled(isSaving)
                        ForEach(Array(windows.dropFirst()), id: \.self) { window in
                            ModelChoicePill(
                                label: ModelList.windowLabel(window),
                                selected: picked.contextWindow == window,
                                identifier: "window-\(window)"
                            ) {
                                store.clearModelChangeNotice(key)
                                chosen = ModelSettings(
                                    model: picked.model,
                                    effort: picked.effort,
                                    contextWindow: window
                                )
                            }
                            .disabled(isSaving)
                        }
                    }
                }

                if let refusalMessage {
                    Text(refusalMessage)
                        .font(.footnote)
                        .foregroundStyle(Theme.Palette.error)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("model-sheet-error")
                }

                Button {
                    apply(picked)
                } label: {
                    HStack(spacing: 8) {
                        if isSaving {
                            ProgressView().controlSize(.small).tint(Theme.Palette.page)
                        }
                        Text(applyTitle)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(InkButtonStyle())
                .disabled(picked == current || isSaving || !canApplyHost)
                .accessibilityIdentifier("model-apply")
            }
            .padding(.horizontal, Theme.Metrics.margin)
            .padding(.top, 12)
            .padding(.bottom, 16)
            .background(Theme.Palette.page)
            .overlay(alignment: .top) {
                Rectangle().fill(Theme.Palette.border).frame(height: 0.5)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Theme.Palette.muted)
            TextField("Search models", text: $query)
                .font(Theme.Typeface.body)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("model-search")
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(Theme.Palette.subtle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .background(Theme.Palette.surface, in: Theme.shape(Theme.Radius.control))
        .overlay(Theme.shape(Theme.Radius.control).stroke(Theme.Palette.border, lineWidth: 0.5))
    }

    private func modelRow(
        _ row: ModelOption,
        selected: Bool,
        list: ModelList,
        picked: ModelSettings
    ) -> some View {
        Button {
            store.clearModelChangeNotice(key)
            // An effort or context window the new model does not take falls back, as on the desktop and Android.
            chosen = ModelSettings(
                model: row.id,
                effort: list.effort(for: row.id, desired: picked.effort),
                contextWindow: list.window(for: row.id, desired: picked.contextWindow)
            )
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.body)
                    .foregroundStyle(selected ? Theme.Palette.accent : Theme.Palette.subtle)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.id)
                        .font(selected ? Theme.Typeface.body.weight(.semibold) : Theme.Typeface.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let owner = row.owner, !owner.isEmpty {
                        Text(owner)
                            .font(Theme.Typeface.detail)
                            .foregroundStyle(Theme.Palette.muted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isSaving)
        .accessibilityIdentifier("model-\(row.id)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(selected ? "Selected" : "")
    }

    private func choiceGroup<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(Theme.Typeface.label)
                .foregroundStyle(Theme.Palette.muted)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    content()
                }
            }
        }
    }

    private var applyTitle: String {
        switch changeState {
        case .saving: "Saving…"
        case .unconfirmed: "Refreshing…"
        case .refused, .none: "Apply"
        }
    }

    private func apply(_ settings: ModelSettings) {
        let store = self.store
        let key = self.key
        Task {
            await store.setModel(host: key.host, threadId: key.thread, settings: settings)
        }
        dismiss()
    }
}

private struct ModelChoicePill: View {
    let label: String
    let selected: Bool
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.footnote.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? Theme.Palette.page : Color.primary)
                .padding(.horizontal, 13)
                .frame(minHeight: 34)
                .background(selected ? Theme.Palette.accent : Theme.Palette.surface, in: Capsule())
                .overlay {
                    if !selected {
                        Capsule().stroke(Theme.Palette.border, lineWidth: 0.5)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(selected ? "Selected" : "")
    }
}
