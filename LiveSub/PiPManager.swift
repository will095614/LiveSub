import AVKit
import SwiftUI
import UIKit

/// PiP 浮窗管理：用 AVPictureInPictureVideoCallViewController 呈現任意 SwiftUI 內容，
/// 這是 iPhone 上唯一合法的跨 App 浮動畫面。
@MainActor
final class PiPManager: NSObject, AVPictureInPictureControllerDelegate {
    private var pipController: AVPictureInPictureController?
    private var pipVC: AVPictureInPictureVideoCallViewController?
    private var hostController: UIViewController?
    private var possibleObservation: NSKeyValueObservation?
    private var startTimeoutWorkItem: DispatchWorkItem?
    private var stopFallbackWorkItem: DispatchWorkItem?

    private var pendingStart = false
    private var isRestoring = false
    private var isStopping = false

    var onStopped: (() -> Void)?
    var onFailed: ((String) -> Void)?
    var onActiveChanged: ((Bool) -> Void)?

    var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }
    var isActive: Bool { pipController?.isPictureInPictureActive ?? false }

    func start<Content: View>(content: Content) {
        teardown()

        guard isSupported else {
            onFailed?("此裝置不支援子母畫面（PiP）")
            return
        }
        guard let sourceView = activeSourceView() else {
            onFailed?("找不到作用中的視窗，無法啟動浮窗")
            return
        }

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
        self.hostController = host

        let source = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: sourceView,
            contentViewController: pipVC
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.delegate = self
        self.pipController = controller

        pendingStart = true
        isRestoring = false
        isStopping = false
        scheduleStartTimeout()

        // 剛建立 AVPictureInPictureController 時 isPictureInPicturePossible 可能尚未為 true，
        // 透過 KVO 在就緒瞬間啟動，避免靜默失敗。
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, _ in
            Self.onMain {
                self?.tryStartIfPossible()
            }
        }
    }

    /// 使用者從 PiP 點「返回 App」後，若想手動重新開啟浮窗可呼叫此方法。
    func resume() {
        guard let controller = pipController, !isStopping else { return }
        guard !controller.isPictureInPictureActive else { return }
        pendingStart = true
        isRestoring = false
        scheduleStartTimeout()
        tryStartIfPossible()
    }

    func stop() {
        pendingStart = false
        isRestoring = false
        startTimeoutWorkItem?.cancel()
        startTimeoutWorkItem = nil
        possibleObservation?.invalidate()
        possibleObservation = nil

        guard let controller = pipController else {
            teardown()
            return
        }
        controller.canStartPictureInPictureAutomaticallyFromInline = false

        if controller.isPictureInPictureActive {
            isStopping = true
            controller.stopPictureInPicture()
            stopFallbackWorkItem?.cancel()
            let fallback = DispatchWorkItem { [weak self] in
                self?.teardown()
            }
            stopFallbackWorkItem = fallback
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: fallback)
        } else {
            teardown()
        }
    }

    // MARK: - Private

    private func tryStartIfPossible() {
        guard pendingStart, !isStopping, let controller = pipController else { return }
        guard controller.isPictureInPicturePossible else { return }
        pendingStart = false
        controller.startPictureInPicture()
    }

    private func scheduleStartTimeout() {
        startTimeoutWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopping, !self.isActive else { return }
            self.teardown()
            self.onFailed?("系統尚未允許啟動子母畫面（請確認系統設定已開啟子母畫面，且沒有其他 PiP 正在使用）")
        }
        startTimeoutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: item)
    }

    private func teardown() {
        pendingStart = false
        isRestoring = false
        isStopping = false

        startTimeoutWorkItem?.cancel()
        startTimeoutWorkItem = nil
        stopFallbackWorkItem?.cancel()
        stopFallbackWorkItem = nil
        possibleObservation?.invalidate()
        possibleObservation = nil

        if let controller = pipController {
            controller.canStartPictureInPictureAutomaticallyFromInline = false
            controller.delegate = nil
            pipController = nil
        }
        if let host = hostController {
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
            hostController = nil
        }
        pipVC = nil
    }

    private func activeSourceView() -> UIView? {
        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = windowScenes.first(where: { $0.activationState == .foregroundActive }) ?? windowScenes.first
        let window = activeScene?.windows.first(where: { $0.isKeyWindow })
            ?? activeScene?.windows.first
            ?? windowScenes.flatMap { $0.windows }.first
        return window?.rootViewController?.view ?? window
    }

    private nonisolated static func onMain(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(work)
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated(work)
            }
        }
    }

    // MARK: - AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        let controllerID = ObjectIdentifier(pictureInPictureController)
        Self.onMain { [weak self] in
            guard let self, self.pipController.map(ObjectIdentifier.init) == controllerID else { return }
            self.pendingStart = false
            self.isRestoring = false
            self.startTimeoutWorkItem?.cancel()
            self.startTimeoutWorkItem = nil
            self.onActiveChanged?(true)
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        let controllerID = ObjectIdentifier(pictureInPictureController)
        let message = error.localizedDescription
        Self.onMain { [weak self] in
            guard let self, self.pipController.map(ObjectIdentifier.init) == controllerID, !self.isStopping else { return }
            self.teardown()
            self.onActiveChanged?(false)
            self.onFailed?(message)
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        let controllerID = ObjectIdentifier(pictureInPictureController)
        Self.onMain { [weak self] in
            if let self, self.pipController.map(ObjectIdentifier.init) == controllerID {
                self.isRestoring = true
            }
            completionHandler(true)
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        let controllerID = ObjectIdentifier(pictureInPictureController)
        Self.onMain { [weak self] in
            guard let self, self.pipController.map(ObjectIdentifier.init) == controllerID else { return }
            self.onActiveChanged?(false)

            if self.isStopping {
                self.teardown()
                return
            }
            if self.isRestoring {
                // 使用者點「返回 App」按鈕：保留 pipController，切回其他 App 時系統會自動恢復浮窗。
                self.isRestoring = false
                return
            }
            // 使用者主動關閉浮窗（點 X）：結束本次翻譯階段。
            self.teardown()
            self.onStopped?()
        }
    }
}
