import AVFoundation
import AVKit
import QuartzCore
import SwiftUI
import UIKit

/// 追蹤 PiP 內容視圖的實際尺寸與方向轉場，協助偵測手動捏合縮放與螢幕旋轉。
private final class SubtitlePiPViewController: AVPictureInPictureVideoCallViewController {
    var onLayoutBoundsChanged: ((CGSize, UIWindowScene?) -> Void)?
    var onTransitionCompleted: ((CGSize, UIWindowScene?) -> Void)?

    private var lastReportedBoundsSize: CGSize = .zero
    private var lastReportedInterfaceOrientation: UIInterfaceOrientation?

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        let scene = view.window?.windowScene
        let interfaceOrientation = scene?.interfaceOrientation

        // 字幕更新會高頻觸發 viewDidLayoutSubviews；尺寸與介面方向未改變時直接略過，避免無謂的主執行緒場景掃描
        let sizeChanged = abs(size.width - lastReportedBoundsSize.width) > 0.5
            || abs(size.height - lastReportedBoundsSize.height) > 0.5
        let orientationChanged = interfaceOrientation != lastReportedInterfaceOrientation
        guard sizeChanged || orientationChanged else { return }

        lastReportedBoundsSize = size
        lastReportedInterfaceOrientation = interfaceOrientation
        onLayoutBoundsChanged?(size, scene)
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            let currentSize = self.view.bounds.size
            let scene = self.view.window?.windowScene
            self.lastReportedBoundsSize = currentSize
            self.lastReportedInterfaceOrientation = scene?.interfaceOrientation
            self.onTransitionCompleted?(currentSize, scene)
        }
    }
}

/// PiP 浮窗管理：用 AVPictureInPictureVideoCallViewController 呈現任意 SwiftUI 內容，
/// 這是 iPhone 上唯一合法的跨 App 浮動畫面。
/// 支援依直向／橫向自動調整 preferredContentSize，並在 PiP 活躍期間透過 delegate-driven 停止並重啟 PiP
/// 讓 AVKit／Pegasus 套用新方向長寬比，同時尊重使用者手動捏合縮放的尺寸檔位並保留全部字幕與翻譯狀態。
@MainActor
final class PiPManager: NSObject, AVPictureInPictureControllerDelegate {
    private enum PiPOrientation: Equatable {
        case portrait
        case landscape

        /// 直向窄而偏高（360x200，適合多行換行），橫向寬扁字幕條（640x160，較大字級、較少行數）。
        var basePreferredSize: CGSize {
            switch self {
            case .portrait:
                return CGSize(width: 360, height: 200)
            case .landscape:
                return CGSize(width: 640, height: 160)
            }
        }
    }

    /// 對應系統 PiP 捏合縮放的三個視覺檔位，供方向切換重啟後還原最接近的系統檔位。
    private enum PiPSizeTier: Equatable {
        case compact
        case medium
        case expanded

        var scaleMultiplier: CGFloat {
            switch self {
            case .compact:
                return 0.70
            case .medium:
                return 1.00
            case .expanded:
                return 1.35
            }
        }

        static func closest(forEffectiveScale scale: CGFloat) -> PiPSizeTier {
            if scale < 0.84 {
                return .compact
            }
            if scale > 1.18 {
                return .expanded
            }
            return .medium
        }
    }

    private enum OrientationRestartPhase: Equatable {
        case idle
        case waitingForStop
        case restartingStart
    }

    private enum OrientationTrigger {
        case deviceNotification
        case pipSceneOrBounds
        case lifecycle
    }

    private static let initialStartDelay: TimeInterval = 0.15
    private static let restartStartDelay: TimeInterval = 0.20
    private static let kvoSettleDelay: TimeInterval = 0.08
    private static let retryInterval: TimeInterval = 0.30
    private static let startConfirmationDelay: TimeInterval = 0.65
    private static let maxStartAttempts = 20
    private static let maxRestartAttempts = 10
    private static let maxStartTimeout: TimeInterval = 8.0
    private static let maxRestartTimeout: TimeInterval = 4.5
    private static let orientationDebounceDelay: TimeInterval = 0.25
    private static let minRestartInterval: TimeInterval = 0.65
    private static let restartStopFallbackDelay: TimeInterval = 2.0

    private var pipController: AVPictureInPictureController?
    private var pipVC: SubtitlePiPViewController?
    private var hostController: UIViewController?
    private var sourceView: UIView?
    private var sourceViewConstraints: [NSLayoutConstraint] = []
    private var sourceViewWidthConstraint: NSLayoutConstraint?
    private var sourceViewHeightConstraint: NSLayoutConstraint?
    private weak var hostParentVC: UIViewController?

    private var possibleObservation: NSKeyValueObservation?
    private var orientationObservers: [NSObjectProtocol] = []
    private var isGeneratingOrientationNotifications = false

