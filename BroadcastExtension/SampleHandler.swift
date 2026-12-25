import CoreMedia
import Foundation
import Network
import ReplayKit

final class SampleHandler: RPBroadcastSampleHandler {
    private static let maxInFlightVideoPackets = 2

    private let networkQueue = DispatchQueue(label: "com.localmirror.broadcast.network", qos: .userInteractive)
    private let videoEncoder = VideoEncoder()

    private let stateLock = NSLock()
    private var isConnectionReady = false
    private var inFlightVideoPackets = 0
    private var connectionGeneration: UInt64 = 0

    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var lastDiscoveredEndpoint: NWEndpoint?
    private var heartbeatTimer: DispatchSourceTimer?
    private var parser = MirrorPacketParser()
    private var heartbeatSequence = 0
    private var isActive = false

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        videoEncoder.onEncodedWireData = { [weak self] wireData in
            self?.enqueueEncodedVideoData(wireData)
        }

        networkQueue.async { [weak self] in
            self?.startDiscovery()
        }
    }

    override func broadcastPaused() {
        // Keep TCP socket alive while paused.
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
        case .audioApp, .audioMic:
            // Phase 3: ignore audio (Phase 4 will add audio).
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
                self.decrementInFlight(forGeneration: generation)
                return
            }

            activeConnection.send(content: wireData, completion: .contentProcessed { [weak self] sendError in
                guard let self else { return }
                self.decrementInFlight(forGeneration: generation)
                if sendError != nil {
                    self.networkQueue.async { [weak self] in
                        guard let self, self.connection === activeConnection else { return }
                        self.resetActiveConnection(scheduleReconnect: true)
                    }
                }
            })
        }
    }

    private func decrementInFlight(forGeneration generation: UInt64) {
        stateLock.lock()
        if connectionGeneration == generation {
            inFlightVideoPackets = max(0, inFlightVideoPackets - 1)
        }
        stateLock.unlock()
    }

    private func markConnectionReady(_ ready: Bool) {
        stateLock.lock()
        connectionGeneration &+= 1
        inFlightVideoPackets = 0
        isConnectionReady = ready
        stateLock.unlock()
    }

    // MARK: - Networking (called exclusively on networkQueue)

    private func startDiscovery() {
        teardownAll()
        isActive = true

        let descriptor = NWBrowser.Descriptor.bonjour(type: MirrorProtocol.bonjourServiceType, domain: nil)
        let newBrowser = NWBrowser(for: descriptor, using: MirrorProtocol.makeTCPParameters())

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.isActive else { return }
            self.lastDiscoveredEndpoint = results.first?.endpoint
            guard self.connection == nil, let endpoint = self.lastDiscoveredEndpoint else { return }
            self.connect(to: endpoint)
        }

        browser = newBrowser
        newBrowser.start(queue: networkQueue)
    }

    private func connect(to endpoint: NWEndpoint) {
        let newConnection = NWConnection(to: endpoint, using: MirrorProtocol.makeTCPParameters())
        connection = newConnection
        parser.reset()
        heartbeatSequence = 0
        markConnectionReady(false)

        newConnection.stateUpdateHandler = { [weak self] state in
            guard let self, self.connection === newConnection else { return }

            switch state {
            case .ready:
                self.markConnectionReady(true)
                self.videoEncoder.requestKeyframe()
                self.startHeartbeatTimer(on: newConnection)
                self.receiveNext(on: newConnection)
            case .failed:
                self.resetActiveConnection(scheduleReconnect: true)
            case .cancelled:
                self.resetActiveConnection(scheduleReconnect: false)
            default:
                break
            }
        }

        newConnection.start(queue: networkQueue)
    }

    private func resetActiveConnection(scheduleReconnect: Bool) {
        markConnectionReady(false)
        stopHeartbeatTimer()
        let old = connection
        connection = nil
        old?.cancel()
        parser.reset()

        if scheduleReconnect, isActive {
            networkQueue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.isActive, self.connection == nil,
                      let endpoint = self.lastDiscoveredEndpoint else {
                    return
                }
                self.connect(to: endpoint)
            }
        }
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
            targetConnection.send(content: packet.serialize(), completion: .contentProcessed { _ in })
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
                _ = try? self.parser.append(data)
            }

            if let error {
                _ = error
                self.resetActiveConnection(scheduleReconnect: true)
                return
            }

            if isComplete {
                self.resetActiveConnection(scheduleReconnect: false)
                return
            }

            self.receiveNext(on: targetConnection)
        }
    }

    private func teardownAll() {
        isActive = false
        lastDiscoveredEndpoint = nil
        resetActiveConnection(scheduleReconnect: false)
        browser?.cancel()
        browser = nil
    }
}
