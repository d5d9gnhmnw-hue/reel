import Foundation

/// Cast V2, the part a sender needs: protobuf `CastMessage` framing and the JSON messages of the connection, heartbeat, receiver and media
/// namespaces. Hand-written (no library): the message has seven fields and the frames are a 4-byte length plus the protobuf.
struct CastMessage: Equatable {
    var source: String
    var destination: String
    var namespace: String
    /// The JSON text (string payloads only; Reel sends and reads no binary payloads).
    var payload: String

    static let maximumFrame = 64 * 1024
}

enum CastNamespace {
    static let connection = "urn:x-cast:com.google.cast.tp.connection"
    static let heartbeat = "urn:x-cast:com.google.cast.tp.heartbeat"
    static let receiver = "urn:x-cast:com.google.cast.receiver"
    static let media = "urn:x-cast:com.google.cast.media"
}

enum CastWire {
    // MARK: protobuf pieces

    private static func varint(_ value: UInt64) -> [UInt8] {
        var v = value, out: [UInt8] = []
        repeat { var byte = UInt8(v & 0x7F); v >>= 7; if v != 0 { byte |= 0x80 }; out.append(byte) } while v != 0
        return out
    }

    private static func field(_ number: Int, string: String) -> [UInt8] {
        let bytes = Array(string.utf8)
        return varint(UInt64(number << 3 | 2)) + varint(UInt64(bytes.count)) + bytes
    }

    /// The protobuf bytes of `message` (protocol version 0 = CASTV2_1_0, payload type 0 = STRING).
    static func encode(_ message: CastMessage) -> Data {
        var out: [UInt8] = varint(UInt64(1 << 3 | 0)) + varint(0)
        out += field(2, string: message.source)
        out += field(3, string: message.destination)
        out += field(4, string: message.namespace)
        out += varint(UInt64(5 << 3 | 0)) + varint(0)
        out += field(6, string: message.payload)
        return Data(out)
    }

    /// One frame: 4-byte big-endian length, then the protobuf.
    static func frame(_ message: CastMessage) -> Data {
        let body = encode(message)
        var length = UInt32(body.count).bigEndian
        return Data(bytes: &length, count: 4) + body
    }

    enum DecodeError: Error, Equatable { case truncated, tooLarge, notAMessage }

    /// Reads a protobuf `CastMessage`. Unknown fields are skipped; binary payloads and anything malformed are errors. Never crashes on junk.
    static func decode(_ data: Data) throws -> CastMessage {
        let bytes = [UInt8](data)
        var i = 0
        var source = "", destination = "", namespace = "", payload = ""
        var payloadType = 0, sawPayload = false
        func readVarint() throws -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while true {
                guard i < bytes.count, shift < 64 else { throw DecodeError.truncated }
                let b = bytes[i]; i += 1
                result |= UInt64(b & 0x7F) << shift
                if b & 0x80 == 0 { return result }
                shift += 7
            }
        }
        func readLengthDelimited() throws -> [UInt8] {
            let length = try readVarint()
            guard length <= UInt64(bytes.count - i) else { throw DecodeError.truncated }
            defer { i += Int(length) }
            return Array(bytes[i..<(i + Int(length))])
        }
        while i < bytes.count {
            let tag = try readVarint()
            let number = Int(tag >> 3), wire = Int(tag & 7)
            switch wire {
            case 0:
                let v = try readVarint()
                if number == 5 { payloadType = Int(truncatingIfNeeded: v) }
            case 2:
                let chunk = try readLengthDelimited()
                let text = String(decoding: chunk, as: UTF8.self)
                switch number {
                case 2: source = text
                case 3: destination = text
                case 4: namespace = text
                case 6: payload = text; sawPayload = true
                default: break
                }
            case 1: guard bytes.count - i >= 8 else { throw DecodeError.truncated }; i += 8
            case 5: guard bytes.count - i >= 4 else { throw DecodeError.truncated }; i += 4
            default: throw DecodeError.notAMessage
            }
        }
        guard !namespace.isEmpty, payloadType == 0, sawPayload else { throw DecodeError.notAMessage }
        return CastMessage(source: source, destination: destination, namespace: namespace, payload: payload)
    }

    /// Takes whole frames off the front of `buffer`. A length over the limit is an error (a peer that sends one is not a Cast device).
    static func extractFrames(from buffer: inout Data) throws -> [Data] {
        var frames: [Data] = []
        while buffer.count >= 4 {
            let length = buffer.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            guard length <= UInt32(CastMessage.maximumFrame) else { throw DecodeError.tooLarge }
            guard buffer.count >= 4 + Int(length) else { break }
            frames.append(buffer.subdata(in: (buffer.startIndex + 4)..<(buffer.startIndex + 4 + Int(length))))
            buffer.removeFirst(4 + Int(length))
        }
        return frames
    }

    // MARK: JSON messages

    static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    static func parse(_ payload: String) -> [String: Any]? {
        guard payload.utf8.count <= CastMessage.maximumFrame, let data = payload.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

/// The ids and app a sender uses.
enum CastIDs {
    static let sender = "sender-0"
    static let platformReceiver = "receiver-0"
    /// The Default Media Receiver every Chromecast ships with: plays a URL, shows nothing else.
    static let defaultMediaReceiver = "CC1AD845"
}

/// What a receiver told us about itself.
struct CastReceiverStatus: Equatable {
    var appID: String?
    var transportID: String?
    var sessionID: String?
    var volume: Double?
    var muted: Bool?

    static func from(_ json: [String: Any]) -> CastReceiverStatus? {
        guard json["type"] as? String == "RECEIVER_STATUS", let status = json["status"] as? [String: Any] else { return nil }
        var out = CastReceiverStatus()
        if let app = (status["applications"] as? [[String: Any]])?.first {
            out.appID = app["appId"] as? String
            out.transportID = app["transportId"] as? String
            out.sessionID = app["sessionId"] as? String
        }
        if let volume = status["volume"] as? [String: Any] {
            out.volume = volume["level"] as? Double
            out.muted = volume["muted"] as? Bool
        }
        return out
    }
}

struct CastMediaStatus: Equatable {
    enum Player: String { case idle = "IDLE", playing = "PLAYING", paused = "PAUSED", buffering = "BUFFERING", unknown }
    var mediaSessionID: Int?
    var state: Player = .unknown
    var currentTime: Double?
    var idleReason: String?

    static func from(_ json: [String: Any]) -> CastMediaStatus? {
        guard json["type"] as? String == "MEDIA_STATUS", let first = (json["status"] as? [[String: Any]])?.first else { return nil }
        var out = CastMediaStatus()
        out.mediaSessionID = first["mediaSessionId"] as? Int
        out.state = (first["playerState"] as? String).flatMap(Player.init(rawValue:)) ?? .unknown
        out.currentTime = first["currentTime"] as? Double
        out.idleReason = first["idleReason"] as? String
        return out
    }
}