    private var startRetryWorkItem: DispatchWorkItem?
    private var startTimeoutWorkItem: DispatchWorkItem?
    private var stopFallbackWorkItem: DispatchWorkItem?
    private var baselineCaptureWorkItem: DispatchWorkItem?
    private var orientationRestartDebounceWorkItem: DispatchWorkItem?
    private var restartStopFallbackWorkItem: DispatchWorkItem?

    private var pendingStart = false
    private var isStartingTransition = false
    private var startAttempts = 0
    private var didCallStartPictureInPicture = false
    private var isRestoring = false
    private var isStopping = false
    private var isActiveStartForOrientationRestart = false

    // 方向與重啟協調狀態
    private var currentOrientation: PiPOrientation = .portrait
    private var appliedPiPOrientation: PiPOrientation = .portrait
    private var startingPiPOrientation: PiPOrientation = .portrait
    private var currentPreferredSize: CGSize = PiPOrientation.portrait.basePreferredSize
    private var orientationRestartPhase: OrientationRestartPhase = .idle
    private var scheduledRestartTargetOrientation: PiPOrientation?
    private var lastOrientationRestartDate: Date = .distantPast
    private var needsRestartWhenForegroundActive = false

    // 各方向訊號的最後已知值（僅在訊號實際變化時觸發，避免方向鎖定時不同來源互相震盪成迴圈）
    private var lastObservedDeviceOrientation: PiPOrientation?
    private var lastObservedPiPSceneOrientation: PiPOrientation?
    private var lastObservedScreenOrientation: PiPOrientation?

    // 使用者手動捏合縮放狀態
    private var userSizeTier: PiPSizeTier = .medium
    private var settledPiPSizeTier: PiPSizeTier = .medium
    private var baselineActivePiPSize: CGSize?
    private var lastObservedActivePiPSize: CGSize?
    private var ignoreBoundsResizeUntil: Date = .distantPast

    var onStopped: (() -> Void)?
    var onFailed: ((String) -> Void)?
    var onActiveChanged: ((Bool) -> Void)?

