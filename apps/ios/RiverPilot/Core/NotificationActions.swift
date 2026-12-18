import RiverPilotKit
import UIKit
import UserNotifications

/// A button on a notification.
nonisolated enum NotificationAction: String, CaseIterable, Sendable {
    /// Answers a question with what the user types.
    case answer = "ANSWER"
    /// Resolves a question without telling the agent anything.
    case ignore = "IGNORE"
    case allowOnce = "ALLOW_ONCE"
    case deny = "DENY"

    /// What a notification says when the action did not reach the computer.
    var notSentTitle: String {
        switch self {
        case .answer, .ignore: "Reply not sent"
        case .allowOnce, .deny: "Approval not sent"
        }
    }

    var notSentBody: String {
        switch self {
        case .answer: "Your computer could not be reached. Your reply is kept as a draft in the thread."
        case .ignore: "Your computer could not be reached. The question still waits in the thread."
        case .allowOnce, .deny: "Your computer could not be reached. The request still waits in the thread."
        }
    }
}

/// The sets of buttons a notification carries.
nonisolated enum NotificationCategory {
    static let question = "QUESTION"
    static let approval = "APPROVAL"
    /// An approval whose request the notification shows only the start of: it can be denied from there, not allowed.
    static let approvalDenyOnly = "APPROVAL_DENY_ONLY"

    static var all: Set<UNNotificationCategory> {
        let answer = UNTextInputNotificationAction(
            identifier: NotificationAction.answer.rawValue, title: "Answer…", options: [],
            textInputButtonTitle: "Send", textInputPlaceholder: "Your answer")
        let ignore = UNNotificationAction(identifier: NotificationAction.ignore.rawValue, title: "Ignore", options: [])
        // Allowing asks for the phone to be unlocked; denying is safe from the lock screen.
        let allow = UNNotificationAction(
            identifier: NotificationAction.allowOnce.rawValue, title: "Allow once", options: [.authenticationRequired])
        let deny = UNNotificationAction(identifier: NotificationAction.deny.rawValue, title: "Deny", options: [.destructive])
        return [
            UNNotificationCategory(identifier: question, actions: [answer, ignore], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: approval, actions: [allow, deny], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: approvalDenyOnly, actions: [deny], intentIdentifiers: [], options: []),
        ]
    }
}

/// What a notification's action needs of the app: the connections, the store's calls, and
/// the thread's draft. A test's own in tests.
protocol NotificationActionGate: AnyObject {
    /// Runs `work` with the connections up though the app is in the background, and pauses them after it.
    func connected<T>(_ work: @MainActor () async -> T) async -> T
    /// Whether `host` is connected and holds its threads as they are now.
    func isReady(_ host: String) -> Bool
    /// The pending request of `kind` in `key`: the one with `id`, or its oldest when no ID came with the notification.
    func pending(_ kind: ItemKind, id: String?, in key: ThreadKey) -> Item?
    func answer(_ item: Item, in key: ThreadKey, answers: [String: Answer]) async throws
    func dismiss(_ item: Item, in key: ThreadKey) async throws
    func approve(_ item: Item, in key: ThreadKey, allow: Bool) async throws
    /// Keeps `text` as the draft of `key`, for the user to send from the thread.
    func keepDraft(_ text: String, for key: ThreadKey)
}

/// Carries out a notification's action: it reconnects, waits a few seconds for the
/// computer, and sends. What cannot be sent becomes one more notification saying so, and a
/// typed reply stays as the thread's draft. No error shows anywhere else.
final class NotificationActionHandler {
    nonisolated enum Refusal: Error { case gone, partial }

    private let gate: any NotificationActionGate
    private let poster: any NotificationPosting
    private let sleep: @Sendable (Duration) async throws -> Void
    /// How long the computer has to connect and send its threads.
    private let wait: Duration
    private let step: Duration

    init(
        gate: any NotificationActionGate, poster: any NotificationPosting,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        wait: Duration = .seconds(6), step: Duration = .milliseconds(100)
    ) {
        self.gate = gate
        self.poster = poster
        self.sleep = sleep
        self.wait = wait
        self.step = step
    }

    /// Whether the action reached the computer, or there was nothing left to act on.
    @discardableResult
    func perform(_ action: NotificationAction, key: ThreadKey, item: String?, text: String?) async -> Bool {
        let reply = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // An answer with nothing typed says nothing.
        if action == .answer, reply.isEmpty { return true }
        let sent = await gate.connected {
            guard await self.ready(key.host) else { return false }
            do {
                try await self.send(action, key: key, item: item, reply: reply)
                return true
            } catch {
                return false
            }
        }
        if sent { return true }
        if action == .answer { gate.keepDraft(reply, for: key) }
        await poster.post(
            LocalNote(
                id: "notSent/\(key.host)/\(key.thread)", title: action.notSentTitle, body: action.notSentBody, key: key, notSent: true))
        return false
    }

