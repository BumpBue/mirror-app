import AudioToolbox
import CoreMedia
import Foundation
import Network
import ReplayKit

final class SampleHandler: RPBroadcastSampleHandler {
    private static let maxInFlightVideoPackets = 2
    private static let maxInFlightAudioPackets = 4
    private static let connectionAttemptTimeoutNs: UInt64 = 2_500_000_000 // 2.5s
    private static let canonicalChannels: UInt32 = 2
    private static let canonicalBitsPerChannel: UInt32 = 16

    private let networkQueue = DispatchQueue(label: "com.localmirror.broadcast.network", qos: .userInteractive)
    private let videoEncoder = VideoEncoder()

    private let stateLock = NSLock()
    private var isConnectionReady = false
    private var isAudioEnabled = false // Controlled by iPad audioControl (type 6)
    private var inFlightVideoPackets = 0
    private var inFlightAudioPackets = 0
    private var lastSentAudioConfig: MirrorAudioConfig?
    private var latestObservedAudioConfig: MirrorAudioConfig?
    private var connectionGeneration: UInt64 = 0

    // Live Extension Audio Diagnostics (reported once/sec via AUD_DBG ping)
    private var audioAppCallbacks: UInt64 = 0
    private var audioExtractErrors: UInt64 = 0
    private var lastAudioErrorStatus: OSStatus = 0
    private var audioPacketsSent: UInt64 = 0
    private var lastAudioFormatSummary: String = "-"

    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var connectionAttemptStartNs: UInt64 = 0
    private var lastDiscoveredEndpoint: NWEndpoint?
    private var reconnectTimer: DispatchSourceTimer?
    private var heartbeatTimer: DispatchSourceTimer?
    private var parser = MirrorPacketParser()
    private var isActive = false

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        stateLock.lock()
        isAudioEnabled = false
        lastSentAudioConfig = nil
        latestObservedAudioConfig = nil
        inFlightVideoPackets = 0
        inFlightAudioPackets = 0
        isConnectionReady = false
        audioAppCallbacks = 0
        audioExtractErrors = 0
        lastAudioErrorStatus = 0
        audioPacketsSent = 0
        lastAudioFormatSummary = "-"
        stateLock.unlock()

        videoEncoder.onEncodedWireData = { [weak self] wireData in
            self?.enqueueEncodedVideoData(wireData)
        }

