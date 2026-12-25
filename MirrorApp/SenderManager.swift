import Foundation
import Network

struct DiscoveredReceiver: Identifiable, Hashable {
    let id: String
    let name: String
    let endpoint: NWEndpoint

    static func == (lhs: DiscoveredReceiver, rhs: DiscoveredReceiver) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

private final class SenderParserBox {
    var parser = MirrorPacketParser()
}

@MainActor
final class SenderManager: ObservableObject {
    @Published private(set) var discoveredReceivers: [DiscoveredReceiver] = []
    @Published private(set) var browserStatusText = "Idle"
    @Published private(set) var connectionStatusText = "Disconnected"
    @Published private(set) var isConnected = false
    @Published private(set) var connectedTargetName: String?
    @Published private(set) var lastLatencyMs: Double?
    @Published private(set) var pingsSent = 0
    @Published private(set) var pongsReceived = 0
    @Published private(set) var logs: [LogEntry] = []

    @Published var isAutoPingEnabled = false {
        didSet {
            updateAutoPingTimer()
        }
    }

    private let networkQueue = DispatchQueue(label: "com.localmirror.sender.network", qos: .userInitiated)
    private let parserBox = SenderParserBox()
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var pingSequence = 0
    private var autoPingTimer: Timer?

    func startBrowsing() {
        stopBrowsing()

        let descriptor = NWBrowser.Descriptor.bonjour(type: MirrorProtocol.bonjourServiceType, domain: nil)
        let newBrowser = NWBrowser(for: descriptor, using: MirrorProtocol.makeTCPParameters())

        newBrowser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                self?.handleBrowserState(state)
            }
        }

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            let receivers: [DiscoveredReceiver] = results.compactMap { result in
                switch result.endpoint {
                case .service(let name, let type, let domain, _):
                    return DiscoveredReceiver(
                        id: "\(name).\(type).\(domain)",
                        name: name,
                        endpoint: result.endpoint
                    )
                default:
                    return DiscoveredReceiver(
                        id: "\(result.endpoint)",
                        name: "\(result.endpoint)",
                        endpoint: result.endpoint
                    )
                }
            }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

