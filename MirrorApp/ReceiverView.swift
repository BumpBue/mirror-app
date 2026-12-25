import SwiftUI

struct ReceiverView: View {
    @ObservedObject var manager: ReceiverManager
    @State private var showConnectionDetails = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                statusCard
                audioPreferenceCard
                connectionDetailsDisclosure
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
                Text("Screen wake-lock active • Ready for iPhone broadcast")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    private var audioPreferenceCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $manager.isAudioEnabled) {
                HStack(spacing: 10) {
                    Image(systemName: manager.isAudioEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.title3)
                        .foregroundStyle(manager.isAudioEnabled ? Color.green : Color.secondary)
                        .frame(width: 28)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("iPhone Audio")
                            .font(.subheadline.bold())
                        Text(
                            manager.isAudioEnabled
                                ? "ON: Streams lossless stereo iPhone audio (mixes cleanly with iPad music)."
                                : "OFF: Silent mode — iPad background music plays untouched."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding()
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    private var connectionDetailsDisclosure: some View {
        DisclosureGroup("Connection Details", isExpanded: $showConnectionDetails) {
            VStack(spacing: 12) {
                networkInfoSection
                Divider()
                clientsAndStatsSection
                Divider()
                logSection
            }
            .padding(.top, 10)
        }
        .font(.subheadline.bold())
        .padding()
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    private var networkInfoSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Local IPv4 & Port")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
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
    }

    private var clientsAndStatsSection: some View {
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
                    .font(.title3.monospacedDigit().bold())
            }
        }
    }

    private var logSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Debug Log")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear") {
                    manager.clearLogs()
                }
                .font(.caption)
            }

            if manager.logs.isEmpty {
                Text("No events logged yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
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

/// Pure black full-screen H.264 + optional stereo audio receiver stage with auto-hiding car HUD.
struct FullScreenVideoReceiverView: View {
    @ObservedObject var manager: ReceiverManager

    @State private var showStats = false
    @State private var hudAutoHideTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            VideoDecoderView(
                decoder: manager.videoDecoder,
                layerRevision: manager.displayLayerRevision,
                orientation: manager.videoOrientation,
                flip180: manager.isFlipped180,
                isAspectFill: manager.isAspectFill
            )
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture {
                toggleHUD()
            }

            if manager.isHUDVisible {
                VStack {
                    topHUDBar
                    Spacer()
                    bottomCarControlsDock
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .transition(.opacity)
            }
        }
        .statusBarHidden(!manager.isHUDVisible)
        .persistentSystemOverlays(manager.isHUDVisible ? .automatic : .hidden)
        .onChange(of: manager.isHUDVisible) { visible in
            if visible {
                scheduleHUDAutoHide()
            } else {
                cancelHUDAutoHide()
            }
        }
        .onDisappear {
            cancelHUDAutoHide()
        }
    }

    private var topHUDBar: some View {
        HStack(spacing: 12) {
            Button {
                cancelHUDAutoHide()
                manager.disconnectActiveVideoStream()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left")
                    Text("Disconnect")
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .background(Color.red.opacity(0.9), in: Capsule())
                .foregroundStyle(.white)
            }

            Spacer()

            if showStats {
                HStack(spacing: 14) {
                    hudStat(title: "RES", value: manager.videoResolutionText)
                    hudDivider
                    hudStat(title: "FPS", value: String(format: "%.0f", manager.videoFPS))
                    hudDivider
                    hudStat(title: "BITRATE", value: String(format: "%.2f Mbps", manager.videoBitrateMbps))
                    hudDivider
                    hudStat(title: "AUD", value: manager.audioHUDValueText)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(.ultraThinMaterial, in: Capsule())
                .environment(\.colorScheme, .dark)
                .transition(.opacity)
            }

            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    showStats.toggle()
                }
                scheduleHUDAutoHide()
            } label: {
                Image(systemName: "chart.bar.xaxis")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 40, height: 40)
                    .background(
                        showStats ? AnyShapeStyle(Color.blue.opacity(0.88)) : AnyShapeStyle(Material.ultraThinMaterial),
                        in: Circle()
                    )
                    .foregroundStyle(.white)
            }
            .environment(\.colorScheme, .dark)
            .accessibilityLabel("Toggle Stats")
        }
    }

    private var bottomCarControlsDock: some View {
        HStack(spacing: 12) {
            Button {
                manager.isAudioEnabled.toggle()
                scheduleHUDAutoHide()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: manager.isAudioEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    Text(manager.isAudioEnabled ? "Audio ON" : "Audio OFF")
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(
                    manager.isAudioEnabled ? AnyShapeStyle(Color.green.opacity(0.88)) : AnyShapeStyle(Material.ultraThinMaterial),
                    in: Capsule()
                )
                .foregroundStyle(.white)
            }

            Button {
                manager.isFlipped180.toggle()
                scheduleHUDAutoHide()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                    Text("Flip 180°")
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(
                    manager.isFlipped180 ? AnyShapeStyle(Color.blue.opacity(0.88)) : AnyShapeStyle(Material.ultraThinMaterial),
                    in: Capsule()
                )
                .foregroundStyle(.white)
            }

            Button {
                manager.isAspectFill.toggle()
                scheduleHUDAutoHide()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: manager.isAspectFill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    Text(manager.isAspectFill ? "Fill" : "Fit")
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(
                    manager.isAspectFill ? AnyShapeStyle(Color.blue.opacity(0.88)) : AnyShapeStyle(Material.ultraThinMaterial),
                    in: Capsule()
                )
                .foregroundStyle(.white)
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func toggleHUD() {
        withAnimation(.easeInOut(duration: 0.18)) {
            manager.isHUDVisible.toggle()
        }
    }

    private func scheduleHUDAutoHide() {
        cancelHUDAutoHide()
        hudAutoHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.22)) {
                manager.isHUDVisible = false
            }
        }
    }

    private func cancelHUDAutoHide() {
        hudAutoHideTask?.cancel()
        hudAutoHideTask = nil
    }

    private var hudDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.25))
            .frame(width: 1, height: 22)
    }

    private func hudStat(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(.white.opacity(0.65))
            Text(value)
                .font(.footnote.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
    }
}
