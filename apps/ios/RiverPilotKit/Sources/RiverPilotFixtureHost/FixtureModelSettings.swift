import Foundation
import RiverPilotKit

/// What `river-pilot-fake-host` serves for `models` and applies for `set_model`:
/// updates the thread's row in the served snapshot as `crates/core`'s
/// `action::set_model` does and returns the `river-pilot-event` that announces it.
public enum FixtureModelSettings {
    public struct Change: Sendable {
        public var snapshot: JSONValue
        public var thread: JSONValue
        public var events: [(event: String, payload: JSONValue)]
    }

    public struct Refusal: Error, Sendable, Equatable {
        public let message: String

        public init(_ message: String) {
            self.message = message
        }
    }

    public static let catalog: JSONValue = [
        "models": [
            [
                "id": "claude-opus-5", "api": "messages", "owner": "anthropic",
                "efforts": ["low", "medium", "high", "xhigh"], "contextWindows": [200_000, 1_000_000],
            ],
            [
                "id": "glm-5.3", "api": "responses", "owner": "zhipu",
                "efforts": ["low", "high", "max"], "contextWindows": [262_144],
            ],
            [
                "id": "gpt-6-astra", "api": "responses", "owner": "openai",
                "efforts": ["low", "medium", "high", "xhigh"], "contextWindows": [400_000, 1_000_000],
            ],
        ],
        "errors": [],
        "defaultModel": "gpt-6-astra",
        "defaultEffort": "medium",
    ]

    /// Applies `set_model` to `served`; returns `nil` for any other action,
    /// `.failure` when the host would refuse the edit (empty model, unknown thread,
    /// or unsupported context window), and `.success` with the updated snapshot,
    /// thread row, and `river-pilot-event`.
    public static func apply(
        _ action: JSONValue,
        to served: JSONValue,
        catalog: JSONValue = FixtureModelSettings.catalog
    ) -> Result<Change, Refusal>? {
        guard action["action"]?.stringValue == "set_model" else { return nil }
        guard let threadId = action["id"]?.stringValue, !threadId.isEmpty else {
            return .failure(Refusal("Thread ID is required"))
        }
        guard let rawModel = action["model"]?.stringValue else {
            return .failure(Refusal("Model must not be empty"))
        }
        let model = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            return .failure(Refusal("Model must not be empty"))
        }
        let effort = action["effort"]?.stringValue ?? ""
        let requestedWindow: Int64?
        if let explicit = action["contextWindow"]?.numberValue, explicit > 0 {
            requestedWindow = Int64(explicit)
        } else if let legacy = action["window"]?.numberValue, legacy > 0 {
            requestedWindow = Int64(legacy)
        } else {
            requestedWindow = nil
        }

        if let requestedWindow,
            let listed = catalog["models"]?.arrayValue?.first(where: { $0["id"]?.stringValue == model }),
            let allowed = listed["contextWindows"]?.arrayValue?.compactMap({ $0.numberValue.map(Int64.init) }),
            !allowed.contains(requestedWindow)
        {
            return .failure(
                Refusal("Context window \(requestedWindow) is not supported by \(model)")
            )
        }

        guard case .object(var snapshot) = served,
            var threads = snapshot["threads"]?.arrayValue,
            let index = threads.firstIndex(where: { $0["id"]?.stringValue == threadId }),
            case .object(var thread) = threads[index]
        else {
            return .failure(Refusal("Thread \(threadId) no longer exists"))
        }

        thread["model"] = .string(model)
        thread["effort"] = .string(effort)
        thread["window"] = .number(0)
        thread["contextWindow"] = requestedWindow.map { .number(Double($0)) } ?? .null
        let updated: JSONValue = .object(thread)
        threads[index] = updated
        snapshot["threads"] = .array(threads)
        let event: JSONValue = ["kind": "thread", "threadId": .string(threadId), "thread": updated]
        return .success(Change(snapshot: .object(snapshot), thread: updated, events: [("river-pilot-event", event)]))
    }

    /// Updates `threadId`'s status in `served`.
    public static func setStatus(_ status: String, for threadId: String, in served: JSONValue) -> JSONValue {
        guard case .object(var snapshot) = served,
            var threads = snapshot["threads"]?.arrayValue,
            let index = threads.firstIndex(where: { $0["id"]?.stringValue == threadId }),
            case .object(var thread) = threads[index]
        else { return served }

        thread["status"] = .string(status)
        threads[index] = .object(thread)
        snapshot["threads"] = .array(threads)
        return .object(snapshot)
    }
}
