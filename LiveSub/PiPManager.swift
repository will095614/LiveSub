import AVFoundation
import AVKit
import QuartzCore
import SwiftUI
import UIKit

/// 底部停駐字幕區的真實 UIView 容器，同時作為 `AVPictureInPictureController` 的 `activeVideoCallSourceView`。
/// 當視圖進入視窗且取得非零尺寸時通知 `PiPManager` 綁定；退至背景時系統會從此停駐區域平滑彈出 PiP 浮窗，
/// 返回前景時再平滑停駐回此區域。
final class DockedPiPContainerView: UIView {
    var onLayoutReady: ((UIView) -> Void)?

    private var lastReportedBounds: CGRect = .zero
    private weak var lastReportedWindow: UIWindow?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        reportIfReady()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        reportIfReady()
    }

    private func reportIfReady() {
        guard let window, bounds.width > 1, bounds.height > 1 else { return }
        let boundsChanged = abs(bounds.width - lastReportedBounds.width) > 0.5
            || abs(bounds.height - lastReportedBounds.height) > 0.5
        let windowChanged = (window !== lastReportedWindow)
        guard boundsChanged || windowChanged else { return }
        lastReportedBounds = bounds
        lastReportedWindow = window
        onLayoutReady?(self)
    }
}

/// PiP 浮窗管理（YouTube / Bilibili / Netflix 停駐式行為）：
/// - 前景進行中：字幕停駐於主畫面底部，絕不彈出浮動 PiP
/// - 切至背景：自動啟動固定舒適比例（400x180）的 PiP 浮窗
/// - 返回前景：自動將 PiP 停駐回主畫面底部（含點 PiP 返回鍵或從多工切換回 App）
/// - 點 PiP 關閉（X）：僅隱藏本次背景停留期間的 PiP，不停止廣播／辨識／翻譯；
///   直到下次「返回前景 → 再次切出背景」循環才會重新顯示 PiP
/// - 系統 PiP 衝突（如 YouTube PiP 搶佔系統唯一 PiP 槽位）：優雅讓位並以退避節奏（3–5 秒）重試回收，
///   絕不快速搶佔或形成重啟迴圈；使用者按 X 時全面抑制重試。
@MainActor
final class PiPManager: NSObject, AVPictureInPictureControllerDelegate {
    /// 單一固定舒適比例（約 2.22:1），直向與橫向皆易讀，內容依寬度自適應（不再於旋轉時重啟 PiP）。
    static let preferredPiPSize = CGSize(width: 400, height: 180)

    private static let backgroundStartFallbackDelay: TimeInterval = 0.35
    private static let startConfirmationTimeout: TimeInterval = 1.40
    private static let conflictBackoffSchedule: [TimeInterval] = [3.0, 4.0, 5.0]

    private var pipController: AVPictureInPictureController?
    private var pipVC: AVPictureInPictureVideoCallViewController?
    private var hostController: UIHostingController<AnyView>?
    private weak var dockedSourceView: UIView?
    private weak var hostParentVC: UIViewController?
    private var pendingContent: AnyView?

    private var possibleObservation: NSKeyValueObservation?
    private var suspendedObservation: NSKeyValueObservation?
    private var lifecycleObservers: [NSObjectProtocol] = []

    private var backgroundStartFallbackWorkItem: DispatchWorkItem?
    private var conflictRetryWorkItem: DispatchWorkItem?
    private var startConfirmationWorkItem: DispatchWorkItem?
    private var stopFallbackWorkItem: DispatchWorkItem?

    private var isSessionActive = false
    private var isStoppingSession = false
    private var isStartingTransition = false
    private var isRestoring = false
    private var isDockingForForeground = false
    /// 使用者在本次背景停留期間主動按 X 隱藏 PiP；下次回到前景時重設為 false。
    private var isPausedForCurrentBackgroundStint = false
    /// PiP 曾被使用者按 X 關閉後，回到前景主動刷新 contentSource 以確保下次切出背景能順利自動啟動。
    private var needsContentSourceRefreshOnForeground = false

