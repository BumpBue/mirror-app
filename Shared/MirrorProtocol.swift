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

    /// Writes a 13-byte MirrorPacket header directly into a raw destination buffer of at least 13 bytes.
    public static func writeHeader(
        type: MirrorPacketType,
        pts: Int64,
        payloadLength: UInt32,
        to destination: UnsafeMutableRawPointer
    ) {
        let ptr = destination.assumingMemoryBound(to: UInt8.self)
        ptr[0] = type.rawValue

        let ptsBits = UInt64(bitPattern: pts)
        ptr[1] = UInt8((ptsBits >> 56) & 0xFF)
        ptr[2] = UInt8((ptsBits >> 48) & 0xFF)
        ptr[3] = UInt8((ptsBits >> 40) & 0xFF)
        ptr[4] = UInt8((ptsBits >> 32) & 0xFF)
        ptr[5] = UInt8((ptsBits >> 24) & 0xFF)
        ptr[6] = UInt8((ptsBits >> 16) & 0xFF)
        ptr[7] = UInt8((ptsBits >> 8) & 0xFF)
        ptr[8] = UInt8(ptsBits & 0xFF)

        ptr[9] = UInt8((payloadLength >> 24) & 0xFF)
        ptr[10] = UInt8((payloadLength >> 16) & 0xFF)
        ptr[11] = UInt8((payloadLength >> 8) & 0xFF)
        ptr[12] = UInt8(payloadLength & 0xFF)
    }
}

public enum MirrorPacketType: UInt8, CustomStringConvertible {
    case ping = 0
    case videoConfig = 1
    case videoFrame = 2
    case audioConfig = 3
    case audioPCM = 4
    case requestKeyframe = 5
    case audioControl = 6
    case pong = 99

    public var description: String {
        switch self {
        case .ping: return "ping(0)"
        case .videoConfig: return "videoConfig(1)"
        case .videoFrame: return "videoFrame(2)"
        case .audioConfig: return "audioConfig(3)"
        case .audioPCM: return "audioPCM(4)"
        case .requestKeyframe: return "requestKeyframe(5)"
        case .audioControl: return "audioControl(6)"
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
        var data = Data(count: MirrorProtocol.headerSize + payload.count)
        data.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            MirrorProtocol.writeHeader(
                type: type,
                pts: pts,
                payloadLength: UInt32(payload.count),
                to: base
            )
            if !payload.isEmpty {
                payload.copyBytes(
                    to: base.advanced(by: MirrorProtocol.headerSize).assumingMemoryBound(to: UInt8.self),
                    count: payload.count
                )
            }
        }
        return data
    }

    public var utf8Payload: String? {
        String(data: payload, encoding: .utf8)
    }
}

/// Payload framing for `videoConfig` (`type = 1`):
/// - Byte 0: `orientation: UInt8` (`CGImagePropertyOrientation.rawValue`, default 1 = `.up`)
/// - Bytes 1..2: `spsLength: UInt16` (big-endian)
/// - Next `spsLength` bytes: raw SPS NALU bytes
/// - Next 2 bytes: `ppsLength: UInt16` (big-endian)
/// - Next `ppsLength` bytes: raw PPS NALU bytes
public struct MirrorVideoConfig: Equatable {
    public let orientation: UInt8
    public let sps: Data
    public let pps: Data

    public init(orientation: UInt8, sps: Data, pps: Data) {
        self.orientation = (1...8).contains(orientation) ? orientation : 1
        self.sps = sps
        self.pps = pps
    }

    public func serializePayload() -> Data {
        let spsLen = UInt16(clamping: sps.count)
        let ppsLen = UInt16(clamping: pps.count)
        var data = Data(capacity: 1 + 2 + Int(spsLen) + 2 + Int(ppsLen))
        data.append(orientation)
        data.append(UInt8((spsLen >> 8) & 0xFF))
        data.append(UInt8(spsLen & 0xFF))
        data.append(sps.prefix(Int(spsLen)))
        data.append(UInt8((ppsLen >> 8) & 0xFF))
        data.append(UInt8(ppsLen & 0xFF))
        data.append(pps.prefix(Int(ppsLen)))
        return data
    }