        networkQueue.async { [weak self] in
            self?.startNetworking()
        }
    }

    override func broadcastPaused() {
        // Keep TCP socket and reconnect loop alive while paused.
    }

    override func broadcastResumed() {
        videoEncoder.requestKeyframe()
    }

    override func broadcastFinished() {
        videoEncoder.onEncodedWireData = nil
        videoEncoder.invalidate()
        networkQueue.sync {
            self.teardownAll()
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        switch sampleBufferType {
        case .video:
            autoreleasepool {
                handleVideoSampleBuffer(sampleBuffer)
            }
        case .audioApp:
            autoreleasepool {
                handleAudioAppSampleBuffer(sampleBuffer)
            }
        default:
            break
        }
    }

    // MARK: - Video Capture & Backpressure

    private func handleVideoSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        stateLock.lock()
        let ready = isConnectionReady
        let inFlight = inFlightVideoPackets
        stateLock.unlock()

        // Drop incoming frames BEFORE calling VTCompressionSessionEncodeFrame when disconnected or congested.
        guard ready, inFlight < Self.maxInFlightVideoPackets else {
            return
        }

        guard CMSampleBufferDataIsReady(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)

        var orientation: UInt8 = 1
        if let attachment = CMGetAttachment(
            sampleBuffer,
            key: RPVideoSampleOrientationKey as CFString,
            attachmentModeOut: nil
        ) as? NSNumber {
            let raw = attachment.intValue
            if (1...8).contains(raw) {
                orientation = UInt8(raw)
            }
        }

        videoEncoder.encode(
            pixelBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            orientation: orientation
        )
    }

    private func enqueueEncodedVideoData(_ wireData: Data) {
        stateLock.lock()
        guard isConnectionReady else {
            stateLock.unlock()
            return
        }
        inFlightVideoPackets += 1
        let generation = connectionGeneration
        stateLock.unlock()

        networkQueue.async { [weak self] in
            guard let self else { return }

            guard self.isActive, let activeConnection = self.connection else {
                self.decrementVideoInFlight(forGeneration: generation)
                return
            }

            activeConnection.send(content: wireData, completion: .contentProcessed { [weak self] sendError in
                guard let self else { return }
                self.decrementVideoInFlight(forGeneration: generation)
                if sendError != nil {
                    self.networkQueue.async { [weak self] in
                        guard let self, self.connection === activeConnection else { return }
                        self.resetActiveConnection()
                    }
                }
            })
        }
    }

    private func decrementVideoInFlight(forGeneration generation: UInt64) {
        stateLock.lock()
        if connectionGeneration == generation {
            inFlightVideoPackets = max(0, inFlightVideoPackets - 1)
        }
        stateLock.unlock()
    }

    // MARK: - ReplayKit .audioApp Extraction -> Canonical Interleaved Int16 LE Stereo

    private func handleAudioAppSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer)
        let asbdPtr = formatDesc.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0) }

        var detectedSummary: String?
        if let asbd = asbdPtr?.pointee {
            detectedSummary = String(
                format: "%d/%d/%d/0x%X",
                Int(asbd.mSampleRate.rounded()),
                asbd.mChannelsPerFrame,
                asbd.mBitsPerChannel,
                asbd.mFormatFlags
            )
        }

        // Increment callback count at the very top BEFORE checking isAudioEnabled.
        stateLock.lock()
        audioAppCallbacks &+= 1
        if let detectedSummary {
            lastAudioFormatSummary = detectedSummary
        }
        let ready = isConnectionReady
        let audioEnabled = isAudioEnabled
        let audioInFlight = inFlightAudioPackets
        stateLock.unlock()

        guard ready, audioEnabled, audioInFlight < Self.maxInFlightAudioPackets else {
            return
        }

        guard CMSampleBufferDataIsReady(sampleBuffer) else {
            recordAudioExtractionError(-12730)
            return
        }

        guard let asbd = asbdPtr?.pointee else {
            recordAudioExtractionError(-12731)
            return
        }

        guard asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate >= 8_000,
              asbd.mSampleRate <= 192_000,
              asbd.mChannelsPerFrame >= 1,
              (asbd.mBitsPerChannel == 16 || asbd.mBitsPerChannel == 24 || asbd.mBitsPerChannel == 32) else {
            recordAudioExtractionError(-12732)
            return
        }

        let totalSamplesInBuffer = CMSampleBufferGetNumSamples(sampleBuffer)
        guard totalSamplesInBuffer > 0 else {
            return
        }

        let ptsTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsUs: Int64
        if ptsTime.isNumeric {
            ptsUs = Int64(CMTimeGetSeconds(ptsTime) * 1_000_000.0)
        } else {
            ptsUs = MirrorProtocol.currentTimestampMicroseconds()
        }

        let sampleRateU32 = UInt32(asbd.mSampleRate.rounded())
        let audioConfig = MirrorAudioConfig(
            sampleRate: sampleRateU32,
            channels: Self.canonicalChannels,
            bitsPerChannel: Self.canonicalBitsPerChannel
        )

        // Attempt 1: Two-step CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer with flags = 0.
        var extractedPCM = extractCanonicalStereoPCMFromAudioBufferList(
            sampleBuffer: sampleBuffer,
            asbd: asbd,
            totalSamples: totalSamplesInBuffer
        )

        // Attempt 2 (Fallback): Raw CMBlockBufferCopyDataBytes if AudioBufferList query/fetch failed.
        if extractedPCM.pcmBytes == nil {
            let fallbackPCM = extractCanonicalStereoPCMFromBlockBuffer(
                sampleBuffer: sampleBuffer,
                asbd: asbd,
                totalSamples: totalSamplesInBuffer
            )
            if fallbackPCM != nil {
                extractedPCM = (fallbackPCM, noErr)
            }
        }

        guard let canonicalPCM = extractedPCM.pcmBytes,
              !canonicalPCM.isEmpty,
              UInt32(canonicalPCM.count) <= MirrorProtocol.maxPayloadLength else {
            recordAudioExtractionError(extractedPCM.status != noErr ? extractedPCM.status : -12733)
            return
        }

        stateLock.lock()
        guard isConnectionReady, isAudioEnabled, inFlightAudioPackets < Self.maxInFlightAudioPackets else {
            stateLock.unlock()
            return
        }
        lastAudioErrorStatus = 0
        latestObservedAudioConfig = audioConfig
        let shouldPrependConfig = (lastSentAudioConfig != audioConfig)
        if shouldPrependConfig {
            lastSentAudioConfig = audioConfig
        }
        inFlightAudioPackets += 1
        let generation = connectionGeneration
        stateLock.unlock()

        let configPayload = shouldPrependConfig ? audioConfig.serializePayload() : nil
        let configPacketSize = configPayload.map { MirrorProtocol.headerSize + $0.count } ?? 0
        let pcmPacketSize = MirrorProtocol.headerSize + canonicalPCM.count

        var wireData = Data(count: configPacketSize + pcmPacketSize)
        wireData.withUnsafeMutableBytes { outRaw in
            guard let outBase = outRaw.baseAddress else { return }
            var offset = 0

            if let configPayload {
                MirrorProtocol.writeHeader(
                    type: .audioConfig,
                    pts: ptsUs,
                    payloadLength: UInt32(configPayload.count),
                    to: outBase
                )
                offset += MirrorProtocol.headerSize
                configPayload.copyBytes(
                    to: outBase.advanced(by: offset).assumingMemoryBound(to: UInt8.self),
                    count: configPayload.count
                )
                offset += configPayload.count
            }

            MirrorProtocol.writeHeader(
                type: .audioPCM,
                pts: ptsUs,
                payloadLength: UInt32(canonicalPCM.count),
                to: outBase.advanced(by: offset)
            )
            offset += MirrorProtocol.headerSize

            canonicalPCM.withUnsafeBufferPointer { pcmPtr in
                guard let srcBase = pcmPtr.baseAddress else { return }
                outBase.advanced(by: offset)
                    .assumingMemoryBound(to: UInt8.self)
                    .update(from: srcBase, count: canonicalPCM.count)
            }
        }

        networkQueue.async { [weak self] in
            guard let self else { return }
            guard self.isActive, let activeConnection = self.connection else {
                self.decrementAudioInFlight(forGeneration: generation)
                return
            }

            activeConnection.send(content: wireData, completion: .contentProcessed { [weak self] sendError in
                guard let self else { return }
                self.decrementAudioInFlight(forGeneration: generation)
                if sendError == nil {
                    self.stateLock.lock()
                    self.audioPacketsSent &+= 1
                    self.stateLock.unlock()
                } else {
                    self.networkQueue.async { [weak self] in
                        guard let self, self.connection === activeConnection else { return }
                        self.resetActiveConnection()
                    }
                }
            })
        }
    }

    /// Two-step dynamic `AudioBufferList` sizing & extraction (`flags: 0`).
    private func extractCanonicalStereoPCMFromAudioBufferList(
        sampleBuffer: CMSampleBuffer,
        asbd: AudioStreamBasicDescription,
        totalSamples: Int
    ) -> (pcmBytes: [UInt8]?, status: OSStatus) {
        var listSize = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &listSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: nil
        )

        guard sizeStatus == noErr, listSize >= MemoryLayout<AudioBufferList>.size else {
            return (nil, sizeStatus != noErr ? sizeStatus : -12734)
        }

        let rawABLPtr = UnsafeMutableRawPointer.allocate(
            byteCount: listSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer {
            rawABLPtr.deallocate()
        }

        let ablPtr = rawABLPtr.bindMemory(to: AudioBufferList.self, capacity: 1)
        var retainedBlockBuffer: CMBlockBuffer?

        let fetchStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: listSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: &retainedBlockBuffer
        )

        guard fetchStatus == noErr else {
            return (nil, fetchStatus)
        }

        return withExtendedLifetime(retainedBlockBuffer) {
            let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
            guard !abl.isEmpty,
                  let buf0Data = abl[0].mData,
                  abl[0].mDataByteSize > 0 else {
                return (nil, -12735)
            }

            let flags = asbd.mFormatFlags
            let isFloat = (flags & kAudioFormatFlagIsFloat) != 0
            let isBigEndian = (flags & kAudioFormatFlagIsBigEndian) != 0
            let isPlanar = (flags & kAudioFormatFlagIsNonInterleaved) != 0 || abl.count > 1
            let bits = Int(asbd.mBitsPerChannel)
            let bytesPerSample = bits / 8
            let srcChannels = Int(asbd.mChannelsPerFrame)
            guard bytesPerSample > 0 else { return (nil, -12736) }

            let leftPtr = UnsafePointer(buf0Data.assumingMemoryBound(to: UInt8.self))

            if isPlanar {
                let buf0Frames = Int(abl[0].mDataByteSize) / bytesPerSample
                let rightPtr: UnsafePointer<UInt8>?
                let frameCount: Int

                if abl.count >= 2, let buf1Data = abl[1].mData, abl[1].mDataByteSize > 0 {
                    let buf1Frames = Int(abl[1].mDataByteSize) / bytesPerSample
                    frameCount = min(totalSamples, min(buf0Frames, buf1Frames))
                    rightPtr = UnsafePointer(buf1Data.assumingMemoryBound(to: UInt8.self))
                } else {
                    frameCount = min(totalSamples, buf0Frames)
                    rightPtr = nil
                }

                guard frameCount > 0 else { return (nil, -12737) }
                let converted = Self.convertToCanonicalStereoInt16LE(
                    frameCount: frameCount,
                    leftPtr: leftPtr,
                    rightPlanarPtr: rightPtr,
                    interleavedStride: bytesPerSample,
                    rightInterleavedOffset: 0,
                    bitsPerChannel: bits,
                    isFloat: isFloat,
                    isBigEndian: isBigEndian
                )
                return (converted, noErr)
            } else {
                let frameStride = max(Int(asbd.mBytesPerFrame), bytesPerSample * srcChannels)
                guard frameStride > 0 else { return (nil, -12738) }
                let availableFrames = Int(abl[0].mDataByteSize) / frameStride
                let frameCount = min(totalSamples, availableFrames)
                guard frameCount > 0 else { return (nil, -12739) }

                let rightOffset = srcChannels >= 2 ? bytesPerSample : 0
                let converted = Self.convertToCanonicalStereoInt16LE(
                    frameCount: frameCount,
                    leftPtr: leftPtr,
                    rightPlanarPtr: nil,
                    interleavedStride: frameStride,
                    rightInterleavedOffset: rightOffset,
                    bitsPerChannel: bits,
                    isFloat: isFloat,
                    isBigEndian: isBigEndian
                )
                return (converted, noErr)
            }
        }
    }

    /// Fallback extractor reading directly from `CMSampleBufferGetDataBuffer` + `CMBlockBufferCopyDataBytes`.
    private func extractCanonicalStereoPCMFromBlockBuffer(
        sampleBuffer: CMSampleBuffer,
        asbd: AudioStreamBasicDescription,
        totalSamples: Int
    ) -> [UInt8]? {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return nil
        }

        let totalByteLength = CMBlockBufferGetDataLength(blockBuffer)
        guard totalByteLength > 0 else { return nil }

        var rawBytes = [UInt8](repeating: 0, count: totalByteLength)
        let copyStatus = rawBytes.withUnsafeMutableBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: totalByteLength,
                destination: base
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        let flags = asbd.mFormatFlags
        let isFloat = (flags & kAudioFormatFlagIsFloat) != 0
        let isBigEndian = (flags & kAudioFormatFlagIsBigEndian) != 0
        let isPlanar = (flags & kAudioFormatFlagIsNonInterleaved) != 0
        let bits = Int(asbd.mBitsPerChannel)
        let bytesPerSample = bits / 8
        let srcChannels = Int(asbd.mChannelsPerFrame)
        guard bytesPerSample > 0, srcChannels >= 1 else { return nil }

        return rawBytes.withUnsafeBufferPointer { bufPtr -> [UInt8]? in
            guard let basePtr = bufPtr.baseAddress else { return nil }

            if isPlanar && srcChannels >= 2 {
                let perChannelBytes = totalByteLength / srcChannels
                let availableFrames = perChannelBytes / bytesPerSample
                let frameCount = min(totalSamples, availableFrames)
                guard frameCount > 0 else { return nil }

                let rightPtr = basePtr.advanced(by: perChannelBytes)
                return Self.convertToCanonicalStereoInt16LE(
                    frameCount: frameCount,
                    leftPtr: basePtr,
                    rightPlanarPtr: rightPtr,
                    interleavedStride: bytesPerSample,
                    rightInterleavedOffset: 0,
                    bitsPerChannel: bits,
                    isFloat: isFloat,
                    isBigEndian: isBigEndian
                )
            } else {
                let frameStride = isPlanar ? bytesPerSample : max(Int(asbd.mBytesPerFrame), bytesPerSample * srcChannels)
                guard frameStride > 0 else { return nil }
                let availableFrames = totalByteLength / frameStride
                let frameCount = min(totalSamples, availableFrames)
                guard frameCount > 0 else { return nil }

                let rightOffset = (!isPlanar && srcChannels >= 2) ? bytesPerSample : 0
                return Self.convertToCanonicalStereoInt16LE(
                    frameCount: frameCount,
                    leftPtr: basePtr,
                    rightPlanarPtr: nil,
                    interleavedStride: frameStride,
                    rightInterleavedOffset: rightOffset,
                    bitsPerChannel: bits,
                    isFloat: isFloat,
                    isBigEndian: isBigEndian
                )
            }
        }
    }

    private static func convertToCanonicalStereoInt16LE(
        frameCount: Int,
        leftPtr: UnsafePointer<UInt8>,
        rightPlanarPtr: UnsafePointer<UInt8>?,
        interleavedStride: Int,
        rightInterleavedOffset: Int,
        bitsPerChannel: Int,
        isFloat: Bool,
        isBigEndian: Bool
    ) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: frameCount * 4)
        out.withUnsafeMutableBufferPointer { dstBuf in
            guard let dst = dstBuf.baseAddress else { return }
            var dstOffset = 0

            for f in 0..<frameCount {
                let sampleBaseOffset = f * interleavedStride
                let leftSample = decodeToInt16(
                    from: leftPtr,
                    offset: sampleBaseOffset,
                    bits: bitsPerChannel,
                    isFloat: isFloat,
                    isBigEndian: isBigEndian
                )

                let rightSample: Int16
                if let rightPlanarPtr {
                    rightSample = decodeToInt16(
                        from: rightPlanarPtr,
                        offset: sampleBaseOffset,
                        bits: bitsPerChannel,
                        isFloat: isFloat,
                        isBigEndian: isBigEndian
                    )
                } else if rightInterleavedOffset > 0 {
                    rightSample = decodeToInt16(
                        from: leftPtr,
                        offset: sampleBaseOffset + rightInterleavedOffset,
                        bits: bitsPerChannel,
                        isFloat: isFloat,
                        isBigEndian: isBigEndian
                    )
                } else {
                    rightSample = leftSample
                }

                let lBits = UInt16(bitPattern: leftSample)
                let rBits = UInt16(bitPattern: rightSample)
                dst[dstOffset] = UInt8(lBits & 0xFF)
                dst[dstOffset + 1] = UInt8((lBits >> 8) & 0xFF)
                dst[dstOffset + 2] = UInt8(rBits & 0xFF)
                dst[dstOffset + 3] = UInt8((rBits >> 8) & 0xFF)
                dstOffset += 4
            }
        }
        return out
    }

    @inline(__always)
    private static func decodeToInt16(
        from ptr: UnsafePointer<UInt8>,
        offset: Int,
        bits: Int,
        isFloat: Bool,
        isBigEndian: Bool
    ) -> Int16 {
        if !isFloat && bits == 16 {
            let word: UInt16
            if isBigEndian {
                word = (UInt16(ptr[offset]) << 8) | UInt16(ptr[offset + 1])
            } else {
                word = UInt16(ptr[offset]) | (UInt16(ptr[offset + 1]) << 8)
            }
            return Int16(bitPattern: word)
        } else if isFloat && bits == 32 {
            let raw: UInt32
            if isBigEndian {
                raw = (UInt32(ptr[offset]) << 24)
                    | (UInt32(ptr[offset + 1]) << 16)
                    | (UInt32(ptr[offset + 2]) << 8)
                    | UInt32(ptr[offset + 3])
            } else {
                raw = UInt32(ptr[offset])
                    | (UInt32(ptr[offset + 1]) << 8)
                    | (UInt32(ptr[offset + 2]) << 16)
                    | (UInt32(ptr[offset + 3]) << 24)
            }
            let sample = Float(bitPattern: raw)
            guard sample.isFinite else { return 0 }
            let clamped = max(-1.0, min(1.0, sample))
            return Int16((clamped * 32767.0).rounded())
        } else if !isFloat && bits == 24 {
            let topWord: UInt16
            if isBigEndian {
                topWord = (UInt16(ptr[offset]) << 8) | UInt16(ptr[offset + 1])
            } else {
                topWord = UInt16(ptr[offset + 1]) | (UInt16(ptr[offset + 2]) << 8)
            }
            return Int16(bitPattern: topWord)
        } else if !isFloat && bits == 32 {
            let topWord: UInt16
            if isBigEndian {
                topWord = (UInt16(ptr[offset]) << 8) | UInt16(ptr[offset + 1])
            } else {
                topWord = UInt16(ptr[offset + 2]) | (UInt16(ptr[offset + 3]) << 8)
            }
            return Int16(bitPattern: topWord)
        }
        return 0
    }

    private func recordAudioExtractionError(_ status: OSStatus) {
        stateLock.lock()
        audioExtractErrors &+= 1
        lastAudioErrorStatus = status
        stateLock.unlock()
    }

    private func decrementAudioInFlight(forGeneration generation: UInt64) {
        stateLock.lock()
        if connectionGeneration == generation {
            inFlightAudioPackets = max(0, inFlightAudioPackets - 1)
        }
        stateLock.unlock()
    }

    private func markConnectionState(ready: Bool) {
        stateLock.lock()
        connectionGeneration &+= 1
        inFlightVideoPackets = 0
        inFlightAudioPackets = 0
        lastSentAudioConfig = nil
        isConnectionReady = ready
        stateLock.unlock()
    }

    // MARK: - Resilient Networking & 1-Second Reconnect Loop (exclusively on networkQueue)

    private func startNetworking() {
        teardownAll()
        isActive = true
        startBrowser()
        startReconnectTimer()
    }

    private func startBrowser() {
        browser?.cancel()
        browser = nil

        let descriptor = NWBrowser.Descriptor.bonjour(type: MirrorProtocol.bonjourServiceType, domain: nil)
        let newBrowser = NWBrowser(for: descriptor, using: MirrorProtocol.makeTCPParameters())

        newBrowser.stateUpdateHandler = { [weak self] state in
            guard let self, self.isActive, self.browser === newBrowser else { return }
            switch state {
            case .failed, .cancelled:
                self.browser = nil
            default:
                break
            }
        }

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.isActive else { return }
            if let firstEndpoint = results.first?.endpoint {
                self.lastDiscoveredEndpoint = firstEndpoint
            }
            if self.connection == nil, let endpoint = self.lastDiscoveredEndpoint {
                self.connect(to: endpoint)
            }
        }

        browser = newBrowser
        newBrowser.start(queue: networkQueue)
    }

    private func startReconnectTimer() {
        stopReconnectTimer()

        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            self?.handleReconnectTick()
        }
        reconnectTimer = timer
        timer.resume()
    }

    private func stopReconnectTimer() {
        reconnectTimer?.cancel()
        reconnectTimer = nil
    }

    private func handleReconnectTick() {
        guard isActive else { return }

        if browser == nil {
            startBrowser()
        }

        if connection != nil {
            stateLock.lock()
            let ready = isConnectionReady
            stateLock.unlock()

            if !ready {
                let elapsedNs = DispatchTime.now().uptimeNanoseconds &- connectionAttemptStartNs
                if elapsedNs >= Self.connectionAttemptTimeoutNs {
                    resetActiveConnection()
                    startBrowser()
                }
            }
            return
        }

        if let endpoint = lastDiscoveredEndpoint {
            connect(to: endpoint)
        }
    }

    private func connect(to endpoint: NWEndpoint) {
        guard isActive, connection == nil else { return }

        let newConnection = NWConnection(to: endpoint, using: MirrorProtocol.makeTCPParameters())
        connection = newConnection
        connectionAttemptStartNs = DispatchTime.now().uptimeNanoseconds
        parser.reset()
        markConnectionState(ready: false)

        newConnection.stateUpdateHandler = { [weak self] state in
            guard let self, self.connection === newConnection else { return }

            switch state {
            case .ready:
                self.markConnectionState(ready: true)
                // Start TCP receive loop immediately upon .ready (including after every reconnect).
                self.receiveNext(on: newConnection)
                self.videoEncoder.requestKeyframe()
                self.resendCachedAudioConfigIfEnabled(on: newConnection)
                self.startHeartbeatTimer(on: newConnection)
            case .failed, .cancelled:
                self.resetActiveConnection()
            default:
                break
            }
        }

        newConnection.start(queue: networkQueue)
    }

    private func resendCachedAudioConfigIfEnabled(on targetConnection: NWConnection) {
        stateLock.lock()
        let audioOn = isAudioEnabled
        let cachedConfig = latestObservedAudioConfig
        if audioOn, let cachedConfig {
            lastSentAudioConfig = cachedConfig
        }
        stateLock.unlock()

        if audioOn, let cachedConfig {
            let packet = MirrorPacket(
                type: .audioConfig,
                pts: MirrorProtocol.currentTimestampMicroseconds(),
                payload: cachedConfig.serializePayload()
            )
            targetConnection.send(content: packet.serialize(), completion: .contentProcessed { _ in })
        }
    }

    private func resetActiveConnection() {
        markConnectionState(ready: false)
        stopHeartbeatTimer()
        let old = connection
        connection = nil
        old?.cancel()
        parser.reset()
    }

    /// Sends 1-second `AUD_DBG` diagnostic heartbeat via `ping` (type 0).
    private func startHeartbeatTimer(on targetConnection: NWConnection) {
        stopHeartbeatTimer()

        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.isActive, self.connection === targetConnection else { return }

            self.stateLock.lock()
            let enFlag = self.isAudioEnabled ? 1 : 0
            let callbacks = self.audioAppCallbacks
            let errStatus = self.lastAudioErrorStatus
            let sentPkts = self.audioPacketsSent
            let fmt = self.lastAudioFormatSummary
            self.stateLock.unlock()

            let message = "AUD_DBG en=\(enFlag) cb=\(callbacks) err=\(errStatus) sent=\(sentPkts) fmt=\(fmt)"
            let packet = MirrorPacket(
                type: .ping,
                pts: MirrorProtocol.currentTimestampMicroseconds(),
                payload: Data(message.utf8)
            )
            targetConnection.send(content: packet.serialize(), completion: .contentProcessed { [weak self] sendError in
                if sendError != nil {
                    self?.networkQueue.async { [weak self] in
                        guard let self, self.connection === targetConnection else { return }
                        self.resetActiveConnection()
                    }
                }
            })
        }

        heartbeatTimer = timer
        timer.resume()
    }

    private func stopHeartbeatTimer() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    private func receiveNext(on targetConnection: NWConnection) {
        targetConnection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, self.isActive, self.connection === targetConnection else { return }

            if let data, !data.isEmpty {
                do {
                    let packets = try self.parser.append(data)
                    for packet in packets {
                        self.handleIncomingControlPacket(packet, on: targetConnection)
                    }
                } catch {
                    self.resetActiveConnection()
                    return
                }
            }

            if isComplete || error != nil {
                self.resetActiveConnection()
                return
            }

            self.receiveNext(on: targetConnection)
        }
    }

    private func handleIncomingControlPacket(_ packet: MirrorPacket, on targetConnection: NWConnection) {
        switch packet.type {
        case .requestKeyframe:
            videoEncoder.requestKeyframe()
            resendCachedAudioConfigIfEnabled(on: targetConnection)

        case .audioControl:
            let enabled = (packet.payload.first ?? 0) != 0
            stateLock.lock()
            let changed = (isAudioEnabled != enabled)
            isAudioEnabled = enabled
            if changed {
                lastSentAudioConfig = nil
            }
            stateLock.unlock()

            if enabled {
                resendCachedAudioConfigIfEnabled(on: targetConnection)
            }

        default:
            break
        }
    }

    private func teardownAll() {
        isActive = false
        stopReconnectTimer()
        lastDiscoveredEndpoint = nil
        resetActiveConnection()
        browser?.cancel()
        browser = nil

        stateLock.lock()
        isAudioEnabled = false
        lastSentAudioConfig = nil
        latestObservedAudioConfig = nil
        stateLock.unlock()
    }
}
