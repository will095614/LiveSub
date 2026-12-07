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
/// - 返回前景：自動將 PiP 停駐回主畫面底部，並清除前一次背景的讓位／按 X 抑制狀態與重試排程；
///   若控制器曾遭系統衝突讓位、按 X 關閉或陷入異常狀態，於前景重建全新 PiP 控制器以確保下次切出必能恢復
/// - 點 PiP 關閉（X）：僅隱藏本次背景停留期間的 PiP，不停止廣播／辨識／翻譯；
///   直到下次「返回前景 → 再次切出背景」循環才會重新顯示 PiP
/// - 系統 PiP 衝突（如 YouTube PiP 搶佔系統唯一 PiP 槽位）：優雅讓位並以退避節奏（3–5 秒）重試回收，
///   絕不快速搶佔或形成重啟迴圈；使用者按 X 時全面抑制重試。
@MainActor
final class PiPManager: NSObject, AVPictureInPictureControllerDelegate {
    private enum AppForegroundPhase: String {
        case foregroundActive
        case resigningActive
        case background
        case enteringForeground

        static func current() -> AppForegroundPhase {
            switch UIApplication.shared.applicationState {
            case .active:
                return .foregroundActive
            case .inactive:
                return .resigningActive
            case .background:
                return .background
            @unknown default:
                return .foregroundActive
            }
        }
    }

    /// 單一固定舒適比例（約 2.22:1），直向與橫向皆易讀，內容依寬度自適應（不再於旋轉時重啟 PiP）。
    static let preferredPiPSize = CGSize(width: 400, height: 180)

    private static let backgroundStartFallbackDelay: TimeInterval = 0.35
    private static let startConfirmationTimeout: TimeInterval = 1.40
    private static let startingTransitionTimeout: TimeInterval = 3.00
    private static let dockCompletionFallbackDelay: TimeInterval = 0.65
    private static let controllerPossibleGracePeriod: TimeInterval = 0.80
    private static let minBackgroundRebuildInterval: TimeInterval = 3.50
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
    private var startingTransitionTimeoutWorkItem: DispatchWorkItem?
    private var postRebuildStartWorkItem: DispatchWorkItem?
    private var dockFallbackWorkItem: DispatchWorkItem?
    private var stopFallbackWorkItem: DispatchWorkItem?

    private var foregroundPhase: AppForegroundPhase = .foregroundActive
    private var isSessionActive = false
    private var isStoppingSession = false
    private var isStartingTransition = false
    private var isRestoring = false
    private var isDockingForForeground = false

    /// 使用者在本次背景停留期間主動按 X 隱藏 PiP；下次回到前景時重設為 false。
    private var isSuppressedByUserX = false
    /// 本次背景停留期間曾遭系統或他牌 App（如 YouTube）PiP 搶佔／讓位；下次回到前景或重新成功啟動時重設為 false。
    private var isDisplacedBySystem = false
    /// 目前控制器是否處於系統暫停狀態（isPictureInPictureSuspended）。
    private var isSuspendedBySystem = false

    /// 曾遭系統衝突讓位、按 X 關閉、啟動失敗或異常停駐後，於前景重建全新 AVPictureInPictureController 以清除過期狀態。
    private var needsControllerRebuildOnForeground = false
    /// 背景啟動嘗試未確認或 isPictureInPicturePossible 卡在 false 時，下次背景重試前重建控制器。
    private var needsControllerRebuildBeforeNextStart = false
    /// 背景重建完成後等待 isPictureInPicturePossible 轉為 true 即刻觸發一次新鮮啟動。
    private var pendingStartAfterRebuild = false

    private var lastSuspendedAt: Date = .distantPast
    private var lastAudioConflictAt: Date = .distantPast
    private var lastPiPStartedAt: Date = .distantPast
    private var lastControllerCreatedAt: Date = .distantPast
    private var lastBackgroundRebuildAt: Date = .distantPast
    private var lastObservedPossible = false
    private var conflictRetryAttempt = 0

    var onFailed: ((String) -> Void)?
    var onActiveChanged: ((Bool) -> Void)?
    var onPausedForBackgroundStintChanged: ((Bool) -> Void)?

