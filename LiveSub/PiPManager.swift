import AVFoundation
import AVKit
import Combine
import CoreGraphics
import CoreMedia
import CoreVideo
import QuartzCore
import UIKit

/// 底部停駐字幕區的真實 UIView 容器，承載 `AVSampleBufferDisplayLayer` 作為系統 PiP 來源。
/// 退至背景時系統會從此停駐區域平滑彈出 PiP 浮窗（含原生系統關閉 × 與返回 App 控制），
/// 返回前景時再平滑停駐回此區域。
final class DockedPiPContainerView: UIView {
    var onLayoutReady: ((DockedPiPContainerView) -> Void)?

    private weak var displayLayer: AVSampleBufferDisplayLayer?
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

    func attachDisplayLayer(_ layer: AVSampleBufferDisplayLayer) {
        if let existing = displayLayer, existing !== layer {
            existing.removeFromSuperlayer()
        }
        displayLayer = layer
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if layer.superlayer !== self.layer {
            layer.removeFromSuperlayer()
            self.layer.addSublayer(layer)
        }
        if !bounds.isEmpty {
            layer.frame = bounds
        }
        CATransaction.commit()
    }

    func detachDisplayLayer(_ layer: AVSampleBufferDisplayLayer) {
        if displayLayer === layer {
            displayLayer = nil
        }
        if layer.superlayer === self.layer {
            layer.removeFromSuperlayer()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        reportIfReady()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let displayLayer, !bounds.isEmpty {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            displayLayer.frame = bounds
            CATransaction.commit()
        }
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

// MARK: - Subtitle CoreGraphics -> IOSurface CVPixelBuffer -> CMSampleBuffer Renderer

/// 字幕影格快照：僅於實際文字或顯示模式變更時才重繪 CoreGraphics，其餘心跳直接重用不可變 CVPixelBuffer。
private struct SubtitleFrameSnapshot: Equatable {
    let displayMode: SubtitleDisplayMode
    let finalizedOriginal: String
    let provisionalOriginal: String
    let finalizedTranslation: String
    let provisionalTranslation: String

    @MainActor
    init(translator: Translator) {
        self.displayMode = translator.displayMode
        self.finalizedOriginal = translator.displayFinalizedOriginal
        self.provisionalOriginal = translator.displayProvisionalOriginal
        self.finalizedTranslation = translator.displayFinalizedTranslation
        self.provisionalTranslation = translator.displayProvisionalTranslation
    }

    var hasAnyOriginal: Bool {
        !finalizedOriginal.isEmpty || !provisionalOriginal.isEmpty
    }
}

/// 純 CPU CoreGraphics/CoreText 字幕影格產生器：
/// - 使用 IOSurface 支援的 `CVPixelBufferPool`（800x360 @ 2x Retina），確保跨進程 SpringBoard PiP 合成不黑屏
/// - 完全於 CPU 繪製，於 iOS 背景狀態下同樣 100% 安全（不觸發背景 GPU/Metal 限制）
/// - 版型、字重、顏色與自動縮放邏輯與 `SubtitleView` 一致
@MainActor
private final class SubtitleSampleBufferRenderer {
    private static let logicalSize = PiPManager.preferredPiPSize
    private static let renderScale: CGFloat = 2.0
    private static let pixelWidth = Int(logicalSize.width * renderScale)
    private static let pixelHeight = Int(logicalSize.height * renderScale)
    private static let cardBackgroundColor = UIColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1.0)
    private static let colorSpace = CGColorSpaceCreateDeviceRGB()
    private static let bitmapInfo: UInt32 =
        CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    private static let shrinkFactors: [CGFloat] = [1.0, 0.88, 0.78, 0.68, 0.58, 0.50, 0.45]

    private var pixelBufferPool: CVPixelBufferPool?
    private var formatDescription: CMVideoFormatDescription?
    private var lastSnapshot: SubtitleFrameSnapshot?
    private var lastPixelBuffer: CVPixelBuffer?

    func reset() {
        lastSnapshot = nil
        lastPixelBuffer = nil
        formatDescription = nil
        if let pool = pixelBufferPool {
            CVPixelBufferPoolFlush(pool, .excessBuffers)
            pixelBufferPool = nil
        }
    }

    func makeSampleBuffer(
        for snapshot: SubtitleFrameSnapshot,
        presentationTimeStamp pts: CMTime,
        forceRedraw: Bool
    ) -> CMSampleBuffer? {
        let pixelBuffer: CVPixelBuffer
        if !forceRedraw, snapshot == lastSnapshot, let cached = lastPixelBuffer {
            pixelBuffer = cached
        } else {
            guard let rendered = renderPixelBuffer(for: snapshot) else { return nil }
            lastSnapshot = snapshot
            lastPixelBuffer = rendered
            pixelBuffer = rendered
        }

        let fmtDesc: CMVideoFormatDescription
        if let cachedDesc = formatDescription {
            fmtDesc = cachedDesc
        } else {
            var created: CMVideoFormatDescription?
            let status = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &created
            )
            guard status == noErr, let created else { return nil }
            formatDescription = created
            fmtDesc = created
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: fmtDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr else { return nil }
        return sampleBuffer
    }

    private func ensurePool() -> CVPixelBufferPool? {
        if let pool = pixelBufferPool {
            return pool
        }
        let pixelAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Self.pixelWidth,
            kCVPixelBufferHeightKey as String: Self.pixelHeight,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            // 關鍵：IOSurface 屬性為實體裝置跨進程 PiP 顯示必要條件，缺少會造成實體機 PiP 黑屏。
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        var createdPool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            nil,
            pixelAttributes as CFDictionary,
            &createdPool
        )
        guard status == kCVReturnSuccess, let createdPool else {
            AppLog.pip.error("PiP state: CVPixelBufferPoolCreate failed (status=\(status))")
            return nil
        }
        pixelBufferPool = createdPool
        return createdPool
    }

    private func renderPixelBuffer(for snapshot: SubtitleFrameSnapshot) -> CVPixelBuffer? {
        guard let pool = ensurePool() else { return nil }
        var bufferOut: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &bufferOut)
        guard status == kCVReturnSuccess, let pixelBuffer = bufferOut else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let ctx = CGContext(
            data: baseAddress,
            width: Self.pixelWidth,
            height: Self.pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: Self.colorSpace,
            bitmapInfo: Self.bitmapInfo
        ) else {
            return nil
        }

        // 1. 填滿不透明深色字幕底卡
        ctx.setFillColor(Self.cardBackgroundColor.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: Self.pixelWidth, height: Self.pixelHeight))