    public static func parse(from payload: Data) -> MirrorVideoConfig? {
        return payload.withUnsafeBytes { raw in
            guard raw.count >= 5 else { return nil }
            let rawOrientation = raw[0]
            let orientation: UInt8 = (1...8).contains(rawOrientation) ? rawOrientation : 1

            let spsLen = (UInt16(raw[1]) << 8) | UInt16(raw[2])
            let ppsHeaderOffset = 3 + Int(spsLen)
            guard spsLen > 0, raw.count >= ppsHeaderOffset + 2 else { return nil }

            let ppsLen = (UInt16(raw[ppsHeaderOffset]) << 8) | UInt16(raw[ppsHeaderOffset + 1])
            let totalNeeded = ppsHeaderOffset + 2 + Int(ppsLen)
            guard ppsLen > 0, raw.count >= totalNeeded, let base = raw.baseAddress else { return nil }

            let sps = Data(bytes: base.advanced(by: 3), count: Int(spsLen))
            let pps = Data(bytes: base.advanced(by: ppsHeaderOffset + 2), count: Int(ppsLen))
            return MirrorVideoConfig(orientation: orientation, sps: sps, pps: pps)
        }
    }
}

/// Payload framing for `audioConfig` (`type = 3`):
/// 12 bytes big-endian describing canonical Interleaved Little-Endian Signed Int16 LPCM:
/// - Bytes 0..3:  `sampleRate: UInt32` (e.g. 44100 or 48000)
/// - Bytes 4..7:  `channels: UInt32` (stereo = 2)
/// - Bytes 8..11: `bitsPerChannel: UInt32` (16)
public struct MirrorAudioConfig: Equatable {
    public static let payloadSize = 12

    public let sampleRate: UInt32
    public let channels: UInt32
    public let bitsPerChannel: UInt32

    public init(sampleRate: UInt32, channels: UInt32, bitsPerChannel: UInt32) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitsPerChannel = bitsPerChannel
    }

    public func serializePayload() -> Data {
        var data = Data(count: Self.payloadSize)
        data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            ptr[0] = UInt8((sampleRate >> 24) & 0xFF)
            ptr[1] = UInt8((sampleRate >> 16) & 0xFF)
            ptr[2] = UInt8((sampleRate >> 8) & 0xFF)
            ptr[3] = UInt8(sampleRate & 0xFF)

            ptr[4] = UInt8((channels >> 24) & 0xFF)
            ptr[5] = UInt8((channels >> 16) & 0xFF)
            ptr[6] = UInt8((channels >> 8) & 0xFF)
            ptr[7] = UInt8(channels & 0xFF)

            ptr[8] = UInt8((bitsPerChannel >> 24) & 0xFF)
            ptr[9] = UInt8((bitsPerChannel >> 16) & 0xFF)
            ptr[10] = UInt8((bitsPerChannel >> 8) & 0xFF)
            ptr[11] = UInt8(bitsPerChannel & 0xFF)
        }
        return data
    }

    public static func parse(from payload: Data) -> MirrorAudioConfig? {
        return payload.withUnsafeBytes { raw in
            guard raw.count >= Self.payloadSize else { return nil }
            let sr = (UInt32(raw[0]) << 24) | (UInt32(raw[1]) << 16) | (UInt32(raw[2]) << 8) | UInt32(raw[3])
            let ch = (UInt32(raw[4]) << 24) | (UInt32(raw[5]) << 16) | (UInt32(raw[6]) << 8) | UInt32(raw[7])
            let bits = (UInt32(raw[8]) << 24) | (UInt32(raw[9]) << 16) | (UInt32(raw[10]) << 8) | UInt32(raw[11])
            guard sr >= 8_000, sr <= 192_000, (ch == 1 || ch == 2), bits == 16 else {
                return nil
            }
            return MirrorAudioConfig(sampleRate: sr, channels: ch, bitsPerChannel: bits)
        }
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