            Task { @MainActor [weak self] in
                self?.discoveredReceivers = receivers
            }
        }

        browser = newBrowser
        browserStatusText = "Browsing..."
        newBrowser.start(queue: networkQueue)
        appendLog("Started Bonjour browser for \(MirrorProtocol.bonjourServiceType)")
    }

    func stopBrowsing() {
        let activeBrowser = browser
        browser = nil
        discoveredReceivers = []
        browserStatusText = "Stopped"
        networkQueue.async {
            activeBrowser?.cancel()
        }
    }

    func connect(to receiver: DiscoveredReceiver) {
        connect(to: receiver.endpoint, displayName: receiver.name)
    }

    func connectManually(host: String, portString: String) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = portString.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedHost.isEmpty else {
            appendLog("Manual connect error: IP/host is empty.")
            return
        }
        guard let portNum = UInt16(trimmedPort), let nwPort = NWEndpoint.Port(rawValue: portNum) else {
            appendLog("Manual connect error: Invalid port '\(trimmedPort)'.")
            return
        }

        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(trimmedHost), port: nwPort)
        connect(to: endpoint, displayName: "\(trimmedHost):\(portNum)")
    }

    private func connect(to endpoint: NWEndpoint, displayName: String) {
        disconnect()

        let newConnection = NWConnection(to: endpoint, using: MirrorProtocol.makeTCPParameters())
        connection = newConnection
        connectedTargetName = displayName
        connectionStatusText = "Connecting to \(displayName)..."
        lastLatencyMs = nil
        pingsSent = 0
        pongsReceived = 0
        pingSequence = 0

        let box = parserBox
        networkQueue.async {
            box.parser.reset()
        }

        newConnection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                self?.handleConnectionState(state, for: newConnection, displayName: displayName)
            }
        }

        appendLog("Connecting to \(displayName)...")
        newConnection.start(queue: networkQueue)
    }

    func disconnect() {
        isAutoPingEnabled = false
        updateAutoPingTimer()

        let activeConnection = connection
        connection = nil
        isConnected = false
        connectedTargetName = nil
        connectionStatusText = "Disconnected"

        if let activeConnection {
            networkQueue.async {
                activeConnection.cancel()
            }
        }
    }

    func sendPing() {
        guard isConnected, let activeConnection = connection else { return }

        pingSequence += 1
        let seq = pingSequence
        let nowMicros = MirrorProtocol.currentTimestampMicroseconds()
        let payloadText = "APP_PING #\(seq)"
        let packet = MirrorPacket(type: .ping, pts: nowMicros, payload: Data(payloadText.utf8))
        let wireData = packet.serialize()

        pingsSent += 1

        activeConnection.send(content: wireData, completion: .contentProcessed { [weak self] error in
            if let error {
                Task { @MainActor [weak self] in
                    self?.appendLog("Send ping error: \(error.localizedDescription)")
                }
            }
        })
    }

    func clearLogs() {
        logs.removeAll()
    }

    private func handleBrowserState(_ state: NWBrowser.State) {
        switch state {
        case .setup:
            browserStatusText = "Setting up..."
        case .ready:
            browserStatusText = "Browsing \(MirrorProtocol.bonjourServiceType)"
        case .failed(let error):
            browserStatusText = "Browser failed: \(error.localizedDescription)"
            appendLog("Browser failed: \(error.localizedDescription)")
        case .waiting(let error):
            browserStatusText = "Waiting: \(error.localizedDescription)"
            appendLog("Browser waiting: \(error.localizedDescription)")
        case .cancelled:
            browserStatusText = "Stopped"
        @unknown default:
            break
        }
    }

    private func handleConnectionState(_ state: NWConnection.State, for targetConnection: NWConnection, displayName: String) {
        guard connection === targetConnection else { return }

        switch state {
        case .preparing:
            connectionStatusText = "Connecting to \(displayName)..."
        case .waiting(let error):
            connectionStatusText = "Waiting: \(error.localizedDescription)"
            appendLog("Connection waiting: \(error.localizedDescription)")
        case .ready:
            isConnected = true
            connectionStatusText = "Connected to \(displayName)"
            appendLog("Connected to \(displayName)")
            updateAutoPingTimer()
            networkQueue.async { [weak self] in
                self?.receiveNext(on: targetConnection)
            }
        case .failed(let error):
            appendLog("Connection failed: \(error.localizedDescription)")
            disconnect()
            connectionStatusText = "Failed: \(error.localizedDescription)"
        case .cancelled:
            isConnected = false
            updateAutoPingTimer()
            connectionStatusText = "Disconnected"
        default:
            break
        }
    }

    nonisolated private func receiveNext(on targetConnection: NWConnection) {
        targetConnection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }

            if let data, !data.isEmpty {
                do {
                    let packets = try self.parserBox.parser.append(data)
                    let nowMicros = MirrorProtocol.currentTimestampMicroseconds()
                    for packet in packets {
                        self.handleIncomingPacket(packet, receivedAtMicros: nowMicros)
                    }
                } catch {
                    Task { @MainActor in
                        self.appendLog("Protocol parse error: \(error.localizedDescription)")
                        self.disconnect()
                    }
                    return
                }
            }

            if let error {
                Task { @MainActor in
                    if self.connection === targetConnection {
                        self.appendLog("Receive error: \(error.localizedDescription)")
                        self.disconnect()
                    }
                }
                return
            }

            if isComplete {
                Task { @MainActor in
                    if self.connection === targetConnection {
                        self.appendLog("Receiver closed the connection.")
                        self.disconnect()
                    }
                }
                return
            }

            self.receiveNext(on: targetConnection)
        }
    }

    nonisolated private func handleIncomingPacket(_ packet: MirrorPacket, receivedAtMicros: Int64) {
        switch packet.type {
        case .pong:
            let rttMs = Double(receivedAtMicros - packet.pts) / 1000.0
            let text = packet.utf8Payload ?? "<\(packet.payload.count)B>"
            Task { @MainActor in
                self.pongsReceived += 1
                self.lastLatencyMs = rttMs
                self.appendLog(String(format: "PONG \"%@\" — %.2f ms", text, rttMs))
            }
        default:
            Task { @MainActor in
                self.appendLog("RX \(packet.type) (\(packet.payload.count)B)")
            }
        }
    }

    private func updateAutoPingTimer() {
        autoPingTimer?.invalidate()
        autoPingTimer = nil

        guard isAutoPingEnabled, isConnected else { return }
        autoPingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sendPing()
            }
        }
    }

    private func appendLog(_ message: String) {
        logs.insert(LogEntry(message: message), at: 0)
        if logs.count > 200 {
            logs.removeLast(logs.count - 200)
        }
    }
}