        // 2. 轉換座標系為 UIKit 左上原點邏輯點（400x180 pt @ 2x）
        ctx.translateBy(x: 0, y: CGFloat(Self.pixelHeight))
        ctx.scaleBy(x: Self.renderScale, y: -Self.renderScale)

        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        drawSubtitleText(for: snapshot, in: Self.logicalSize)
        return pixelBuffer
    }

    private func drawSubtitleText(for snapshot: SubtitleFrameSnapshot, in size: CGSize) {
        let horizontalPadding: CGFloat = 18
        let verticalPadding: CGFloat = 14
        let contentWidth = size.width - horizontalPadding * 2
        let contentHeight = size.height - verticalPadding * 2
        let showOriginal = (snapshot.displayMode == .originalAndTranslation && snapshot.hasAnyOriginal)

        let baseTransFontSize: CGFloat = (snapshot.displayMode == .translationOnly) ? 24.5 : 20.5
        let baseOrigFontSize: CGFloat = 13.5
        let sectionSpacing: CGFloat = showOriginal ? 7.0 : 0.0
        let transLineSpacing: CGFloat = (snapshot.displayMode == .translationOnly) ? 4.0 : 3.0
        let origLineSpacing: CGFloat = 2.0

        var chosenOrigAttr: NSAttributedString?
        var chosenTransAttr: NSAttributedString = makeTranslationAttributedString(
            snapshot: snapshot,
            fontSize: baseTransFontSize,
            lineSpacing: transLineSpacing
        )
        var chosenOrigHeight: CGFloat = 0
        var chosenTransHeight: CGFloat = 0

        let measureOptions: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let unconstrainedSize = CGSize(width: contentWidth, height: .greatestFiniteMagnitude)

        for factor in Self.shrinkFactors {
            let origScale = max(factor, 0.50)
            let origAttr: NSAttributedString? = showOriginal
                ? makeOriginalAttributedString(
                    snapshot: snapshot,
                    fontSize: baseOrigFontSize * origScale,
                    lineSpacing: origLineSpacing
                )
                : nil
            let transAttr = makeTranslationAttributedString(
                snapshot: snapshot,
                fontSize: baseTransFontSize * factor,
                lineSpacing: max(1.5, transLineSpacing * factor)
            )

            let rawOrigHeight = origAttr.map {
                ceil($0.boundingRect(with: unconstrainedSize, options: measureOptions, context: nil).height)
            } ?? 0
            let effectiveOrigHeight = min(rawOrigHeight, contentHeight * 0.36)
            let transHeight = ceil(transAttr.boundingRect(with: unconstrainedSize, options: measureOptions, context: nil).height)

            chosenOrigAttr = origAttr
            chosenTransAttr = transAttr
            chosenOrigHeight = effectiveOrigHeight
            chosenTransHeight = transHeight

            if effectiveOrigHeight + sectionSpacing + transHeight <= contentHeight {
                break
            }
        }

        let drawOptions: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
        let totalHeight = min(contentHeight, chosenOrigHeight + sectionSpacing + chosenTransHeight)
        var cursorY = verticalPadding + max(0, (contentHeight - totalHeight) * 0.5)

        if let origAttr = chosenOrigAttr, chosenOrigHeight > 0 {
            let origRect = CGRect(x: horizontalPadding, y: cursorY, width: contentWidth, height: chosenOrigHeight)
            origAttr.draw(with: origRect, options: drawOptions, context: nil)
            cursorY += chosenOrigHeight + sectionSpacing
        }

        let remainingHeight = max(16, (verticalPadding + contentHeight) - cursorY)
        let transRect = CGRect(x: horizontalPadding, y: cursorY, width: contentWidth, height: remainingHeight)
        chosenTransAttr.draw(with: transRect, options: drawOptions, context: nil)
    }

    private func makeOriginalAttributedString(
        snapshot: SubtitleFrameSnapshot,
        fontSize: CGFloat,
        lineSpacing: CGFloat
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineSpacing = lineSpacing
        paragraph.lineBreakMode = .byWordWrapping

        let font = UIFont.systemFont(ofSize: fontSize, weight: .regular)
        let finalized = snapshot.finalizedOriginal
        let provisional = snapshot.provisionalOriginal

        let result = NSMutableAttributedString()
        if finalized.isEmpty {
            result.append(NSAttributedString(string: provisional, attributes: [
                .font: font,
                .foregroundColor: UIColor(white: 1.0, alpha: 0.62),
                .paragraphStyle: paragraph,
            ]))
        } else if provisional.isEmpty {
            result.append(NSAttributedString(string: finalized, attributes: [
                .font: font,
                .foregroundColor: UIColor(white: 1.0, alpha: 0.68),
                .paragraphStyle: paragraph,
            ]))
        } else {
            result.append(NSAttributedString(string: finalized, attributes: [
                .font: font,
                .foregroundColor: UIColor(white: 1.0, alpha: 0.68),
                .paragraphStyle: paragraph,
            ]))
            result.append(NSAttributedString(string: " " + provisional, attributes: [
                .font: font,
                .foregroundColor: UIColor(white: 1.0, alpha: 0.52),
                .paragraphStyle: paragraph,
            ]))
        }
        return result
    }

    private func makeTranslationAttributedString(
        snapshot: SubtitleFrameSnapshot,
        fontSize: CGFloat,
        lineSpacing: CGFloat
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineSpacing = lineSpacing
        paragraph.lineBreakMode = .byWordWrapping

        let font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
        let finalized = snapshot.finalizedTranslation
        let provisional = snapshot.provisionalTranslation

        let result = NSMutableAttributedString()
        if finalized.isEmpty && provisional.isEmpty {
            result.append(NSAttributedString(string: "等待字幕…", attributes: [
                .font: font,
                .foregroundColor: UIColor(white: 1.0, alpha: 0.65),
                .paragraphStyle: paragraph,
            ]))
        } else if finalized.isEmpty {
            result.append(NSAttributedString(string: provisional, attributes: [
                .font: font,
                .foregroundColor: UIColor(white: 1.0, alpha: 0.92),
                .paragraphStyle: paragraph,
            ]))
        } else if provisional.isEmpty {
            result.append(NSAttributedString(string: finalized, attributes: [
                .font: font,
                .foregroundColor: UIColor.white,
                .paragraphStyle: paragraph,
            ]))
        } else {
            result.append(NSAttributedString(string: finalized, attributes: [
                .font: font,
                .foregroundColor: UIColor.white,
                .paragraphStyle: paragraph,
            ]))
            result.append(NSAttributedString(string: "\n" + provisional, attributes: [
                .font: font,
                .foregroundColor: UIColor(white: 1.0, alpha: 0.78),
                .paragraphStyle: paragraph,
            ]))
        }
        return result
    }
}

