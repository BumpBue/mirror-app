import Foundation
import Network
import UIKit

private final class ReceiverClientSession {
    let id = UUID()
    let connection: NWConnection
    let endpointDescription: String
    var parser = MirrorPacketParser()

    init(connection: NWConnection) {
        self.connection = connection
        self.endpointDescription = "\(connection.endpoint)"
    }
}

private final class ReceiverSessionStore {
    var sessions: [UUID: ReceiverClientSession] = [:]
    var activeVideoSessionID: UUID?
    var hasEnteredVideoMode = false
    var isAudioEnabled = false
    var audioControlRetryTimer: DispatchSourceTimer?

    // Rolling throughput, video & audio counters (exclusively mutated on networkQueue)
    var framesInWindow = 0
    var bytesInWindow = 0
    var packetsInWindow = 0
    var audioPacketsInWindow = 0
    var latestRxAudioPktsPerSec = 0
    var activeAudioSampleRate: UInt32 = 0
    var windowStartUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds

    func resetStreamMetrics() {
        hasEnteredVideoMode = false
        framesInWindow = 0
        bytesInWindow = 0
        packetsInWindow = 0
        audioPacketsInWindow = 0
        latestRxAudioPktsPerSec = 0
        activeAudioSampleRate = 0
        windowStartUptimeNs = DispatchTime.now().uptimeNanoseconds
    }
}

private final class NotificationObserverBag {
    var tokens: [NSObjectProtocol] = []