    var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }
    var isActive: Bool { pipController?.isPictureInPictureActive ?? false }

    deinit {
        possibleObservation?.invalidate()
        startRetryWorkItem?.cancel()
        startTimeoutWorkItem?.cancel()
        stopFallbackWorkItem?.cancel()
        baselineCaptureWorkItem?.cancel()
        orientationRestartDebounceWorkItem?.cancel()
        restartStopFallbackWorkItem?.cancel()
        let center = NotificationCenter.default
        for observer in orientationObservers {
            center.removeObserver(observer)
        }
        if isGeneratingOrientationNotifications {
            Self.onMainAsync {
                UIDevice.current.endGeneratingDeviceOrientationNotifications()
            }
        }
    }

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

        guard let (window, rootVC) = activeWindowAndRootViewController() else {
            onFailed?("找不到作用中的視窗，無法啟動浮窗")
            return
        }

        // 先啟用裝置方向通知，確保讀取初始方向時即可取得實體方向感測狀態。
        enableDeviceOrientationNotifications()

        currentOrientation = resolveInitialOrientation(for: window)
        appliedPiPOrientation = currentOrientation
        startingPiPOrientation = currentOrientation
        lastObservedDeviceOrientation = orientation(from: UIDevice.current.orientation)
        lastObservedPiPSceneOrientation = window.windowScene.flatMap { orientation(from: $0.interfaceOrientation) }
        lastObservedScreenOrientation = window.windowScene.flatMap { orientation(fromScreenBounds: $0.screen.bounds) }

        userSizeTier = .medium
        settledPiPSizeTier = .medium
        currentPreferredSize = preferredSizeForOrientation(currentOrientation)
        baselineActivePiPSize = nil
        lastObservedActivePiPSize = nil
        ignoreBoundsResizeUntil = Date().addingTimeInterval(1.0)
        orientationRestartPhase = .idle
        scheduledRestartTargetOrientation = nil
        lastOrientationRestartDate = .distantPast
        needsRestartWhenForegroundActive = false

        guard let sourceView = makeSourceView(in: rootVC) else {
            stopObservingOrientation()
            onFailed?("找不到作用中的視窗，無法啟動浮窗")
            return
        }

        let pipVC = SubtitlePiPViewController()
        pipVC.preferredContentSize = currentPreferredSize
        pipVC.view.backgroundColor = .black
        pipVC.onLayoutBoundsChanged = { [weak self] size, pipScene in
            self?.handlePiPLayoutBoundsChanged(size, pipScene: pipScene)
        }
        pipVC.onTransitionCompleted = { [weak self] size, pipScene in
            self?.handlePiPLayoutBoundsChanged(size, pipScene: pipScene)
        }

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

        startObservingOrientation()

        let source = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: sourceView,
            contentViewController: pipVC
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.delegate = self
        self.pipController = controller

        beginStartSequence(for: controller, isOrientationRestart: false)
    }

    /// 使用者從 PiP 點「返回 App」後，若想手動重新開啟浮窗可呼叫此方法。
    func resume() {
        guard let controller = pipController, let pipVC, !isStopping else { return }
        guard !controller.isPictureInPictureActive else { return }
        guard !pendingStart, !isStartingTransition else { return }

        do {
            try ensureAudioSessionActive()
        } catch {
            onFailed?("Audio Session 設定失敗：\(error.localizedDescription)")
            return
        }

        needsRestartWhenForegroundActive = false
        orientationRestartPhase = .idle
        orientationRestartDebounceWorkItem?.cancel()
        orientationRestartDebounceWorkItem = nil
        scheduledRestartTargetOrientation = nil

        evaluateOrientationChange(trigger: .lifecycle, pipScene: nil)
        let targetSize = preferredSizeForOrientation(currentOrientation)
        currentPreferredSize = targetSize
        startingPiPOrientation = currentOrientation

        ensureHierarchyAttached()
        updateSourceViewPreferredSize(targetSize, forceLayout: true)
        pipVC.preferredContentSize = targetSize
        if let sourceView, !sourceView.bounds.isEmpty {
            pipVC.view.frame = sourceView.bounds
        }
        pipVC.view.layoutIfNeeded()
        CATransaction.flush()

        if let sourceView, sourceView.window?.windowScene?.activationState == .foregroundActive {
            let refreshedSource = AVPictureInPictureController.ContentSource(
                activeVideoCallSourceView: sourceView,
                contentViewController: pipVC
            )
            controller.contentSource = refreshedSource
        }
        controller.canStartPictureInPictureAutomaticallyFromInline = true

        beginStartSequence(for: controller, isOrientationRestart: false)
    }

    func stop() {
        pendingStart = false
        isStartingTransition = false
        isRestoring = false
        isActiveStartForOrientationRestart = false
        orientationRestartPhase = .idle
        needsRestartWhenForegroundActive = false
        scheduledRestartTargetOrientation = nil
        cancelStartTimers()
        orientationRestartDebounceWorkItem?.cancel()
        orientationRestartDebounceWorkItem = nil
        restartStopFallbackWorkItem?.cancel()
        restartStopFallbackWorkItem = nil
        baselineCaptureWorkItem?.cancel()
        baselineCaptureWorkItem = nil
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

    // MARK: - Orientation & Manual Pinch-Resize Tracking (Item 8)

    private func enableDeviceOrientationNotifications() {
        if !isGeneratingOrientationNotifications {
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            isGeneratingOrientationNotifications = true
        }
    }

    private func startObservingOrientation() {
        let center = NotificationCenter.default
        for observer in orientationObservers {
            center.removeObserver(observer)
        }
        orientationObservers.removeAll()

        enableDeviceOrientationNotifications()

        let deviceObs = center.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Self.onMain { [weak self] in
                self?.evaluateOrientationChange(trigger: .deviceNotification, pipScene: nil)
            }
        }
        let activeObs = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Self.onMain { [weak self] in
                self?.handleLifecycleActivation()
            }
        }
        let sceneObs = center.addObserver(
            forName: UIScene.didActivateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Self.onMain { [weak self] in
                self?.handleLifecycleActivation()
            }
        }

        orientationObservers = [deviceObs, activeObs, sceneObs]
    }

    private func stopObservingOrientation() {
        let center = NotificationCenter.default
        for observer in orientationObservers {
            center.removeObserver(observer)
        }
        orientationObservers.removeAll()

        if isGeneratingOrientationNotifications {
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
            isGeneratingOrientationNotifications = false
        }
    }

    private func handleLifecycleActivation() {
        guard !isStopping else { return }
        evaluateOrientationChange(trigger: .lifecycle, pipScene: nil)
        if needsRestartWhenForegroundActive,
           !isActive,
           !pendingStart,
           !isStartingTransition,
           orientationRestartPhase == .idle,
           pipController != nil {
            needsRestartWhenForegroundActive = false
            resume()
        }
    }

    private func resolveInitialOrientation(for window: UIWindow) -> PiPOrientation {
        // 優先採用實體裝置方向（已排除 faceUp/faceDown/unknown），再退回主視窗方向與尺寸
        if let device = orientation(from: UIDevice.current.orientation) {
            return device
        }
        if let sceneOrientation = window.windowScene?.interfaceOrientation,
           let resolved = orientation(from: sceneOrientation) {
            return resolved
        }
        if window.bounds.width != window.bounds.height {
            return window.bounds.width > window.bounds.height ? .landscape : .portrait
        }
        return .portrait
    }

    private func orientation(from deviceOrientation: UIDeviceOrientation) -> PiPOrientation? {
        switch deviceOrientation {
        case .landscapeLeft, .landscapeRight:
            return .landscape
        case .portrait, .portraitUpsideDown:
            return .portrait
        default:
            // 忽略 faceUp / faceDown / unknown，避免平放手機時亂切方向
            return nil
        }
    }

    private func orientation(from interfaceOrientation: UIInterfaceOrientation) -> PiPOrientation? {
        switch interfaceOrientation {
        case .landscapeLeft, .landscapeRight:
            return .landscape
        case .portrait, .portraitUpsideDown:
            return .portrait
        default:
            return nil
        }
    }

    private func orientation(fromScreenBounds bounds: CGRect) -> PiPOrientation? {
        guard bounds.width > 1, bounds.height > 1, abs(bounds.width - bounds.height) > 1 else {
            return nil
        }
        return bounds.width > bounds.height ? .landscape : .portrait
    }

    private func orientation(fromPiPBoundsFallback size: CGSize) -> PiPOrientation? {
        guard size.width > 50, size.height > 30 else { return nil }
        let aspect = size.width / size.height
        if size.height > size.width * 1.05 {
            return .portrait
        }
        if aspect >= 2.8 {
            return .landscape
        }
        return nil
    }

    private func detectOrientationChange(
        trigger: OrientationTrigger,
        pipScene: UIWindowScene?,
        pipBounds: CGSize?
    ) -> PiPOrientation? {
        let effectivePiPScene = pipScene ?? pipVC?.view.window?.windowScene
        let appWindow = activeWindowAndRootViewController()?.0
        let appWindowScene = appWindow?.windowScene

        let deviceOrientation = orientation(from: UIDevice.current.orientation)
        let pipSceneOrientation = effectivePiPScene.flatMap { orientation(from: $0.interfaceOrientation) }
        let appSceneOrientation: PiPOrientation? = {
            guard let appWindowScene, appWindowScene.activationState == .foregroundActive else { return nil }
            if let resolved = orientation(from: appWindowScene.interfaceOrientation) {
                return resolved
            }
            if let bounds = appWindow?.bounds, bounds.width != bounds.height {
                return bounds.width > bounds.height ? .landscape : .portrait
            }
            return nil
        }()
        let screenBoundsOrientation = effectivePiPScene.flatMap { orientation(fromScreenBounds: $0.screen.bounds) }
            ?? pipVC?.view.window.flatMap { orientation(fromScreenBounds: $0.screen.bounds) }

        switch trigger {
        case .deviceNotification:
            // 實體裝置旋轉通知：直接以實體方向為準（不受主 App 退背景或系統直向鎖定競態影響）
            if let deviceOrientation {
                let changed = (deviceOrientation != lastObservedDeviceOrientation)
                lastObservedDeviceOrientation = deviceOrientation
                if changed || deviceOrientation != currentOrientation {
                    return deviceOrientation
                }
            }
            return nil

        case .pipSceneOrBounds:
            // 1. 先補查實體裝置方向是否有實際變化（避免背景或節流時漏接通知）
            if let deviceOrientation, deviceOrientation != lastObservedDeviceOrientation {
                lastObservedDeviceOrientation = deviceOrientation
                if let pipSceneOrientation {
                    lastObservedPiPSceneOrientation = pipSceneOrientation
                }
                if let screenBoundsOrientation {
                    lastObservedScreenOrientation = screenBoundsOrientation
                }
                return deviceOrientation
            }

            // 2. 退回訊號 1：PiP 宿主 scene 的 interfaceOrientation 實際發生切換
            //    （例如手機平放，或直向鎖定下在 YouTube 切換全螢幕）
            if let pipSceneOrientation {
                let previous = lastObservedPiPSceneOrientation
                lastObservedPiPSceneOrientation = pipSceneOrientation
                if previous != nil, pipSceneOrientation != previous {
                    return pipSceneOrientation
                }
                if previous == nil, deviceOrientation == nil {
                    return pipSceneOrientation
                }
            }

            // 3. 退回訊號 2：PiP 所在螢幕的 screen.bounds 寬高比實際發生切換
            if let screenBoundsOrientation {
                let previous = lastObservedScreenOrientation
                lastObservedScreenOrientation = screenBoundsOrientation
                if previous != nil, screenBoundsOrientation != previous {
                    return screenBoundsOrientation
                }
                if previous == nil, deviceOrientation == nil, pipSceneOrientation == nil {
                    return screenBoundsOrientation
                }
            }

            // 4. 退回訊號 3：上述訊號皆不可用時，以 PiP view bounds 明顯形態作為最後退回判斷
            if deviceOrientation == nil, pipSceneOrientation == nil, screenBoundsOrientation == nil,
               let pipBounds {
                return orientation(fromPiPBoundsFallback: pipBounds)
            }
            return nil

        case .lifecycle:
            if let deviceOrientation {
                lastObservedDeviceOrientation = deviceOrientation
                return deviceOrientation
            }
            if let pipSceneOrientation {
                lastObservedPiPSceneOrientation = pipSceneOrientation
                return pipSceneOrientation
            }
            if let appSceneOrientation {
                return appSceneOrientation
            }
            if let screenBoundsOrientation {
                lastObservedScreenOrientation = screenBoundsOrientation
                return screenBoundsOrientation
            }
            return nil
        }
    }

    @discardableResult
    private func evaluateOrientationChange(
        trigger: OrientationTrigger,
        pipScene: UIWindowScene?,
        pipBounds: CGSize? = nil
    ) -> Bool {
        guard let pipVC, !isStopping else { return false }
        guard let detected = detectOrientationChange(
            trigger: trigger,
            pipScene: pipScene,
            pipBounds: pipBounds
        ) else {
            return false
        }

        let orientationChanged = (detected != currentOrientation)
        currentOrientation = detected
        let targetSize = preferredSizeForOrientation(detected)
        currentPreferredSize = targetSize

        // 若已轉回目前 PiP 實際套用的方向，取消待執行的防抖重啟（合併快速來回旋轉）
        if detected == appliedPiPOrientation {
            if orientationRestartPhase == .idle {
                orientationRestartDebounceWorkItem?.cancel()
                orientationRestartDebounceWorkItem = nil
                scheduledRestartTargetOrientation = nil
            }
            if !isActive && !isStartingTransition && orientationRestartPhase == .idle {
                pipVC.preferredContentSize = targetSize
                updateSourceViewPreferredSize(targetSize, forceLayout: true)
            }
            return orientationChanged
        }

        // 尚未進入 PiP（或使用者返回 App 暫停中）：直接原地更新尺寸，不觸發重啟
        if !isActive && !isStartingTransition && orientationRestartPhase == .idle {
            orientationRestartDebounceWorkItem?.cancel()
            orientationRestartDebounceWorkItem = nil
            scheduledRestartTargetOrientation = nil
            appliedPiPOrientation = detected
            startingPiPOrientation = detected
            pipVC.preferredContentSize = targetSize
            updateSourceViewPreferredSize(targetSize, forceLayout: true)
            return true
        }

        // 正在重啟停止或啟動過場中：更新目標尺寸，由 didStop／didStart 完成後接續套用最新方向
        if orientationRestartPhase != .idle || isStartingTransition {
            pipVC.preferredContentSize = targetSize
            updateSourceViewPreferredSize(targetSize, forceLayout: false)
            return true
        }

        // PiP 活躍中：AVKit／Pegasus 僅在啟動時讀取 preferredContentSize 作為長寬比提示，
        // 透過防抖後的 delegate-driven stop -> didStop -> start 重啟 PiP 套用新長寬比。
        scheduleOrientationRestartIfNeeded()
        return true
    }

    private func scheduleOrientationRestartIfNeeded() {
        guard !isStopping, orientationRestartPhase == .idle else { return }
        let targetOrientation = currentOrientation
        guard targetOrientation != appliedPiPOrientation else {
            orientationRestartDebounceWorkItem?.cancel()
            orientationRestartDebounceWorkItem = nil
            scheduledRestartTargetOrientation = nil
            return
        }

        // 若已排程同一目標方向的重啟，不重複往後延遲（次要訊號確認同一方向時保持反應靈敏）
        if orientationRestartDebounceWorkItem != nil, scheduledRestartTargetOrientation == targetOrientation {
            return
        }

        orientationRestartDebounceWorkItem?.cancel()
        scheduledRestartTargetOrientation = targetOrientation

        let elapsed = Date().timeIntervalSince(lastOrientationRestartDate)
        let cooldownRemaining = max(0, Self.minRestartInterval - elapsed)
        let delay = max(Self.orientationDebounceDelay, cooldownRemaining)

        let item = DispatchWorkItem { [weak self] in
            self?.performScheduledOrientationRestart()
        }
        orientationRestartDebounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func performScheduledOrientationRestart() {
        orientationRestartDebounceWorkItem = nil
        scheduledRestartTargetOrientation = nil

        guard !isStopping,
              orientationRestartPhase == .idle,
              let controller = pipController,
              let pipVC else {
            return
        }

        let targetOrientation = currentOrientation
        guard targetOrientation != appliedPiPOrientation else { return }

        let targetSize = preferredSizeForOrientation(targetOrientation)
        currentPreferredSize = targetSize

        // 若防抖期間已離開 PiP，僅原地更新尺寸而不自行彈出浮窗
        guard controller.isPictureInPictureActive else {
            if !isStartingTransition {
                appliedPiPOrientation = targetOrientation
                pipVC.preferredContentSize = targetSize
                updateSourceViewPreferredSize(targetSize, forceLayout: true)
            }
            return
        }

        // 啟動 delegate-driven PiP 重啟：保留 hostController / SubtitleView / Translator 全部狀態
        orientationRestartPhase = .waitingForStop
        lastOrientationRestartDate = Date()
        baselineCaptureWorkItem?.cancel()
        baselineCaptureWorkItem = nil
        ignoreBoundsResizeUntil = Date().addingTimeInterval(1.8)

        pipVC.preferredContentSize = targetSize
        updateSourceViewPreferredSize(targetSize, forceLayout: false)
        controller.stopPictureInPicture()

        restartStopFallbackWorkItem?.cancel()
        let fallback = DispatchWorkItem { [weak self] in
            self?.handleRestartStopFallbackTimeout()
        }
        restartStopFallbackWorkItem = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.restartStopFallbackDelay, execute: fallback)
    }

    private func handleRestartStopFallbackTimeout() {
        restartStopFallbackWorkItem = nil
        guard orientationRestartPhase == .waitingForStop, !isStopping, let controller = pipController else {
            return
        }
        if !controller.isPictureInPictureActive {
            continueOrientationRestartAfterStop(for: controller)
        } else {
            // 系統未執行停止請求時結束本次重啟，避免卡住或反覆嘗試形成迴圈
            orientationRestartPhase = .idle
            appliedPiPOrientation = currentOrientation
            scheduleBaselineCapture(after: 0.50)
        }
    }

    private func continueOrientationRestartAfterStop(for controller: AVPictureInPictureController) {
        restartStopFallbackWorkItem?.cancel()
        restartStopFallbackWorkItem = nil

        guard orientationRestartPhase == .waitingForStop,
              !isStopping,
              let pipVC,
              let sourceView else {
            orientationRestartPhase = .idle
            return
        }

        orientationRestartPhase = .restartingStart

        let targetOrientation = currentOrientation
        let targetSize = preferredSizeForOrientation(targetOrientation)
        currentPreferredSize = targetSize
        startingPiPOrientation = targetOrientation

        // 將既有 pipVC（含既有的 UIHostingController<SubtitleView>）掛回 sourceView，
        // 以等比例符合目標長寬比的幾何尺寸完成版面配置後再重啟 PiP。
        ensureHierarchyAttached()
        updateSourceViewPreferredSize(targetSize, forceLayout: true)
        pipVC.preferredContentSize = targetSize
        if !sourceView.bounds.isEmpty {
            pipVC.view.frame = sourceView.bounds
        }
        pipVC.view.isHidden = false
        pipVC.view.alpha = 1
        pipVC.view.layoutIfNeeded()
        CATransaction.flush()

        // 前景時重新綁定 ContentSource（沿用同一個 sourceView 與 pipVC），強制刷新 AVKit 的尺寸快取；
        // 背景時保留既有熱連線 proxy，提高背景重啟成功率。
        if sourceView.window?.windowScene?.activationState == .foregroundActive {
            let refreshedSource = AVPictureInPictureController.ContentSource(
                activeVideoCallSourceView: sourceView,
                contentViewController: pipVC
            )
            controller.contentSource = refreshedSource
        }
        controller.canStartPictureInPictureAutomaticallyFromInline = true

        try? ensureAudioSessionActive()
        ignoreBoundsResizeUntil = Date().addingTimeInterval(1.8)
        beginStartSequence(for: controller, isOrientationRestart: true)
    }

    private func abortOrientationRestartGracefully() {
        pendingStart = false
        isStartingTransition = false
        isActiveStartForOrientationRestart = false
        orientationRestartPhase = .idle
        cancelStartTimers()
        restartStopFallbackWorkItem?.cancel()
        restartStopFallbackWorkItem = nil
        orientationRestartDebounceWorkItem?.cancel()
        orientationRestartDebounceWorkItem = nil
        scheduledRestartTargetOrientation = nil

        ensureHierarchyAttached()
        updateSourceViewPreferredSize(currentPreferredSize, forceLayout: true)
        pipVC?.preferredContentSize = currentPreferredSize
        pipController?.canStartPictureInPictureAutomaticallyFromInline = true

        let isForegroundActive = sourceView?.window?.windowScene?.activationState == .foregroundActive
        needsRestartWhenForegroundActive = !isForegroundActive
        // 保留整個翻譯與字幕工作階段，不呼叫 teardown() 或 onStopped()/onFailed()
        AppLog.pip.notice("PiP orientation restart deferred (foregroundActive=\(isForegroundActive))")
        onActiveChanged?(false)
    }

    private func preferredSizeForOrientation(_ orientation: PiPOrientation) -> CGSize {
        let base = orientation.basePreferredSize
        let scale = userSizeTier.scaleMultiplier
        // 嚴格保持目標方向長寬比（直向 1.8:1、橫向 4.0:1），並依使用者最後捏合檔位縮放尺寸提示
        return CGSize(
            width: (base.width * scale).rounded(),
            height: (base.height * scale).rounded()
        )
    }

    private func scheduleBaselineCapture(after delay: TimeInterval) {
        baselineCaptureWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isActive, self.orientationRestartPhase == .idle,
                  let size = self.pipVC?.view.bounds.size,
                  size.width > 50, size.height > 30 else { return }
            self.baselineActivePiPSize = size
            self.lastObservedActivePiPSize = size
        }
        baselineCaptureWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func handlePiPLayoutBoundsChanged(_ newSize: CGSize, pipScene: UIWindowScene?) {
        guard !isStopping else { return }

        // 先檢查方向訊號（PiP 宿主 scene 的 interfaceOrientation、screen bounds、PiP view bounds 退回訊號）
        let triggeredOrientationChange = evaluateOrientationChange(
            trigger: .pipSceneOrBounds,
            pipScene: pipScene,
            pipBounds: newSize
        )
        if triggeredOrientationChange {
            return
        }

        // 重啟、過場或防抖期間不記錄捏合縮放，避免將系統重排版誤判為使用者手動縮放
        guard isActive,
              orientationRestartPhase == .idle,
              !isStartingTransition,
              orientationRestartDebounceWorkItem == nil,
              newSize.width > 50,
              newSize.height > 30 else {
            return
        }
        guard Date() >= ignoreBoundsResizeUntil else {
            lastObservedActivePiPSize = newSize
            return
        }

        guard let baseline = baselineActivePiPSize else {
            baselineActivePiPSize = newSize
            lastObservedActivePiPSize = newSize
            return
        }

        let prev = lastObservedActivePiPSize ?? baseline
        let deltaW = abs(newSize.width - prev.width)
        let deltaH = abs(newSize.height - prev.height)
        guard deltaW > 8 || deltaH > 8 else { return }
        lastObservedActivePiPSize = newSize

        // 相對穩定基準換算使用者目前捏合檔位；僅記錄供下次方向切換時近似還原，絕不反覆重啟與使用者搶尺寸
        let relativeScale = newSize.width / max(baseline.width, 1)
        let effectiveScale = settledPiPSizeTier.scaleMultiplier * relativeScale
        userSizeTier = PiPSizeTier.closest(forEffectiveScale: effectiveScale)
    }

    private func sourceViewSize(fitting targetSize: CGSize, in containerSize: CGSize) -> CGSize {
        guard targetSize.width > 0, targetSize.height > 0 else {
            return PiPOrientation.portrait.basePreferredSize
        }
        guard containerSize.width > 1, containerSize.height > 1 else {
            return targetSize
        }
        let scale = min(1.0, containerSize.width / targetSize.width, containerSize.height / targetSize.height)
        return CGSize(
            width: max((targetSize.width * scale).rounded(.down), 1),
            height: max((targetSize.height * scale).rounded(.down), 1)
        )
    }

    private func updateSourceViewPreferredSize(_ size: CGSize, forceLayout: Bool) {
        let containerBounds = sourceView?.superview?.bounds.size ?? .zero
        let fitted = sourceViewSize(fitting: size, in: containerBounds)
        sourceViewWidthConstraint?.constant = fitted.width
        sourceViewHeightConstraint?.constant = fitted.height
        if (forceLayout || !isActive), let sourceView {
            sourceView.superview?.layoutIfNeeded()
            sourceView.layoutIfNeeded()
        }
    }

    // MARK: - Private

    private func ensureAudioSessionActive() throws {
        try AudioSessionManager.activateForPiP()
    }

    private func beginStartSequence(
        for controller: AVPictureInPictureController,
        isOrientationRestart: Bool
    ) {
        pendingStart = true
        isStartingTransition = false
        startAttempts = 0
        didCallStartPictureInPicture = false
        isRestoring = false
        isStopping = false
        isActiveStartForOrientationRestart = isOrientationRestart

        observePossibleState(for: controller)
        scheduleStartTimeout()
        // 不在建立或剛停止 AVPictureInPictureController 的同一個 RunLoop tick 同步呼叫 startPictureInPicture()，
        // 避免 Pegasus XPC 尚未完成握手或前一個 PiP 視窗尚未完全釋放而被靜默忽略。
        let delay = isOrientationRestart ? Self.restartStartDelay : Self.initialStartDelay
        scheduleNextStartAttempt(after: delay)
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
            isActiveStartForOrientationRestart = false
            orientationRestartPhase = .idle
            cancelStartTimers()
            return
        }
        if controller.isPictureInPicturePossible && !didCallStartPictureInPicture {
            let delay = isActiveStartForOrientationRestart ? Self.restartStartDelay : Self.kvoSettleDelay
            scheduleNextStartAttempt(after: delay)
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
            isActiveStartForOrientationRestart = false
            orientationRestartPhase = .idle
            cancelStartTimers()
            return
        }

        let maxAttempts = isActiveStartForOrientationRestart ? Self.maxRestartAttempts : Self.maxStartAttempts
        guard startAttempts < maxAttempts else {
            failStartDueToReadiness(controller: controller)
            return
        }
        startAttempts += 1

        ensureHierarchyAttached()
        updateSourceViewPreferredSize(currentPreferredSize, forceLayout: true)
        if let pipVC, let sourceView, !sourceView.bounds.isEmpty {
            pipVC.preferredContentSize = currentPreferredSize
            pipVC.view.frame = sourceView.bounds
            pipVC.view.layoutIfNeeded()
        }
        CATransaction.flush()

        let sourceReady = isSourceViewReadyForPiP(allowBackground: isActiveStartForOrientationRestart)
        if sourceReady && controller.isPictureInPicturePossible {
            try? ensureAudioSessionActive()
            startingPiPOrientation = currentOrientation
            didCallStartPictureInPicture = true
            controller.startPictureInPicture()

            // 若系統在初始化過渡期靜默忽略本次呼叫，於有限次數內重試。
            if startAttempts < maxAttempts {
                scheduleNextStartAttempt(after: Self.startConfirmationDelay)
            }
            return
        }

        if startAttempts < maxAttempts {
            scheduleNextStartAttempt(after: Self.retryInterval)
        } else {
            failStartDueToReadiness(controller: controller)
        }
    }

    private func scheduleStartTimeout() {
        startTimeoutWorkItem?.cancel()
        let timeout = isActiveStartForOrientationRestart ? Self.maxRestartTimeout : Self.maxStartTimeout
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopping, !self.isActive, let controller = self.pipController else { return }
            self.failStartDueToReadiness(controller: controller)
        }
        startTimeoutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: item)
    }

    private func failStartDueToReadiness(controller: AVPictureInPictureController) {
        if isActiveStartForOrientationRestart || orientationRestartPhase != .idle {
            abortOrientationRestartGracefully()
            return
        }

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
        isActiveStartForOrientationRestart = false

        orientationRestartPhase = .idle
        scheduledRestartTargetOrientation = nil
        lastOrientationRestartDate = .distantPast
        needsRestartWhenForegroundActive = false
        lastObservedDeviceOrientation = nil
        lastObservedPiPSceneOrientation = nil
        lastObservedScreenOrientation = nil

        userSizeTier = .medium
        settledPiPSizeTier = .medium
        baselineActivePiPSize = nil
        lastObservedActivePiPSize = nil
        ignoreBoundsResizeUntil = .distantPast

        cancelStartTimers()
        stopObservingOrientation()
        stopFallbackWorkItem?.cancel()
        stopFallbackWorkItem = nil
        baselineCaptureWorkItem?.cancel()
        baselineCaptureWorkItem = nil
        orientationRestartDebounceWorkItem?.cancel()
        orientationRestartDebounceWorkItem = nil
        restartStopFallbackWorkItem?.cancel()
        restartStopFallbackWorkItem = nil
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
            pipVC.onLayoutBoundsChanged = nil
            pipVC.onTransitionCompleted = nil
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
        sourceViewWidthConstraint = nil
        sourceViewHeightConstraint = nil
        sourceView?.removeFromSuperview()
        sourceView = nil
        hostParentVC = nil
    }

    private func isSourceViewReadyForPiP(allowBackground: Bool) -> Bool {
        guard let sourceView,
              let window = sourceView.window,
              !sourceView.isHidden,
              !window.isHidden,
              !sourceView.bounds.isEmpty else {
            return false
        }
        if allowBackground {
            return true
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

            let fittedSize = sourceViewSize(fitting: currentPreferredSize, in: rootView.bounds.size)
            let widthConstraint = container.widthAnchor.constraint(equalToConstant: fittedSize.width)
            widthConstraint.priority = .defaultHigh
            let heightConstraint = container.heightAnchor.constraint(equalToConstant: fittedSize.height)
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
            sourceViewWidthConstraint = widthConstraint
            sourceViewHeightConstraint = heightConstraint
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
            ? CGRect(origin: .zero, size: currentPreferredSize)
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
            if self.orientationRestartPhase == .idle && !self.pendingStart {
                self.startingPiPOrientation = self.currentOrientation
            }
            self.ignoreBoundsResizeUntil = Date().addingTimeInterval(0.90)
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
            self.isActiveStartForOrientationRestart = false
            self.needsRestartWhenForegroundActive = false
            self.orientationRestartPhase = .idle
            self.appliedPiPOrientation = self.startingPiPOrientation
            self.settledPiPSizeTier = self.userSizeTier
            self.baselineActivePiPSize = nil
            self.lastObservedActivePiPSize = nil
            self.cancelStartTimers()
            self.ignoreBoundsResizeUntil = Date().addingTimeInterval(0.75)
            self.scheduleBaselineCapture(after: 0.80)
            AppLog.pip.info("PiP started (orientation=\(String(describing: self.appliedPiPOrientation), privacy: .public))")
            self.onActiveChanged?(true)

            // 若啟動或重啟期間裝置又旋轉至新方向，待啟動完成後依防抖與最小間隔補排一次重啟。
            if self.currentOrientation != self.appliedPiPOrientation {
                self.scheduleOrientationRestartIfNeeded()
            }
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

            if self.isActiveStartForOrientationRestart || self.orientationRestartPhase == .restartingStart {
                self.isStartingTransition = false
                if self.pendingStart && self.startAttempts < Self.maxRestartAttempts {
                    self.scheduleNextStartAttempt(after: Self.retryInterval)
                } else {
                    self.abortOrientationRestartGracefully()
                }
                return
            }

            AppLog.pip.error("PiP failed to start: \(message, privacy: .public)")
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
            self.baselineCaptureWorkItem?.cancel()
            self.baselineCaptureWorkItem = nil

            if self.isStopping {
                self.onActiveChanged?(false)
                self.teardown()
                return
            }

            if self.orientationRestartPhase == .waitingForStop {
                self.continueOrientationRestartAfterStop(for: pictureInPictureController)
                return
            }

            if self.orientationRestartPhase == .restartingStart {
                self.abortOrientationRestartGracefully()
                return
            }

            self.onActiveChanged?(false)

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
