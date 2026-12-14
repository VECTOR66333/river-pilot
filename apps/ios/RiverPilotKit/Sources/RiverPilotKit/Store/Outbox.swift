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
public final class Outbox: Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var host: String
        var send: PendingSend

        var hasAttachments: Bool {
            !(send.item.attachments ?? []).isEmpty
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
        if let onQuarantined {
            for err in quarantinedErrors {
                onQuarantined(err)
            }
        } else if let first = quarantinedErrors.first {
            throw first
        }
        guard !newer.isEmpty else { return plain }
        if let order = newer.first?.order {
            var remaining: [RequestKey: Entry] = [:]
            var insertionOrder: [RequestKey] = []
            for entry in plain + newer.map({ Entry(host: $0.host, send: $0.send) }) {
                let key = entry.requestKey
                if remaining[key] == nil {
                    insertionOrder.append(key)
                }
                remaining[key] = entry
            }
            var result: [Entry] = []
            for key in order {
                if let entry = remaining.removeValue(forKey: key) {
                    result.append(entry)
                }
            }
            for key in insertionOrder {
                if let entry = remaining.removeValue(forKey: key) {
                    result.append(entry)
                }
            }
            return result
        }
        var merged = plain
        for placed in newer.sorted(by: { $0.index < $1.index }) {
            let idx = min(max(0, placed.index), merged.count)
            merged.insert(Entry(host: placed.host, send: placed.send), at: idx)
        }
        return merged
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

    /// Replaces the outbox files off the main thread, writing the attachment
    /// sidecar first so a crash mid-save coalesces cleanly by request ID on load.
    func save(_ entries: [Entry], done: @escaping @Sendable ((any Error)?) -> Void) {
        let attachmentsURL = attachmentsFile
        writes.async { [file, attachmentsURL, beforeWrite] in
            beforeWrite?()
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                var newer: [PlacedEntry] = []
                for (index, entry) in entries.enumerated() where entry.hasAttachments {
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
                let plain = entries.filter { !$0.hasAttachments }
                try Self.writeProtected(plain, to: file)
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
