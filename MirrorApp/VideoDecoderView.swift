import AVFoundation
import CoreMedia
import ImageIO
import SwiftUI
import UIKit

/// Thread-safe H.264 AVCC stream decoder feeding an `AVSampleBufferDisplayLayer`.
final class VideoStreamDecoder {
    struct ConfigMetadata: Equatable {
        let orientation: UInt8
        let visualWidth: Int32
        let visualHeight: Int32
    }

    let displayLayer: AVSampleBufferDisplayLayer

    private let decoderLock = NSLock()
    private var formatDescription: CMVideoFormatDescription?
    private var lastConfig: MirrorVideoConfig?
    private var needsKeyframe = true

    init() {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        self.displayLayer = layer
    }

    /// Parses SPS/PPS + orientation from a `videoConfig` (type 1) payload and updates the active format description.
    func handleVideoConfigPayload(_ payload: Data) -> ConfigMetadata? {
        guard let config = MirrorVideoConfig.parse(from: payload) else {
            return nil
        }

        decoderLock.lock()
        defer { decoderLock.unlock() }

        if let existingDesc = formatDescription, lastConfig == config {
            let dims = CMVideoFormatDescriptionGetDimensions(existingDesc)
            let swaps = VideoDisplayContainerView.swapsDimensions(for: config.orientation)
            return ConfigMetadata(
                orientation: config.orientation,
                visualWidth: swaps ? dims.height : dims.width,
                visualHeight: swaps ? dims.width : dims.height
            )
        }

        var newFormatDesc: CMFormatDescription?
        let status: OSStatus = config.sps.withUnsafeBytes { spsRaw in
            config.pps.withUnsafeBytes { ppsRaw in
                guard let spsBase = spsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let ppsBase = ppsRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    return -1
                }
                let parameterPointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                let parameterSizes: [Int] = [config.sps.count, config.pps.count]
                return parameterPointers.withUnsafeBufferPointer { ptrBuf in
                    parameterSizes.withUnsafeBufferPointer { sizeBuf in
                        guard let ptrBase = ptrBuf.baseAddress,
                              let sizeBase = sizeBuf.baseAddress else {
                            return -1
                        }
                        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrBase,
                            parameterSetSizes: sizeBase,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &newFormatDesc
                        )
                    }
                }
            }
        }

        guard status == noErr, let validDesc = newFormatDesc else {
            return nil
        }

        let spsOrPpsChanged = (lastConfig?.sps != config.sps || lastConfig?.pps != config.pps)
        formatDescription = validDesc
        lastConfig = config
        if spsOrPpsChanged {
            needsKeyframe = true
        }

        let dims = CMVideoFormatDescriptionGetDimensions(validDesc)
        let swaps = VideoDisplayContainerView.swapsDimensions(for: config.orientation)
        return ConfigMetadata(
            orientation: config.orientation,
            visualWidth: swaps ? dims.height : dims.width,
            visualHeight: swaps ? dims.width : dims.height
        )
    }

    /// Wraps raw AVCC bytes into a CoreMedia-owned `CMBlockBuffer` + immediate `CMSampleBuffer` and enqueues for display.
    /// Returns `true` when a frame is successfully enqueued.
    @discardableResult
    func handleVideoFrame(avccPayload: Data, ptsMicros: Int64) -> Bool {
        let dataLength = avccPayload.count
        guard dataLength > 4 else { return false }

        let isIDR = Self.containsIDRKeyframe(in: avccPayload)

        decoderLock.lock()
        guard let activeFormatDesc = formatDescription else {
            decoderLock.unlock()
            return false
        }

        if isRendererFailed() {
            flushRendererKeepImage()
            needsKeyframe = true
        }

        if needsKeyframe {
            guard isIDR else {
                decoderLock.unlock()
                return false
            }
            needsKeyframe = false
        }
        decoderLock.unlock()

        // Allocate fresh CoreMedia-owned memory block (never wrap Swift Data pointer directly).
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: dataLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: dataLength,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else {
            return false
        }

        let replaceStatus: OSStatus = avccPayload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: dataLength
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else {
            return false
        }

        var timingInfo = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: ptsMicros, timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = dataLength
        var sampleBuffer: CMSampleBuffer?

        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: activeFormatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timingInfo,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else {
            return false
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        enqueueOnRenderer(sampleBuffer)
        return true
    }

    func resetParserState() {
        decoderLock.lock()
        formatDescription = nil
        lastConfig = nil
        needsKeyframe = true
        decoderLock.unlock()
    }

    func flushAndReset() {
        resetParserState()
        if #available(iOS 17.0, *) {
            displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        } else {
            displayLayer.flushAndRemoveImage()
        }
    }

    // MARK: - Private Renderer Helpers (iOS 16.0+ compatible)

    private func isRendererFailed() -> Bool {
        if #available(iOS 17.0, *) {
            return displayLayer.sampleBufferRenderer.status == .failed
        } else {
            return displayLayer.status == .failed
        }
    }

    private func flushRendererKeepImage() {
        if #available(iOS 17.0, *) {
            displayLayer.sampleBufferRenderer.flush()
        } else {
            displayLayer.flush()
        }
    }

    private func enqueueOnRenderer(_ sampleBuffer: CMSampleBuffer) {
        if #available(iOS 17.0, *) {
            displayLayer.sampleBufferRenderer.enqueue(sampleBuffer)
        } else {
            displayLayer.enqueue(sampleBuffer)
        }
    }

    private static func containsIDRKeyframe(in avccData: Data) -> Bool {
        return avccData.withUnsafeBytes { raw in
            var offset = 0
            let count = raw.count
            while offset + 5 <= count {
                let naluLength =
                    (Int(raw[offset]) << 24) |
                    (Int(raw[offset + 1]) << 16) |
                    (Int(raw[offset + 2]) << 8) |
                    Int(raw[offset + 3])
                guard naluLength > 0, offset + 4 + naluLength <= count else {
                    break
                }
                let naluType = raw[offset + 4] & 0x1F
                if naluType == 5 {
                    return true
                }
                offset += 4 + naluLength
            }
            return false
        }
    }
}

