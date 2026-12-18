import Foundation
import os

/// Sends to hosts that list `commands`, kept outside the cache until their host
/// answers, so they outlive the app and no cache limit or Clear cache removes them.
///
/// Plain text-only sends live in `file` (`river-pilot-outbox.json`), while sends
/// carrying `attachments` live in `attachmentsFile` (`river-pilot-outbox-2.json`),
/// mirroring Android's `PhoneStorage.newerOutbox`. A pre-attachment iOS build
/// reads and rewrites `file` alone, so rolling back never strips files from an
/// attachment-bearing send or replays its command ID with a different digest.
///
/// Sends that wait for the running turn to end live in `afterTurnFile`
/// (`river-pilot-outbox-3.json`), with or without attachments. A build from
/// before them reads `delivery` as steer or queue only, so it would steer one
/// into the running turn and write it back as a steer; it reads neither this
/// file nor writes it, so the send waits there, as it was, for this build.
public final class Outbox: Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var host: String
        var send: PendingSend

        var hasAttachments: Bool {
            !(send.item.attachments ?? []).isEmpty
        }

        var waitsForTurn: Bool {
            send.delivery == .afterTurn
        }

        fileprivate var requestKey: RequestKey {
            RequestKey(host: host, thread: send.item.threadId, id: send.id)
        }
    }

    fileprivate struct RequestKey: Codable, Hashable, Sendable {
        var host: String
        var thread: String
        var id: String
    }

    private struct PlacedEntry: Codable, Equatable, Sendable {
        var index: Int
        var host: String
        var send: PendingSend
        var order: [RequestKey]?
    }

    static let log = Logger(subsystem: "ai.river.pilot", category: "outbox")

    public let file: URL
    public var attachmentsFile: URL {
        let ext = file.pathExtension
        let stem = file.deletingPathExtension().lastPathComponent
        let name = ext.isEmpty ? "\(stem)-2" : "\(stem)-2.\(ext)"
        return file.deletingLastPathComponent().appendingPathComponent(name)
    }

    public var afterTurnFile: URL {
        let ext = file.pathExtension
        let stem = file.deletingPathExtension().lastPathComponent
        let name = ext.isEmpty ? "\(stem)-3" : "\(stem)-3.\(ext)"
        return file.deletingLastPathComponent().appendingPathComponent(name)
    }

    private let writes = DispatchQueue(label: "ai.river.pilot.outbox")
    /// Runs on the writer queue before each write; tests hold a write with it.
    private let beforeWrite: (@Sendable () -> Void)?

    public convenience init(file: URL) {
        self.init(file: file, beforeWrite: nil)
    }

    init(file: URL, beforeWrite: (@Sendable () -> Void)?) {
        self.file = file
        self.beforeWrite = beforeWrite
    }

    /// The sends the outbox files hold, read at launch. Each file is decoded
    /// independently so a corrupt plain or attachment file is moved aside while
    /// preserving the surviving companion queue.
    func load(onQuarantined: ((OutboxError) -> Void)? = nil) throws -> [Entry] {
        var quarantinedErrors: [OutboxError] = []
        let plain: [Entry] = try decodeFile(file, errors: &quarantinedErrors) ?? []
        let newer: [PlacedEntry] = try decodeFile(attachmentsFile, errors: &quarantinedErrors) ?? []
        let waiting: [PlacedEntry] = try decodeFile(afterTurnFile, errors: &quarantinedErrors) ?? []
        if let onQuarantined {
            for err in quarantinedErrors {
                onQuarantined(err)
            }
        } else if let first = quarantinedErrors.first {
            throw first
        }
        let earlier = Self.merged(plain: plain, newer: newer)
        guard !waiting.isEmpty else { return earlier }
        // A send in both is one a save moved out of this file and did not
        // finish: it no longer waits for a turn, and the other file's is it.
        let moved = Set(earlier.map(\.requestKey))
        let still = waiting.map { Entry(host: $0.host, send: $0.send) }.filter { !moved.contains($0.requestKey) }
        // The order written with the sends that wait for a turn places them
        // among the rest; what an earlier build added since comes after.
        return Self.ordered(earlier + still, by: waiting.first?.order ?? [])
    }

    private static func merged(plain: [Entry], newer: [PlacedEntry]) -> [Entry] {
        guard !newer.isEmpty else { return plain }
        if let order = newer.first?.order {
            return ordered(plain + newer.map { Entry(host: $0.host, send: $0.send) }, by: order)
        }
        var merged = plain
        for placed in newer.sorted(by: { $0.index < $1.index }) {
            let idx = min(max(0, placed.index), merged.count)
            merged.insert(Entry(host: placed.host, send: placed.send), at: idx)
        }
        return merged
    }

    /// `entries` once each, the last of a request standing for it: those `order` names in its order, then the rest as they came.
    private static func ordered(_ entries: [Entry], by order: [RequestKey]) -> [Entry] {
        var remaining: [RequestKey: Entry] = [:]
        var insertionOrder: [RequestKey] = []
        for entry in entries {
            let key = entry.requestKey
            if remaining[key] == nil {
                insertionOrder.append(key)
            }
            remaining[key] = entry
        }
        var result: [Entry] = []
        for key in order + insertionOrder {
            if let entry = remaining.removeValue(forKey: key) {
                result.append(entry)
            }
        }
        return result
    }

    private func decodeFile<T: Decodable>(_ target: URL, errors: inout [OutboxError]) throws -> T? {
        guard FileManager.default.fileExists(atPath: target.path) else { return nil }
        let data = try Data(contentsOf: target)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            let aside = target.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))")
            try FileManager.default.moveItem(at: target, to: aside)
            errors.append(OutboxError.unreadable(aside: aside.path, reason: String(describing: error)))
            return nil
        }
    }

    /// Replaces the outbox files off the main thread: the attachment sidecar
    /// before the plain file, and the file of sends that wait for a turn
    /// last, so a save cut short, or one whose write fails, leaves every
    /// send it was given before in at least one file, and `load` makes one
    /// of a send left in two.
    func save(_ entries: [Entry], done: @escaping @Sendable ((any Error)?) -> Void) {
        let attachmentsURL = attachmentsFile
        let afterTurnURL = afterTurnFile
        writes.async { [file, attachmentsURL, afterTurnURL, beforeWrite] in
            beforeWrite?()
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                var newer: [PlacedEntry] = []
                for (index, entry) in entries.enumerated() where entry.hasAttachments && !entry.waitsForTurn {
                    let order = newer.isEmpty ? entries.map(\.requestKey) : nil
                    newer.append(PlacedEntry(index: index, host: entry.host, send: entry.send, order: order))
                }
                if newer.isEmpty {
                    if FileManager.default.fileExists(atPath: attachmentsURL.path) {
                        try FileManager.default.removeItem(at: attachmentsURL)
                    }
                } else {
                    try Self.writeProtected(newer, to: attachmentsURL)
                }
                let plain = entries.filter { !$0.hasAttachments && !$0.waitsForTurn }
                try Self.writeProtected(plain, to: file)
                // Last: a send a computer would not keep for the turn's end leaves this
                // file for one of the two above, and is in one of them before it is gone from here.
                var waiting: [PlacedEntry] = []
                for (index, entry) in entries.enumerated() where entry.waitsForTurn {
                    let order = waiting.isEmpty ? entries.map(\.requestKey) : nil
                    waiting.append(PlacedEntry(index: index, host: entry.host, send: entry.send, order: order))
                }
                if waiting.isEmpty {
                    if FileManager.default.fileExists(atPath: afterTurnURL.path) {
                        try FileManager.default.removeItem(at: afterTurnURL)
                    }
                } else {
                    try Self.writeProtected(waiting, to: afterTurnURL)
                }
                done(nil)
            } catch {
                Self.log.error("writing the outbox \(file.path, privacy: .public): \(String(describing: error), privacy: .public)")
                done(error)
            }
        }
    }

    private static func writeProtected<T: Encodable>(_ value: T, to target: URL) throws {
        try JSONEncoder().encode(value).write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = target
        try excluded.setResourceValues(values)
    }

    /// New threads asked for while their computer was away
    /// (`river-pilot-outbox-threads.json`), beside the sends and as lasting.
    public var threadsFile: URL {
        let ext = file.pathExtension
        let stem = file.deletingPathExtension().lastPathComponent
        let name = ext.isEmpty ? "\(stem)-threads" : "\(stem)-threads.\(ext)"
        return file.deletingLastPathComponent().appendingPathComponent(name)
    }

    /// The queued new threads, read at launch; a file that does not read is moved aside.
    func loadThreads() -> [QueuedThread] {
        var errors: [OutboxError] = []
        do {
            let threads: [QueuedThread] = try decodeFile(threadsFile, errors: &errors) ?? []
            for error in errors { Self.log.error("\(error.description, privacy: .public)") }
            return threads
        } catch {
            Self.log.error("reading queued threads \(self.threadsFile.path, privacy: .public): \(String(describing: error), privacy: .public)")
            return []
        }
    }

    /// Replaces the queued new threads off the main thread, in order with every other write.
    func saveThreads(_ threads: [QueuedThread], done: @escaping @Sendable ((any Error)?) -> Void) {
        let target = threadsFile
        writes.async { [beforeWrite] in
            beforeWrite?()
            do {
                if threads.isEmpty {
                    if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
                } else {
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Self.writeProtected(threads, to: target)
                }
                done(nil)
            } catch {
                Self.log.error("writing queued threads \(target.path, privacy: .public): \(String(describing: error), privacy: .public)")
                done(error)
            }
        }
    }

    /// Waits for every write made so far.
    func flushed() async {
        await withCheckedContinuation { continuation in writes.async { continuation.resume() } }
    }
}

enum OutboxError: Error, CustomStringConvertible {
    case unreadable(aside: String, reason: String)

    var description: String {
        switch self {
        case .unreadable(let aside, let reason): "Unsent messages could not be read and were kept in \(aside): \(reason)"
        }
    }
}
