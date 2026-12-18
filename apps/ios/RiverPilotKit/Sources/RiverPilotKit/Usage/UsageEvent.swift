import Foundation

/// Everything usage analytics can report (docs/privacy.md, "Usage analytics").
///
/// An event is a name that is a literal here, with counts, flags and other
/// such names. No case carries a string, so no title, message, path,
/// computer name, id or anything typed can be put in one. A new event, or a
/// new value of one, is added here, to `UsageAllowlist`, to
/// `usage-allowlist.json` and to docs/privacy.md in the same change.
public enum UsageEvent: Equatable, Sendable {
    /// The app was opened and reached the screen.
    case appOpened
    /// The app came back to the screen.
    case appForegrounded
    case viewOpened(Screen)
    /// A message was sent to a thread, with how many attachments.
    case messageSent(attachments: Int, afterTurn: Bool)
    /// A thread was started; `queued` when its computer was away and it waits.
    case threadStarted(queued: Bool)
    case questionAnswered
    case approvalAnswered(allow: Bool)
    case dictationStarted
    /// A computer was paired; `automatic` when the app upgraded a connection itself.
    case computerPaired(automatic: Bool)
    case threadMenuAction(ThreadAction)
    /// A link in a message was opened.
    case linkOpened(LinkKind)
    case themeChanged(ThemeSetting)

    /// A page of the app. `pane` is `settings` for Settings and its pages, `main` for the rest.
    public enum Screen: String, CaseIterable, Sendable {
        case threads, thread, docs, plan, brief, search, needs
        case pullRequests = "prs"
        case pullRequest = "pr"
        case newThread = "new_thread"
        case pairing
        case settings = "home"
        case appearance, notifications, storage, licenses

        var pane: String {
            switch self {
            case .settings, .appearance, .notifications, .storage, .licenses: "settings"
            default: "main"
            }
        }
    }

    public enum ThreadAction: String, CaseIterable, Sendable {
        case retire, stop, kill, rename
        case moveBacklog = "move_backlog"
        case moveActive = "move_active"
    }

    public enum LinkKind: String, CaseIterable, Sendable {
        case thread, plan, brief, pr, web, file
    }

    /// Which look was changed, never what it was changed to.
    public enum ThemeSetting: String, CaseIterable, Sendable {
        case mode, palette
        case pureBlack = "pure_black"
    }

    public var name: String {
        switch self {
        case .appOpened: "app_opened"
        case .appForegrounded: "app_foregrounded"
        case .viewOpened: "view_opened"
        case .messageSent: "message_sent"
        case .threadStarted: "thread_started"
        case .questionAnswered: "question_answered"
        case .approvalAnswered: "approval_answered"
        case .dictationStarted: "dictation_started"
        case .computerPaired: "computer_paired"
        case .threadMenuAction: "thread_menu_action"
        case .linkOpened: "link_opened"
        case .themeChanged: "theme_changed"
        }
    }

    public var properties: [String: UsageValue] {
        switch self {
        case .appOpened, .appForegrounded, .questionAnswered, .dictationStarted: [:]
        case .viewOpened(let screen): ["pane": .name(screen.pane), "view": .name(screen.rawValue)]
        case .messageSent(let attachments, let afterTurn):
            ["attachments": .count(min(max(attachments, 0), UsageAllowlist.mostAttachments)), "after_turn": .flag(afterTurn)]
        case .threadStarted(let queued): ["queued": .flag(queued)]
        case .approvalAnswered(let allow): ["allow": .flag(allow)]
        case .computerPaired(let automatic): ["automatic": .flag(automatic)]
        case .threadMenuAction(let action): ["action": .name(action.rawValue)]
        case .linkOpened(let kind): ["kind": .name(kind.rawValue)]
        case .themeChanged(let setting): ["setting": .name(setting.rawValue)]
        }
    }

