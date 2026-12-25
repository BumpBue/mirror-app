import SwiftUI

struct ReceiverView: View {
    @ObservedObject var manager: ReceiverManager

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                statusCard
                networkInfoCard
                clientsAndStatsCard
                logCard
            }
            .padding()
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Circle()
                    .fill(manager.isListening ? Color.green : Color.gray)
                    .frame(width: 12, height: 12)
                Text(manager.statusText)
                    .font(.headline)
                Spacer()
                Button(manager.isListening ? "Stop" : "Start Listening") {
                    manager.toggleListening()
                }
                .buttonStyle(.borderedProminent)
                .tint(manager.isListening ? .red : .blue)
            }

            if manager.isListening {
                Text("Screen wake-lock active • Advertising \(MirrorProtocol.bonjourServiceType)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    private var networkInfoCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Local IPv4 & Port")
                    .font(.subheadline.bold())
                Spacer()
                Button("Refresh IPs") {
                    manager.refreshLocalAddresses()
                }
                .font(.caption)
            }

            if manager.localAddresses.isEmpty {
                Text("No active Wi-Fi / Hotspot IPv4 address found")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(manager.localAddresses) { item in
                    HStack {
                        Text(item.interfaceName)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .frame(width: 72, alignment: .leading)
                        Text(item.address)
                            .font(.callout.monospaced().bold())
                            .textSelection(.enabled)
                        Spacer()
                        if let port = manager.listeningPort {
                            Text(":\(String(port))")
                                .font(.callout.monospaced().bold())
                                .foregroundStyle(.tint)
                        }
                    }
                }
            }
        }
        .padding()
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    private var clientsAndStatsCard: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Connected Clients")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if manager.connectedClients.isEmpty {
                    Text("None")
                        .font(.subheadline.bold())
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(manager.connectedClients, id: \.self) { client in
                        Text(client)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            VStack(alignment: .trailing, spacing: 4) {
                Text("Packets RX")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("\(manager.receivedPacketCount)")
                    .font(.title2.monospacedDigit().bold())
            }
        }
        .padding()
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    private var logCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Received Log")
                    .font(.subheadline.bold())
                Spacer()
                Button("Clear") {
                    manager.clearLogs()
                }
                .font(.caption)
            }

            if manager.logs.isEmpty {
                Text("Waiting for incoming Ping / Heartbeat packets...")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(manager.logs) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            Text(entry.timestamp)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                            Text(entry.message)
                                .font(.caption.monospaced())
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
        .padding()
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }
}
