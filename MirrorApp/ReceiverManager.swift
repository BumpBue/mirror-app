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

    // Rolling throughput & frame counters (exclusively mutated on networkQueue)
    var framesInWindow = 0
    var bytesInWindow = 0
    var packetsInWindow = 0
    var windowStartUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds

    func resetVideoMetrics() {
        hasEnteredVideoMode = false
        framesInWindow = 0
        bytesInWindow = 0
        packetsInWindow = 0
        windowStartUptimeNs = DispatchTime.now().uptimeNanoseconds
    }
}

@MainActor
final class ReceiverManager: ObservableObject {
    @Published private(set) var isListening = false
    @Published private(set) var statusText = "Stopped"
    @Published private(set) var listeningPort: UInt16?
    @Published private(set) var localAddresses: [LocalIPAddress] = []
    @Published private(set) var connectedClients: [String] = []
    @Published private(set) var receivedPacketCount = 0
    @Published private(set) var logs: [LogEntry] = []

    // Phase 3 Video Streaming State
    @Published private(set) var isReceivingVideo = false
    @Published var isHUDVisible = false
    @Published private(set) var videoOrientation: UInt8 = 1
    @Published private(set) var videoResolutionText = "--"
    @Published private(set) var videoFPS: Double = 0
    @Published private(set) var videoBitrateMbps: Double = 0

    let videoDecoder = VideoStreamDecoder()

    private let networkQueue = DispatchQueue(label: "com.localmirror.receiver.network", qos: .userInteractive)
    private let sessionStore = ReceiverSessionStore()
    private var listener: NWListener?

    init() {
        refreshLocalAddresses()
    }

    func refreshLocalAddresses() {
        localAddresses = NetworkUtils.localIPv4Addresses()
    }

    func toggleListening() {
        if isListening {
            stopListening()
        } else {
            startListening()
        }
    }

