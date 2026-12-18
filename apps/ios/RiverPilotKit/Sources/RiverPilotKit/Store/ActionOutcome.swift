import Foundation

public enum ActionOutcome: Equatable, Sendable {
    case refused, notSent, unknown

    public init(error: any Error) {
        if case RelayError.notConnected = error {
            self = .notSent
        } else {
            self = .unknown
        }
    }
}

public struct ActionSubmission: Equatable, Sendable {
    public private(set) var feedback = ActionFeedback.ready
    private var request: UUID?

    public init() {}

    public mutating func begin() -> UUID? {
        guard feedback.canSubmit else { return nil }
        let id = UUID()
        request = id
        feedback = .pending
        return id
    }

    public mutating func fail(_ id: UUID, error: any Error) -> Bool {
        guard request == id else { return false }
        feedback = ActionFeedback(error: error)
        return feedback == .unknown
    }

    public mutating func failUnsent(_ id: UUID) {
        guard request == id else { return }
        request = nil
        feedback = .unsent
    }

    public mutating func reconcile(effectConfirmed: Bool) {
        if effectConfirmed {
            request = nil
            feedback = .ready
        } else if feedback == .unknown {
            request = nil
            feedback = .unconfirmed
        }
    }
}

public enum ActionFeedback: Equatable, Sendable {
    case ready, unsent, pending, unknown, unconfirmed, refused

    public init(error: any Error) {
        switch ActionOutcome(error: error) {
        case .refused: self = .refused
        case .notSent: self = .unsent
        case .unknown: self = .unknown
        }
    }

    public var canSubmit: Bool { self != .pending && self != .unknown }

    public var help: String {
        switch self {
        case .ready: ""
        case .unsent: "Action was not sent."
        case .pending, .unknown: "Waiting for the host to confirm this action. It will not be sent again automatically."
        case .unconfirmed: "The refreshed host has not confirmed this action. You can try again."
        case .refused: "The host did not accept this action. Try again."
        }
    }

    public func title(_ ready: String, pending: String) -> String {
        switch self {
        case .ready, .unsent, .unconfirmed: ready
        case .pending, .unknown: pending
        case .refused: "Try again"
        }
    }
}
