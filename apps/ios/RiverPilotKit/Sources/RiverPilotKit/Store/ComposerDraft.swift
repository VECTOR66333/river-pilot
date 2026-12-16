import Foundation
import Observation

/// Lives with the thread, not the view that started an upload.
@MainActor @Observable
public final class ComposerSession {
    public var draft = ComposerDraft() {
        didSet {
            // The list observes presence, not every keystroke.
            if oldValue.isEmpty != draft.isEmpty { hasDraft = !draft.isEmpty }
            if oldValue.attachmentGeneration != draft.attachmentGeneration { uploadError = nil }
        }
    }
    private var hasDraft = false
    public private(set) var isUploading = false
    public var uploadError: String?
    public private(set) var answers: [String: [String: Answer]] = [:]
    private var hasAnswers = false
    public var hasUnsentWork: Bool { hasDraft || isUploading || hasAnswers }

    public var recoveryText: String {
        var parts = [draft.text] + draft.attachments.map(\.path)
        for batch in answers.values {
            for answer in batch.values { parts += answer.selected + [answer.text] }
        }
        return parts.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    public func setAnswers(_ batch: [String: Answer], for request: String) {
        let filled = batch.filter { !$0.value.selected.isEmpty || !$0.value.text.isEmpty || $0.value.skipped == true }
        answers[request] = filled.isEmpty ? nil : filled
        let pending = !answers.isEmpty
        if hasAnswers != pending { hasAnswers = pending }
    }

    public func beginUpload() -> (@MainActor (Attachment) -> Void)? {
        guard !isUploading else { return nil }
        let generation = draft.attachmentGeneration
        isUploading = true
        uploadError = nil
        return { [self] attachment in
            guard draft.attachmentGeneration == generation, !draft.attachments.contains(attachment) else { return }
            draft.attachments.append(attachment)
        }
    }

    public func endUpload() { isUploading = false }
}

/// The thread composer's draft text and the editing session generation that owns it.
///
/// Clearing advances `generation` so the SwiftUI `TextField` replaces its backing
/// UIKit text view (`.id(draft.generation)`) and any late `textViewDidChange`
/// callback emitted while the old field tears down — such as an autocorrect
/// commit, marked-text flush, inline prediction (`FB13727682`), or active
/// dictation buffer — is ignored instead of restoring the sent message.
public struct ComposerDraft: Equatable, Hashable, Sendable {
    public var text: String
    public var attachments: [Attachment]
    /// Monotonic token identifying the active `TextField` editing session.
    /// Increments only on programmatic clear or restore, never during typing.
    public private(set) var generation: Int
    /// Answering a question clears the text but keeps both pending and saved attachments.
    fileprivate private(set) var attachmentGeneration = 0

    public init(text: String = "", attachments: [Attachment] = [], generation: Int = 0) {
        self.text = text
        self.attachments = attachments
        self.generation = generation
    }

    public var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isEmpty: Bool {
        text.isEmpty && attachments.isEmpty
    }

    public var hasSendableContent: Bool {
        !trimmedText.isEmpty || !attachments.isEmpty
    }

    /// The text visible to a `TextField` bound to `session`. A dismantled
    /// session reads empty even if new text has been entered in its successor.
    public func text(for session: Int) -> String {
        session == generation ? text : ""
    }

    /// Applies an edit from a `TextField` bound to `session`.
    /// Returns `false` and ignores the write when `session` is stale.
    @discardableResult
    public mutating func update(_ next: String, from session: Int) -> Bool {
        guard session == generation else { return false }
        text = next
        return true
    }

    /// Consumes and clears the trimmed draft for sending, advancing `generation`
    /// so the previous `TextField` instance cannot write stale text back during
    /// teardown. Returns `nil` when the draft is blank.
    public mutating func takeForSend() -> String? {
        let prompt = trimmedText
        guard !prompt.isEmpty else { return nil }
        clear()
        return prompt
    }

    /// Consumes both text and attached files for sending, permitting attachment-only messages.
    public mutating func takeSubmission() -> (prompt: String, attachments: [Attachment])? {
        let prompt = trimmedText
        let attached = attachments
        guard !prompt.isEmpty || !attached.isEmpty else { return nil }
        clear()
        return (prompt, attached)
    }

    /// Clears the draft and advances `generation` to reset the backing text view.
    public mutating func clear() {
        text = ""
        attachments = []
        attachmentGeneration &+= 1
        generation &+= 1
    }

    /// Clears the draft text only when its trimmed text still equals `submitted`,
    /// preserving unsent `attachments` and anything typed while an asynchronous
    /// question answer was in flight. Returns `true` when cleared.
    @discardableResult
    public mutating func clearIfUnchanged(matchingTrimmed submitted: String) -> Bool {
        guard trimmedText == submitted else { return false }
        text = ""
        generation &+= 1
        return true
    }

    /// Restores failed message text and attachments into a fresh editing session.
    public mutating func restore(_ restored: String, attachments: [Attachment] = []) {
        text = restored
        self.attachments = attachments
        attachmentGeneration &+= 1
        generation &+= 1
    }
}
