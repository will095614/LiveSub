import AVFoundation
import AVKit
import QuartzCore
import SwiftUI
import UIKit

/// PiP 浮窗管理：用 AVPictureInPictureVideoCallViewController 呈現任意 SwiftUI 內容，
/// 這是 iPhone 上唯一合法的跨 App 浮動畫面。
@MainActor
final class PiPManager: NSObject, AVPictureInPictureControllerDelegate {
    private static let preferredPiPSize = CGSize(width: 340, height: 140)
    private static let initialStartDelay: TimeInterval = 0.15
    private static let kvoSettleDelay: TimeInterval = 0.08
    private static let retryInterval: TimeInterval = 0.30
    private static let startConfirmationDelay: TimeInterval = 0.65
    private static let maxStartAttempts = 20
    private static let maxStartTimeout: TimeInterval = 8.0

    private var pipController: AVPictureInPictureController?
    private var pipVC: AVPictureInPictureVideoCallViewController?
    private var hostController: UIViewController?
    private var sourceView: UIView?
    private var sourceViewConstraints: [NSLayoutConstraint] = []
    private weak var hostParentVC: UIViewController?

    private var possibleObservation: NSKeyValueObservation?
    private var startRetryWorkItem: DispatchWorkItem?
    private var startTimeoutWorkItem: DispatchWorkItem?
    private var stopFallbackWorkItem: DispatchWorkItem?

    private var pendingStart = false
    private var isStartingTransition = false
    private var startAttempts = 0
    private var didCallStartPictureInPicture = false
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

        // 啟動 PiP 前先確保 AVAudioSession 已設定為背景可混音播放並啟用。
        do {
            try ensureAudioSessionActive()
        } catch {
            onFailed?("Audio Session 設定失敗：\(error.localizedDescription)")
            return
        }

        guard let (_, rootVC) = activeWindowAndRootViewController(),
              let sourceView = makeSourceView(in: rootVC) else {
            onFailed?("找不到作用中的視窗，無法啟動浮窗")
            return
        }

        let pipVC = AVPictureInPictureVideoCallViewController()
        pipVC.preferredContentSize = Self.preferredPiPSize
        pipVC.view.backgroundColor = .black

        let host = UIHostingController(rootView: content)
        host.safeAreaRegions = []
        host.view.backgroundColor = .black
        host.view.translatesAutoresizingMaskIntoConstraints = false