// MARK: - PiPManager

/// PiP 浮窗管理（使用 `AVSampleBufferDisplayLayer` 搭配原生系統關閉 × 與返回控制）：
/// - 為什麼採用 `AVSampleBufferDisplayLayer` 而非 `AVPictureInPictureVideoCallViewController`：
///   Apple 官方明確規定 `AVPictureInPictureVideoCallViewController` 不接收任何觸控事件，
///   單點一律直接跳回 App 且無系統關閉鍵；改用 `AVSampleBufferDisplayLayer` 搭配公開 API
///   `requiresLinearPlayback = true` 與無限即時時間軸，可提供原生可點擊的系統關閉（×）與返回按鈕：
///   點 × 僅關閉 PiP 絕不跳回 App，點返回按鈕則平滑停駐回主畫面底部。
/// - 前景進行中：字幕停駐於主畫面底部，絕不彈出浮動 PiP
/// - 切至背景：透過 `canStartPictureInPictureAutomaticallyFromInline` 自動啟動 400x180 比例 PiP
/// - 返回前景：自動將 PiP 停駐回主畫面底部，並清除前一次背景的讓位／按 × 抑制狀態與重試排程；
///   若控制器曾遭系統衝突讓位、按 × 關閉或陷入異常狀態，於前景重建全新 PiP 控制器以確保下次切出必能恢復
/// - 點 PiP 關閉（×）：僅隱藏本次背景停留期間的 PiP，不停止廣播／辨識／翻譯；
///   直到下次「返回前景 → 再次切出背景」循環才會重新顯示 PiP
/// - 系統 PiP 衝突（如 YouTube PiP 搶佔系統唯一 PiP 槽位）：優雅讓位並以退避節奏（3–5 秒）重試回收，
///   絕不快速搶佔或形成重啟迴圈；使用者按 × 時全面抑制重試。
@MainActor
final class PiPManager: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    private enum AppForegroundPhase: String {
        case foregroundActive
        case resigningActive
        case background
        case enteringForeground