    deinit {
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

@MainActor
final class ReceiverManager: ObservableObject {
    private static let audioEnabledDefaultsKey = "com.localmirror.receiver.iphoneAudioEnabled"
    private static let aspectFillDefaultsKey = "com.localmirror.receiver.aspectFill"

    @Published private(set) var isListening = false
    @Published private(set) var statusText = "Stopped"
    @Published private(set) var listeningPort: UInt16?
    @Published private(set) var localAddresses: [LocalIPAddress] = []
    @Published private(set) var connectedClients: [String] = []
    @Published private(set) var receivedPacketCount = 0
    @Published private(set) var logs: [LogEntry] = []

    // Video & HUD State
    @Published private(set) var isReceivingVideo = false
    @Published var isHUDVisible = false
    @Published private(set) var displayLayerRevision = UUID()
    @Published private(set) var videoOrientation: UInt8 = 1
    @Published private(set) var videoResolutionText = "--"
    @Published private(set) var videoFPS: Double = 0
    @Published private(set) var videoBitrateMbps: Double = 0
    @Published var isFlipped180 = false

    // Live Audio Telemetry & Diagnostics
    @Published private(set) var audioSampleRate: UInt32 = 0
    @Published private(set) var audioPacketsPerSec: Double = 0
    @Published private(set) var extensionAudioDebugText: String = ""

    @Published var isAspectFill: Bool {
        didSet {
            UserDefaults.standard.set(isAspectFill, forKey: Self.aspectFillDefaultsKey)
        }
    }

    // Persistent Car-Friendly iPhone Audio Toggle
    @Published var isAudioEnabled: Bool {
        didSet {
            guard isAudioEnabled != oldValue else { return }
            UserDefaults.standard.set(isAudioEnabled, forKey: Self.audioEnabledDefaultsKey)
            applyAudioToggleChange(isAudioEnabled)
        }
    }

    var audioHUDValueText: String {
        guard isAudioEnabled else { return "OFF" }
        let rxPkts = Int(audioPacketsPerSec.rounded())
        if rxPkts > 0 {
            if audioSampleRate > 0 {
                let khz = Double(audioSampleRate) / 1000.0
                return String(format: "%.1fk • %d/s", khz, rxPkts)
            }
            return "\(rxPkts)/s"
        }
        if extensionAudioDebugText.isEmpty {
            return "WAIT"
        }
        return "WAIT \(extensionAudioDebugText)"
    }

    let videoDecoder = VideoStreamDecoder()
    private let audioPlayer = AudioPlayer()

    private let networkQueue = DispatchQueue(label: "com.localmirror.receiver.network", qos: .userInteractive)
    private let sessionStore = ReceiverSessionStore()
    private var listener: NWListener?
    private var shouldBeListening = false
    private var isListenerHealthy = false
    private var didEnterBackground = false
    private let observerBag = NotificationObserverBag()

    init() {
        let savedAudio = UserDefaults.standard.bool(forKey: Self.audioEnabledDefaultsKey)
        let savedFill = UserDefaults.standard.bool(forKey: Self.aspectFillDefaultsKey)
        self.isAudioEnabled = savedAudio
        self.isAspectFill = savedFill
        self.sessionStore.isAudioEnabled = savedAudio

        // Do NOT activate AVAudioSession on launch; keep iPad audio untouched.
        if !savedAudio {
            audioPlayer.setEnabled(false, listenerActive: false)
        }

        refreshLocalAddresses()
        setupLifecycleObservers()
    }

    func refreshLocalAddresses() {
        localAddresses = NetworkUtils.localIPv4Addresses()
    }

    func toggleListening() {
        if shouldBeListening {
            stopListening()
        } else {
            startListening()
        }
    }

    func startListening() {
        guard !shouldBeListening else { return }
        shouldBeListening = true
        isListening = true
        UIApplication.shared.isIdleTimerDisabled = true
        audioPlayer.setEnabled(isAudioEnabled, listenerActive: true)
        startAudioControlRetryTimer()
        startListenerInstance()
    }

    func stopListening() {
        guard shouldBeListening || isListening || listener != nil else { return }

        shouldBeListening = false
        isListening = false
        isListenerHealthy = false
        listeningPort = nil
        statusText = "Stopped"
        connectedClients = []
        extensionAudioDebugText = ""

        let activeListener = listener
        listener = nil

        endFullScreenVideoUI(logMessage: nil, keepAudioSession: false)
        audioPlayer.setEnabled(false, listenerActive: false)
        UIApplication.shared.isIdleTimerDisabled = false

        let store = sessionStore
        let decoder = videoDecoder
        networkQueue.async {
            store.audioControlRetryTimer?.cancel()
            store.audioControlRetryTimer = nil

            activeListener?.cancel()
            let allSessions = store.sessions.values
            store.sessions.removeAll()
            store.activeVideoSessionID = nil
            store.resetStreamMetrics()
            decoder.resetParserState()
            for session in allSessions {
                session.connection.cancel()
            }
        }

        appendLog("Listener stopped.")
    }

    /// Disconnects from the HUD and returns cleanly to the Receiver screen.
    func disconnectActiveVideoStream() {
        appendLog("Disconnected from HUD.")
        stopListening()
    }

    func clearLogs() {
        logs.removeAll()
        receivedPacketCount = 0
    }

    // MARK: - App Lifecycle & Seamless Foreground Recovery

    private func setupLifecycleObservers() {
        let bgToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.didEnterBackground = true
                self.videoDecoder.markWaitingForKeyframe()
                self.audioPlayer.flushAndResync()
            }
        }

        let fgToken = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleForegroundReturn(recreateDisplayLayer: true)
            }
        }

        let activeToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let needsRecreate = self.didEnterBackground
                self.handleForegroundReturn(recreateDisplayLayer: needsRecreate)
            }
        }

        observerBag.tokens = [bgToken, fgToken, activeToken]
    }

    private func handleForegroundReturn(recreateDisplayLayer: Bool) {
        didEnterBackground = false
        refreshLocalAddresses()

        guard shouldBeListening else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        audioPlayer.setEnabled(isAudioEnabled, listenerActive: true)

        if recreateDisplayLayer {
            videoDecoder.prepareForForegroundResume(isAspectFill: isAspectFill)
            displayLayerRevision = UUID()
            audioPlayer.flushAndResync()
            appendLog("Foreground resume: refreshed display layer & requested IDR keyframe.")
        } else {
            videoDecoder.markWaitingForKeyframe()
        }

        if listener == nil || !isListenerHealthy {
            startListenerInstance()
        }

        let audioByte: UInt8 = isAudioEnabled ? 1 : 0
        let store = sessionStore
        networkQueue.async {
            store.isAudioEnabled = (audioByte != 0)
            let now = MirrorProtocol.currentTimestampMicroseconds()
            let keyframeReq = MirrorPacket(type: .requestKeyframe, pts: now, payload: Data()).serialize()
            let audioCtrl = MirrorPacket(type: .audioControl, pts: now, payload: Data([audioByte])).serialize()
            var combined = Data(capacity: keyframeReq.count + audioCtrl.count)
            combined.append(keyframeReq)
            combined.append(audioCtrl)

            // Broadcast to ALL currently connected TCP clients.
            for session in store.sessions.values {
                session.connection.send(content: combined, completion: .contentProcessed { _ in })
            }
        }
    }

    private func applyAudioToggleChange(_ enabled: Bool) {
        audioPlayer.setEnabled(enabled, listenerActive: shouldBeListening)

        if !enabled {
            audioPacketsPerSec = 0
        }

        let store = sessionStore
        networkQueue.async { [weak self] in
            store.isAudioEnabled = enabled
            if !enabled {
                store.audioPacketsInWindow = 0
                store.latestRxAudioPktsPerSec = 0
            }
            self?.broadcastAudioControlOnNetworkQueue()
        }

        if enabled {
            appendLog("iPhone Audio ON (Lossless stereo • mixWithOthers).")
        } else {
            appendLog("iPhone Audio OFF (Silent map mode • iPad music undisturbed).")
        }
    }

    /// Starts a 2-second timer on `networkQueue` that re-broadcasts `audioControl = [1]` to ALL connected clients
    /// whenever `isAudioEnabled == true` and `rxAudioPktsPerSec == 0`.
    private func startAudioControlRetryTimer() {
        let store = sessionStore
        let queue = networkQueue
        queue.async { [weak self] in
            store.audioControlRetryTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                guard self.sessionStore.isAudioEnabled,
                      self.sessionStore.latestRxAudioPktsPerSec == 0,
                      !self.sessionStore.sessions.isEmpty else {
                    return
                }
                self.broadcastAudioControlOnNetworkQueue()
            }
            store.audioControlRetryTimer = timer
            timer.resume()
        }
    }

    /// Sends current `audioControl` (`type = 6`) to ALL currently connected TCP clients.
    nonisolated private func broadcastAudioControlOnNetworkQueue() {
        let audioByte: UInt8 = sessionStore.isAudioEnabled ? 1 : 0
        let packet = MirrorPacket(
            type: .audioControl,
            pts: MirrorProtocol.currentTimestampMicroseconds(),
            payload: Data([audioByte])
        ).serialize()

        for session in sessionStore.sessions.values {
            session.connection.send(content: packet, completion: .contentProcessed { _ in })
        }
    }

    // MARK: - NWListener Management

    private func startListenerInstance() {
        guard shouldBeListening else { return }

        if let oldListener = listener {
            listener = nil
            isListenerHealthy = false
            networkQueue.async {
                oldListener.cancel()
            }
        }

        refreshLocalAddresses()
        let deviceName = UIDevice.current.name

        do {
            let newListener = try NWListener(using: MirrorProtocol.makeTCPParameters())
            newListener.service = NWListener.Service(name: deviceName, type: MirrorProtocol.bonjourServiceType)

            newListener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    self?.handleListenerState(state, for: newListener)
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                self?.acceptConnection(connection)
            }

            listener = newListener
            isListening = true
            statusText = "Starting..."
            appendLog("Advertising Bonjour '\(deviceName)' (\(MirrorProtocol.bonjourServiceType))...")
            newListener.start(queue: networkQueue)
        } catch {
            isListenerHealthy = false
            statusText = "Listener error: \(error.localizedDescription)"
            appendLog("Listener init error: \(error.localizedDescription)")
        }
    }

    private func handleListenerState(_ state: NWListener.State, for targetListener: NWListener) {
        guard listener === targetListener else { return }

        switch state {
        case .setup:
            statusText = "Setting up..."
        case .waiting(let error):
            isListenerHealthy = false
            statusText = "Waiting: \(error.localizedDescription)"
            appendLog("Listener waiting: \(error.localizedDescription)")
        case .ready:
            isListenerHealthy = true
            let port = targetListener.port?.rawValue
            listeningPort = port
            refreshLocalAddresses()
            if let port {
                statusText = "Listening on port \(port)"
                appendLog("Ready & advertising Bonjour on TCP port \(port)")
            } else {
                statusText = "Listening"
                appendLog("Ready & advertising Bonjour")
            }
        case .failed(let error):
            isListenerHealthy = false
            listeningPort = nil
            listener = nil
            networkQueue.async {
                targetListener.cancel()
            }

            if shouldBeListening {
                statusText = "Recovering listener..."
                appendLog("Listener interrupted (\(error.localizedDescription)); auto-recovering.")
                if UIApplication.shared.applicationState == .active {
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        guard let self, self.shouldBeListening, self.listener == nil else { return }
                        self.startListenerInstance()
                    }
                }
            } else {
                statusText = "Stopped"
            }
        case .cancelled:
            isListenerHealthy = false
            if !shouldBeListening {
                statusText = "Stopped"
            }
        @unknown default:
            break
        }
    }

    // MARK: - Client Connection & Packet Handling (exclusively on networkQueue)

    nonisolated private func acceptConnection(_ connection: NWConnection) {
        let session = ReceiverClientSession(connection: connection)
        sessionStore.sessions[session.id] = session

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.receiveNext(on: session)
                // Immediately broadcast audioControl to ALL connected clients (main app + BroadcastExtension).
                self.broadcastAudioControlOnNetworkQueue()
                let audioByte: UInt8 = self.sessionStore.isAudioEnabled ? 1 : 0

                Task { @MainActor in
                    self.updateConnectedClients(adding: session.endpointDescription)
                    self.appendLog("Client connected: \(session.endpointDescription) (broadcast audioControl=\(audioByte))")
                }
            case .failed(let error):
                Task { @MainActor in
                    self.appendLog("Client error (\(session.endpointDescription)): \(error.localizedDescription)")
                }
                self.closeSession(session)
            case .cancelled:
                self.closeSession(session)
            default:
                break
            }
        }

        connection.start(queue: networkQueue)
    }

    nonisolated private func receiveNext(on session: ReceiverClientSession) {
        session.connection.receive(minimumIncompleteLength: 1, maximumLength: 131072) { [weak self] data, _, isComplete, error in
            guard let self else { return }

            if let data, !data.isEmpty {
                do {
                    let packets = try session.parser.append(data)
                    for packet in packets {
                        self.handlePacket(packet, on: session)
                    }
                } catch {
                    Task { @MainActor in
                        self.appendLog("Protocol error from \(session.endpointDescription): \(error.localizedDescription)")
                    }
                    self.closeSession(session)
                    return
                }
            }

            if let error {
                Task { @MainActor in
                    self.appendLog("Receive error (\(session.endpointDescription)): \(error.localizedDescription)")
                }
                self.closeSession(session)
                return
            }

            if isComplete {
                Task { @MainActor in
                    self.appendLog("Client disconnected: \(session.endpointDescription)")
                }
                self.closeSession(session)
                return
            }

            self.receiveNext(on: session)
        }
    }

    nonisolated private func handlePacket(_ packet: MirrorPacket, on session: ReceiverClientSession) {
        switch packet.type {
        case .ping:
            let text = packet.utf8Payload ?? "<\(packet.payload.count) bytes>"
            let pong = MirrorPacket(type: .pong, pts: packet.pts, payload: packet.payload)
            let wireData = pong.serialize()

            session.connection.send(content: wireData, completion: .contentProcessed { [weak self] sendError in
                if let sendError {
                    Task { @MainActor in
                        self?.appendLog("Failed to send pong: \(sendError.localizedDescription)")
                    }
                }
            })

            if text.hasPrefix("AUD_DBG ") {
                let compactBadge = Self.formatCompactAudioDebug(from: text)
                Task { @MainActor in
                    self.receivedPacketCount += 1
                    if self.extensionAudioDebugText != compactBadge {
                        self.extensionAudioDebugText = compactBadge
                    }
                }
                if sessionStore.hasEnteredVideoMode {
                    reportStreamMetricsIfNeeded()
                }
            } else {
                Task { @MainActor in
                    self.receivedPacketCount += 1
                    if !self.isReceivingVideo {
                        self.appendLog("PING [\(session.endpointDescription)]: \"\(text)\" -> PONG sent")
                    }
                }
            }

        case .videoConfig:
            adoptVideoSessionIfNeeded(session)
            sessionStore.bytesInWindow += MirrorProtocol.headerSize + packet.payload.count
            sessionStore.packetsInWindow += 1

            if let meta = videoDecoder.handleVideoConfigPayload(packet.payload) {
                let resString = "\(meta.visualWidth)×\(meta.visualHeight)"
                let orientation = meta.orientation
                Task { @MainActor in
                    if self.videoOrientation != orientation {
                        self.videoOrientation = orientation
                    }
                    if self.videoResolutionText != resString {
                        self.videoResolutionText = resString
                        self.appendLog("Video config: \(resString) (orientation=\(orientation))")
                    }
                }
            }

        case .videoFrame:
            adoptVideoSessionIfNeeded(session)
            let wireBytes = MirrorProtocol.headerSize + packet.payload.count
            sessionStore.bytesInWindow += wireBytes
            sessionStore.packetsInWindow += 1

            let enqueued = videoDecoder.handleVideoFrame(avccPayload: packet.payload, ptsMicros: packet.pts)
            if enqueued {
                sessionStore.framesInWindow += 1
                if !sessionStore.hasEnteredVideoMode {
                    sessionStore.hasEnteredVideoMode = true
                    sessionStore.windowStartUptimeNs = DispatchTime.now().uptimeNanoseconds
                    Task { @MainActor in
                        self.enterFullScreenVideoUI()
                    }
                }
            }

            reportStreamMetricsIfNeeded()

        case .audioConfig:
            sessionStore.bytesInWindow += MirrorProtocol.headerSize + packet.payload.count
            sessionStore.packetsInWindow += 1
            if let config = audioPlayer.handleAudioConfigPayload(packet.payload) {
                let previousRate = sessionStore.activeAudioSampleRate
                sessionStore.activeAudioSampleRate = config.sampleRate
                if previousRate != config.sampleRate {
                    Task { @MainActor in
                        self.audioSampleRate = config.sampleRate
                        self.appendLog("Audio config: \(config.sampleRate) Hz • \(config.channels)ch • \(config.bitsPerChannel)-bit PCM")
                    }
                }
            }

        case .audioPCM:
            sessionStore.bytesInWindow += MirrorProtocol.headerSize + packet.payload.count
            sessionStore.packetsInWindow += 1
            sessionStore.audioPacketsInWindow += 1

            if sessionStore.isAudioEnabled {
                audioPlayer.handleAudioPCMPayload(packet.payload)
            }
            reportStreamMetricsIfNeeded()

        default:
            Task { @MainActor in
                self.receivedPacketCount += 1
                self.appendLog("RX \(packet.type) (\(packet.payload.count)B) from \(session.endpointDescription)")
            }
        }
    }

    nonisolated private static func formatCompactAudioDebug(from rawPing: String) -> String {
        let body = rawPing.dropFirst("AUD_DBG ".count)
        let parts = body.split(separator: " ").compactMap { token -> String? in
            if token == "fmt=-" { return nil }
            return token.replacingOccurrences(of: "=", with: ":")
        }
        guard !parts.isEmpty else { return "" }
        return "[\(parts.joined(separator: " "))]"
    }

    nonisolated private func adoptVideoSessionIfNeeded(_ session: ReceiverClientSession) {
        if sessionStore.activeVideoSessionID != session.id {
            if sessionStore.activeVideoSessionID != nil {
                videoDecoder.resetParserState()
                sessionStore.resetStreamMetrics()
                audioPlayer.flushAndResync()
            }
            sessionStore.activeVideoSessionID = session.id
            broadcastAudioControlOnNetworkQueue()
        }
    }

    nonisolated private func reportStreamMetricsIfNeeded() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let elapsedNs = nowNs &- sessionStore.windowStartUptimeNs
        guard elapsedNs >= 500_000_000 else { return } // 2 Hz HUD refresh

        let elapsedSec = Double(elapsedNs) / 1_000_000_000.0
        let fps = Double(sessionStore.framesInWindow) / elapsedSec
        let mbps = (Double(sessionStore.bytesInWindow) * 8.0) / (elapsedSec * 1_000_000.0)
        let audioRatePerSec = Double(sessionStore.audioPacketsInWindow) / elapsedSec
        let roundedAudioRate = Int(audioRatePerSec.rounded())
        let packetDelta = sessionStore.packetsInWindow
        let sampleRate = sessionStore.activeAudioSampleRate

        sessionStore.latestRxAudioPktsPerSec = roundedAudioRate
        sessionStore.framesInWindow = 0
        sessionStore.bytesInWindow = 0
        sessionStore.packetsInWindow = 0
        sessionStore.audioPacketsInWindow = 0
        sessionStore.windowStartUptimeNs = nowNs

        Task { @MainActor in
            self.receivedPacketCount += packetDelta
            self.videoFPS = fps
            self.videoBitrateMbps = mbps
            self.audioPacketsPerSec = audioRatePerSec
            if sampleRate > 0 && self.audioSampleRate != sampleRate {
                self.audioSampleRate = sampleRate
            }
        }
    }

    nonisolated private func closeSession(_ session: ReceiverClientSession) {
        let existed = sessionStore.sessions.removeValue(forKey: session.id) != nil
        let wasActiveVideo = (sessionStore.activeVideoSessionID == session.id)
        if wasActiveVideo {
            sessionStore.activeVideoSessionID = nil
            sessionStore.resetStreamMetrics()
            videoDecoder.resetParserState()
        }

        session.connection.cancel()

        if existed || wasActiveVideo {
            Task { @MainActor in
                if existed {
                    self.updateConnectedClients(removing: session.endpointDescription)
                }
                if self.connectedClients.isEmpty {
                    self.extensionAudioDebugText = ""
                }
                if wasActiveVideo {
                    let keepAudioReady = self.shouldBeListening && self.isAudioEnabled
                    self.endFullScreenVideoUI(
                        logMessage: "Stream disconnected (\(session.endpointDescription)). Waiting for reconnect...",
                        keepAudioSession: keepAudioReady
                    )
                }
            }
        }
    }

    private func enterFullScreenVideoUI() {
        UIApplication.shared.isIdleTimerDisabled = true
        audioPlayer.setEnabled(isAudioEnabled, listenerActive: true)
        if !isReceivingVideo {
            isHUDVisible = false
            isReceivingVideo = true
            appendLog("Receiving stream — entered full-screen view.")
        }
    }

    private func endFullScreenVideoUI(logMessage: String?, keepAudioSession: Bool) {
        let wasReceiving = isReceivingVideo
        isReceivingVideo = false
        isHUDVisible = false
        videoFPS = 0
        videoBitrateMbps = 0
        videoResolutionText = "--"
        videoOrientation = 1
        audioSampleRate = 0
        audioPacketsPerSec = 0
        videoDecoder.flushAndReset()
        audioPlayer.resetForStreamEnd(keepSessionIfEnabledAndListening: keepAudioSession)
        UIApplication.shared.isIdleTimerDisabled = shouldBeListening

        if wasReceiving, let logMessage {
            appendLog(logMessage)
        }
    }

    private func updateConnectedClients(adding endpoint: String) {
        connectedClients.append(endpoint)
    }

    private func updateConnectedClients(removing endpoint: String) {
        if let index = connectedClients.firstIndex(of: endpoint) {
            connectedClients.remove(at: index)
        }
    }

    private func appendLog(_ message: String) {
        logs.insert(LogEntry(message: message), at: 0)
        if logs.count > 200 {
            logs.removeLast(logs.count - 200)
        }
    }
}