/// UIKit container hosting `AVSampleBufferDisplayLayer` with orientation-aware bounds and rotation transform.
final class VideoDisplayContainerView: UIView {
    private weak var attachedDisplayLayer: AVSampleBufferDisplayLayer?
    private var orientationRaw: UInt8 = 1

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func attach(displayLayer: AVSampleBufferDisplayLayer, orientation: UInt8) {
        if attachedDisplayLayer !== displayLayer {
            attachedDisplayLayer?.removeFromSuperlayer()
            displayLayer.videoGravity = .resizeAspect
            displayLayer.backgroundColor = UIColor.black.cgColor
            layer.addSublayer(displayLayer)
            attachedDisplayLayer = displayLayer
        }
        orientationRaw = orientation
        updateLayerLayout()
    }

    func updateOrientation(_ newOrientation: UInt8) {
        guard orientationRaw != newOrientation else { return }
        orientationRaw = newOrientation
        updateLayerLayout()
    }

    func detachDisplayLayer() {
        if let displayLayer = attachedDisplayLayer, displayLayer.superlayer === layer {
            displayLayer.removeFromSuperlayer()
        }
        attachedDisplayLayer = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateLayerLayout()
    }

    private func updateLayerLayout() {
        guard let displayLayer = attachedDisplayLayer else { return }
        let (transform, swapsAxes) = Self.transform(for: orientationRaw)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.setAffineTransform(.identity)
        if swapsAxes {
            displayLayer.bounds = CGRect(x: 0, y: 0, width: bounds.height, height: bounds.width)
        } else {
            displayLayer.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        }
        displayLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        displayLayer.setAffineTransform(transform)
        CATransaction.commit()
    }

    static func swapsDimensions(for rawOrientation: UInt8) -> Bool {
        transform(for: rawOrientation).swapsAxes
    }

    static func transform(for rawOrientation: UInt8) -> (transform: CGAffineTransform, swapsAxes: Bool) {
        let orientation = CGImagePropertyOrientation(rawValue: UInt32(rawOrientation)) ?? .up
        switch orientation {
        case .up:
            return (.identity, false)
        case .upMirrored:
            return (CGAffineTransform(scaleX: -1, y: 1), false)
        case .down:
            return (CGAffineTransform(rotationAngle: .pi), false)
        case .downMirrored:
            return (CGAffineTransform(rotationAngle: .pi).scaledBy(x: -1, y: 1), false)
        case .leftMirrored:
            return (CGAffineTransform(rotationAngle: -.pi / 2).scaledBy(x: -1, y: 1), true)
        case .right:
            return (CGAffineTransform(rotationAngle: .pi / 2), true)
        case .rightMirrored:
            return (CGAffineTransform(rotationAngle: .pi / 2).scaledBy(x: -1, y: 1), true)
        case .left:
            return (CGAffineTransform(rotationAngle: -.pi / 2), true)
        @unknown default:
            return (.identity, false)
        }
    }
}

struct VideoDecoderView: UIViewRepresentable {
    let decoder: VideoStreamDecoder
    let orientation: UInt8

    func makeUIView(context: Context) -> VideoDisplayContainerView {
        let view = VideoDisplayContainerView()
        view.attach(displayLayer: decoder.displayLayer, orientation: orientation)
        return view
    }

    func updateUIView(_ uiView: VideoDisplayContainerView, context: Context) {
        uiView.attach(displayLayer: decoder.displayLayer, orientation: orientation)
        uiView.updateOrientation(orientation)
    }

    static func dismantleUIView(_ uiView: VideoDisplayContainerView, coordinator: ()) {
        uiView.detachDisplayLayer()
    }
}
