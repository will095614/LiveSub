import AVKit
import SwiftUI
import UIKit

/// PiP 浮窗管理：用 AVPictureInPictureVideoCallViewController 呈現任意 SwiftUI 內容，
/// 這是 iPhone 上唯一合法的跨 App 浮動畫面。
final class PiPManager: NSObject, AVPictureInPictureControllerDelegate {
    private var pipController: AVPictureInPictureController?
    private var pipVC: AVPictureInPictureVideoCallViewController?
    var onStopped: (() -> Void)?
    var onFailed: ((String) -> Void)?

    var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }
    var isActive: Bool { pipController?.isPictureInPictureActive ?? false }

    func start<Content: View>(content: Content) {
        guard isSupported else { return }
        let pipVC = AVPictureInPictureVideoCallViewController()
        pipVC.preferredContentSize = CGSize(width: 340, height: 140)
        let host = UIHostingController(rootView: content)
        pipVC.addChild(host)
        host.view.frame = pipVC.view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.backgroundColor = .black
        pipVC.view.addSubview(host.view)
        host.didMove(toParent: pipVC)
        self.pipVC = pipVC

        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first
        let sourceView = window?.rootViewController?.view ?? window ?? UIView()

        let source = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: sourceView,
            contentViewController: pipVC
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.delegate = self
        pipController = controller
        controller.startPictureInPicture()
    }

    func stop() {
        pipController?.stopPictureInPicture()
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        onStopped?()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        onFailed?(error.localizedDescription)
    }
}
