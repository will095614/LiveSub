import ReplayKit
import SwiftUI

/// 系統廣播選擇器按鈕：使用者點按後跳出系統「開始廣播」授權畫面。
/// 廣播必須由使用者手動啟動，App 無法代按。
struct BroadcastPickerView: UIViewRepresentable {
    private static func resolvedExtensionBundleID() -> String {
        if let pluginsURL = Bundle.main.builtInPlugInsURL {
            let appexURL = pluginsURL.appendingPathComponent("BroadcastExtension.appex")
            if let extBundle = Bundle(url: appexURL),
               let bundleID = extBundle.bundleIdentifier,
               !bundleID.isEmpty {
                return bundleID
            }
        }
        return "com.will095614.LiveSub.Broadcast"
    }

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 56, height: 56))
        picker.preferredExtension = Self.resolvedExtensionBundleID()
        picker.showsMicrophoneButton = false
        picker.backgroundColor = .clear

        // 放大內建按鈕的點擊區、套用語意藍色並補上 VoiceOver 標籤
        for subview in picker.subviews {
            if let button = subview as? UIButton {
                button.tintColor = .systemBlue
                button.transform = CGAffineTransform(scaleX: 1.55, y: 1.55)
                button.accessibilityLabel = "開始螢幕廣播"
                button.accessibilityHint = "開啟系統螢幕廣播以擷取直播音訊"
            }
        }
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
