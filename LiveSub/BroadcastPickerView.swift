import SwiftUI
import ReplayKit

/// 系統廣播選擇器按鈕：使用者點按後跳出系統「開始廣播」授權畫面。
/// 廣播必須由使用者手動啟動，App 無法代按。
struct BroadcastPickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 60, height: 60))
        picker.preferredExtension = "com.will095614.LiveSub.Broadcast"
        picker.showsMicrophoneButton = false
        // 放大內建按鈕的點擊區並著色
        for subview in picker.subviews {
            if let button = subview as? UIButton {
                button.tintColor = .systemBlue
                button.transform = CGAffineTransform(scaleX: 1.6, y: 1.6)
            }
        }
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
