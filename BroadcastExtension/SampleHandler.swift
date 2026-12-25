import Foundation
import Network
import ReplayKit

final class SampleHandler: RPBroadcastSampleHandler {
    private let networkQueue = DispatchQueue(label: "com.localmirror.broadcast.network", qos: .userInitiated)
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var heartbeatTimer: DispatchSourceTimer?
    private var parser = MirrorPacketParser()
    private var heartbeatSequence = 0
    private var isActive = false

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        networkQueue.async { [weak self] in
            self?.startDiscoveryAndHeartbeat()
        }
    }

    override func broadcastPaused() {
        // Phase 2: no-op.
    }

    override func broadcastResumed() {
        // Phase 2: no-op.
    }

    override func broadcastFinished() {
        networkQueue.sync {
            self.teardownAll()
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        // Phase 2: ignore video/audio frames (Phase 3 will add VideoToolbox).
    }

    // MARK: - Private (called exclusively on networkQueue)

    private func startDiscoveryAndHeartbeat() {
        teardownAll()
        isActive = true

        let descriptor = NWBrowser.Descriptor.bonjour(type: MirrorProtocol.bonjourServiceType, domain: nil)
        let newBrowser = NWBrowser(for: descriptor, using: MirrorProtocol.makeTCPParameters())

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.isActive else { return }
            guard self.connection == nil, let first = results.first else { return }
            self.connect(to: first.endpoint)
        }

        browser = newBrowser
        newBrowser.start(queue: networkQueue)
    }

    private func connect(to endpoint: NWEndpoint) {
        let newConnection = NWConnection(to: endpoint, using: MirrorProtocol.makeTCPParameters())
        connection = newConnection
        parser.reset()
        heartbeatSequence = 0

        newConnection.stateUpdateHandler = { [weak self] state in
            guard let self, self.connection === newConnection else { return }

            switch state {
            case .ready:
                self.startHeartbeatTimer(on: newConnection)
                self.receiveNext(on: newConnection)
            case .failed, .cancelled:
                self.stopHeartbeatTimer()
                if self.connection === newConnection {
                    self.connection = nil
                }
            default:
                break
            }
        }

        newConnection.start(queue: networkQueue)
    }

    private func startHeartbeatTimer(on targetConnection: NWConnection) {
        stopHeartbeatTimer()

        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        timer.schedule(deadline: .now(), repeating: 1.0)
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

            if isComplete || error != nil {
                self.stopHeartbeatTimer()
                targetConnection.cancel()
                if self.connection === targetConnection {
                    self.connection = nil
                }
                return
            }

            self.receiveNext(on: targetConnection)
        }
    }

    private func teardownAll() {
        isActive = false
        stopHeartbeatTimer()

        browser?.cancel()
        browser = nil

        connection?.cancel()
        connection = nil

        parser.reset()
    }
}