    func startListening() {
        guard !isListening else { return }
        refreshLocalAddresses()

        let deviceName = UIDevice.current.name
        do {
            let newListener = try NWListener(using: MirrorProtocol.makeTCPParameters())
            newListener.service = NWListener.Service(name: deviceName, type: MirrorProtocol.bonjourServiceType)

            newListener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    self?.handleListenerState(state)
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                self?.acceptConnection(connection)
            }

            listener = newListener
            isListening = true
            statusText = "Starting..."
            UIApplication.shared.isIdleTimerDisabled = true
            appendLog("Starting Bonjour listener '\(deviceName)' (\(MirrorProtocol.bonjourServiceType))...")
            newListener.start(queue: networkQueue)
        } catch {
            statusText = "Failed: \(error.localizedDescription)"
            appendLog("Listener init error: \(error.localizedDescription)")
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    func stopListening() {
        guard isListening || listener != nil else { return }

        let activeListener = listener
        listener = nil
        isListening = false
        listeningPort = nil
        statusText = "Stopped"
        connectedClients = []
        endFullScreenVideoUI(logMessage: nil)
        UIApplication.shared.isIdleTimerDisabled = false

        let store = sessionStore
        let decoder = videoDecoder
        networkQueue.async {
            activeListener?.cancel()
            let allSessions = store.sessions.values
            store.sessions.removeAll()
            store.activeVideoSessionID = nil
            store.resetVideoMetrics()
            decoder.resetParserState()
            for session in allSessions {
                session.connection.cancel()
            }
        }

        appendLog("Listener stopped.")
    }

    /// Disconnects the currently streaming video client and returns to the Receiver waiting screen.
    func disconnectActiveVideoStream() {
        endFullScreenVideoUI(logMessage: "Disconnected active video stream.")

        let store = sessionStore
        let decoder = videoDecoder
        networkQueue.async { [weak self] in
            decoder.resetParserState()
            store.resetVideoMetrics()
            guard let videoID = store.activeVideoSessionID else { return }
            store.activeVideoSessionID = nil
            if let session = store.sessions[videoID] {
                self?.closeSession(session)
            }
        }
    }

    func clearLogs() {
        logs.removeAll()
        receivedPacketCount = 0
    }

    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .setup:
            statusText = "Setting up..."
        case .waiting(let error):
            statusText = "Waiting: \(error.localizedDescription)"
            appendLog("Listener waiting: \(error.localizedDescription)")
        case .ready:
            let port = listener?.port?.rawValue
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
            statusText = "Failed: \(error.localizedDescription)"
            appendLog("Listener failed: \(error.localizedDescription)")
            stopListening()
        case .cancelled:
            statusText = "Stopped"
        @unknown default:
            break
        }
    }

    nonisolated private func acceptConnection(_ connection: NWConnection) {
        let session = ReceiverClientSession(connection: connection)
        sessionStore.sessions[session.id] = session

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                Task { @MainActor in
                    self.updateConnectedClients(adding: session.endpointDescription)
                    self.appendLog("Client connected: \(session.endpointDescription)")
                }
                self.receiveNext(on: session)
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

            Task { @MainActor in
                self.receivedPacketCount += 1
                if !self.isReceivingVideo {
                    self.appendLog("PING [\(session.endpointDescription)]: \"\(text)\" -> PONG sent")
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

            reportVideoMetricsIfNeeded()

        default:
            Task { @MainActor in
                self.receivedPacketCount += 1
                self.appendLog("RX \(packet.type) (\(packet.payload.count)B) from \(session.endpointDescription)")
            }
        }
    }

    nonisolated private func adoptVideoSessionIfNeeded(_ session: ReceiverClientSession) {
        if sessionStore.activeVideoSessionID != session.id {
            if sessionStore.activeVideoSessionID != nil {
                videoDecoder.resetParserState()
                sessionStore.resetVideoMetrics()
            }
            sessionStore.activeVideoSessionID = session.id
        }
    }

    nonisolated private func reportVideoMetricsIfNeeded() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let elapsedNs = nowNs &- sessionStore.windowStartUptimeNs
        guard elapsedNs >= 500_000_000 else { return } // 2 Hz HUD refresh

        let elapsedSec = Double(elapsedNs) / 1_000_000_000.0
        let fps = Double(sessionStore.framesInWindow) / elapsedSec
        let mbps = (Double(sessionStore.bytesInWindow) * 8.0) / (elapsedSec * 1_000_000.0)
        let packetDelta = sessionStore.packetsInWindow

        sessionStore.framesInWindow = 0
        sessionStore.bytesInWindow = 0
        sessionStore.packetsInWindow = 0
        sessionStore.windowStartUptimeNs = nowNs

        Task { @MainActor in
            self.receivedPacketCount += packetDelta
            self.videoFPS = fps
            self.videoBitrateMbps = mbps
        }
    }

    nonisolated private func closeSession(_ session: ReceiverClientSession) {
        let existed = sessionStore.sessions.removeValue(forKey: session.id) != nil
        let wasActiveVideo = (sessionStore.activeVideoSessionID == session.id)
        if wasActiveVideo {
            sessionStore.activeVideoSessionID = nil
            sessionStore.resetVideoMetrics()
            videoDecoder.resetParserState()
        }

        session.connection.cancel()

        if existed || wasActiveVideo {
            Task { @MainActor in
                if existed {
                    self.updateConnectedClients(removing: session.endpointDescription)
                }
                if wasActiveVideo {
                    self.endFullScreenVideoUI(logMessage: "Broadcast ended (\(session.endpointDescription)).")
                }
            }
        }
    }

    private func enterFullScreenVideoUI() {
        UIApplication.shared.isIdleTimerDisabled = true
        if !isReceivingVideo {
            isHUDVisible = false
            isReceivingVideo = true
            appendLog("Receiving H.264 stream — entered full-screen view.")
        }
    }

    private func endFullScreenVideoUI(logMessage: String?) {
        let wasReceiving = isReceivingVideo
        isReceivingVideo = false
        isHUDVisible = false
        videoFPS = 0
        videoBitrateMbps = 0
        videoResolutionText = "--"
        videoOrientation = 1
        videoDecoder.flushAndReset()
        UIApplication.shared.isIdleTimerDisabled = isListening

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
