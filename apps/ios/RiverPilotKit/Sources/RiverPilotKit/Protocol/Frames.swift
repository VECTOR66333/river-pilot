import Foundation

/// Mirrors `crates/relay-protocol/src/frames.rs`. Fields the phone never
/// reads are not declared; unknown JSON keys are ignored on decode.
public struct HostInfo: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var protocolVersion: Int
    public var version: String
    /// Whether the computer answers now. A computer lists the ones it links
    /// to even while they are away (`false`), and then serves its own copy of
    /// them. An older computer does not say, and lists only those that answer.
    public var online: Bool?
    /// Whether the listing computer holds everything the listed one has. An
    /// older computer does not say.
    public var synced: Bool?
    /// Whether the listed computer can offer the phone a pairing of its own.
    public var directPair: Bool?
    /// A quiet or reconnecting peer link, as observed by the listing computer.
    public var silentSince: String?

    enum CodingKeys: String, CodingKey {
        case id, name, version, online, synced, directPair, silentSince
        case protocolVersion = "protocol"
    }

    public init(
        id: String, name: String, protocolVersion: Int = 1, version: String, online: Bool? = nil, synced: Bool? = nil,
        directPair: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.protocolVersion = protocolVersion
        self.version = version
        self.online = online
        self.synced = synced
        self.directPair = directPair
    }

    /// The computer is listed but does not answer: what its lister serves is
    /// its own copy.
    public var isAway: Bool { online == false }
}

/// River Pilot to phone, after the handshake (`DirectHandshake`).
public enum RelayToClient: Sendable, Equatable {
    case hosts([HostInfo])
    case result(host: String, id: UInt64, result: JSONValue)
    case error(host: String, id: UInt64, error: String)
    case event(host: String, event: String, payload: JSONValue)
}

extension RelayToClient: Decodable {
    enum CodingKeys: String, CodingKey {
        case type, hosts, host, id, result, error, event, payload
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "hosts":
            self = .hosts(try container.decode([HostInfo].self, forKey: .hosts))
        case "result":
            self = .result(
                host: try container.decode(String.self, forKey: .host),
                id: try container.decode(UInt64.self, forKey: .id),
                result: try container.decode(JSONValue.self, forKey: .result)
            )
        case "error":
            self = .error(
                host: try container.decode(String.self, forKey: .host),
                id: try container.decode(UInt64.self, forKey: .id),
                error: try container.decode(String.self, forKey: .error)
            )
        case "event":
            self = .event(
                host: try container.decode(String.self, forKey: .host),
                event: try container.decode(String.self, forKey: .event),
                payload: try container.decode(JSONValue.self, forKey: .payload)
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: container, debugDescription: "unknown frame type \(type)")
        }
    }
}

/// Phone to River Pilot.
public struct ClientCall: Encodable, Sendable {
    public var host: String
    public var id: UInt64
    public var call: String
    public var args: JSONValue

    enum CodingKeys: String, CodingKey {
        case type, host, id, call, args
    }

    public init(host: String, id: UInt64, call: String, args: JSONValue) {
        self.host = host
        self.id = id
        self.call = call
        self.args = args
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode("call", forKey: .type)
        try container.encode(host, forKey: .host)
        try container.encode(id, forKey: .id)
        try container.encode(call, forKey: .call)
        try container.encode(args, forKey: .args)
    }
}