    private func ready(_ host: String) async -> Bool {
        var waited = Duration.zero
        while !gate.isReady(host) {
            guard waited < wait, (try? await sleep(step)) != nil else { return false }
            waited += step
        }
        return true
    }

    private func send(_ action: NotificationAction, key: ThreadKey, item id: String?, reply: String) async throws {
        switch action {
        case .answer:
            // The question was answered or withdrawn meanwhile: what was typed is not thrown away.
            guard let item = gate.pending(.question, id: id, in: key) else { throw Refusal.gone }
            try await gate.answer(item, in: key, answers: Self.answers(to: item, with: reply))
        case .ignore:
            guard let item = gate.pending(.question, id: id, in: key) else { return }
            try await gate.dismiss(item, in: key)
        case .allowOnce, .deny:
            // Settled elsewhere meanwhile: nothing is left to send.
            guard let item = gate.pending(.approval, id: id, in: key) else { return }
            // As in the thread: a request the phone holds only the start of is not allowed from it.
            if action == .allowOnce, item.textBytes != nil { throw Refusal.partial }
            try await gate.approve(item, in: key, allow: action == .allowOnce)
        }
    }

    /// `reply` as the answer to the first question of `item`; any further ones are skipped.
    static func answers(to item: Item, with reply: String) -> [String: Answer] {
        let questions = item.request?.questions ?? []
        guard let first = questions.first else { return [item.id: Answer(text: reply)] }
        var answers = [first.id: Answer(text: reply)]
        for question in questions.dropFirst() { answers[question.id] = Answer(skipped: true) }
        return answers
    }
}

/// The app's own connections and store, for a notification's action.
final class ModelActionGate: NotificationActionGate {
    private let model: AppModel

    init(model: AppModel) {
        self.model = model
    }

    private var store: ThreadStore { model.store }

    func connected<T>(_ work: @MainActor () async -> T) async -> T {
        await model.withBackgroundConnection(work)
    }

    func isReady(_ host: String) -> Bool { store.hasCurrentSnapshot(host) }

    func pending(_ kind: ItemKind, id: String?, in key: ThreadKey) -> Item? {
        let waiting = (store.host(key.host)?.snapshot?.items ?? [])
            .filter { $0.threadId == key.thread && $0.kind == kind && $0.isPendingRequest }
            .sorted { ($0.at ?? "") < ($1.at ?? "") }
        guard let id else { return waiting.first }
        return waiting.first { $0.id == id }
    }

    func answer(_ item: Item, in key: ThreadKey, answers: [String: Answer]) async throws {
        try await store.answer(host: key.host, threadId: item.threadId, id: item.id, answers: answers)
    }

    func dismiss(_ item: Item, in key: ThreadKey) async throws {
        try await store.dismiss(host: key.host, threadId: item.threadId, id: item.id)
    }

    func approve(_ item: Item, in key: ThreadKey, allow: Bool) async throws {
        do {
            try await store.performAction(
                host: key.host, .approve(threadId: item.threadId, request: item.request?.id ?? item.id, allow: allow))
        } catch {
            // The store keeps a failed action's text for a page to show; this one is told by a notification only.
            if store.error == error.localizedDescription { store.error = nil }
            throw error
        }
    }

    func keepDraft(_ text: String, for key: ThreadKey) {
        UnsentReplies.keep(text, for: key, in: model.defaults)
        UnsentReplies.restore(into: store, defaults: model.defaults, forget: false)
    }
}

/// The replies a notification could not send, kept with the app's settings so that one
/// outlives the app being closed in the background, until its thread's box holds it.
enum UnsentReplies {
    static let key = "unsentReplies"

    private static func name(_ thread: ThreadKey) -> String { "\(thread.host)/\(thread.thread)" }

    static func all(in defaults: UserDefaults) -> [String: String] {
        defaults.dictionary(forKey: key) as? [String: String] ?? [:]
    }

    /// A later reply to the same thread goes under the earlier one.
    static func keep(_ text: String, for thread: ThreadKey, in defaults: UserDefaults) {
        var kept = all(in: defaults)
        kept[name(thread)] = [kept[name(thread)], text].compactMap { $0 }.joined(separator: "\n")
        defaults.set(kept, forKey: key)
    }

    /// Puts each kept reply into its thread's draft, after what the user had typed there,
    /// and with `forget`, once the user is in the app to see it, keeps it no longer.
    static func restore(into store: ThreadStore, defaults: UserDefaults, forget: Bool) {
        let kept = all(in: defaults)
        guard !kept.isEmpty else { return }
        for (name, text) in kept {
            let parts = name.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let composer = store.editComposer(ThreadKey(host: parts[0], thread: parts[1]))
            let typed = composer.draft.trimmedText
            guard !typed.contains(text) else { continue }
            composer.draft.restore(typed.isEmpty ? text : "\(typed)\n\(text)", attachments: composer.draft.attachments)
        }
        if forget { defaults.removeObject(forKey: key) }
    }
}
