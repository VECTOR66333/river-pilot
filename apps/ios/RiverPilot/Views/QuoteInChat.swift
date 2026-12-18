import RiverPilotKit
import SwiftUI

/// Puts a passage in the conversation's message box as a quote. A code block
/// or a table calls it from its own menu: `quote(text, from: "Code")`.
struct QuoteAction {
    let run: @MainActor (_ text: String, _ source: String?) -> Void

    @MainActor
    func callAsFunction(_ text: String, from source: String? = nil) { run(text, source) }
}

extension EnvironmentValues {
    /// Set inside a conversation that can take a quote; `nil` anywhere else.
    @Entry var quoteInChat: QuoteAction?
}

extension AppModel {
    /// Opens a thread with a passage quoted in its message box: what a brief's or a plan's page calls.
    func open(quoting request: QuoteRequest) {
        request.prefill(store)
        open(host: request.key.host, thread: request.key.thread)
    }
}

/// Copy and Quote in chat, for a long press on a message.
struct MessageQuoteMenu: ViewModifier {
    let text: String
    let source: String
    let id: String
    @Environment(\.quoteInChat) private var quote

    func body(content: Content) -> some View {
        content.contextMenu {
            Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
                .accessibilityIdentifier("copy-message-\(id)")
            if let quote {
                Button("Quote in chat", systemImage: "text.quote") { quote(text, from: source) }
                    .accessibilityIdentifier("quote-message-\(id)")
            }
        }
    }
}