    // 系統 PiP 衝突讓位與退避回收狀態
    private var isSuspendedBySystem = false
    private var lastSuspendedAt: Date = .distantPast
    private var lastAudioConflictAt: Date = .distantPast
    private var lastPiPStartedAt: Date = .distantPast
    private var lastObservedPossible = false
    private var conflictRetryAttempt = 0

    var onFailed: ((String) -> Void)?
    var onActiveChanged: ((Bool) -> Void)?
    var onPausedForBackgroundStintChanged: ((Bool) -> Void)?

    var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }
    var isActive: Bool {
        (pipController?.isPictureInPictureActive ?? false) && !isSuspendedBySystem
    }

    deinit {
        possibleObservation?.invalidate()
        suspendedObservation?.invalidate()
        backgroundStartFallbackWorkItem?.cancel()
        conflictRetryWorkItem?.cancel()
        startConfirmationWorkItem?.cancel()
        stopFallbackWorkItem?.cancel()
        let center = NotificationCenter.default
        for observer in lifecycleObservers {
            center.removeObserver(observer)
        }
    }

    /// 開始翻譯階段：準備 PiP 控制器（停駐於前景底部，不於前景彈出浮窗），待切至背景時自動啟用。
    func beginSession<Content: View>(content: Content) {
        teardown()

        guard isSupported else {
            onFailed?("此裝置不支援子母畫面（PiP）")
            return
        }

        do {
            try AudioSessionManager.activateForPiP()
        } catch {
            onFailed?("Audio Session 設定失敗：\(error.localizedDescription)")
            return
        }

        isSessionActive = true
        isStoppingSession = false
        isStartingTransition = false
        isRestoring = false
        isDockingForForeground = false
        isPausedForCurrentBackgroundStint = false
        needsContentSourceRefreshOnForeground = false
        isSuspendedBySystem = false
        lastSuspendedAt = .distantPast
        lastAudioConflictAt = .distantPast
        lastPiPStartedAt = .distantPast
        conflictRetryAttempt = 0
        pendingContent = AnyView(content)

        addLifecycleObservers()
        onPausedForBackgroundStintChanged?(false)
        onActiveChanged?(false)

        if let sourceView = dockedSourceView,
           sourceView.window != nil,
           !sourceView.bounds.isEmpty {
            setupControllerIfReady()
        }
    }

    /// 綁定底部停駐字幕區的真實 UIView 作為 PiP sourceView。
    func attachDockedSourceView(_ view: UIView) {
        let viewChanged = (dockedSourceView !== view)
        dockedSourceView = view

        guard isSessionActive, !isStoppingSession else { return }

        if pipController == nil {
            setupControllerIfReady()
            return
        }

        guard let controller = pipController, let pipVC else { return }
        if !controller.isPictureInPictureActive && !isStartingTransition {
            let parentVC = findNearestViewController(for: view) ?? hostParentVC ?? activeWindowAndRootViewController()?.1
            if let parentVC {
                attachPiPViewController(pipVC, to: parentVC, in: view)
                hostParentVC = parentVC
            }
            if viewChanged && UIApplication.shared.applicationState == .active {
                refreshContentSource(for: controller, sourceView: view, pipVC: pipVC)
            }
        }
    }

    /// 結束整個翻譯階段：立刻關閉 PiP 並釋放所有資源與監聽器。
    func stop() {
        isSessionActive = false
        isStoppingSession = true
        isStartingTransition = false
        isRestoring = false
        isDockingForForeground = false
        isPausedForCurrentBackgroundStint = false
        needsContentSourceRefreshOnForeground = false
        isSuspendedBySystem = false
        conflictRetryAttempt = 0

        cancelBackgroundTimers()
        removeLifecycleObservers()
        possibleObservation?.invalidate()
        possibleObservation = nil
        suspendedObservation?.invalidate()
        suspendedObservation = nil
        pendingContent = nil

        guard let controller = pipController else {
            teardown()
            onActiveChanged?(false)
            return
        }
        controller.canStartPictureInPictureAutomaticallyFromInline = false

        if controller.isPictureInPictureActive {
            controller.stopPictureInPicture()
            stopFallbackWorkItem?.cancel()
            let fallback = DispatchWorkItem { [weak self] in
                self?.teardown()
            }
            stopFallbackWorkItem = fallback
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: fallback)
        } else {
            teardown()
            onActiveChanged?(false)
        }
        dockedSourceView = nil
    }

    // MARK: - Controller Setup & Hierarchy

    private func setupControllerIfReady() {
        guard isSessionActive, !isStoppingSession, pipController == nil else { return }
        guard let sourceView = dockedSourceView,
              sourceView.window != nil,
              !sourceView.bounds.isEmpty,
              let content = pendingContent else {
            return
        }
        guard let parentVC = findNearestViewController(for: sourceView) ?? activeWindowAndRootViewController()?.1 else {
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

        attachPiPViewController(pipVC, to: parentVC, in: sourceView)
        sourceView.layoutIfNeeded()
        CATransaction.flush()

        let source = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: sourceView,
            contentViewController: pipVC
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.canStartPictureInPictureAutomaticallyFromInline = !isPausedForCurrentBackgroundStint
        controller.delegate = self

        self.hostParentVC = parentVC
        self.pipVC = pipVC
        self.hostController = host
        self.pipController = controller

        observeControllerState(controller)
        AppLog.pip.info("PiP controller prepared for docked source view (size=\(Int(Self.preferredPiPSize.width))x\(Int(Self.preferredPiPSize.height)))")

        // 前景時絕不啟動浮窗；若建立當下已處於背景且使用者未按 X，才安排背景啟動。
        if UIApplication.shared.applicationState == .background && !isPausedForCurrentBackgroundStint {
            scheduleBackgroundStartFallback()
        }
    }

    private func refreshContentSource(
        for controller: AVPictureInPictureController,
        sourceView: UIView,
        pipVC: AVPictureInPictureVideoCallViewController
    ) {
        guard !controller.isPictureInPictureActive, !isStartingTransition else { return }
        pipVC.preferredContentSize = Self.preferredPiPSize
        if !sourceView.bounds.isEmpty {
            pipVC.view.frame = sourceView.bounds
        }
        pipVC.view.layoutIfNeeded()
        CATransaction.flush()

        let refreshedSource = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: sourceView,
            contentViewController: pipVC
        )
        controller.contentSource = refreshedSource
        controller.canStartPictureInPictureAutomaticallyFromInline = !isPausedForCurrentBackgroundStint
    }

    private func observeControllerState(_ controller: AVPictureInPictureController) {
        possibleObservation?.invalidate()
        suspendedObservation?.invalidate()

        let controllerID = ObjectIdentifier(controller)
        lastObservedPossible = controller.isPictureInPicturePossible

        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] observed, _ in
            let possible = observed.isPictureInPicturePossible
            Self.onMainAsync {
                guard let self, self.pipController.map(ObjectIdentifier.init) == controllerID else { return }
                self.handlePossibleChanged(possible)
            }
        }

        suspendedObservation = controller.observe(\.isPictureInPictureSuspended, options: [.initial, .new]) { [weak self] observed, _ in
            let suspended = observed.isPictureInPictureSuspended
            Self.onMainAsync {
                guard let self, self.pipController.map(ObjectIdentifier.init) == controllerID else { return }
                self.handleSuspendedChanged(suspended)
            }
        }
    }

    private func handlePossibleChanged(_ possible: Bool) {
        let previouslyPossible = lastObservedPossible
        lastObservedPossible = possible

        guard isSessionActive, !isStoppingSession else { return }

        // 若原本因衝突等待回收，且系統重新開放 isPictureInPicturePossible，待短暫緩衝後再溫和嘗試回收。
        if possible && !previouslyPossible,
           UIApplication.shared.applicationState == .background,
           !isPausedForCurrentBackgroundStint,
           !isStartingTransition,
           !isSuspendedBySystem,
           pipController?.isPictureInPictureActive != true,
           conflictRetryWorkItem != nil {
            scheduleConflictRetry(overrideDelay: 2.0)
        }
    }

    private func handleSuspendedChanged(_ suspended: Bool) {
        guard isSessionActive, !isStoppingSession else { return }
        isSuspendedBySystem = suspended

        if suspended {
            lastSuspendedAt = Date()
            // 系統因另一 App PiP（如 YouTube / FaceTime）暫停我方浮窗：優雅讓位，不搶佔、不停止。
            cancelBackgroundTimers()
            onActiveChanged?(false)
            AppLog.pip.info("PiP suspended by system (another PiP active); yielding gracefully")
        } else {
            let activeNow = (pipController?.isPictureInPictureActive ?? false)
            if activeNow && UIApplication.shared.applicationState != .active {
                onActiveChanged?(true)
                AppLog.pip.info("PiP resumed automatically after system suspension")
            } else if !activeNow
                && UIApplication.shared.applicationState == .background
                && !isPausedForCurrentBackgroundStint
                && !isStartingTransition {
                scheduleConflictRetry()
            }
        }
    }

    // MARK: - Foreground / Background & Audio Conflict Observers

    private func addLifecycleObservers() {
        removeLifecycleObservers()
        let center = NotificationCenter.default
        let audioSession = AVAudioSession.sharedInstance()

        let willEnterFg = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Self.onMain {
                self?.handleForegroundEntry(isActive: false)
            }
        }

        let didBecomeActive = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Self.onMain {
                self?.handleForegroundEntry(isActive: true)
            }
        }

        let didEnterBg = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Self.onMain {
                self?.handleDidEnterBackground()
            }
        }

        let audioInterruption = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: audioSession,
            queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Self.onMain {
                guard let self, let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw),
                      type == .began else { return }
                self.lastAudioConflictAt = Date()
            }
        }

        let secondaryHint = center.addObserver(
            forName: AVAudioSession.silenceSecondaryAudioHintNotification,
            object: audioSession,
            queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt
            Self.onMain {
                guard let self, let typeRaw,
                      let type = AVAudioSession.SilenceSecondaryAudioHintType(rawValue: typeRaw),
                      type == .begin else { return }
                self.lastAudioConflictAt = Date()
            }
        }

        lifecycleObservers = [
            willEnterFg,
            didBecomeActive,
            didEnterBg,
            audioInterruption,
            secondaryHint,
        ]
    }

    private func removeLifecycleObservers() {
        let center = NotificationCenter.default
        for observer in lifecycleObservers {
            center.removeObserver(observer)
        }
        lifecycleObservers.removeAll()
    }

    private func handleForegroundEntry(isActive didBecomeActive: Bool) {
        guard isSessionActive, !isStoppingSession else { return }

        cancelBackgroundTimers()
        conflictRetryAttempt = 0
        isSuspendedBySystem = false

        // 返回前景結束前一次「按 X 隱藏」週期：下次切出背景時自動恢復 PiP。
        if isPausedForCurrentBackgroundStint {
            isPausedForCurrentBackgroundStint = false
            needsContentSourceRefreshOnForeground = true
            onPausedForBackgroundStintChanged?(false)
        }

        guard let controller = pipController else {
            setupControllerIfReady()
            return
        }

        // 不論使用者是點 PiP 返回鍵或從多工切換回 App，前景期間絕不可存在浮動 PiP：立即停駐回底部。
        if controller.isPictureInPictureActive || isStartingTransition {
            if !isRestoring {
                isDockingForForeground = true
                controller.stopPictureInPicture()
                AppLog.pip.info("Docking active PiP on foreground entry")
            }
            return
        }

        ensureHierarchyAttached()
        controller.canStartPictureInPictureAutomaticallyFromInline = true

        if didBecomeActive, needsContentSourceRefreshOnForeground,
           let sourceView = dockedSourceView,
           sourceView.window != nil,
           let pipVC {
            needsContentSourceRefreshOnForeground = false
            refreshContentSource(for: controller, sourceView: sourceView, pipVC: pipVC)
        }
    }

    private func handleDidEnterBackground() {
        guard isSessionActive, !isStoppingSession else { return }

        isDockingForForeground = false

        // 若使用者已在本次背景期間按 X，保持隱藏，絕不重試。
        guard !isPausedForCurrentBackgroundStint else {
            cancelBackgroundTimers()
            return
        }

        guard let controller = pipController else {
            setupControllerIfReady()
            return
        }

        if controller.isPictureInPictureActive || isStartingTransition || isSuspendedBySystem {
            return
        }

        // 系統的 canStartPictureInPictureAutomaticallyFromInline 通常已於切出瞬間觸發；
        // 若未觸發（例如裝置關閉自動 PiP 或另一 App 正佔用槽位），短延遲後補發背景啟動／衝突退避回收。
        scheduleBackgroundStartFallback()
    }

    // MARK: - Background Auto-Start & Conflict Backoff Reclaim

    private func scheduleBackgroundStartFallback() {
        backgroundStartFallbackWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.backgroundStartFallbackWorkItem = nil
            self.attemptBackgroundStart(isConflictReclaim: false)
        }
        backgroundStartFallbackWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.backgroundStartFallbackDelay, execute: item)
    }

    private func scheduleConflictRetry(overrideDelay: TimeInterval? = nil) {
        guard isSessionActive,
              !isStoppingSession,
              !isPausedForCurrentBackgroundStint,
              !isSuspendedBySystem,
              UIApplication.shared.applicationState == .background else {
            cancelBackgroundTimers()
            return
        }
        guard pipController?.isPictureInPictureActive != true, !isStartingTransition else {
            return
        }

        conflictRetryWorkItem?.cancel()
        let delay: TimeInterval
        if let overrideDelay {
            delay = overrideDelay
        } else {
            let idx = min(conflictRetryAttempt, Self.conflictBackoffSchedule.count - 1)
            delay = Self.conflictBackoffSchedule[idx]
            conflictRetryAttempt = min(conflictRetryAttempt + 1, Self.conflictBackoffSchedule.count - 1)
        }

        AppLog.pip.info("Scheduling PiP conflict reclaim retry in \(delay, format: .fixed(precision: 1))s")
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.conflictRetryWorkItem = nil
            self.attemptBackgroundStart(isConflictReclaim: true)
        }
        conflictRetryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func attemptBackgroundStart(isConflictReclaim: Bool) {
        guard isSessionActive,
              !isStoppingSession,
              !isPausedForCurrentBackgroundStint,
              !isSuspendedBySystem,
              UIApplication.shared.applicationState == .background,
              let controller = pipController else {
            return
        }
        guard !controller.isPictureInPictureActive, !isStartingTransition else { return }

        try? AudioSessionManager.activateForPiP()
        AudioSessionManager.resumeBackgroundKeepalive()

        guard controller.isPictureInPicturePossible else {
            // 槽位尚未釋放：靜默退避等待下次檢查，不硬搶。
            scheduleConflictRetry()
            return
        }

        ensureHierarchyAttached()
        if let pipVC {
            pipVC.preferredContentSize = Self.preferredPiPSize
            pipVC.view.isHidden = false
            pipVC.view.alpha = 1
        }
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.startPictureInPicture()
        AppLog.pip.info("Attempting background PiP start (reclaim=\(isConflictReclaim))")

        startConfirmationWorkItem?.cancel()
        let confirm = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.startConfirmationWorkItem = nil
            guard self.isSessionActive,
                  !self.isStoppingSession,
                  !self.isPausedForCurrentBackgroundStint,
                  !self.isSuspendedBySystem,
                  UIApplication.shared.applicationState == .background,
                  self.pipController?.isPictureInPictureActive != true,
                  !self.isStartingTransition else {
                return
            }
            // 若本次啟動未成功取得 PiP 槽位（例如 YouTube PiP 仍佔用），改採退避節奏等待槽位釋放。
            self.scheduleConflictRetry()
        }
        startConfirmationWorkItem = confirm
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.startConfirmationTimeout, execute: confirm)
    }

    private func cancelBackgroundTimers() {
        backgroundStartFallbackWorkItem?.cancel()
        backgroundStartFallbackWorkItem = nil
        conflictRetryWorkItem?.cancel()
        conflictRetryWorkItem = nil
        startConfirmationWorkItem?.cancel()
        startConfirmationWorkItem = nil
    }

    // MARK: - View Hierarchy Helpers

    private func ensureHierarchyAttached() {
        guard let pipVC,
              let sourceView = dockedSourceView,
              pipController?.isPictureInPictureActive != true,
              !isStartingTransition else {
            return
        }
        guard let parentVC = findNearestViewController(for: sourceView) ?? hostParentVC ?? activeWindowAndRootViewController()?.1 else {
            return
        }
        attachPiPViewController(pipVC, to: parentVC, in: sourceView)
        hostParentVC = parentVC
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
            pipVC.view.isHidden = false
            pipVC.view.alpha = 1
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

        // 保持 translatesAutoresizingMaskIntoConstraints = true，讓 AVKit 搬入 PiP 視窗時能正確套用 frame 與 autoresizingMask。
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

    private func findNearestViewController(for view: UIView) -> UIViewController? {
        var responder: UIResponder? = view.next
        while let current = responder {
            if let vc = current as? UIViewController {
                return vc
            }
            responder = current.next
        }
        return view.window?.rootViewController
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
        return nil
    }

    private func teardown() {
        isSessionActive = false
        isStoppingSession = false
        isStartingTransition = false
        isRestoring = false
        isDockingForForeground = false
        isPausedForCurrentBackgroundStint = false
        needsContentSourceRefreshOnForeground = false
        isSuspendedBySystem = false
        conflictRetryAttempt = 0
        pendingContent = nil

        cancelBackgroundTimers()
        stopFallbackWorkItem?.cancel()
        stopFallbackWorkItem = nil
        removeLifecycleObservers()
        possibleObservation?.invalidate()
        possibleObservation = nil
        suspendedObservation?.invalidate()
        suspendedObservation = nil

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
        hostParentVC = nil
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
            self.cancelBackgroundTimers()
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
            self.isStartingTransition = false
            self.isRestoring = false
            self.isDockingForForeground = false
            self.cancelBackgroundTimers()

            if self.isStoppingSession || !self.isSessionActive {
                pictureInPictureController.stopPictureInPicture()
                return
            }

            // 前景作用中絕不允許存在浮動 PiP（防範快速切出又立刻切回的競態）。
            if UIApplication.shared.applicationState == .active {
                self.isDockingForForeground = true
                pictureInPictureController.stopPictureInPicture()
                AppLog.pip.info("PiP started after foreground return; docking immediately")
                return
            }

            self.lastPiPStartedAt = Date()
            self.isSuspendedBySystem = pictureInPictureController.isPictureInPictureSuspended
            self.onActiveChanged?(!self.isSuspendedBySystem)
            AppLog.pip.info("PiP started in background")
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
            guard let self, self.pipController.map(ObjectIdentifier.init) == controllerID else { return }
            self.isStartingTransition = false
            self.startConfirmationWorkItem?.cancel()
            self.startConfirmationWorkItem = nil

            guard self.isSessionActive, !self.isStoppingSession else { return }

            AppLog.pip.notice("PiP start deferred/failed: \(message, privacy: .public)")
            self.onActiveChanged?(false)

            // 若在背景且使用者並未按 X（例如另一 App 正佔用系統 PiP 槽位），優雅讓位並退避重試回收，絕不終止翻譯階段。
            if UIApplication.shared.applicationState == .background && !self.isPausedForCurrentBackgroundStint {
                self.scheduleConflictRetry()
            }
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
                self.isPausedForCurrentBackgroundStint = false
                self.conflictRetryAttempt = 0
                self.cancelBackgroundTimers()
                self.onPausedForBackgroundStintChanged?(false)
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
            self.startConfirmationWorkItem?.cancel()
            self.startConfirmationWorkItem = nil

            if self.isStoppingSession || !self.isSessionActive {
                self.onActiveChanged?(false)
                self.teardown()
                return
            }

            self.onActiveChanged?(false)
            self.ensureHierarchyAttached()

            let isForegroundNow = (UIApplication.shared.applicationState == .active)
            if self.isRestoring || self.isDockingForForeground || isForegroundNow {
                self.isRestoring = false
                self.isDockingForForeground = false
                self.isPausedForCurrentBackgroundStint = false
                self.isSuspendedBySystem = false
                self.conflictRetryAttempt = 0
                self.cancelBackgroundTimers()
                self.onPausedForBackgroundStintChanged?(false)
                pictureInPictureController.canStartPictureInPictureAutomaticallyFromInline = true
                if isForegroundNow, self.needsContentSourceRefreshOnForeground,
                   let sourceView = self.dockedSourceView,
                   sourceView.window != nil,
                   let pipVC = self.pipVC {
                    self.needsContentSourceRefreshOnForeground = false
                    self.refreshContentSource(for: pictureInPictureController, sourceView: sourceView, pipVC: pipVC)
                }
                AppLog.pip.info("PiP stopped and docked to foreground bottom bar")
                return
            }

            // 背景下被停止且未經過 restoreUserInterface：區分「系統／他牌 PiP 衝突讓位」與「使用者主動按 X 隱藏」。
            let now = Date()
            let wasRecentlySuspended = self.isSuspendedBySystem
                || pictureInPictureController.isPictureInPictureSuspended
                || now.timeIntervalSince(self.lastSuspendedAt) < 5.0
            let hadRecentAudioConflict = now.timeIntervalSince(self.lastAudioConflictAt) < 2.5
            let pipBecameUnavailable = !pictureInPictureController.isPictureInPicturePossible
            let stoppedImmediatelyAfterStart = now.timeIntervalSince(self.lastPiPStartedAt) < 1.5
            let isSystemDisplacement = wasRecentlySuspended
                || hadRecentAudioConflict
                || pipBecameUnavailable
                || stoppedImmediatelyAfterStart

            if isSystemDisplacement {
                // 另一 App PiP（如 YouTube）搶佔系統唯一 PiP 槽位：優雅讓位並以退避節奏重試回收。
                if stoppedImmediatelyAfterStart {
                    // 剛啟動隨即被擠掉：直接拉高退避至上限 5 秒，絕不互搶。
                    self.conflictRetryAttempt = Self.conflictBackoffSchedule.count - 1
                } else if now.timeIntervalSince(self.lastPiPStartedAt) >= 4.0 {
                    self.conflictRetryAttempt = 0
                }
                self.isSuspendedBySystem = false
                AppLog.pip.info("PiP displaced by system/another app; yielding with backoff reclaim")
                self.scheduleConflictRetry()
                return
            }

            // 使用者主動按 PiP 上的 X：僅隱藏本次背景停留期間的浮窗，音訊擷取／辨識／翻譯持續執行，
            // 並全面抑制背景重試，直到下次「返回前景 → 再次切出背景」才恢復。
            self.isPausedForCurrentBackgroundStint = true
            self.needsContentSourceRefreshOnForeground = true
            self.conflictRetryAttempt = 0
            self.cancelBackgroundTimers()
            pictureInPictureController.canStartPictureInPictureAutomaticallyFromInline = false
            self.onPausedForBackgroundStintChanged?(true)
            AppLog.pip.info("PiP closed by user (x); paused for current background stint while capture/translation continue")
        }
    }
}
