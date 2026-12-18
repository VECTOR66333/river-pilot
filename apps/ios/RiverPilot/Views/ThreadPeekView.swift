import RiverPilotKit
import SwiftUI

/// The last of a thread's conversation, to read without opening it: a sheet
/// with the newest messages, and Open thread to go there. Nothing in it
/// answers, sends or changes the thread.
///
/// `ThreadPeekView(key:open:)` reads the store from the environment
/// (`.environment(store)`); `ThreadPeekView(store:key:open:)` is given it.
struct ThreadPeekView: View {
    /// How many of the newest entries show.
    static let tail = 24

    let key: ThreadKey
    /// The thread also shows on the page under this sheet, which keeps its
    /// transcript loaded: closing the sheet must not let it go.
    var keepsTranscript = false
    let open: () -> Void
    private let given: ThreadStore?
    @Environment(ThreadStore.self) private var injected: ThreadStore?
    @Environment(\.dismiss) private var dismiss

    init(key: ThreadKey, open: @escaping () -> Void) {
        self.key = key
        self.open = open
        given = nil
    }

    init(store: ThreadStore, key: ThreadKey, keepsTranscript: Bool = false, open: @escaping () -> Void) {
        self.key = key
        self.keepsTranscript = keepsTranscript
        self.open = open
        given = store
    }

    var body: some View {
        NavigationStack {
            Group {
                if let store = given ?? injected {
                    ThreadTail(store: store, key: key, keepsTranscript: keepsTranscript)
                } else {
                    // No store was handed over: there is nothing to read, only the way in.
                    Text("Open the thread to read it.")
                        .font(.subheadline).foregroundStyle(Theme.Palette.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Theme.Palette.page)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Button {
                    dismiss()
                    open()
                } label: {
                    Text("Open thread").frame(maxWidth: .infinity)
                }
                .buttonStyle(InkButtonStyle())
                .padding(.horizontal, Theme.Metrics.margin)
                .padding(.vertical, 10)
                .background(Theme.Palette.page)
                .accessibilityIdentifier("peek-open-thread")
            }
            .navigationTitle((given ?? injected)?.host(key.host)?.thread(key.thread)?.title ?? "Thread")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                        .accessibilityIdentifier("peek-close")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// The newest entries of a thread's transcript, read-only.
private struct ThreadTail: View {
    let store: ThreadStore
    let key: ThreadKey
    let keepsTranscript: Bool

    var body: some View {
        let host = store.host(key.host)
        let thread = host?.thread(key.thread)
        let transcript = store.transcript(key)
        let entries = transcript.entries.suffix(ThreadPeekView.tail)
        let byId = Dictionary(transcript.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let titles = host?.snapshot?.titles ?? [:]
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Metrics.entryGap) {
                if entries.isEmpty {
                    empty(transcript, online: host?.online == true)
                } else if transcript.entries.count > entries.count || transcript.before != nil {
                    Text("Earlier messages are in the thread")
                        .font(.caption).foregroundStyle(Theme.Palette.subtle)
                        .frame(maxWidth: .infinity)
                }
                ForEach(entries) { entry in
                    switch entry {
                    case .item(let item): row(item, titles: titles)
                    case .work(_, let ids, let running):
                        WorkLine(summary: WorkSummary(items: ids.compactMap { byId[$0] }), live: running && thread?.isRunning == true)
                            .accessibilityIdentifier("peek-work")
                    }
                }
                if thread?.status == .failed || thread?.status == .disconnected {
                    StoppedBanner(disconnected: thread?.status == .disconnected)
                }
            }
            .padding(.horizontal, Theme.Metrics.reading)
            .padding(.vertical, 12)
        }
        .defaultScrollAnchor(.bottom)
        .environment(\.attachmentSource, AttachmentSource(store: store, host: key.host, cwd: thread?.cwd))
        .onAppear { store.ensureTranscript(key) }
        .onChange(of: host?.syncGeneration) { _, _ in store.ensureTranscript(key) }
        .onDisappear { if !keepsTranscript { store.releaseTranscript(key) } }
        .accessibilityIdentifier("thread-peek")
    }

    /// A message as the thread shows it; a request as a line that says what
    /// waits, since nothing is answered from here.
    @ViewBuilder
    private func row(_ item: Item, titles: [String: String]) -> some View {
        switch item.kind {
        case .question:
            request(item.state == .pending ? "Waiting on your answer" : "Asked", item.request?.questions?.first?.question ?? item.text, code: false)
        case .approval:
            request(item.state == .pending ? "Waiting on your approval" : "Asked to run", item.text, code: true)
        default:
            MessageView(item: item, hostId: key.host, store: store, fromTitle: item.from.flatMap { titles[$0] }, onOpenThread: { _ in })
        }
    }

    private func request(_ label: String, _ text: String, code: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(Theme.Palette.muted)
            Text(text)
                .font(code ? Theme.Typeface.code : .subheadline)
                .lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(Theme.Palette.panel, in: Theme.shape(Theme.Radius.control))
        .overlay(Theme.shape(Theme.Radius.control).stroke(Theme.Palette.border, lineWidth: 1))
    }

    @ViewBuilder
    private func empty(_ transcript: TranscriptState, online: Bool) -> some View {
        VStack(spacing: 10) {
            if transcript.error != nil {
                Text("This thread did not load.").font(.subheadline).foregroundStyle(Theme.Palette.muted)
                Button("Try again") { store.ensureTranscript(key) }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.Palette.accent)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("peek-retry")
            } else if transcript.loaded {
                Text("Nothing in this thread yet.").font(.subheadline).foregroundStyle(Theme.Palette.muted)
            } else if online {
                ProgressView()
            } else {
                Text("This computer is out of reach, and nothing of this thread is kept on the phone.")
                    .font(.subheadline).foregroundStyle(Theme.Palette.muted)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }
}
