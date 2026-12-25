import SwiftUI
import UIKit

enum MirrorRole: String, CaseIterable, Identifiable {
    case sender = "Sender (iPhone)"
    case receiver = "Receiver (iPad)"

    var id: String { rawValue }
}

struct ContentView: View {
    @State private var selectedRole: MirrorRole = UIDevice.current.userInterfaceIdiom == .pad ? .receiver : .sender
    @StateObject private var receiverManager = ReceiverManager()
    @StateObject private var senderManager = SenderManager()

    private var deviceSubtitle: String {
        "\(UIDevice.current.name) • \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
    }

    var body: some View {
        Group {
            if selectedRole == .receiver && receiverManager.isReceivingVideo {
                FullScreenVideoReceiverView(manager: receiverManager)
            } else {
                standardShellView
            }
        }
        .onChange(of: selectedRole) { newRole in
            switch newRole {
            case .sender:
                receiverManager.stopListening()
            case .receiver:
                senderManager.disconnect()
                senderManager.stopBrowsing()
            }
        }
    }

    private var standardShellView: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("MirrorApp")
                            .font(.title2.bold())
                        Text(deviceSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("Phase 4")
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                        .foregroundStyle(.tint)
                }

                Picker("Role", selection: $selectedRole) {
                    ForEach(MirrorRole.allCases) { role in
                        Text(role.rawValue).tag(role)
                    }
                }
                .pickerStyle(.segmented)
            }
            .padding(.horizontal)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider()

            Group {
                switch selectedRole {
                case .sender:
                    SenderView(manager: senderManager)
                case .receiver:
                    ReceiverView(manager: receiverManager)
                }
            }
        }
    }
}
