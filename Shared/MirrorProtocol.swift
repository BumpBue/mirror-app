import Foundation
import Network

public enum MirrorProtocol {
    public static let bonjourServiceType = "_localmirror._tcp"
    public static let headerSize = 13
    public static let maxPayloadLength: UInt32 = 16 * 1024 * 1024 // 16 MB safety guard

    public static func makeTCPParameters() -> NWParameters {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 5

        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.includePeerToPeer = true
        return parameters
    }

    public static func currentTimestampMicroseconds() -> Int64 {
        Int64(DispatchTime.now().uptimeNanoseconds / 1_000)
    }
}

public enum MirrorPacketType: UInt8, CustomStringConvertible {
    case ping = 0
    case videoConfig = 1
    case videoFrame = 2
    case audioConfig = 3
    case audioPCM = 4
    case pong = 99

    public var description: String {
        switch self {
        case .ping: return "ping(0)"
        case .videoConfig: return "videoConfig(1)"
        case .videoFrame: return "videoFrame(2)"
        case .audioConfig: return "audioConfig(3)"
        case .audioPCM: return "audioPCM(4)"
        case .pong: return "pong(99)"
        }
    }
}

public enum MirrorProtocolError: Error, LocalizedError {
    case unknownPacketType(UInt8)
    case payloadTooLarge(UInt32)

    public var errorDescription: String? {
        switch self {
        case .unknownPacketType(let raw):
            return "Unknown packet type: \(raw)"
        case .payloadTooLarge(let length):
            return "Payload too large: \(length) bytes"
        }
    }
}

public struct MirrorPacket {
    public let type: MirrorPacketType
    public let pts: Int64
    public let payload: Data

    public init(type: MirrorPacketType, pts: Int64, payload: Data = Data()) {
        self.type = type
        self.pts = pts
        self.payload = payload
    }

    public func serialize() -> Data {
        var data = Data(capacity: MirrorProtocol.headerSize + payload.count)
        data.append(type.rawValue)

        var ptsBE = pts.bigEndian
        withUnsafeBytes(of: &ptsBE) { data.append(contentsOf: $0) }

        var lengthBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { data.append(contentsOf: $0) }

        data.append(payload)
        return data
    }

    public var utf8Payload: String? {
        String(data: payload, encoding: .utf8)
    }
}

/// Accumulates arbitrary TCP stream chunks and extracts complete MirrorPackets.
/// Safely handles partial headers, partial payloads, and coalesced packets.
public struct MirrorPacketParser {
    private var buffer = Data()

    public init() {}

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }

    public mutating func append(_ chunk: Data) throws -> [MirrorPacket] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)

        var packets: [MirrorPacket] = []
        var consumed = 0

        try buffer.withUnsafeBytes { rawBuffer in
            let totalCount = rawBuffer.count
            while totalCount - consumed >= MirrorProtocol.headerSize {
                let rawType = rawBuffer[consumed]

                var ptsBits: UInt64 = 0
                for i in 0..<8 {
                    ptsBits = (ptsBits << 8) | UInt64(rawBuffer[consumed + 1 + i])
                }
                let pts = Int64(bitPattern: ptsBits)

                let length: UInt32 =
                    (UInt32(rawBuffer[consumed + 9]) << 24) |
                    (UInt32(rawBuffer[consumed + 10]) << 16) |
                    (UInt32(rawBuffer[consumed + 11]) << 8) |
                    UInt32(rawBuffer[consumed + 12])

                guard length <= MirrorProtocol.maxPayloadLength else {
                    throw MirrorProtocolError.payloadTooLarge(length)
                }

                let packetSize = MirrorProtocol.headerSize + Int(length)
                guard totalCount - consumed >= packetSize else {
                    break
                }

                guard let packetType = MirrorPacketType(rawValue: rawType) else {
                    throw MirrorProtocolError.unknownPacketType(rawType)
                }

                let payloadStart = consumed + MirrorProtocol.headerSize
                let payloadData: Data
                if length > 0, let baseAddress = rawBuffer.baseAddress {
                    payloadData = Data(bytes: baseAddress.advanced(by: payloadStart), count: Int(length))
                } else {
                    payloadData = Data()
                }

                packets.append(MirrorPacket(type: packetType, pts: pts, payload: payloadData))
                consumed += packetSize
            }
        }

        if consumed > 0 {
            if consumed == buffer.count {
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer = Data(buffer.dropFirst(consumed))
            }
        }

        return packets
    }
}