        @MainActor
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

    /// 單一固定舒適比例（約 2.22:1），直向與橫向皆易讀，內容依寬度自適應。
    static let preferredPiPSize = CGSize(width: 400, height: 180)

    private static let backgroundStartFallbackDelay: TimeInterval = 0.35
    private static let startConfirmationTimeout: TimeInterval = 1.40
    private static let startingTransitionTimeout: TimeInterval = 3.00
    private static let dockCompletionFallbackDelay: TimeInterval = 0.65
    private static let controllerPossibleGracePeriod: TimeInterval = 0.80
    private static let minBackgroundRebuildInterval: TimeInterval = 3.50
    private static let frameKeepaliveInterval: TimeInterval = 1.00
    private static let conflictBackoffSchedule: [TimeInterval] = [3.0, 4.0, 5.0]

    private let frameRenderer = SubtitleSampleBufferRenderer()
    private weak var translator: Translator?
    private weak var dockedSourceView: DockedPiPContainerView?
    private var displayLayer: AVSampleBufferDisplayLayer?
    private var controlTimebase: CMTimebase?
    private var pipController: AVPictureInPictureController?

    private var translatorChangeCancellable: AnyCancellable?
    private var renderCoalesceScheduled = false
    private var lastEnqueuedPTS: CMTime = .invalid
    private var lastFrameEnqueuedAt: CFAbsoluteTime = 0
    private var enqueuedFrameCount: UInt64 = 0
    private var frameKeepaliveTimer: DispatchSourceTimer?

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

    /// 使用者在本次背景停留期間主動按 × 隱藏 PiP；下次回到前景時重設為 false。
    private var isSuppressedByUserX = false
    /// 本次背景停留期間曾遭系統或他牌 App（如 YouTube）PiP 搶佔／讓位；下次回到前景或重新成功啟動時重設為 false。
    private var isDisplacedBySystem = false
    /// 目前控制器是否處於系統暫停狀態（isPictureInPictureSuspended）。
    private var isSuspendedBySystem = false

    /// 曾遭系統衝突讓位、按 × 關閉、啟動失敗或異常停駐後，於前景重建全新 AVPictureInPictureController 以清除過期狀態。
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
        translatorChangeCancellable?.cancel()
        frameKeepaliveTimer?.cancel()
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

