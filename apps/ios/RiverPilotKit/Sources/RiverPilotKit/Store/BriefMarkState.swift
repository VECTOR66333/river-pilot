import Foundation

/// Which briefs the user has read or put away, kept on the phone alone: a
/// computer is never told. A brief is unread until it is opened, and again
/// when its computer lists a newer revision of it.
public struct BriefMarkState: Equatable, Sendable {
    /// Which briefs a list shows.
    public enum Filter: String, CaseIterable, Sendable {
        case all, unread, archived
    }

    /// The revision last read, by `key(host:id:)`.
    public private(set) var read: [String: Double]
    public private(set) var archived: Set<String>

    public static let readKey = "brief-marks-read"
    public static let archivedKey = "brief-marks-archived"

    public init(read: [String: Double] = [:], archived: Set<String> = []) {
        self.read = read
        self.archived = archived
    }

    public init(defaults: UserDefaults) {
        let read = (defaults.dictionary(forKey: Self.readKey) ?? [:]).compactMapValues { ($0 as? NSNumber)?.doubleValue }
        self.init(read: read, archived: Set(defaults.stringArray(forKey: Self.archivedKey) ?? []))
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(read, forKey: Self.readKey)
        defaults.set(archived.sorted(), forKey: Self.archivedKey)
    }

    public static func key(host: String, id: String) -> String { "\(host)|\(id)" }

    public func isUnread(host: String, id: String, revision: Double?) -> Bool {
        guard let seen = read[Self.key(host: host, id: id)] else { return true }
        return seen < (revision ?? 0)
    }

    public func isArchived(host: String, id: String) -> Bool { archived.contains(Self.key(host: host, id: id)) }

    /// Whether a brief belongs in a list under `filter`. Archived briefs show only under Archived.
    public func shows(_ filter: Filter, host: String, id: String, revision: Double?) -> Bool {
        let archived = isArchived(host: host, id: id)
        switch filter {
        case .all: return !archived
        case .unread: return !archived && isUnread(host: host, id: id, revision: revision)
        case .archived: return archived
        }
    }

    public mutating func setRead(_ isRead: Bool, host: String, id: String, revision: Double?) {
        read[Self.key(host: host, id: id)] = isRead ? (revision ?? 0) : nil
    }

    public mutating func setArchived(_ isArchived: Bool, host: String, id: String) {
        let key = Self.key(host: host, id: id)
        if isArchived { archived.insert(key) } else { archived.remove(key) }
    }

    /// Forgets the briefs `host` no longer lists, so the marks never outgrow the lists.
    public mutating func prune(host: String, keeping ids: Set<String>) {
        let kept = Set(ids.map { Self.key(host: host, id: $0) })
        let prefix = Self.key(host: host, id: "")
        read = read.filter { !$0.key.hasPrefix(prefix) || kept.contains($0.key) }
        archived = archived.filter { !$0.hasPrefix(prefix) || kept.contains($0) }
    }
}
