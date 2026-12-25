import ReplayKit
import SwiftUI

struct BroadcastPickerRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 50, height: 50))
        if let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty {
            picker.preferredExtension = "\(bundleID).broadcast"
        }
        picker.showsMicrophoneButton = false
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        if let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty {
            uiView.preferredExtension = "\(bundleID).broadcast"
        }
        uiView.showsMicrophoneButton = false
    }
}