    var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }
    var isActive: Bool {
        (pipController?.isPictureInPictureActive ?? false) && !isSuspendedBySystem
    }

    private var isInForeground: Bool {
        foregroundPhase == .foregroundActive
            || foregroundPhase == .enteringForeground
            || UIApplication.shared.applicationState == .active
    }

    private var isInBackground: Bool {
        foregroundPhase == .background
            || UIApplication.shared.applicationState == .background
    }

    deinit {
        possibleObservation?.invalidate()
        suspendedObservation?.invalidate()
        backgroundStartFallbackWorkItem?.cancel()
        conflictRetryWorkItem?.cancel()
        startConfirmationWorkItem?.cancel()
        startingTransitionTimeoutWorkItem?.cancel()
        postRebuildStartWorkItem?.cancel()
        dockFallbackWorkItem?.cancel()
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
            AudioSessionManager.resumeBackgroundKeepalive()
        } catch {
            onFailed?("Audio Session 設定失敗：\(error.localizedDescription)")
            return
        }

        foregroundPhase = AppForegroundPhase.current()
        isSessionActive = true
        isStoppingSession = false
        isStartingTransition = false
        isRestoring = false
        isDockingForForeground = false
        isSuppressedByUserX = false
        isDisplacedBySystem = false
        isSuspendedBySystem = false
        needsControllerRebuildOnForeground = false
        needsControllerRebuildBeforeNextStart = false
        pendingStartAfterRebuild = false
        lastSuspendedAt = .distantPast
        lastAudioConflictAt = .distantPast
        lastPiPStartedAt = .distantPast
        lastControllerCreatedAt = .distantPast
        lastBackgroundRebuildAt = .distantPast
        conflictRetryAttempt = 0
        pendingContent = AnyView(content)

        addLifecycleObservers()
        onPausedForBackgroundStintChanged?(false)
        onActiveChanged?(false)
        AppLog.pip.info("PiP state: session begun (phase=\(self.foregroundPhase.rawValue, privacy: .public))")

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
            if viewChanged && isInForeground {
                rebuildController(reason: "source-view-changed")
            }
        }
    }

    /// 系統媒體服務重置後重建 PiP 控制器。
    func handleMediaServicesReset() {
        guard isSessionActive, !isStoppingSession else { return }
        AppLog.pip.notice("PiP state: rebuilding after media services reset (phase=\(self.foregroundPhase.rawValue, privacy: .public))")
        isDisplacedBySystem = false
        isSuspendedBySystem = false
        needsControllerRebuildOnForeground = false
        needsControllerRebuildBeforeNextStart = false
        if isInBackground && !isSuppressedByUserX {
            pendingStartAfterRebuild = true
            rebuildController(reason: "media-services-reset")
            let delay = (pipController?.isPictureInPicturePossible == true) ? 0.15 : 0.90
            schedulePostRebuildStart(delay: delay, isConflictReclaim: false)
        } else {
            rebuildController(reason: "media-services-reset")
        }
    }

    /// 結束整個翻譯階段：立刻關閉 PiP 並釋放所有資源與監聽器。
    func stop() {
        AppLog.pip.info("PiP state: stopping session (active=\(self.pipController?.isPictureInPictureActive ?? false))")
        isSessionActive = false
        isStoppingSession = true
        isStartingTransition = false
        isRestoring = false
        isDockingForForeground = false
        isSuppressedByUserX = false
        isDisplacedBySystem = false
        isSuspendedBySystem = false
        needsControllerRebuildOnForeground = false
        needsControllerRebuildBeforeNextStart = false
        pendingStartAfterRebuild = false
        conflictRetryAttempt = 0

        cancelBackgroundTimers()
        cancelStartingTransitionTimeout()
        dockFallbackWorkItem?.cancel()
        dockFallbackWorkItem = nil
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

    // MARK: - Controller Setup, Rebuild & Hierarchy

    @discardableResult
    private func setupControllerIfReady() -> Bool {
        guard isSessionActive, !isStoppingSession, pipController == nil else { return false }
        guard let sourceView = dockedSourceView,
              sourceView.window != nil,
              !sourceView.bounds.isEmpty,
              let content = pendingContent else {
            return false
        }
        guard let parentVC = findNearestViewController(for: sourceView) ?? activeWindowAndRootViewController()?.1 else {
            return false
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
        controller.canStartPictureInPictureAutomaticallyFromInline = !isSuppressedByUserX
        controller.delegate = self

        self.hostParentVC = parentVC
        self.pipVC = pipVC
        self.hostController = host
        self.pipController = controller
        self.lastControllerCreatedAt = Date()
        self.needsControllerRebuildOnForeground = false

        observeControllerState(controller)
        AppLog.pip.info("PiP state: controller prepared (possible=\(controller.isPictureInPicturePossible), autoInline=\(controller.canStartPictureInPictureAutomaticallyFromInline), phase=\(self.foregroundPhase.rawValue, privacy: .public))")

        // 前景時絕不啟動浮窗；若建立當下已處於背景且使用者未按 X 且未由重建啟動流程接管，才安排背景啟動。
        if isInBackground && !isInForeground && !isSuppressedByUserX && !pendingStartAfterRebuild {
            scheduleBackgroundStartFallback()
        }
        return true
    }

    /// 完整重建 AVPictureInPictureController 與 AVPictureInPictureVideoCallViewController，
    /// 徹底清除系統衝突讓位或按 X 後殘留的異常狀態（例如 isPictureInPicturePossible 卡在 false 或代理失效）。
    private func rebuildController(reason: String) {
        guard isSessionActive, !isStoppingSession else { return }
        AppLog.pip.info("PiP state: rebuilding controller (reason=\(reason, privacy: .public), phase=\(self.foregroundPhase.rawValue, privacy: .public))")

        possibleObservation?.invalidate()
        possibleObservation = nil
        suspendedObservation?.invalidate()
        suspendedObservation = nil
        dockFallbackWorkItem?.cancel()
        dockFallbackWorkItem = nil
        cancelStartingTransitionTimeout()
        startConfirmationWorkItem?.cancel()
        startConfirmationWorkItem = nil
        postRebuildStartWorkItem?.cancel()
        postRebuildStartWorkItem = nil

        isStartingTransition = false
        isRestoring = false
        isDockingForForeground = false
        isSuspendedBySystem = false

        if let oldController = pipController {
            oldController.canStartPictureInPictureAutomaticallyFromInline = false
            oldController.delegate = nil
            if oldController.isPictureInPictureActive {
                oldController.stopPictureInPicture()
            }
            pipController = nil
        }
        if let host = hostController {
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
            hostController = nil
        }
        if let oldPipVC = pipVC {
            if oldPipVC.parent != nil {
                oldPipVC.willMove(toParent: nil)
                oldPipVC.view.removeFromSuperview()
                oldPipVC.removeFromParent()
            } else {
                oldPipVC.view.removeFromSuperview()
            }
            pipVC = nil
        }
        hostParentVC = nil

        try? AudioSessionManager.activateForPiP()
        AudioSessionManager.resumeBackgroundKeepalive()

        let created = setupControllerIfReady()
        if !created {
            // 若此刻 sourceView 尚未完成掛載，保留旗標待 attachDockedSourceView 或 didBecomeActive 補建。
            needsControllerRebuildOnForeground = true
            AppLog.pip.notice("PiP state: controller rebuild deferred (source view not ready yet)")
        }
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
        if possible != previouslyPossible {
            AppLog.pip.info("PiP state: possible changed \(previouslyPossible) -> \(possible) (phase=\(self.foregroundPhase.rawValue, privacy: .public), pendingRebuildStart=\(self.pendingStartAfterRebuild))")
        }

        guard possible,
              isInBackground,
              !isInForeground,
              !isSuppressedByUserX,
              !isStartingTransition,
              !isSuspendedBySystem,
              pipController?.isPictureInPictureActive != true else {
            return
        }

        if pendingStartAfterRebuild {
            pendingStartAfterRebuild = false
            schedulePostRebuildStart(delay: 0.12, isConflictReclaim: isDisplacedBySystem)
        } else if !previouslyPossible && conflictRetryWorkItem != nil {
            scheduleConflictRetry(overrideDelay: 2.0, reason: "possible-recovered")
        }
    }

    private func handleSuspendedChanged(_ suspended: Bool) {
        guard isSessionActive, !isStoppingSession else { return }
        let previouslySuspended = isSuspendedBySystem
        isSuspendedBySystem = suspended

        if suspended {
            if isInForeground {
                needsControllerRebuildOnForeground = true
                AppLog.pip.info("PiP state: controller reported suspended while foreground; marked for rebuild")
                return
            }
            lastSuspendedAt = Date()
            isDisplacedBySystem = true
            needsControllerRebuildOnForeground = true
            // 系統因另一 App PiP（如 YouTube / FaceTime）暫停我方浮窗：優雅讓位，不搶佔、不停止。
            cancelBackgroundTimers()
            onActiveChanged?(false)
            if !previouslySuspended {
                AppLog.pip.info("PiP state: stopped-by-system/displaced (suspended=true, active=\(self.pipController?.isPictureInPictureActive ?? false), possible=\(self.pipController?.isPictureInPicturePossible ?? false)); yielding gracefully")
            }
        } else if previouslySuspended {
            let activeNow = (pipController?.isPictureInPictureActive ?? false)
            if activeNow && !isInForeground {
                isDisplacedBySystem = false
                onActiveChanged?(true)
                AppLog.pip.info("PiP state: resumed automatically after system suspension")
            } else if !activeNow
                && isInBackground
                && !isInForeground
                && !isSuppressedByUserX
                && !isStartingTransition {
                AppLog.pip.info("PiP state: system suspension ended while inactive; scheduling reclaim retry")
                scheduleConflictRetry(reason: "suspension-ended")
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
                self?.handleForegroundEntry(didBecomeActive: false)
            }
        }

        let didBecomeActive = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Self.onMain {
                self?.handleForegroundEntry(didBecomeActive: true)
            }
        }

        let willResignActive = center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Self.onMain {
                self?.handleWillResignActive()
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
            willResignActive,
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

    private func handleWillResignActive() {
        guard isSessionActive, !isStoppingSession else { return }
        foregroundPhase = .resigningActive
        if !isSuppressedByUserX, let controller = pipController, !controller.isPictureInPictureActive {
            controller.canStartPictureInPictureAutomaticallyFromInline = true
        }
    }

    private func handleForegroundEntry(didBecomeActive: Bool) {
        guard isSessionActive, !isStoppingSession else { return }

        foregroundPhase = didBecomeActive ? .foregroundActive : .enteringForeground

        let clearedDisplaced = isDisplacedBySystem
        let clearedSuspended = isSuspendedBySystem
        let clearedSuppressedByX = isSuppressedByUserX
        let cancelledRetries = (backgroundStartFallbackWorkItem != nil
            || conflictRetryWorkItem != nil
            || startConfirmationWorkItem != nil
            || postRebuildStartWorkItem != nil)

        // 返回前景時一律清除前一次背景的讓位、系統暫停、按 X 抑制狀態與所有背景重試計時器。
        cancelBackgroundTimers()
        conflictRetryAttempt = 0
        isDisplacedBySystem = false
        isSuspendedBySystem = false
        needsControllerRebuildBeforeNextStart = false
        pendingStartAfterRebuild = false

        if isSuppressedByUserX {
            isSuppressedByUserX = false
            needsControllerRebuildOnForeground = true
            onPausedForBackgroundStintChanged?(false)
        }
        if clearedDisplaced || clearedSuspended {
            needsControllerRebuildOnForeground = true
        }

        // 先確保 AudioSession 與靜音保活於前景即處於作用中，再檢查或重建 PiP 控制器。
        try? AudioSessionManager.activateForPiP()
        AudioSessionManager.resumeBackgroundKeepalive()

        AppLog.pip.info("PiP state: foreground entry (didBecomeActive=\(didBecomeActive), clearedDisplaced=\(clearedDisplaced), clearedSuspended=\(clearedSuspended), clearedX=\(clearedSuppressedByX), cancelledRetries=\(cancelledRetries), needsRebuild=\(self.needsControllerRebuildOnForeground))")

        guard let controller = pipController else {
            setupControllerIfReady()
            return
        }

        // 前景期間絕不可存在浮動 PiP：立即停駐回底部；若控制器原為系統暫停／讓位狀態則標記停駐後重建，並設逾時防卡死。
        if controller.isPictureInPictureActive || isStartingTransition {
            if controller.isPictureInPictureSuspended || clearedDisplaced || clearedSuspended {
                needsControllerRebuildOnForeground = true
            }
            if !isRestoring {
                isDockingForForeground = true
                controller.canStartPictureInPictureAutomaticallyFromInline = false
                controller.stopPictureInPicture()
                scheduleDockFallback()
                AppLog.pip.info("PiP state: docking active PiP on foreground entry (active=\(controller.isPictureInPictureActive), suspended=\(controller.isPictureInPictureSuspended), starting=\(self.isStartingTransition))")
            }
            return
        }

        dockFallbackWorkItem?.cancel()
        dockFallbackWorkItem = nil
        isDockingForForeground = false
        isRestoring = false

        let controllerAge = Date().timeIntervalSince(lastControllerCreatedAt)
        let isStuckUnavailable = !controller.isPictureInPicturePossible && controllerAge >= Self.controllerPossibleGracePeriod
        let isStuckSuspended = controller.isPictureInPictureSuspended

        if needsControllerRebuildOnForeground || isStuckUnavailable || isStuckSuspended {
            let reason = needsControllerRebuildOnForeground
                ? "foreground-after-displace-or-x"
                : (isStuckSuspended ? "foreground-stuck-suspended" : "foreground-possible-stuck-false")
            rebuildController(reason: reason)
            return
        }

        ensureHierarchyAttached()
        controller.canStartPictureInPictureAutomaticallyFromInline = true
    }

    private func handleDidEnterBackground() {
        guard isSessionActive, !isStoppingSession else { return }

        foregroundPhase = .background
        dockFallbackWorkItem?.cancel()
        dockFallbackWorkItem = nil
        isDockingForForeground = false

        // 若使用者已在本次背景期間按 X，保持隱藏，絕不重試。
        guard !isSuppressedByUserX else {
            cancelBackgroundTimers()
            AppLog.pip.info("PiP state: background entry skipped (suppressed by user x)")
            return
        }

        conflictRetryAttempt = 0
        try? AudioSessionManager.activateForPiP()
        AudioSessionManager.resumeBackgroundKeepalive()

        AppLog.pip.info("PiP state: background entry (hasController=\(self.pipController != nil), active=\(self.pipController?.isPictureInPictureActive ?? false), possible=\(self.pipController?.isPictureInPicturePossible ?? false), suspended=\(self.pipController?.isPictureInPictureSuspended ?? false), starting=\(self.isStartingTransition), needsRebuild=\(self.needsControllerRebuildOnForeground || self.needsControllerRebuildBeforeNextStart))")

        guard let controller = pipController else {
            pendingStartAfterRebuild = true
            if setupControllerIfReady() {
                let delay = (pipController?.isPictureInPicturePossible == true) ? 0.15 : 0.90
                schedulePostRebuildStart(delay: delay, isConflictReclaim: false)
            }
            return
        }

        if controller.isPictureInPictureActive && !controller.isPictureInPictureSuspended && !isSuspendedBySystem {
            AppLog.pip.info("PiP state: already visibly active on background entry")
            return
        }

        if isStartingTransition {
            if startingTransitionTimeoutWorkItem == nil {
                scheduleStartingTransitionTimeout()
            }
            AppLog.pip.info("PiP state: start transition already in flight on background entry")
            return
        }

        let controllerAge = Date().timeIntervalSince(lastControllerCreatedAt)
        let controllerUnhealthy = needsControllerRebuildOnForeground
            || needsControllerRebuildBeforeNextStart
            || controller.isPictureInPictureSuspended
            || isSuspendedBySystem
            || (!controller.isPictureInPicturePossible && controllerAge >= Self.controllerPossibleGracePeriod)

        if controllerUnhealthy {
            lastBackgroundRebuildAt = Date()
            needsControllerRebuildOnForeground = false
            needsControllerRebuildBeforeNextStart = false
            pendingStartAfterRebuild = true
            rebuildController(reason: "background-entry-unhealthy")
            let delay = (pipController?.isPictureInPicturePossible == true) ? 0.15 : 0.90
            schedulePostRebuildStart(delay: delay, isConflictReclaim: false)
            return
        }

        controller.canStartPictureInPictureAutomaticallyFromInline = true
        // 系統的 canStartPictureInPictureAutomaticallyFromInline 通常已於切出瞬間觸發；
        // 若未觸發（例如裝置關閉自動 PiP、剛重建尚未自動觸發或另一 App 正佔用槽位），短延遲後補發全新背景啟動。
        scheduleBackgroundStartFallback()
    }

    // MARK: - Background Auto-Start & Conflict Backoff Reclaim

    private func scheduleBackgroundStartFallback() {
        backgroundStartFallbackWorkItem?.cancel()
        AppLog.pip.info("PiP state: retry scheduled in \(Self.backgroundStartFallbackDelay, format: .fixed(precision: 2))s (attempt=0, reason=background-start-fallback)")
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.backgroundStartFallbackWorkItem = nil
            AppLog.pip.info("PiP state: retry fired (attempt=0, reason=background-start-fallback)")
            self.attemptBackgroundStart(isConflictReclaim: false)
        }
        backgroundStartFallbackWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.backgroundStartFallbackDelay, execute: item)
    }

    private func schedulePostRebuildStart(delay: TimeInterval, isConflictReclaim: Bool) {
        postRebuildStartWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.postRebuildStartWorkItem = nil
            self.pendingStartAfterRebuild = false
            AppLog.pip.info("PiP state: retry fired (attempt=0, reason=post-rebuild-start)")
            self.attemptBackgroundStart(isConflictReclaim: isConflictReclaim)
        }
        postRebuildStartWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func scheduleConflictRetry(overrideDelay: TimeInterval? = nil, reason: String = "conflict-backoff") {
        guard isSessionActive,
              !isStoppingSession,
              !isSuppressedByUserX,
              !isSuspendedBySystem,
              isInBackground,
              !isInForeground else {
            cancelBackgroundTimers()
            return
        }
        if let controller = pipController,
           controller.isPictureInPictureActive && !controller.isPictureInPictureSuspended {
            return
        }
        guard !isStartingTransition else {
            return
        }

        conflictRetryWorkItem?.cancel()
        let delay: TimeInterval
        let attemptNumber: Int
        if let overrideDelay {
            delay = overrideDelay
            attemptNumber = conflictRetryAttempt
        } else {
            let idx = min(conflictRetryAttempt, Self.conflictBackoffSchedule.count - 1)
            delay = Self.conflictBackoffSchedule[idx]
            attemptNumber = conflictRetryAttempt + 1
            conflictRetryAttempt = min(conflictRetryAttempt + 1, Self.conflictBackoffSchedule.count - 1)
        }

        AppLog.pip.info("PiP state: retry scheduled in \(delay, format: .fixed(precision: 1))s (attempt=\(attemptNumber), reason=\(reason, privacy: .public))")
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.conflictRetryWorkItem = nil
            AppLog.pip.info("PiP state: retry fired (attempt=\(attemptNumber), reason=\(reason, privacy: .public))")
            self.attemptBackgroundStart(isConflictReclaim: true)
        }
        conflictRetryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func attemptBackgroundStart(isConflictReclaim: Bool) {
        guard isSessionActive,
              !isStoppingSession,
              !isSuppressedByUserX,
              isInBackground,
              !isInForeground else {
            return
        }
        if let controller = pipController,
           controller.isPictureInPictureActive && !controller.isPictureInPictureSuspended && !isSuspendedBySystem {
            return
        }
        guard !isStartingTransition else { return }

        try? AudioSessionManager.activateForPiP()
        AudioSessionManager.resumeBackgroundKeepalive()

        let now = Date()
        let controllerAge = now.timeIntervalSince(lastControllerCreatedAt)
        let canRebuildNow = now.timeIntervalSince(lastBackgroundRebuildAt) >= Self.minBackgroundRebuildInterval
        let missingController = (pipController == nil)
        let stuckUnavailable = (pipController?.isPictureInPicturePossible == false) && controllerAge >= Self.controllerPossibleGracePeriod
        let stuckSuspended = (pipController?.isPictureInPictureSuspended == true) || isSuspendedBySystem
        let explicitRebuildNeeded = needsControllerRebuildOnForeground || needsControllerRebuildBeforeNextStart

        if missingController || (canRebuildNow && (stuckUnavailable || stuckSuspended || explicitRebuildNeeded)) {
            let reason = missingController
                ? "bg-missing-controller"
                : (stuckSuspended ? "bg-stuck-suspended" : (stuckUnavailable ? "bg-possible-stuck-false" : "bg-explicit-recover"))
            lastBackgroundRebuildAt = now
            needsControllerRebuildOnForeground = false
            needsControllerRebuildBeforeNextStart = false
            pendingStartAfterRebuild = true
            rebuildController(reason: reason)
            if pipController?.isPictureInPicturePossible == true {
                schedulePostRebuildStart(delay: 0.15, isConflictReclaim: isConflictReclaim)
            } else {
                // 等待新控制器透過 KVO 轉為 possible=true；若 0.9 秒內仍未就緒則回落至退避重試。
                schedulePostRebuildStart(delay: 0.90, isConflictReclaim: true)
            }
            return
        }

        guard let controller = pipController else {
            scheduleConflictRetry(reason: "controller-unavailable")
            return
        }

        guard controller.isPictureInPicturePossible else {
            if controllerAge >= Self.controllerPossibleGracePeriod {
                needsControllerRebuildBeforeNextStart = true
            }
            AppLog.pip.info("PiP state: start deferred (possible=false, reclaim=\(isConflictReclaim))")
            scheduleConflictRetry(reason: "possible-false")
            return
        }

        pendingStartAfterRebuild = false
        ensureHierarchyAttached()
        if let pipVC {
            pipVC.preferredContentSize = Self.preferredPiPSize
            pipVC.view.isHidden = false
            pipVC.view.alpha = 1
        }
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        AppLog.pip.info("PiP state: start attempt (reclaim=\(isConflictReclaim), possible=\(controller.isPictureInPicturePossible), active=\(controller.isPictureInPictureActive), suspended=\(controller.isPictureInPictureSuspended))")
        controller.startPictureInPicture()

        startConfirmationWorkItem?.cancel()
        let confirm = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.startConfirmationWorkItem = nil
            guard self.isSessionActive,
                  !self.isStoppingSession,
                  !self.isSuppressedByUserX,
                  !self.isSuspendedBySystem,
                  self.isInBackground,
                  !self.isInForeground,
                  self.pipController?.isPictureInPictureActive != true,
                  !self.isStartingTransition else {
                return
            }
            // 若本次啟動未成功取得 PiP 槽位（例如 YouTube PiP 仍佔用或舊控制器失效），標記重建並改採退避節奏重試。
            self.needsControllerRebuildBeforeNextStart = true
            AppLog.pip.notice("PiP state: start attempt unconfirmed after timeout; marking rebuild and scheduling retry")
            self.scheduleConflictRetry(reason: "start-unconfirmed")
        }
        startConfirmationWorkItem = confirm
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.startConfirmationTimeout, execute: confirm)
    }

    private func scheduleDockFallback() {
        dockFallbackWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.dockFallbackWorkItem = nil
            guard self.isSessionActive, !self.isStoppingSession, self.isInForeground else { return }
            let stillActiveOrStarting = (self.pipController?.isPictureInPictureActive ?? false)
                || self.isStartingTransition
                || self.isDockingForForeground
            guard stillActiveOrStarting else { return }
            AppLog.pip.notice("PiP state: docked fallback timeout; rebuilding wedged PiP controller")
            self.rebuildController(reason: "dock-timeout")
        }
        dockFallbackWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.dockCompletionFallbackDelay, execute: item)
    }

    private func scheduleStartingTransitionTimeout() {
        startingTransitionTimeoutWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.startingTransitionTimeoutWorkItem = nil
            guard self.isSessionActive, !self.isStoppingSession, self.isStartingTransition else { return }
            self.isStartingTransition = false
            self.needsControllerRebuildOnForeground = true
            self.needsControllerRebuildBeforeNextStart = true
            AppLog.pip.notice("PiP state: starting transition timed out; resetting stuck transition")
            if self.isInForeground {
                self.rebuildController(reason: "starting-transition-timeout-fg")
            } else if self.isInBackground && !self.isSuppressedByUserX {
                self.scheduleConflictRetry(reason: "starting-transition-timeout")
            }
        }
        startingTransitionTimeoutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.startingTransitionTimeout, execute: item)
    }

    private func cancelStartingTransitionTimeout() {
        startingTransitionTimeoutWorkItem?.cancel()
        startingTransitionTimeoutWorkItem = nil
    }

    private func cancelBackgroundTimers() {
        backgroundStartFallbackWorkItem?.cancel()
        backgroundStartFallbackWorkItem = nil
        conflictRetryWorkItem?.cancel()
        conflictRetryWorkItem = nil
        startConfirmationWorkItem?.cancel()
        startConfirmationWorkItem = nil
        postRebuildStartWorkItem?.cancel()
        postRebuildStartWorkItem = nil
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
        isSuppressedByUserX = false
        isDisplacedBySystem = false
        isSuspendedBySystem = false
        needsControllerRebuildOnForeground = false
        needsControllerRebuildBeforeNextStart = false
        pendingStartAfterRebuild = false
        conflictRetryAttempt = 0
        pendingContent = nil

        cancelBackgroundTimers()
        cancelStartingTransitionTimeout()
        dockFallbackWorkItem?.cancel()
        dockFallbackWorkItem = nil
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
            self.pendingStartAfterRebuild = false
            self.cancelBackgroundTimers()
            self.scheduleStartingTransitionTimeout()
            self.pipVC?.view.isHidden = false
            self.pipVC?.view.alpha = 1
            AppLog.pip.info("PiP state: will start (phase=\(self.foregroundPhase.rawValue, privacy: .public))")
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        let controllerID = ObjectIdentifier(pictureInPictureController)
        Self.onMain { [weak self] in
            guard let self, self.pipController.map(ObjectIdentifier.init) == controllerID else { return }
            self.isStartingTransition = false
            self.cancelStartingTransitionTimeout()
            self.isRestoring = false
            self.isDockingForForeground = false
            self.pendingStartAfterRebuild = false
            self.cancelBackgroundTimers()

            if self.isStoppingSession || !self.isSessionActive {
                pictureInPictureController.stopPictureInPicture()
                return
            }

            // 前景作用中或正在回到前景時絕不允許存在浮動 PiP（防範快速切出又立刻切回的競態）。
            if self.isInForeground {
                self.isDockingForForeground = true
                pictureInPictureController.stopPictureInPicture()
                self.scheduleDockFallback()
                AppLog.pip.info("PiP state: started while foreground; docking immediately")
                return
            }

            self.lastPiPStartedAt = Date()
            let suspendedNow = pictureInPictureController.isPictureInPictureSuspended
            self.isSuspendedBySystem = suspendedNow
            if suspendedNow {
                self.isDisplacedBySystem = true
                self.needsControllerRebuildOnForeground = true
            } else {
                self.isDisplacedBySystem = false
                self.needsControllerRebuildBeforeNextStart = false
                self.conflictRetryAttempt = 0
            }
            self.onActiveChanged?(!suspendedNow)
            AppLog.pip.info("PiP state: started in background (suspended=\(suspendedNow))")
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
            self.cancelStartingTransitionTimeout()
            self.startConfirmationWorkItem?.cancel()
            self.startConfirmationWorkItem = nil

            guard self.isSessionActive, !self.isStoppingSession else { return }

            self.needsControllerRebuildOnForeground = true
            self.needsControllerRebuildBeforeNextStart = true
            AppLog.pip.notice("PiP state: start failed: \(message, privacy: .public)")
            self.onActiveChanged?(false)

            // 若在背景且使用者並未按 X（例如另一 App 正佔用系統 PiP 槽位），優雅讓位並退避重試回收，絕不終止翻譯階段。
            if self.isInBackground && !self.isInForeground && !self.isSuppressedByUserX {
                self.scheduleConflictRetry(reason: "start-failed")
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
                self.isSuppressedByUserX = false
                self.isDisplacedBySystem = false
                self.isSuspendedBySystem = false
                self.conflictRetryAttempt = 0
                self.cancelBackgroundTimers()
                self.onPausedForBackgroundStintChanged?(false)
                AppLog.pip.info("PiP state: restore requested; docking to foreground")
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
            self.cancelStartingTransitionTimeout()
            self.startConfirmationWorkItem?.cancel()
            self.startConfirmationWorkItem = nil
            self.dockFallbackWorkItem?.cancel()
            self.dockFallbackWorkItem = nil

            if self.isStoppingSession || !self.isSessionActive {
                self.onActiveChanged?(false)
                self.teardown()
                return
            }

            self.onActiveChanged?(false)
            self.ensureHierarchyAttached()

            let isForegroundDock = self.isRestoring
                || self.isDockingForForeground
                || self.isInForeground
            if isForegroundDock {
                let shouldRebuild = self.needsControllerRebuildOnForeground
                    || self.isDisplacedBySystem
                    || self.isSuspendedBySystem
                    || pictureInPictureController.isPictureInPictureSuspended
                    || !pictureInPictureController.isPictureInPicturePossible
                self.isRestoring = false
                self.isDockingForForeground = false
                self.isSuppressedByUserX = false
                self.isDisplacedBySystem = false
                self.isSuspendedBySystem = false
                self.conflictRetryAttempt = 0
                self.cancelBackgroundTimers()
                self.onPausedForBackgroundStintChanged?(false)
                pictureInPictureController.canStartPictureInPictureAutomaticallyFromInline = true
                AppLog.pip.info("PiP state: docked to foreground bottom bar (rebuildAfterDock=\(shouldRebuild))")
                if shouldRebuild {
                    // 保留重建旗標並於下一個 Main Queue 回合重建，避免在 AVKit delegate 回呼堆疊內同步釋放原控制器。
                    self.needsControllerRebuildOnForeground = true
                    DispatchQueue.main.async { [weak self] in
                        guard let self,
                              self.isSessionActive,
                              !self.isStoppingSession,
                              self.needsControllerRebuildOnForeground,
                              self.pipController?.isPictureInPictureActive != true,
                              !self.isStartingTransition else { return }
                        self.rebuildController(reason: "dock-completed-refresh")
                    }
                }
                return
            }

            // 背景下被停止且未經過 restoreUserInterface：區分「系統／他牌 PiP 衝突讓位」與「使用者主動按 X 隱藏」。
            let now = Date()
            let wasRecentlySuspended = self.isSuspendedBySystem
                || self.isDisplacedBySystem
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
                // 另一 App PiP（如 YouTube）搶佔系統唯一 PiP 槽位：優雅讓位並以退避節奏重試回收，同時標記下次前景重建控制器。
                self.isDisplacedBySystem = true
                self.needsControllerRebuildOnForeground = true
                self.needsControllerRebuildBeforeNextStart = true
                if stoppedImmediatelyAfterStart {
                    // 剛啟動隨即被擠掉：直接拉高退避至上限 5 秒，絕不互搶。
                    self.conflictRetryAttempt = Self.conflictBackoffSchedule.count - 1
                } else if now.timeIntervalSince(self.lastPiPStartedAt) >= 4.0 {
                    self.conflictRetryAttempt = 0
                }
                self.isSuspendedBySystem = false
                AppLog.pip.info("PiP state: stopped-by-system/displaced (wasSuspended=\(wasRecentlySuspended), audioConflict=\(hadRecentAudioConflict), unavailable=\(pipBecameUnavailable), immediate=\(stoppedImmediatelyAfterStart)); yielding with backoff reclaim")
                self.scheduleConflictRetry(reason: "displaced")
                return
            }

            // 使用者主動按 PiP 上的 X：僅隱藏本次背景停留期間的浮窗，音訊擷取／辨識／翻譯持續執行，
            // 並全面抑制背景重試，直到下次「返回前景 → 再次切出背景」才恢復。
            self.isSuppressedByUserX = true
            self.isDisplacedBySystem = false
            self.needsControllerRebuildOnForeground = true
            self.conflictRetryAttempt = 0
            self.cancelBackgroundTimers()
            pictureInPictureController.canStartPictureInPictureAutomaticallyFromInline = false
            self.onPausedForBackgroundStintChanged?(true)
            AppLog.pip.info("PiP state: x pressed by user; suppressed until next foreground->background cycle")
        }
    }
}