    /// 開始翻譯階段：準備 sample-buffer PiP 控制器（停駐於前景底部，不於前景彈出浮窗），待切至背景時自動啟用。
    func beginSession(translator: Translator) {
        teardown()

        guard isSupported else {
            onFailed?("此裝置不支援子母畫面（PiP）")
            return
        }

        do {
            try AudioSessionManager.activateForPiP(force: false)
            AudioSessionManager.resumeBackgroundKeepalive()
        } catch {
            onFailed?("Audio Session 設定失敗：\(error.localizedDescription)")
            return
        }

        self.translator = translator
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

        subscribeToTranslator(translator)
        addLifecycleObservers()
        onActiveChanged?(false)
        AppLog.pip.info("PiP state: session begun (mode=sampleBuffer, phase=\(self.foregroundPhase.rawValue, privacy: .public))")

        if let sourceView = dockedSourceView,
           sourceView.window != nil,
           !sourceView.bounds.isEmpty {
            setupControllerIfReady()
        }
    }

    /// 綁定底部停駐字幕區的真實 UIView 作為 PiP displayLayer 承載容器。
    func attachDockedSourceView(_ view: DockedPiPContainerView) {
        let viewChanged = (dockedSourceView !== view)
        dockedSourceView = view

        guard isSessionActive, !isStoppingSession else { return }

        if pipController == nil {
            setupControllerIfReady()
            return
        }

        guard let controller = pipController, let displayLayer else { return }
        if !controller.isPictureInPictureActive && !isStartingTransition {
            view.attachDisplayLayer(displayLayer)
            enqueueCurrentFrame(forceRedraw: false)
            if viewChanged && isInForeground {
                rebuildController(reason: "source-view-changed")
            }
        }
    }

    /// 系統媒體服務重置後重建 PiP 控制器與顯示層。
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
        stopFrameKeepaliveTimer()
        dockFallbackWorkItem?.cancel()
        dockFallbackWorkItem = nil
        removeLifecycleObservers()
        possibleObservation?.invalidate()
        possibleObservation = nil
        suspendedObservation?.invalidate()
        suspendedObservation = nil
        translatorChangeCancellable?.cancel()
        translatorChangeCancellable = nil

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

    // MARK: - Translator Subscription & Frame Rendering

    private func subscribeToTranslator(_ translator: Translator) {
        translatorChangeCancellable?.cancel()
        translatorChangeCancellable = translator.objectWillChange.sink { [weak self] _ in
            guard let self, self.isSessionActive, !self.isStoppingSession else { return }
            self.scheduleCoalescedFrameRender()
        }
    }

