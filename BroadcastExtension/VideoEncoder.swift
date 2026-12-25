import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

final class VideoEncoder {
    private static let maxLongEdge = 1920
    private static let expectedFPS = 60
    private static let keyframeIntervalFrames = 60
    private static let keyframeIntervalSeconds: Double = 1.0
    private static let averageBitrate = 6_000_000

    private let encoderQueue = DispatchQueue(label: "com.localmirror.broadcast.videoencoder", qos: .userInteractive)
    private let keyframeLock = NSLock()
    private var forceNextKeyframe = true

    private var compressionSession: VTCompressionSession?
    private var currentSourceWidth = 0
    private var currentSourceHeight = 0
    private var lastOrientation: UInt8 = 1

    /// Invoked on VideoToolbox's output callback thread with ready-to-send framed wire bytes.
    /// For IDR keyframes, `videoConfig` (type 1) is prepended directly ahead of `videoFrame` (type 2).
    var onEncodedWireData: ((Data) -> Void)?

    func requestKeyframe() {
        keyframeLock.lock()
        forceNextKeyframe = true
        keyframeLock.unlock()
    }

    func invalidate() {
        encoderQueue.sync {
            teardownSessionLocked()
        }
    }

    func encode(
        pixelBuffer: CVPixelBuffer,
        presentationTimeStamp: CMTime,
        duration: CMTime,
        orientation: UInt8
    ) {
        encoderQueue.sync {
            let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
            let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
            guard srcWidth >= 2, srcHeight >= 2 else { return }

            var needKeyframe = consumeForceKeyframeFlag()

            if compressionSession == nil || srcWidth != currentSourceWidth || srcHeight != currentSourceHeight {
                teardownSessionLocked()
                guard createSessionLocked(sourceWidth: srcWidth, sourceHeight: srcHeight) else {
                    return
                }
                lastOrientation = orientation
                needKeyframe = true
            } else if orientation != lastOrientation {
                lastOrientation = orientation
                needKeyframe = true
            }

            guard let session = compressionSession else { return }

            let frameProps: CFDictionary?
            if needKeyframe {
                frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            } else {
                frameProps = nil
            }

            let frameOrientation = orientation
            let status = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: presentationTimeStamp,
                duration: duration,
                frameProperties: frameProps,
                infoFlagsOut: nil
            ) { [weak self] callbackStatus, infoFlags, encodedSampleBuffer in
                autoreleasepool {
                    self?.handleEncodedSampleBuffer(
                        status: callbackStatus,
                        infoFlags: infoFlags,
                        sampleBuffer: encodedSampleBuffer,
                        orientation: frameOrientation
                    )
                }
            }

            if status != noErr {
                teardownSessionLocked()
                requestKeyframe()
            }
        }
    }

    // MARK: - Private

    private func consumeForceKeyframeFlag() -> Bool {
        keyframeLock.lock()
        let flag = forceNextKeyframe
        forceNextKeyframe = false
        keyframeLock.unlock()
        return flag
    }

    private func createSessionLocked(sourceWidth: Int, sourceHeight: Int) -> Bool {
        let maxEdge = max(sourceWidth, sourceHeight)
        let scale: Double = maxEdge > Self.maxLongEdge ? (Double(Self.maxLongEdge) / Double(maxEdge)) : 1.0

        let scaledWidth = Int((Double(sourceWidth) * scale).rounded())
        let scaledHeight = Int((Double(sourceHeight) * scale).rounded())

        // Force both dimensions to even integers >= 2
        let targetWidth = max(2, (scaledWidth / 2) * 2)
        let targetHeight = max(2, (scaledHeight / 2) * 2)

        var newSession: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(targetWidth),
            height: Int32(targetHeight),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &newSession
        )

        guard createStatus == noErr, let session = newSession else {
            return false
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: Self.expectedFPS))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: Self.keyframeIntervalFrames))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: Self.keyframeIntervalSeconds))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: Self.averageBitrate))

        VTCompressionSessionPrepareToEncodeFrames(session)

        compressionSession = session
        currentSourceWidth = sourceWidth
        currentSourceHeight = sourceHeight
        return true
    }

    private func teardownSessionLocked() {
        if let session = compressionSession {
            VTCompressionSessionInvalidate(session)
            compressionSession = nil
        }
        currentSourceWidth = 0
        currentSourceHeight = 0
    }

    private func handleEncodedSampleBuffer(
        status: OSStatus,
        infoFlags: VTEncodeInfoFlags,
        sampleBuffer: CMSampleBuffer?,
        orientation: UInt8
    ) {
        guard status == noErr,
              !infoFlags.contains(.frameDropped),
              let sampleBuffer,
              CMSampleBufferDataIsReady(sampleBuffer),
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return
        }

        let avccLength = CMBlockBufferGetDataLength(blockBuffer)
        guard avccLength > 0, UInt32(avccLength) <= MirrorProtocol.maxPayloadLength else {
            return
        }

        let ptsTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsMicros: Int64
        if ptsTime.isNumeric {
            ptsMicros = Int64(CMTimeGetSeconds(ptsTime) * 1_000_000.0)
        } else {
            ptsMicros = MirrorProtocol.currentTimestampMicroseconds()
        }

        let isKeyframe = Self.isSyncSample(sampleBuffer)

        var configPayload: Data?
        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            configPayload = Self.extractVideoConfigPayload(from: formatDesc, orientation: orientation)
        }

        let configPacketSize = configPayload.map { MirrorProtocol.headerSize + $0.count } ?? 0
        let framePacketSize = MirrorProtocol.headerSize + avccLength
        var wireData = Data(count: configPacketSize + framePacketSize)

        let copyStatus: OSStatus = wireData.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return -1 }
            var offset = 0

            if let configPayload {
                MirrorProtocol.writeHeader(
                    type: .videoConfig,
                    pts: ptsMicros,
                    payloadLength: UInt32(configPayload.count),
                    to: base
                )
                offset += MirrorProtocol.headerSize
                if !configPayload.isEmpty {
                    configPayload.copyBytes(
                        to: base.advanced(by: offset).assumingMemoryBound(to: UInt8.self),
                        count: configPayload.count
                    )
                    offset += configPayload.count
                }
            }

            MirrorProtocol.writeHeader(
                type: .videoFrame,
                pts: ptsMicros,
                payloadLength: UInt32(avccLength),
                to: base.advanced(by: offset)
            )
            offset += MirrorProtocol.headerSize

            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: avccLength,
                destination: base.advanced(by: offset)
            )
        }

        guard copyStatus == kCMBlockBufferNoErr else { return }
        onEncodedWireData?(wireData)
    }

    private static func isSyncSample(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false),
              CFArrayGetCount(attachments) > 0 else {
            return true
        }
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFDictionary.self)
        guard let valuePtr = CFDictionaryGetValue(
            dict,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()
        ) else {
            return true
        }
        let notSync = CFBooleanGetValue(unsafeBitCast(valuePtr, to: CFBoolean.self))
        return !notSync
    }

    private static func extractVideoConfigPayload(from formatDesc: CMFormatDescription, orientation: UInt8) -> Data? {
        var spsPointer: UnsafePointer<UInt8>?
        var spsSize = 0
        var paramCount = 0
        var nalHeaderLen: Int32 = 0

        let spsStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDesc,
            parameterSetIndex: 0,
            parameterSetPointerOut: &spsPointer,
            parameterSetSizeOut: &spsSize,
            parameterSetCountOut: &paramCount,
            nalUnitHeaderLengthOut: &nalHeaderLen
        )

        var ppsPointer: UnsafePointer<UInt8>?
        var ppsSize = 0

        let ppsStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDesc,
            parameterSetIndex: 1,
            parameterSetPointerOut: &ppsPointer,
            parameterSetSizeOut: &ppsSize,
            parameterSetCountOut: nil,
            nalUnitHeaderLengthOut: nil
        )

        guard spsStatus == noErr,
              ppsStatus == noErr,
              let spsPointer, spsSize > 0,
              let ppsPointer, ppsSize > 0 else {
            return nil
        }

        let spsData = Data(bytes: spsPointer, count: spsSize)
        let ppsData = Data(bytes: ppsPointer, count: ppsSize)
        return MirrorVideoConfig(orientation: orientation, sps: spsData, pps: ppsData).serializePayload()
    }
}