        pipVC.addChild(host)
        pipVC.view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: pipVC.view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: pipVC.view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: pipVC.view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: pipVC.view.bottomAnchor),
        ])
        host.didMove(toParent: pipVC)

        // 先將 pipVC 掛進目前視窗層級的專屬 sourceView，確保 SwiftUI 完成佈局且具備有效視窗與非零尺寸。
        attachPiPViewController(pipVC, to: rootVC, in: sourceView)
        rootVC.view.layoutIfNeeded()
        sourceView.layoutIfNeeded()
        CATransaction.flush()

        self.sourceView = sourceView
        self.hostParentVC = rootVC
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

        beginStartSequence(for: controller)
    }

    /// 使用者從 PiP 點「返回 App」後，若想手動重新開啟浮窗可呼叫此方法。
    func resume() {
        guard let controller = pipController, !isStopping else { return }
        guard !controller.isPictureInPictureActive else { return }

        do {
            try ensureAudioSessionActive()
        } catch {
            onFailed?("Audio Session 設定失敗：\(error.localizedDescription)")
            return
        }

        ensureHierarchyAttached()
        beginStartSequence(for: controller)
    }

    func stop() {
        pendingStart = false
        isStartingTransition = false
        isRestoring = false
        cancelStartTimers()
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

    private func ensureAudioSessionActive() throws {
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try audioSession.setActive(true)
    }

    private func beginStartSequence(for controller: AVPictureInPictureController) {
        pendingStart = true
        isStartingTransition = false
        startAttempts = 0
        didCallStartPictureInPicture = false
        isRestoring = false
        isStopping = false

        observePossibleState(for: controller)
        scheduleStartTimeout()
        // 不在建立 AVPictureInPictureController 的同一個 RunLoop tick 同步呼叫 startPictureInPicture()，
        // 避免 Pegasus XPC 尚未完成握手而被靜默忽略。
        scheduleNextStartAttempt(after: Self.initialStartDelay)
    }

    private func observePossibleState(for controller: AVPictureInPictureController) {
        possibleObservation?.invalidate()
        let controllerID = ObjectIdentifier(controller)
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, _ in
            Self.onMainAsync {
                guard let self, self.pipController.map(ObjectIdentifier.init) == controllerID else { return }
                self.handlePossibleStateChanged()
            }
        }
    }

    private func handlePossibleStateChanged() {
        guard pendingStart, !isStopping, !isStartingTransition, let controller = pipController else { return }
        guard !controller.isPictureInPictureActive else {
            pendingStart = false
            cancelStartTimers()
            return
        }
        if controller.isPictureInPicturePossible && !didCallStartPictureInPicture {
            scheduleNextStartAttempt(after: Self.kvoSettleDelay)
        }
    }

    private func scheduleNextStartAttempt(after delay: TimeInterval) {
        startRetryWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.attemptStartIfReady()
        }
        startRetryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func attemptStartIfReady() {
        guard pendingStart, !isStopping, !isStartingTransition, let controller = pipController else { return }
        guard !controller.isPictureInPictureActive else {
            pendingStart = false
            cancelStartTimers()
            return
        }

        guard startAttempts < Self.maxStartAttempts else {
            failStartDueToReadiness(controller: controller)
            return
        }
        startAttempts += 1

        ensureHierarchyAttached()
        sourceView?.superview?.layoutIfNeeded()
        sourceView?.layoutIfNeeded()
        CATransaction.flush()

        let sourceReady = isSourceViewReadyForPiP()
        if sourceReady && controller.isPictureInPicturePossible {
            try? ensureAudioSessionActive()
            didCallStartPictureInPicture = true
            controller.startPictureInPicture()

            // 若系統在初始化過渡期靜默忽略本次呼叫，於有限次數內重試。
            if startAttempts < Self.maxStartAttempts {
                scheduleNextStartAttempt(after: Self.startConfirmationDelay)
            }
            return
        }

        if startAttempts < Self.maxStartAttempts {
            scheduleNextStartAttempt(after: Self.retryInterval)
        } else {
            failStartDueToReadiness(controller: controller)
        }
    }

    private func scheduleStartTimeout() {
        startTimeoutWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopping, !self.isActive, let controller = self.pipController else { return }
            self.failStartDueToReadiness(controller: controller)
        }
        startTimeoutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.maxStartTimeout, execute: item)
    }

    private func failStartDueToReadiness(controller: AVPictureInPictureController) {
        let possible = controller.isPictureInPicturePossible
        let inWindow = sourceView?.window != nil
        let sceneActive = sourceView?.window?.windowScene?.activationState == .foregroundActive
        let attempts = startAttempts
        let calledStart = didCallStartPictureInPicture

        teardown()
        onActiveChanged?(false)

        if !inWindow || !sceneActive {
            onFailed?("App 視窗尚未進入前景作用中狀態，無法啟動子母畫面（請回到 App 畫面後再重試）")
        } else if !possible {
            onFailed?("系統尚未允許啟動子母畫面（isPictureInPicturePossible=false，請確認系統設定已開啟子母畫面，且沒有其他 PiP 正在使用）")
        } else if calledStart {
            onFailed?("系統未回應子母畫面啟動請求（已重試 \(attempts) 次，請確認系統設定已開啟子母畫面，且沒有其他 PiP 正在使用）")
        } else {
            onFailed?("系統尚未允許啟動子母畫面（請確認系統設定已開啟子母畫面，且沒有其他 PiP 正在使用）")
        }
    }

    private func cancelStartTimers() {
        startRetryWorkItem?.cancel()
        startRetryWorkItem = nil
        startTimeoutWorkItem?.cancel()
        startTimeoutWorkItem = nil
    }

    private func teardown() {
        pendingStart = false
        isStartingTransition = false
        startAttempts = 0
        didCallStartPictureInPicture = false
        isRestoring = false
        isStopping = false

        cancelStartTimers()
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
        if let pipVC {
            if pipVC.parent != nil {
                pipVC.willMove(toParent: nil)
                pipVC.view.removeFromSuperview()
                pipVC.removeFromParent()
            } else {
                pipVC.view.removeFromSuperview()
            }
            self.pipVC = nil
        }
        NSLayoutConstraint.deactivate(sourceViewConstraints)
        sourceViewConstraints.removeAll()
        sourceView?.removeFromSuperview()
        sourceView = nil
        hostParentVC = nil
    }

    private func isSourceViewReadyForPiP() -> Bool {
        guard let sourceView,
              let window = sourceView.window,
              !sourceView.isHidden,
              !window.isHidden,
              !sourceView.bounds.isEmpty else {
            return false
        }
        return window.windowScene?.activationState == .foregroundActive
    }

    private func ensureHierarchyAttached() {
        if sourceView?.window == nil,
           let sourceView,
           let (_, rootVC) = activeWindowAndRootViewController(),
           let rootView = rootVC.view {
            attachSourceView(sourceView, to: rootView)
            hostParentVC = rootVC
        }

        if let pipVC,
           let sourceView,
           let parentVC = hostParentVC ?? activeWindowAndRootViewController()?.1,
           pipController?.isPictureInPictureActive != true,
           !isStartingTransition {
            attachPiPViewController(pipVC, to: parentVC, in: sourceView)
            hostParentVC = parentVC
        }
    }

    private func makeSourceView(in rootVC: UIViewController) -> UIView? {
        guard let rootView = rootVC.view else { return nil }
        let container = UIView()
        container.backgroundColor = .clear
        container.isOpaque = false
        container.isUserInteractionEnabled = false
        container.clipsToBounds = true
        container.alpha = 1
        container.isHidden = false
        container.translatesAutoresizingMaskIntoConstraints = false
        attachSourceView(container, to: rootView)
        return container
    }

    private func attachSourceView(_ container: UIView, to rootView: UIView) {
        if container.superview !== rootView {
            NSLayoutConstraint.deactivate(sourceViewConstraints)
            sourceViewConstraints.removeAll()
            container.removeFromSuperview()
            rootView.insertSubview(container, at: 0)

            let widthConstraint = container.widthAnchor.constraint(equalToConstant: Self.preferredPiPSize.width)
            widthConstraint.priority = .defaultHigh
            let heightConstraint = container.heightAnchor.constraint(equalToConstant: Self.preferredPiPSize.height)
            heightConstraint.priority = .defaultHigh

            let constraints = [
                container.centerXAnchor.constraint(equalTo: rootView.centerXAnchor),
                container.centerYAnchor.constraint(equalTo: rootView.centerYAnchor),
                widthConstraint,
                heightConstraint,
                container.widthAnchor.constraint(lessThanOrEqualTo: rootView.widthAnchor),
                container.heightAnchor.constraint(lessThanOrEqualTo: rootView.heightAnchor),
            ]
            NSLayoutConstraint.activate(constraints)
            sourceViewConstraints = constraints
        }
        rootView.layoutIfNeeded()
        container.layoutIfNeeded()
    }

    private func attachPiPViewController(
        _ pipVC: AVPictureInPictureVideoCallViewController,
        to parentVC: UIViewController,
        in sourceView: UIView
    ) {
        if pipVC.parent === parentVC, pipVC.view.superview === sourceView {
            if !sourceView.bounds.isEmpty {
                pipVC.view.frame = sourceView.bounds
            }
            pipVC.view.layoutIfNeeded()
            return
        }

        if pipVC.parent != nil {
            pipVC.willMove(toParent: nil)
            pipVC.view.removeFromSuperview()
            pipVC.removeFromParent()
        } else if pipVC.view.superview != nil {
            pipVC.view.removeFromSuperview()
        }

        // 保持 translatesAutoresizingMaskIntoConstraints = true，讓 AVKit 接手搬進 PiP 視窗時能正確套用 frame 與 autoresizingMask。
        pipVC.view.translatesAutoresizingMaskIntoConstraints = true
        pipVC.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        pipVC.view.frame = sourceView.bounds.isEmpty
            ? CGRect(origin: .zero, size: Self.preferredPiPSize)
            : sourceView.bounds
        pipVC.view.isHidden = false
        pipVC.view.alpha = 1

        parentVC.addChild(pipVC)
        sourceView.addSubview(pipVC.view)
        pipVC.didMove(toParent: parentVC)
        pipVC.view.layoutIfNeeded()
    }

    private func activeWindowAndRootViewController() -> (UIWindow, UIViewController)? {
        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let sortedScenes = windowScenes.sorted { lhs, rhs in
            let lhsRank = lhs.activationState == .foregroundActive ? 0 : (lhs.activationState == .foregroundInactive ? 1 : 2)
            let rhsRank = rhs.activationState == .foregroundActive ? 0 : (rhs.activationState == .foregroundInactive ? 1 : 2)
            return lhsRank < rhsRank
        }

        for scene in sortedScenes {
            let normalWindows = scene.windows.filter { window in
                window.windowLevel == .normal && !window.isHidden && window.alpha > 0 && window.rootViewController != nil
            }
            if let window = normalWindows.first(where: { $0.isKeyWindow }) ?? normalWindows.first,
               let rootVC = window.rootViewController {
                return (window, rootVC)
            }
        }

        for scene in sortedScenes {
            if let window = scene.windows.first(where: { $0.isKeyWindow && $0.rootViewController != nil })
                ?? scene.windows.first(where: { $0.rootViewController != nil }),
               let rootVC = window.rootViewController {
                return (window, rootVC)
            }
        }
        return nil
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

    private nonisolated static func onMainAsync(_ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated(work)
        }
    }

    // MARK: - AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        let controllerID = ObjectIdentifier(pictureInPictureController)
        Self.onMain { [weak self] in
            guard let self, self.pipController.map(ObjectIdentifier.init) == controllerID else { return }
            self.isStartingTransition = true
            self.startRetryWorkItem?.cancel()
            self.startRetryWorkItem = nil
            self.pipVC?.view.isHidden = false
            self.pipVC?.view.alpha = 1
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        let controllerID = ObjectIdentifier(pictureInPictureController)
        Self.onMain { [weak self] in
            guard let self, self.pipController.map(ObjectIdentifier.init) == controllerID else { return }
            self.pendingStart = false
            self.isStartingTransition = false
            self.isRestoring = false
            self.cancelStartTimers()
            self.onActiveChanged?(true)
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        let controllerID = ObjectIdentifier(pictureInPictureController)
        let nsError = error as NSError
        let message = "\(error.localizedDescription) [\(nsError.domain) \(nsError.code)]"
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
            self.isStartingTransition = false
            self.onActiveChanged?(false)

            if self.isStopping {
                self.teardown()
                return
            }
            if self.isRestoring {
                // 使用者點「返回 App」按鈕：保留 pipController 並把 pipVC 掛回視窗層級，切回其他 App 時系統會自動恢復浮窗。
                self.isRestoring = false
                self.ensureHierarchyAttached()
                return
            }
            // 使用者主動關閉浮窗（點 X）：結束本次翻譯階段。
            self.teardown()
            self.onStopped?()
        }
    }
}