    /// 將同一 RunLoop 回合內多次 `@Published` 變更合併為單次 CoreGraphics 繪製。
    private func scheduleCoalescedFrameRender() {
        guard !renderCoalesceScheduled else { return }
        renderCoalesceScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.renderCoalesceScheduled = false
            guard self.isSessionActive, !self.isStoppingSession else { return }
            self.enqueueCurrentFrame(forceRedraw: false)
        }
    }

    private func enqueueCurrentFrame(forceRedraw: Bool) {
        guard isSessionActive, !isStoppingSession,
              let displayLayer,
              let translator else { return }

        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed {
            let reason = renderer.error?.localizedDescription ?? "unknown"
            AppLog.pip.notice("PiP state: sampleBufferRenderer failed (\(reason, privacy: .public)); flushing and resetting timebase")
            renderer.flush()
            configureTimebase(for: displayLayer)
        }
        if !renderer.isReadyForMoreMediaData {
            renderer.flush()
        }

        let pts = nextMonotonicPTS()
        let snapshot = SubtitleFrameSnapshot(translator: translator)
        guard let sampleBuffer = frameRenderer.makeSampleBuffer(
            for: snapshot,
            presentationTimeStamp: pts,
            forceRedraw: forceRedraw
        ) else {
            return
        }

        renderer.enqueue(sampleBuffer)
        lastFrameEnqueuedAt = CFAbsoluteTimeGetCurrent()
        enqueuedFrameCount &+= 1
        if enqueuedFrameCount == 1 {
            AppLog.pip.info("PiP state: first subtitle sample buffer enqueued")
        }
    }

    private func configureTimebase(for layer: AVSampleBufferDisplayLayer) {
        var timebase: CMTimebase?
        let status = CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        )
        if status == noErr, let timebase {
            CMTimebaseSetTime(timebase, time: .zero)
            CMTimebaseSetRate(timebase, rate: 1.0)
            layer.controlTimebase = timebase
            controlTimebase = timebase
        } else {
            layer.controlTimebase = nil
            controlTimebase = nil
        }
        lastEnqueuedPTS = .invalid
    }

    private func nextMonotonicPTS() -> CMTime {
        let raw: CMTime
        if let timebase = controlTimebase {
            raw = CMTimebaseGetTime(timebase)
        } else {
            raw = CMClockGetTime(CMClockGetHostTimeClock())
        }
        let candidate = raw.isValid ? raw : .zero
        let result: CMTime
        if lastEnqueuedPTS.isValid && CMTimeCompare(candidate, lastEnqueuedPTS) <= 0 {
            result = CMTimeAdd(lastEnqueuedPTS, CMTime(value: 1, timescale: 600))
        } else {
            result = candidate
        }
        lastEnqueuedPTS = result
        return result
    }

    private func startFrameKeepaliveTimer() {
        guard frameKeepaliveTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + Self.frameKeepaliveInterval,
            repeating: Self.frameKeepaliveInterval,
            leeway: .milliseconds(150)
        )
        timer.setEventHandler { [weak self] in
            Self.onMain {
                guard let self else { return }
                guard self.isSessionActive, !self.isStoppingSession else {
                    self.stopFrameKeepaliveTimer()
                    return
                }
                let activeOrStarting = (self.pipController?.isPictureInPictureActive ?? false) || self.isStartingTransition
                guard activeOrStarting else {
                    self.stopFrameKeepaliveTimer()
                    return
                }
                let now = CFAbsoluteTimeGetCurrent()
                if now - self.lastFrameEnqueuedAt >= Self.frameKeepaliveInterval * 0.85 {
                    // 文字未變時直接重用快取 CVPixelBuffer，零重繪成本，確保長靜音時 iOS 18 PiP 不黑屏。
                    self.enqueueCurrentFrame(forceRedraw: false)
                }
            }
        }
        timer.resume()
        frameKeepaliveTimer = timer
    }

    private func stopFrameKeepaliveTimer() {
        frameKeepaliveTimer?.cancel()
        frameKeepaliveTimer = nil
    }

    // MARK: - Controller Setup, Rebuild & Layer Lifecycle

    @discardableResult
    private func setupControllerIfReady() -> Bool {
        guard isSessionActive, !isStoppingSession, pipController == nil else { return false }
        guard let sourceView = dockedSourceView,
              sourceView.window != nil,
              !sourceView.bounds.isEmpty,
              translator != nil else {
            return false
        }

        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1.0).cgColor
        layer.preventsDisplaySleepDuringVideoPlayback = false
        layer.frame = sourceView.bounds
        configureTimebase(for: layer)

        sourceView.attachDisplayLayer(layer)
        self.displayLayer = layer
        self.enqueuedFrameCount = 0
        CATransaction.flush()

        // 必須在建立 AVPictureInPictureController 前先送入至少一幀有效 CMSampleBuffer，
        // 否則 iOS 會將 isPictureInPicturePossible 維持在 false。
        enqueueCurrentFrame(forceRedraw: true)

        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.canStartPictureInPictureAutomaticallyFromInline = !isSuppressedByUserX
        controller.requiresLinearPlayback = true
        controller.delegate = self
        controller.invalidatePlaybackState()

        self.pipController = controller
        self.lastControllerCreatedAt = Date()
        self.needsControllerRebuildOnForeground = false

        observeControllerState(controller)
        AppLog.pip.info("PiP state: controller prepared (mode=sampleBuffer, possible=\(controller.isPictureInPicturePossible), autoInline=\(controller.canStartPictureInPictureAutomaticallyFromInline), phase=\(self.foregroundPhase.rawValue, privacy: .public))")

        // 前景時絕不啟動浮窗；若建立當下已處於背景且使用者未按 × 且未由重建啟動流程接管，才安排背景啟動。
        if isInBackground && !isInForeground && !isSuppressedByUserX && !pendingStartAfterRebuild {
            scheduleBackgroundStartFallback()
        }
        return true
    }

    /// 完整重建 AVPictureInPictureController 與 AVSampleBufferDisplayLayer，
    /// 徹底清除系統衝突讓位或按 × 後殘留的異常狀態（例如 isPictureInPicturePossible 卡在 false 或代理失效）。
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
        stopFrameKeepaliveTimer()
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
        if let oldLayer = displayLayer {
            oldLayer.sampleBufferRenderer.flush()
            oldLayer.controlTimebase = nil
            dockedSourceView?.detachDisplayLayer(oldLayer)
            displayLayer = nil
        }
        controlTimebase = nil
        lastEnqueuedPTS = .invalid

        if isInForeground {
            try? AudioSessionManager.activateForPiP(force: false)
            AudioSessionManager.resumeBackgroundKeepalive()
        } else {
            AudioSessionManager.ensureActiveForPiPInBackground()
        }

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
                enqueueCurrentFrame(forceRedraw: false)
                startFrameKeepaliveTimer()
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

        // 僅追蹤真正的系統音訊中斷（interruption .began），不把 YouTube 正常播片觸發的
        // silenceSecondaryAudioHint 誤判為 PiP 搶佔衝突，避免使用者按 × 被誤判為系統讓位。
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

        lifecycleObservers = [
            willEnterFg,
            didBecomeActive,
            willResignActive,
            didEnterBg,
            audioInterruption,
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
            enqueueCurrentFrame(forceRedraw: false)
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

        // 返回前景時一律清除前一次背景的讓位、系統暫停、按 × 抑制狀態與所有背景重試計時器。
        cancelBackgroundTimers()
        conflictRetryAttempt = 0
        isDisplacedBySystem = false
        isSuspendedBySystem = false
        needsControllerRebuildBeforeNextStart = false
        pendingStartAfterRebuild = false

        if isSuppressedByUserX {
            isSuppressedByUserX = false
            needsControllerRebuildOnForeground = true
        }
        if clearedDisplaced || clearedSuspended {
            needsControllerRebuildOnForeground = true
        }

        // 前景時確保 AudioSession 與靜音保活處於作用中，再檢查或重建 PiP 控制器。
        try? AudioSessionManager.activateForPiP(force: false)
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

        if let sourceView = dockedSourceView, let displayLayer {
            sourceView.attachDisplayLayer(displayLayer)
        }
        enqueueCurrentFrame(forceRedraw: false)
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.invalidatePlaybackState()
    }

    private func handleDidEnterBackground() {
        guard isSessionActive, !isStoppingSession else { return }

        foregroundPhase = .background
        dockFallbackWorkItem?.cancel()
        dockFallbackWorkItem = nil
        isDockingForForeground = false

        // 若使用者已在本次背景期間按 ×，保持隱藏，絕不重試。
        guard !isSuppressedByUserX else {
            cancelBackgroundTimers()
            AppLog.pip.info("PiP state: background entry skipped (suppressed by user x)")
            return
        }

        conflictRetryAttempt = 0
        AudioSessionManager.ensureActiveForPiPInBackground()

        AppLog.pip.info("PiP state: background entry (hasController=\(self.pipController != nil), active=\(self.pipController?.isPictureInPictureActive ?? false), possible=\(self.pipController?.isPictureInPicturePossible ?? false), suspended=\(self.pipController?.isPictureInPictureSuspended ?? false), starting=\(self.isStartingTransition), needsRebuild=\(self.needsControllerRebuildOnForeground || self.needsControllerRebuildBeforeNextStart))")

        guard let controller = pipController else {
            pendingStartAfterRebuild = true
            if setupControllerIfReady() {
                let delay = (pipController?.isPictureInPicturePossible == true) ? 0.15 : 0.90
                schedulePostRebuildStart(delay: delay, isConflictReclaim: false)
            }
            return
        }

        enqueueCurrentFrame(forceRedraw: false)

        if controller.isPictureInPictureActive && !controller.isPictureInPictureSuspended && !isSuspendedBySystem {
            startFrameKeepaliveTimer()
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
        // 若未觸發（例如裝置關閉自動 PiP、剛重建尚未自動觸發或另一 App 正佔用槽位），短延遲後補發背景啟動。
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

        AudioSessionManager.ensureActiveForPiPInBackground()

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
        if let sourceView = dockedSourceView, let displayLayer {
            sourceView.attachDisplayLayer(displayLayer)
        }
        enqueueCurrentFrame(forceRedraw: false)
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.invalidatePlaybackState()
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

    // MARK: - Teardown & MainActor Dispatch Helpers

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
        renderCoalesceScheduled = false

        cancelBackgroundTimers()
        cancelStartingTransitionTimeout()
        stopFrameKeepaliveTimer()
        dockFallbackWorkItem?.cancel()
        dockFallbackWorkItem = nil
        stopFallbackWorkItem?.cancel()
        stopFallbackWorkItem = nil
        removeLifecycleObservers()
        possibleObservation?.invalidate()
        possibleObservation = nil
        suspendedObservation?.invalidate()
        suspendedObservation = nil
        translatorChangeCancellable?.cancel()
        translatorChangeCancellable = nil

        if let controller = pipController {
            controller.canStartPictureInPictureAutomaticallyFromInline = false
            controller.delegate = nil
            pipController = nil
        }
        if let layer = displayLayer {
            layer.sampleBufferRenderer.flush()
            layer.controlTimebase = nil
            dockedSourceView?.detachDisplayLayer(layer)
            displayLayer = nil
        }
        controlTimebase = nil
        lastEnqueuedPTS = .invalid
        enqueuedFrameCount = 0
        frameRenderer.reset()
        translator = nil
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

    // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {
        let controllerID = ObjectIdentifier(pictureInPictureController)
        Self.onMain { [weak self] in
            guard let self, self.pipController.map(ObjectIdentifier.init) == controllerID else { return }
            // 即時字幕為持續串流，不因暫停鍵凍結畫面；若系統切換狀態則立即刷新為作用中。
            self.enqueueCurrentFrame(forceRedraw: false)
            if !playing {
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          let controller = self.pipController,
                          ObjectIdentifier(controller) == controllerID else { return }
                    controller.invalidatePlaybackState()
                }
            }
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        // Apple 官方即時串流建議值：duration = .positiveInfinity 隱藏進度條並避免載入轉圈。
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        let controllerID = ObjectIdentifier(pictureInPictureController)
        Self.onMain { [weak self] in
            guard let self, self.pipController.map(ObjectIdentifier.init) == controllerID else { return }
            self.enqueueCurrentFrame(forceRedraw: false)
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        completionHandler()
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
            self.enqueueCurrentFrame(forceRedraw: false)
            self.startFrameKeepaliveTimer()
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
                self.stopFrameKeepaliveTimer()
            } else {
                self.isDisplacedBySystem = false
                self.needsControllerRebuildBeforeNextStart = false
                self.conflictRetryAttempt = 0
                self.enqueueCurrentFrame(forceRedraw: false)
                self.startFrameKeepaliveTimer()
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
            self.stopFrameKeepaliveTimer()
            self.startConfirmationWorkItem?.cancel()
            self.startConfirmationWorkItem = nil

            guard self.isSessionActive, !self.isStoppingSession else { return }

            self.needsControllerRebuildOnForeground = true
            self.needsControllerRebuildBeforeNextStart = true
            AppLog.pip.notice("PiP state: start failed: \(message, privacy: .public)")
            self.onActiveChanged?(false)

            // 若在背景且使用者並未按 ×（例如另一 App 正佔用系統 PiP 槽位），優雅讓位並退避重試回收，絕不終止翻譯階段。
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
            self.stopFrameKeepaliveTimer()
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
            if let sourceView = self.dockedSourceView, let displayLayer = self.displayLayer {
                sourceView.attachDisplayLayer(displayLayer)
                self.enqueueCurrentFrame(forceRedraw: false)
            }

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

            // 背景下被停止且未經過 restoreUserInterface：區分「系統／他牌 PiP 衝突讓位」與「使用者主動按 × 隱藏」。
            let now = Date()
            let wasRecentlySuspended = self.isSuspendedBySystem
                || self.isDisplacedBySystem
                || pictureInPictureController.isPictureInPictureSuspended
                || now.timeIntervalSince(self.lastSuspendedAt) < 3.0
            let hadRecentAudioConflict = now.timeIntervalSince(self.lastAudioConflictAt) < 1.5
            let pipBecameUnavailable = !pictureInPictureController.isPictureInPicturePossible
            let stoppedImmediatelyAfterStart = now.timeIntervalSince(self.lastPiPStartedAt) < 0.8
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

            // 使用者主動按 PiP 原生關閉鍵（×）：僅隱藏本次背景停留期間的浮窗，音訊擷取／辨識／翻譯持續執行，
            // 不跳回 App，並全面抑制背景重試，直到下次「返回前景 → 再次切出背景」才恢復。
            self.isSuppressedByUserX = true
            self.isDisplacedBySystem = false
            self.needsControllerRebuildOnForeground = true
            self.conflictRetryAttempt = 0
            self.cancelBackgroundTimers()
            pictureInPictureController.canStartPictureInPictureAutomaticallyFromInline = false
            AppLog.pip.info("PiP state: x pressed by user; suppressed until next foreground->background cycle")
        }
    }
}
