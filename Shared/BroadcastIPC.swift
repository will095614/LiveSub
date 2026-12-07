import CoreFoundation
import Darwin
import Foundation

/// 主 App 與 Broadcast Extension 之間的跨進程控制通道：
/// - Darwin Notification（`notify_post` + `notify_register_dispatch`，直接喚醒高優先序 GCD 佇列，零輪詢延遲）
/// - Loopback Socket 控制指令（透過既有音訊連線即時送達 "STOP"）
/// - App Group 旗標（僅供廣播啟動瞬間的競態防範，絕不輪詢）
enum BroadcastIPC {
    static let appGroupID = "group.com.will095614.LiveSub"
    static let stopNotificationName = "com.will095614.LiveSub.stopBroadcast"
    static let socketStopCommand = Data([0x53, 0x54, 0x4F, 0x50]) // "STOP"

    private static let stopFlagKey = "livesub.stopBroadcastRequested"
    private static let stopTimestampKey = "livesub.stopBroadcastTimestamp"
    private static let defaultsQueue = DispatchQueue(
        label: "com.will095614.LiveSub.BroadcastIPC.defaults",
        qos: .userInitiated
    )

    /// 取得可用的 App Group UserDefaults；若目前簽名（例如免費簽名 SideStore）未佈建 App Group 容器則回傳 nil，不觸發沙盒錯誤。
    private static func sharedDefaults() -> UserDefaults? {
        for groupID in candidateAppGroupIDs() {
            if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) != nil,
               let defaults = UserDefaults(suiteName: groupID) {
                return defaults
            }
        }
        return nil
    }

    private static func candidateAppGroupIDs() -> [String] {
        var candidates: [String] = []
        if let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty {
            let baseAppID = bundleID.replacingOccurrences(of: ".Broadcast", with: "")
            let derived = "group.\(baseAppID)"
            candidates.append(derived)
        }
        if !candidates.contains(appGroupID) {
            candidates.append(appGroupID)
        }
        return candidates
    }

    /// 開始新翻譯階段時清除前一次的停止旗標，避免誤傷新啟動的廣播。
    static func clearStopFlag() {
        defaultsQueue.async {
            guard let defaults = sharedDefaults() else { return }
            defaults.set(false, forKey: stopFlagKey)
            defaults.set(0.0, forKey: stopTimestampKey)
        }
    }

    /// 主 App 按下「停止」時呼叫：第一時間直接送出 Darwin 通知喚醒 Extension 立即結束廣播，
    /// 再於序列背景佇列補寫 App Group 旗標作為啟動競態防範，絕不阻塞主執行緒或拖慢通知送達。
    static func requestStopBroadcast() {
        let status = stopNotificationName.withCString { cName in
            notify_post(cName)
        }
        if status != UInt32(NOTIFY_STATUS_OK) {
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            CFNotificationCenterPostNotification(
                center,
                CFNotificationName(stopNotificationName as CFString),
                nil,
                nil,
                true
            )
        }

        let timestamp = Date().timeIntervalSince1970
        defaultsQueue.async {
            guard let defaults = sharedDefaults() else { return }
            defaults.set(true, forKey: stopFlagKey)
            defaults.set(timestamp, forKey: stopTimestampKey)
        }
    }

    /// Extension 於 `broadcastStarted` 啟動瞬間一次性檢查是否存在針對本次廣播的停止請求。
    static func isStopRequested(since broadcastStartTimestamp: TimeInterval) -> Bool {
        guard let defaults = sharedDefaults() else { return false }
        guard defaults.bool(forKey: stopFlagKey) else { return false }
        let timestamp = defaults.double(forKey: stopTimestampKey)
        return timestamp >= (broadcastStartTimestamp - 0.5)
    }

    /// 直接透過 Darwin `notify_register_dispatch` 在 `.userInteractive` 佇列上接收停止通知，
    /// 不依賴 CFRunLoop 或輪詢；若註冊失敗則退回 CFNotificationCenter。
    final class DarwinStopObserver {
        private static let callbackQueue = DispatchQueue(
            label: "com.will095614.LiveSub.Broadcast.darwinStop",
            qos: .userInteractive
        )
        private static let cfFallbackLock = NSLock()
        private static var cfFallbackHandlers: [UInt64: () -> Void] = [:]
        private static var cfNextToken: UInt64 = 1
        private static var cfIsRegistered = false
        private static let cfObserverAnchor = NSObject()

        private let stateLock = NSLock()
        private var notifyToken: Int32 = Int32(NOTIFY_TOKEN_INVALID)
        private var cfToken: UInt64?
        private var isInvalidated = false

        init(onStopRequested: @escaping () -> Void) {
            var token: Int32 = Int32(NOTIFY_TOKEN_INVALID)
            let status = BroadcastIPC.stopNotificationName.withCString { cName in
                notify_register_dispatch(cName, &token, Self.callbackQueue) { [weak self] _ in
                    guard let self else { return }
                    let active = self.stateLock.withLock { !self.isInvalidated }
                    guard active else { return }
                    onStopRequested()
                }
            }

            if status == UInt32(NOTIFY_STATUS_OK), token != Int32(NOTIFY_TOKEN_INVALID) {
                stateLock.withLock {
                    notifyToken = token
                }
            } else {
                let assignedCFToken: UInt64 = Self.cfFallbackLock.withLock {
                    let id = Self.cfNextToken
                    Self.cfNextToken &+= 1
                    Self.cfFallbackHandlers[id] = onStopRequested
                    if !Self.cfIsRegistered {
                        Self.cfIsRegistered = true
                        let center = CFNotificationCenterGetDarwinNotifyCenter()
                        let observerPtr = Unmanaged.passUnretained(Self.cfObserverAnchor).toOpaque()
                        CFNotificationCenterAddObserver(
                            center,
                            observerPtr,
                            { _, _, _, _, _ in
                                DarwinStopObserver.dispatchCFStopSignal()
                            },
                            BroadcastIPC.stopNotificationName as CFString,
                            nil,
                            .deliverImmediately
                        )
                    }
                    return id
                }
                stateLock.withLock {
                    cfToken = assignedCFToken
                }
            }
        }

        deinit {
            invalidate()
        }

        func invalidate() {
            let (tokenToCancel, cfTokenToRemove): (Int32, UInt64?) = stateLock.withLock {
                if isInvalidated {
                    return (Int32(NOTIFY_TOKEN_INVALID), nil)
                }
                isInvalidated = true
                let t = notifyToken
                notifyToken = Int32(NOTIFY_TOKEN_INVALID)
                let cf = cfToken
                cfToken = nil
                return (t, cf)
            }

            if tokenToCancel != Int32(NOTIFY_TOKEN_INVALID) {
                _ = notify_cancel(tokenToCancel)
            }
            if let cfID = cfTokenToRemove {
                Self.cfFallbackLock.withLock {
                    Self.cfFallbackHandlers.removeValue(forKey: cfID)
                    if Self.cfFallbackHandlers.isEmpty && Self.cfIsRegistered {
                        Self.cfIsRegistered = false
                        let center = CFNotificationCenterGetDarwinNotifyCenter()
                        let observerPtr = Unmanaged.passUnretained(Self.cfObserverAnchor).toOpaque()
                        CFNotificationCenterRemoveObserver(
                            center,
                            observerPtr,
                            CFNotificationName(BroadcastIPC.stopNotificationName as CFString),
                            nil
                        )
                    }
                }
            }
        }

        private static func dispatchCFStopSignal() {
            let callbacks: [() -> Void] = cfFallbackLock.withLock {
                Array(cfFallbackHandlers.values)
            }
            for callback in callbacks {
                callback()
            }
        }
    }
}
