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

    private let networkQueue = DispatchQueue(label: "com.localmirror.receiver.network", qos: .userInitiated)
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
        UIApplication.shared.isIdleTimerDisabled = false

        let store = sessionStore
        networkQueue.async {
            activeListener?.cancel()
            let allSessions = store.sessions.values
            store.sessions.removeAll()
            for session in allSessions {
                session.connection.cancel()
            }
        }

        appendLog("Listener stopped.")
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
        session.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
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
                self.appendLog("PING [\(session.endpointDescription)]: \"\(text)\" -> PONG sent")
            }

        default:
            Task { @MainActor in
                self.receivedPacketCount += 1
                self.appendLog("RX \(packet.type) (\(packet.payload.count)B) from \(session.endpointDescription)")
            }
        }
    }

    nonisolated private func closeSession(_ session: ReceiverClientSession) {
        let existed = sessionStore.sessions.removeValue(forKey: session.id) != nil
        session.connection.cancel()
        if existed {
            Task { @MainActor in
                self.updateConnectedClients(removing: session.endpointDescription)
            }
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
