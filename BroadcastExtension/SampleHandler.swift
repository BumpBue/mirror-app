import AudioToolbox
import CoreMedia
import Foundation
import Network
import ReplayKit

final class SampleHandler: RPBroadcastSampleHandler {
    private static let maxInFlightVideoPackets = 2
    private static let maxInFlightAudioPackets = 4
    private static let connectionAttemptTimeoutNs: UInt64 = 2_500_000_000 // 2.5s

    private let networkQueue = DispatchQueue(label: "com.localmirror.broadcast.network", qos: .userInteractive)
    private let videoEncoder = VideoEncoder()

    private let stateLock = NSLock()
    private var isConnectionReady = false
    private var isAudioEnabled = false // Defaults to false until iPad sends audioControl (type 6)
    private var inFlightVideoPackets = 0
    private var inFlightAudioPackets = 0
    private var lastSentAudioASBD: Data?
    private var latestObservedASBD: Data?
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
        lastSentAudioASBD = nil
        latestObservedASBD = nil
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
        case .audioMic:
            // Ignore microphone audio so iOS never degrades system audio quality.
            break
        @unknown default:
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

    // MARK: - Audio Capture & Backpressure

    private func handleAudioAppSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        stateLock.lock()
        let ready = isConnectionReady
        let audioEnabled = isAudioEnabled
        let audioInFlight = inFlightAudioPackets
        stateLock.unlock()

        // Zero overhead when audio is disabled or disconnected; drop if >= 4 packets in flight.
        guard ready, audioEnabled, audioInFlight < Self.maxInFlightAudioPackets else {
            return
        }

        guard CMSampleBufferDataIsReady(sampleBuffer),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc),
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return
        }

        let pcmLength = CMBlockBufferGetDataLength(blockBuffer)
        guard pcmLength > 0, UInt32(pcmLength) <= MirrorProtocol.maxPayloadLength else {
            return
        }

        let ptsTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsMicros: Int64
        if ptsTime.isNumeric {
            ptsMicros = Int64(CMTimeGetSeconds(ptsTime) * 1_000_000.0)
        } else {
            ptsMicros = MirrorProtocol.currentTimestampMicroseconds()
        }

        let asbdSize = MemoryLayout<AudioStreamBasicDescription>.size
        let asbdData = Data(bytes: asbdPtr, count: asbdSize)

        stateLock.lock()
        guard isConnectionReady, isAudioEnabled, inFlightAudioPackets < Self.maxInFlightAudioPackets else {
            stateLock.unlock()
            return
        }
        latestObservedASBD = asbdData
        let shouldPrependConfig = (lastSentAudioASBD != asbdData)
        if shouldPrependConfig {
            lastSentAudioASBD = asbdData
        }
        inFlightAudioPackets += 1
        let generation = connectionGeneration
        stateLock.unlock()

        let configPacketSize = shouldPrependConfig ? (MirrorProtocol.headerSize + asbdData.count) : 0
        let pcmPacketSize = MirrorProtocol.headerSize + pcmLength
        var wireData = Data(count: configPacketSize + pcmPacketSize)

        let copyStatus: OSStatus = wireData.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return -1 }
            var offset = 0

            if shouldPrependConfig {
                MirrorProtocol.writeHeader(
                    type: .audioConfig,
                    pts: ptsMicros,
                    payloadLength: UInt32(asbdData.count),
                    to: base
                )
                offset += MirrorProtocol.headerSize
                asbdData.copyBytes(
                    to: base.advanced(by: offset).assumingMemoryBound(to: UInt8.self),
                    count: asbdData.count
                )
                offset += asbdData.count
            }

            MirrorProtocol.writeHeader(
                type: .audioPCM,
                pts: ptsMicros,
                payloadLength: UInt32(pcmLength),
                to: base.advanced(by: offset)
            )
            offset += MirrorProtocol.headerSize

            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: pcmLength,
                destination: base.advanced(by: offset)
            )
        }

        guard copyStatus == kCMBlockBufferNoErr else {
            decrementAudioInFlight(forGeneration: generation)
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
        lastSentAudioASBD = nil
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
                    // Connection attempt timed out (e.g. iPad suspended in background); reset and refresh browser.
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
                self.videoEncoder.requestKeyframe()
                self.resendCachedAudioConfigIfEnabled(on: newConnection)
                self.startHeartbeatTimer(on: newConnection)
                self.receiveNext(on: newConnection)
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
        let cachedASBD = latestObservedASBD
        if audioOn, let cachedASBD {
            lastSentAudioASBD = cachedASBD
        }
        stateLock.unlock()

        if audioOn, let cachedASBD {
            let packet = MirrorPacket(
                type: .audioConfig,
                pts: MirrorProtocol.currentTimestampMicroseconds(),
                payload: cachedASBD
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
                // Never stop broadcast on remote close or reset; 1s reconnect loop will reconnect when iPad returns.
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
            isAudioEnabled = enabled
            lastSentAudioASBD = nil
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
        lastSentAudioASBD = nil
        latestObservedASBD = nil
        stateLock.unlock()
    }
}
