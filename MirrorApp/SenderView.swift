import SwiftUI

struct SenderView: View {
    @ObservedObject var manager: SenderManager

    @State private var showDiagnostics = false
    @State private var manualHost = ""
    @State private var manualPort = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                primaryBroadcastCard
                diagnosticsDisclosure
            }
            .padding()
        }
        .onChange(of: showDiagnostics) { expanded in
            if expanded {
                manager.startBrowsing()
            } else {
                manager.disconnect()
                manager.stopBrowsing()
            }
        }
    }

    private var primaryBroadcastCard: some View {
        VStack(spacing: 18) {
            BroadcastPickerRepresentable()
                .frame(width: 72, height: 72)
                .background(Color.accentColor.opacity(0.16), in: Circle())

            VStack(spacing: 6) {
                Text("Start Screen Mirroring")
                    .font(.title3.bold())
                Text("Tap above and choose MirrorApp to mirror your iPhone screen and optional stereo audio to your iPad.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, 20)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 16))
    }

    private var diagnosticsDisclosure: some View {
        DisclosureGroup("Diagnostics", isExpanded: $showDiagnostics) {
            VStack(spacing: 14) {
                discoveredReceiversSection
                Divider()
                manualConnectSection
                Divider()
                connectionAndPingSection
                Divider()
                logSection
            }
            .padding(.top, 10)
        }
        .font(.subheadline.bold())
        .padding()
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    private var discoveredReceiversSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Discovered Receivers")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    Text(manager.browserStatusText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh") {
                    manager.startBrowsing()
                }
                .font(.caption)
                .buttonStyle(.bordered)
            }

            if manager.discoveredReceivers.isEmpty {
                Text("No Receivers found yet. Start Receiver mode on iPad.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ForEach(manager.discoveredReceivers) { receiver in
                    Button {
                        manager.connect(to: receiver)
                    } label: {
                        HStack {
                            Image(systemName: "ipad.landscape")
                            Text(receiver.name)
                                .font(.callout.weight(.medium))
                            Spacer()
                            if manager.connectedTargetName == receiver.name && manager.isConnected {
                                Text("Connected")
                                    .font(.caption.bold())
                                    .foregroundStyle(.green)
                            } else {
                                Text("Connect")
                                    .font(.caption)
                                    .foregroundStyle(.tint)
                            }
                        }
                        .padding(10)
                        .background(.background, in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var manualConnectSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Manual TCP Fallback")
                .font(.caption.bold())
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                TextField("iPad IP (e.g. 192.168.1.42)", text: $manualHost)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.decimalPad)
                    .autocorrectionDisabled()

                TextField("Port", text: $manualPort)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numberPad)
                    .frame(width: 84)

                Button("Connect") {
                    manager.connectManually(host: manualHost, portString: manualPort)
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var connectionAndPingSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Circle()
                    .fill(manager.isConnected ? Color.green : Color.gray)
                    .frame(width: 10, height: 10)
                Text(manager.connectionStatusText)
                    .font(.subheadline.bold())
                    .lineLimit(1)
                Spacer()
                if manager.isConnected {
                    Button("Disconnect") {
                        manager.disconnect()
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                    .tint(.red)
                }
            }

            if manager.isConnected {
                HStack(spacing: 12) {
                    Button("Send Ping") {
                        manager.sendPing()
                    }
                    .buttonStyle(.borderedProminent)

                    Toggle("Auto-Ping (1s)", isOn: $manager.isAutoPingEnabled)
                        .font(.subheadline)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Last RTT")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if let rtt = manager.lastLatencyMs {
                            Text(String(format: "%.2f ms", rtt))
                                .font(.title3.monospacedDigit().bold())
                                .foregroundStyle(.green)
                        } else {
                            Text("-- ms")
                                .font(.title3.monospacedDigit().bold())
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 2) {
                        Text("Sent / Pong")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text("\(manager.pingsSent) / \(manager.pongsReceived)")
                            .font(.headline.monospacedDigit())
                    }
                }
            }
        }
    }

    private var logSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Sender Log")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear") {
                    manager.clearLogs()
                }
                .font(.caption)
            }

            if manager.logs.isEmpty {
                Text("No log entries yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
    }
}
