import RiverPilotKit
import SafariServices
import SwiftUI
import UIKit

/// Where a message's references open from: the thread it is in, and that thread's folder.
struct ReferenceContext: Equatable {
    let model: AppModel
    let key: ThreadKey
    let cwd: String?
    /// Closes the sheet the message is shown in, before the app goes to another page.
    var leave: (() -> Void)?

    static func == (lhs: ReferenceContext, rhs: ReferenceContext) -> Bool {
        lhs.model === rhs.model && lhs.key == rhs.key && lhs.cwd == rhs.cwd
    }
}

extension EnvironmentValues {
    /// Set where text is shown inside a thread; nil anywhere else, where links open as the system opens them.
    @Entry var referenceContext: ReferenceContext?
}

extension View {
    /// Links in this view open in the app: files, threads, plans, briefs, pull requests and web pages.
    @ViewBuilder
    func opensReferences(_ context: ReferenceContext?) -> some View {
        if let context {
            environment(\.openURL, OpenURLAction { url in
                guard let reference = TextReference(url: url) else { return .systemAction }
                ReferenceRouter.open(reference, from: context)
                return .handled
            })
        } else {
            self
        }
    }
}

/// Opens what a reference points at. Pages that belong to the app's own
/// stacks are pushed there; the rest are shown over whatever is on screen,
/// so no row of the conversation has to hold a sheet of its own.
@MainActor
enum ReferenceRouter {
    static func open(_ reference: TextReference, from context: ReferenceContext) {
        let model = context.model
        let host = context.key.host
        switch reference {
        case .thread(let id):
            // A thread this computer no longer lists has nothing to open.
            guard id != context.key.thread, model.store.host(host)?.snapshot?.titles[id] != nil else { return }
            context.leave?()
            model.usage.track(.linkOpened(.thread))
            model.push(.thread(ThreadKey(host: host, thread: id)))
        case .plan(let id):
            context.leave?()
            model.usage.track(.linkOpened(.plan))
            model.push(.plan(hostId: host, id: id))
        case .brief(let id):
            context.leave?()
            model.usage.track(.linkOpened(.brief))
            model.push(.brief(hostId: host, id: id))
        case .pullRequest(let url, _):
            let known = model.dashboard.pullRequests(store: model.store).first { url == $0.pr.url || url.hasPrefix($0.pr.url + "/") }
            model.usage.track(.linkOpened(.pr))
            if let known {
                present(UIHostingController(rootView: PullRequestDetailSheet(model: model, opened: known).reportsScreen(.pullRequest, to: model)))
            } else if let page = URL(string: url) {
                web(page)
            }
        case .web(let url):
            model.usage.track(.linkOpened(.web))
            web(url)
        case .file(let path, let line):
            model.usage.track(.linkOpened(.file))
            let source = AttachmentSource(store: model.store, host: host, cwd: context.cwd)
            let screen = UIHostingController(rootView: RemoteFilePreviewScreen(source: source, path: path, line: line))
            screen.modalPresentationStyle = .fullScreen
            present(screen)
        }
    }

    /// A web page in the app's own Safari view; any other address as the system opens it.
    static func web(_ url: URL) {
        guard url.scheme == "https" || url.scheme == "http" else {
            UIApplication.shared.open(url)
            return
        }
        present(SFSafariViewController(url: url))
    }

    private static func present(_ controller: UIViewController) {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard var top = (windows.first(where: \.isKeyWindow) ?? windows.first)?.rootViewController else { return }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        top.present(controller, animated: true)
    }
}

/// A file on the thread's computer: its lines numbered, with Wrap and Copy,
/// and the line the message named set apart. A phone is sent only a file's
/// first lines, and the screen says so.
struct RemoteFilePreviewScreen: View {
    let source: AttachmentSource
    let path: String
    let line: Int?

    private enum Shown {
        case loading
        case text(String, size: Int64?)
        case image(ChatPicture)
        case message(String)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var shown = Shown.loading

    private var name: String { path.split(separator: "/").last.map(String.init) ?? path }

    var body: some View {
        Group {
            switch shown {
            case .text(let text, let size):
                CodeScreen(
                    title: name, subtitle: path,
                    content: .code(text, language: CodeTokenizer.language(forPath: path), first: 1, marked: line),
                    note: Self.note(text: text, size: size, line: line))
            case .loading:
                frame { ProgressView() }
            case .image(let image):
                frame {
                    ZoomablePicture(image: image, label: name)
                }
            case .message(let message):
                frame {
                    VStack(spacing: 10) {
                        Image(systemName: "doc").font(.title2).foregroundStyle(Theme.Palette.muted)
                        Text(message).font(.footnote).foregroundStyle(Theme.Palette.muted).multilineTextAlignment(.center).padding(.horizontal, 24)
                    }
                }
            }
        }
        .task { await load() }
        .accessibilityIdentifier("file-preview")
    }

    private func frame(@ViewBuilder _ content: () -> some View) -> some View {
        NavigationStack {
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.Palette.panel)
                .navigationTitle(name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Close", systemImage: "xmark") { dismiss() }
                            .labelStyle(.iconOnly)
                            .accessibilityIdentifier("file-preview-close")
                    }
                }
                .tint(.primary)
        }
    }

    private func load() async {
        guard source.reads(path) else {
            shown = .message("This thread has no folder to find \(name) in.")
            return
        }
        do {
            if AttachmentSource.mayAnimate(path), let original = await source.referencedPicture(path) {
                shown = .image(original)
                return
            }
            try Task.checkCancellation()
            switch try await source.store.readAttachmentPreview(host: source.host, path: path, cwd: source.cwd ?? "") {
            case .text(let text, let size, _): shown = .text(text, size: size)
            case .image(_, let data, _, _):
                let image = await Task.detached(priority: .userInitiated) { ChatPicture(data: data) }.value
                shown = image.map(Shown.image) ?? .message("This picture cannot be shown.")
            case .binary(let size, _):
                shown = .message("\(name) is not text (\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))).")
            case .unchanged: shown = .message("\(name) could not be read.")
            case nil: shown = .message("Update River Pilot on this thread's computer to read files from here.")
            }
        } catch is CancellationError {
            return
        } catch {
            // Said where the user asked for the file, as a form says its own error.
            shown = .message("\(name) could not be read: \(error.localizedDescription)")
        }
    }

    /// What the screen leaves out: the computer sends a phone a file's first lines only.
    private static func note(text: String, size: Int64?, line: Int?) -> String? {
        let lines = text.utf8.reduce(1) { $0 + ($1 == 0x0A ? 1 : 0) }
        let partial = size.map { $0 > Int64(text.utf8.count) } ?? false
        if let line, line > lines { return "Line \(line) is past what the computer sends a phone: the file's first lines." }
        return partial ? "The start of the file. The computer sends a phone a file's first lines." : nil
    }
}