    /// Every event with every value it can take, for the tests that hold them to the allowlist.
    public static var all: [UsageEvent] {
        [.appOpened, .appForegrounded, .questionAnswered, .dictationStarted]
            + Screen.allCases.map(UsageEvent.viewOpened)
            + [0, 1, 99].flatMap { count in [true, false].map { .messageSent(attachments: count, afterTurn: $0) } }
            + [true, false].flatMap { [.threadStarted(queued: $0), .approvalAnswered(allow: $0), .computerPaired(automatic: $0)] }
            + ThreadAction.allCases.map(UsageEvent.threadMenuAction)
            + LinkKind.allCases.map(UsageEvent.linkOpened)
            + ThemeSetting.allCases.map(UsageEvent.themeChanged)
    }
}

/// A property's value: one of the names an event lists, a flag or a small count.
public enum UsageValue: Equatable, Sendable {
    case name(String)
    case flag(Bool)
    case count(Int)

    var json: Any {
        switch self {
        case .name(let name): name
        case .flag(let flag): flag
        case .count(let count): count
        }
    }
}

/// What a property of an event may hold.
public enum UsageField: Equatable, Sendable {
    case names([String])
    case flag
    case count(most: Int)

    func allows(_ value: UsageValue) -> Bool {
        switch (self, value) {
        case (.names(let names), .name(let name)): names.contains(name)
        case (.flag, .flag): true
        case (.count(let most), .count(let count)): (0...most).contains(count)
        default: false
        }
    }
}

/// The events usage analytics may send, each with the properties it must
/// have and what each may hold. Nothing that is not listed here is sent
/// (`UsageAnalytics.track`). `usage-allowlist.json` is this list as a file,
/// and `UsageAllowlistTests` holds the two, and `UsageEvent`, to each other.
public enum UsageAllowlist {
    static let mostAttachments = 10

    public static let events: [String: [String: UsageField]] = [
        "app_opened": [:],
        "app_foregrounded": [:],
        "view_opened": [
            "pane": .names(["main", "settings"]),
            "view": .names([
                "threads", "thread", "docs", "plan", "brief", "search", "needs", "prs", "pr", "new_thread", "pairing",
                "home", "appearance", "notifications", "storage", "licenses",
            ]),
        ],
        "message_sent": ["attachments": .count(most: mostAttachments), "after_turn": .flag],
        "thread_started": ["queued": .flag],
        "question_answered": [:],
        "approval_answered": ["allow": .flag],
        "dictation_started": [:],
        "computer_paired": ["automatic": .flag],
        "thread_menu_action": ["action": .names(["retire", "stop", "kill", "rename", "move_backlog", "move_active"])],
        "link_opened": ["kind": .names(["thread", "plan", "brief", "pr", "web", "file"])],
        "theme_changed": ["setting": .names(["mode", "palette", "pure_black"])],
    ]

    public static func allows(_ event: UsageEvent) -> Bool {
        allows(name: event.name, properties: event.properties)
    }

    public static func allows(name: String, properties: [String: UsageValue]) -> Bool {
        guard let form = events[name], form.count == properties.count else { return false }
        return properties.allSatisfy { key, value in form[key]?.allows(value) == true }
    }

    /// The list as `usage-allowlist.json` holds it.
    public static var json: [String: [String: Any]] {
        events.mapValues { form in
            form.mapValues { field -> Any in
                switch field {
                case .names(let names): names.sorted()
                case .flag: "flag"
                case .count(let most): "count up to \(most)"
                }
            }
        }
    }
}

extension Action {
    /// What usage analytics count this action as, once its computer took it;
    /// `nil` for one the app also sends by itself, such as marking a thread read.
    var usageEvent: UsageEvent? {
        switch self {
        case .approve(_, _, let allow): .approvalAnswered(allow: allow)
        case .stop: .threadMenuAction(.stop)
        case .killThread: .threadMenuAction(.kill)
        case .setTitle: .threadMenuAction(.rename)
        case .setPlacement(_, let placement), .placeWithUndo(_, _, let placement, _):
            switch placement {
            case .retired: .threadMenuAction(.retire)
            case .backlog: .threadMenuAction(.moveBacklog)
            case .active: .threadMenuAction(.moveActive)
            }
        default: nil
        }
    }
}
