import SwiftUI
import UIKit

enum MirrorRole: String, CaseIterable, Identifiable {
    case sender = "Sender (iPhone)"
    case receiver = "Receiver (iPad)"

    var id: String { rawValue }
}

struct ContentView: View {
    @State private var selectedRole: MirrorRole = UIDevice.current.userInterfaceIdiom == .pad ? .receiver : .sender

    private var deviceName: String {
        UIDevice.current.name
    }

    private var systemVersionText: String {
        "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
    }

    var body: some View {
        VStack(spacing: 24) {
            Spacer()

            VStack(spacing: 8) {
                Image(systemName: "rectangle.on.rectangle.angled")
                    .font(.system(size: 56))
                    .foregroundStyle(.tint)

                Text("MirrorApp")
                    .font(.largeTitle.bold())

                Text("Phase 1: Build & Sideload OK")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 6) {
                Text(deviceName)
                    .font(.title3.weight(.medium))
                Text(systemVersionText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding()
            .frame(maxWidth: 360)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))

            VStack(spacing: 12) {
                Picker("Role", selection: $selectedRole) {
                    ForEach(MirrorRole.allCases) { role in
                        Text(role.rawValue).tag(role)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 360)

                Text("Selected: \(selectedRole.rawValue)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(24)
    }
}
