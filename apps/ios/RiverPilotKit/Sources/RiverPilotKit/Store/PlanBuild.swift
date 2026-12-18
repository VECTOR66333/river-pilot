import Foundation

/// Whether a plan can be built from the phone, and how far along it is.
public enum PlanBuild {
    /// What the plan's page offers.
    public enum Availability: Equatable, Sendable {
        /// Nothing to build: the plan is building, done, or not ready.
        case hidden
        case ready
        /// It could be built, but not from here now: the button shows disabled, with why.
        case unavailable(String)
    }

    public static let offlineCaption = "Your computer is offline. Build this plan once it is back."
    public static let outdatedCaption = "Update River Pilot on your computer to build plans from your phone."

    /// The stage as the plan's page shows it. A plan its computer calls
    /// active is building while the revision that was built is still its
    /// newest and its thread works, or right after the phone asked for it.
    public static func stage(
        state: String?, revision: Double?, builtRevision: Double?, threadRunning: Bool, justBuilt: Bool = false
    ) -> String {
        let state = state ?? "active"
        guard state == "active" || state == "building" else { return state }
        if justBuilt { return "building" }
        guard let builtRevision, builtRevision == revision else { return "active" }
        return threadRunning ? "building" : "active"
    }

    public static func availability(stage: String, online: Bool, capable: Bool) -> Availability {
        guard stage == "active" else { return .hidden }
        guard online else { return .unavailable(offlineCaption) }
        guard capable else { return .unavailable(outdatedCaption) }
        return .ready
    }

    /// The stage in words.
    public static func label(_ stage: String) -> String {
        switch stage {
        case "active": "Ready to build"
        case "building": "Building"
        case "completed", "done": "Done"
        default: stage.prefix(1).uppercased() + stage.dropFirst().replacingOccurrences(of: "_", with: " ")
        }
    }

    /// What `build_plan` is called with.
    public static func arguments(id: String, revision: Double?, threadId: String?) -> JSONValue {
        var args: [String: JSONValue] = ["id": .string(id), "revision": .number(revision ?? 1)]
        if let threadId, !threadId.isEmpty { args["threadId"] = .string(threadId) }
        return .object(args)
    }
}
