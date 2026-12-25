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

    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var connectionAttemptStartNs: UInt64 = 0
    private var lastDiscoveredEndpoint: NWEndpoint?
    private var reconnectTimer: DispatchSourceTimer?
    private var heartbeatTimer: DispatchSourceTimer?
    private var parser = MirrorPacketParser()
    private var heartbeatSequence = 0
    private var isActive = false

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        stateLock.lock()
        isAudioEnabled = false
        lastSentAudioConfig = nil
        latestObservedAudioConfig = nil
        inFlightVideoPackets = 0
        inFlightAudioPackets = 0
        isConnectionReady = false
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

    // MARK: - ReplayKit App Audio Extraction -> Canonical Interleaved Int16 LE Stereo

    private func handleAudioAppSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        stateLock.lock()
        let ready = isConnectionReady
        let audioEnabled = isAudioEnabled
        let audioInFlight = inFlightAudioPackets
        stateLock.unlock()

        // Zero CPU/RAM/network overhead when disabled or disconnected; strict <4 packet backpressure.
        guard ready, audioEnabled, audioInFlight < Self.maxInFlightAudioPackets else {
            return
        }

        guard CMSampleBufferDataIsReady(sampleBuffer),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }

        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate >= 8_000,
              asbd.mSampleRate <= 192_000,
              asbd.mChannelsPerFrame >= 1,
              (asbd.mBitsPerChannel == 16 || asbd.mBitsPerChannel == 32) else {
            return
        }

        let totalSamplesInBuffer = CMSampleBufferGetNumSamples(sampleBuffer)
        guard totalSamplesInBuffer > 0 else { return }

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

        // Stack-allocate variable-length AudioBufferList storage (supports up to 8 planar buffers).
        let maxBuffers = 8
        let ablByteCapacity = MemoryLayout<AudioBufferList>.size + (maxBuffers - 1) * MemoryLayout<AudioBuffer>.stride

        var wirePacket: Data?
        var reservedGeneration: UInt64?

        withUnsafeTemporaryAllocation(byteCount: ablByteCapacity, alignment: MemoryLayout<AudioBufferList>.alignment) { rawABL in
            guard let ablPtr = rawABL.baseAddress?.assumingMemoryBound(to: AudioBufferList.self) else {
                return
            }

            var retainedBlockBuffer: CMBlockBuffer?
            let ablStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sampleBuffer,
                bufferListSizeNeededOut: nil,
                bufferListOut: ablPtr,
                bufferListSize: ablByteCapacity,
                blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault,
                flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
                blockBufferOut: &retainedBlockBuffer
            )

            guard ablStatus == noErr, retainedBlockBuffer != nil else {
                return
            }

            withExtendedLifetime(retainedBlockBuffer) {
                let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
                guard !abl.isEmpty, let firstData = abl[0].mData else { return }

                let flags = asbd.mFormatFlags
                let isFloat = (flags & kAudioFormatFlagIsFloat) != 0
                let isBigEndian = (flags & kAudioFormatFlagIsBigEndian) != 0
                let isPlanar = (flags & kAudioFormatFlagIsNonInterleaved) != 0 || abl.count > 1
                let bitsPerComponent = Int(asbd.mBitsPerChannel)
                let bytesPerComponent = bitsPerComponent / 8
                let sourceChannels = Int(asbd.mChannelsPerFrame)

                let frameCount: Int
                let interleavedFrameStride: Int

                if isPlanar {
                    interleavedFrameStride = bytesPerComponent
                    let buf0Frames = Int(abl[0].mDataByteSize) / bytesPerComponent
                    if abl.count >= 2 {
                        let buf1Frames = Int(abl[1].mDataByteSize) / bytesPerComponent
                        frameCount = min(totalSamplesInBuffer, min(buf0Frames, buf1Frames))
                    } else {
                        frameCount = min(totalSamplesInBuffer, buf0Frames)
                    }
                } else {
                    let computedStride = bytesPerComponent * sourceChannels
                    interleavedFrameStride = max(Int(asbd.mBytesPerFrame), computedStride)
                    guard interleavedFrameStride > 0 else { return }
                    let availableFrames = Int(abl[0].mDataByteSize) / interleavedFrameStride
                    frameCount = min(totalSamplesInBuffer, availableFrames)
                }

                // Canonical output: Interleaved Stereo (2ch) * Int16 (2 bytes) = 4 bytes per frame
                let outPCMByteCount = frameCount * 4
                guard frameCount > 0,
                      outPCMByteCount > 0,
                      UInt32(outPCMByteCount) <= MirrorProtocol.maxPayloadLength else {
                    return
                }

                stateLock.lock()
                guard isConnectionReady, isAudioEnabled, inFlightAudioPackets < Self.maxInFlightAudioPackets else {
                    stateLock.unlock()
                    return
                }
                latestObservedAudioConfig = audioConfig
                let shouldPrependConfig = (lastSentAudioConfig != audioConfig)
                if shouldPrependConfig {
                    lastSentAudioConfig = audioConfig
                }
                inFlightAudioPackets += 1
                let generation = connectionGeneration
                stateLock.unlock()

                reservedGeneration = generation

                let configPayload = shouldPrependConfig ? audioConfig.serializePayload() : nil
                let configPacketSize = configPayload.map { MirrorProtocol.headerSize + $0.count } ?? 0
                let pcmPacketSize = MirrorProtocol.headerSize + outPCMByteCount

                var outData = Data(count: configPacketSize + pcmPacketSize)
                outData.withUnsafeMutableBytes { outRaw in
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
                        payloadLength: UInt32(outPCMByteCount),
                        to: outBase.advanced(by: offset)
                    )
                    offset += MirrorProtocol.headerSize

                    let dst = outBase.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
                    let leftSrc = firstData.assumingMemoryBound(to: UInt8.self)
                    let rightPlanarSrc: UnsafePointer<UInt8>? = (isPlanar && abl.count >= 2 && abl[1].mData != nil)
                        ? UnsafePointer(abl[1].mData!.assumingMemoryBound(to: UInt8.self))
                        : nil

                    var dstOffset = 0
                    for f in 0..<frameCount {
                        let leftSample: Int16
                        let rightSample: Int16

                        if isPlanar {
                            let sampleByteOffset = f * bytesPerComponent
                            leftSample = Self.decodeToInt16(
                                from: leftSrc,
                                offset: sampleByteOffset,
                                bits: bitsPerComponent,
                                isFloat: isFloat,
                                isBigEndian: isBigEndian
                            )
                            if let rightPlanarSrc {
                                rightSample = Self.decodeToInt16(
                                    from: rightPlanarSrc,
                                    offset: sampleByteOffset,
                                    bits: bitsPerComponent,
                                    isFloat: isFloat,
                                    isBigEndian: isBigEndian
                                )
                            } else {
                                rightSample = leftSample
                            }
                        } else {
                            let frameOffset = f * interleavedFrameStride
                            leftSample = Self.decodeToInt16(
                                from: leftSrc,
                                offset: frameOffset,
                                bits: bitsPerComponent,
                                isFloat: isFloat,
                                isBigEndian: isBigEndian
                            )
                            if sourceChannels >= 2 {
                                rightSample = Self.decodeToInt16(
                                    from: leftSrc,
                                    offset: frameOffset + bytesPerComponent,
                                    bits: bitsPerComponent,
                                    isFloat: isFloat,
                                    isBigEndian: isBigEndian
                                )
                            } else {
                                rightSample = leftSample
                            }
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

                wirePacket = outData
            }
        }

        guard let wireData = wirePacket, let generation = reservedGeneration else {
            if let generation = reservedGeneration {
                decrementAudioInFlight(forGeneration: generation)
            }
            return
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
                if sendError != nil {
                    self.networkQueue.async { [weak self] in
                        guard let self, self.connection === activeConnection else { return }
                        self.resetActiveConnection()
                    }
                }
            })
        }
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
        heartbeatSequence = 0
        markConnectionState(ready: false)

        newConnection.stateUpdateHandler = { [weak self] state in
            guard let self, self.connection === newConnection else { return }

            switch state {
            case .ready:
                self.markConnectionState(ready: true)
                // Arm TCP receive loop immediately upon .ready so audioControl (type 6) is processed right away.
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

    private func startHeartbeatTimer(on targetConnection: NWConnection) {
        stopHeartbeatTimer()

        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.isActive, self.connection === targetConnection else { return }
            self.heartbeatSequence += 1
            let message = "EXT_HEARTBEAT #\(self.heartbeatSequence)"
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
