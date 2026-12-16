import RiverPilotKit

/// The fake host's plans and briefs. As from the daemon, a list holds no
/// document's text: a plan's steps come as counts until the plan is read.
public enum FixtureDocs {
    private static let thread: JSONValue = ["id": "doc-thread", "title": "Fix loss spike"]

    private static let listedPlan: JSONValue = [
        "id": "plan-steps", "kind": "plan", "title": "Fix the loss spike", "state": "active", "revision": 2,
        "threadId": "doc-thread", "tasks": ["done": 1, "total": 3], "at": "2026-12-01T09:00:00.000Z",
    ]

    private static let listedBrief: JSONValue = [
        "id": "brief-text", "kind": "brief", "title": "Why the loss spiked", "summary": "One shard repeats.", "revision": 1,
        "threadId": "doc-thread", "at": "2026-12-01T10:00:00.000Z",
    ]

    public static let plans: JSONValue = ["plans": [listedPlan], "threads": [thread]]

    public static func plan(_ id: String?) -> JSONValue {
        guard id == "plan-steps" else { return .null }
        return adding([
            "text": "Find the step, then the shard.",
            "todos": [
                ["id": "1", "content": "Reproduce from the checkpoint", "status": "completed"],
                ["id": "2", "content": "Lower the warmup", "status": "in_progress"],
                ["id": "3", "content": "Write up the cause", "status": "pending"],
            ],
        ], to: listedPlan)
    }

    /// Every brief, or the one `id` names, whole.
    public static func briefs(_ id: String?) -> JSONValue {
        guard let id else { return ["briefs": [listedBrief]] }
        guard id == "brief-text" else { return .null }
        return adding(["text": "The spike starts when **one shard** repeats.\n\n- Router norms rise first\n- Every layer follows"], to: listedBrief)
    }

    private static func adding(_ fields: [String: JSONValue], to document: JSONValue) -> JSONValue {
        .object((document.objectValue ?? [:]).merging(fields) { $1 })
    }
}
