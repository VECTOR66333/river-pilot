import Foundation

/// A computer that exists only in this app's memory, for looking around
/// without one: the app connects to it as to a paired River Pilot, through
/// `opener` in place of the network. Nothing sent to it leaves the phone.
public final class SampleComputer: Sendable {
    public static let hostId = "5a000000-0000-4000-8000-0000000000aa"
    /// Where the sample says its picture of the game lives; the app draws it from its own assets.
    public static let gamePicturePath = SampleContent.gamePicture.path

    /// How the app would reach it: a name that never resolves, since `opener` opens no connection.
    public let pairing: DirectPairing
    public let opener: any WebSocketOpener

    public init(name: String, replyDelay: Duration = .milliseconds(900)) {
        pairing = DirectPairing(
            url: URL(string: "wss://sample.invalid")!, pin: Data(count: Direct.pinBytes), hostId: Self.hostId, hostName: name,
            device: "sample-phone")
        opener = SampleOpener(
            info: HostInfo(id: Self.hostId, name: name, version: "sample"), device: "sample-phone",
            host: SharedSampleHost(replyDelay: replyDelay))
    }
}

/// The one sample host every socket talks to, so coming back to the app
/// finds the threads as the user left them.
private final class SharedSampleHost: @unchecked Sendable {
    let lock = NSLock()
    let replyDelay: Duration
    var host = SampleHost(now: Date())

    init(replyDelay: Duration) { self.replyDelay = replyDelay }
}

private struct SampleOpener: WebSocketOpener {
    let info: HostInfo
    let device: String
    let host: SharedSampleHost

    func open(_ request: URLRequest) async throws -> any WebSocketConnection {
        SampleSocket(info: info, device: device, host: host)
    }
}

/// One connection to the sample computer: the daemon's side of the
/// handshake (`DirectHandshake`), then its answers to the app's calls.
private final class SampleSocket: WebSocketConnection, @unchecked Sendable {
    /// A frame for the `receive` that already waits for one.
    private typealias Handoff = (waiter: CheckedContinuation<String, any Error>, text: String)

    private let info: HostInfo
    private let device: String
    private let shared: SharedSampleHost
    /// Guarded by `shared.lock`, so frames go out in the order the host changed.
    private var queue: [String] = []
    private var waiter: CheckedContinuation<String, any Error>?
    private var closed = false

    init(info: HostInfo, device: String, host: SharedSampleHost) {
        self.info = info
        self.device = device
        shared = host
        queue = [
            Self.encode([
                "type": "challenge", "protocol": .number(Double(Direct.protocolVersion)),
                "nonce": .string(Data(count: Direct.nonceBytes).base64URL),
            ])
        ]
    }

    func send(_ text: String) async throws {
        let frame = try JSONCoding.decoder.decode(JSONValue.self, from: Data(text.utf8))
        switch frame["type"]?.stringValue {
        case "hello":
            let own = try JSONValue(encoding: info)
            deliver { _ in [["type": "welcome", "device": .string(self.device), "host": own], ["type": "hosts", "hosts": [own]]] }
        case "call":
            answer(frame)
        default:
            break
        }
    }

    private func answer(_ frame: JSONValue) {
        let id = frame["id"] ?? .null
        var later: SampleHost.Later?
        deliver { host in
            do {
                let reply = try host.answer(frame["call"]?.stringValue ?? "", frame["args"] ?? [:])
                later = reply.later
                return reply.events.map(Self.event) + [["type": "result", "host": .string(SampleComputer.hostId), "id": id, "result": reply.result]]
            } catch {
                let message = (error as? SampleHost.Refusal)?.message ?? error.localizedDescription
                return [["type": "error", "host": .string(SampleComputer.hostId), "id": id, "error": .string(message)]]
            }
        }
        guard let later else { return }
        let delay = shared.replyDelay
        Task {
            try? await Task.sleep(for: delay)
            self.deliver { $0.finish(later).map(Self.event) }
        }
    }

    func receive() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let next: Result<String, any Error>? = shared.lock.withLock {
                if !queue.isEmpty { return .success(queue.removeFirst()) }
                if closed { return .failure(RelayError.closed) }
                waiter = continuation
                return nil
            }
            if let next { continuation.resume(with: next) }
        }
    }

    func ping() async throws {
        if shared.lock.withLock({ closed }) { throw RelayError.closed }
    }

    var hasEnded: Bool { shared.lock.withLock { closed } }

    func close() {
        let waiting: CheckedContinuation<String, any Error>? = shared.lock.withLock {
            closed = true
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume(throwing: RelayError.closed)
    }

    /// Changes the host and queues the frames that say so in one step. A
    /// closed socket still changes it: the next one's snapshot has the rest.
    private func deliver(_ frames: (inout SampleHost) -> [JSONValue]) {
        let handoff: Handoff? = shared.lock.withLock {
            let made = frames(&shared.host).map(Self.encode)
            guard !closed else { return nil }
            queue += made
            guard let waiting = waiter, !queue.isEmpty else { return nil }
            waiter = nil
            return (waiting, queue.removeFirst())
        }
        handoff?.waiter.resume(returning: handoff?.text ?? "")
    }

    private static func event(_ event: RuntimeEvent) -> JSONValue {
        ["type": "event", "host": .string(SampleComputer.hostId), "event": "river-pilot-event", "payload": (try? JSONValue(encoding: event)) ?? [:]]
    }

    private static func encode(_ frame: JSONValue) -> String {
        String(decoding: (try? JSONCoding.encoder.encode(frame)) ?? Data(), as: UTF8.self)
    }
}
