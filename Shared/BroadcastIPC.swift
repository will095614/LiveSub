import CoreFoundation
import Foundation

/// 主 App 與 Broadcast Extension 之間的跨進程控制通道：
/// - App Group 旗標（若裝置簽名已佈建 App Group 容器則讀寫共享 UserDefaults）
/// - Darwin Notification（不依賴 App Group，跨進程即時喚醒 Extension 結束廣播）
/// - Loopback Socket 控制指令（透過既有音訊連線即時送達 "STOP"）
enum BroadcastIPC {
    static let appGroupID = "group.com.will095614.LiveSub"
    static let stopNotificationName = "com.will095614.LiveSub.stopBroadcast"
    static let socketStopCommand = Data([0x53, 0x54, 0x4F, 0x50]) // "STOP"

    private static let stopFlagKey = "livesub.stopBroadcastRequested"
    private static let stopTimestampKey = "livesub.stopBroadcastTimestamp"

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
        guard let defaults = sharedDefaults() else { return }
        defaults.set(false, forKey: stopFlagKey)
        defaults.set(0.0, forKey: stopTimestampKey)
    }

    /// 主 App 按下「停止」時呼叫：寫入 App Group 停止旗標並發送 Darwin 通知要求 Extension 結束廣播。
    static func requestStopBroadcast() {
        if let defaults = sharedDefaults() {
            defaults.set(true, forKey: stopFlagKey)
            defaults.set(Date().timeIntervalSince1970, forKey: stopTimestampKey)
        }
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(stopNotificationName as CFString),
            nil,
            nil,
            true
        )
    }

    /// Extension 檢查是否存在針對本次廣播（含啟動前短暫競態視窗）的停止請求。
    static func isStopRequested(since broadcastStartTimestamp: TimeInterval) -> Bool {
        guard let defaults = sharedDefaults() else { return false }
        guard defaults.bool(forKey: stopFlagKey) else { return false }
        let timestamp = defaults.double(forKey: stopTimestampKey)
        return timestamp >= (broadcastStartTimestamp - 0.5)
    }

    /// 執行緒與記憶體皆安全的 Darwin Notification 監聽器（以靜態鎖保護回呼表，避免跨執行緒指標懸空）。
    final class DarwinStopObserver {
        private static let lock = NSLock()
        private static var handlers: [UInt64: () -> Void] = [:]
        private static var nextToken: UInt64 = 1
        private static var isRegistered = false
        private static let observerAnchor = NSObject()

        private var token: UInt64?

        init(onStopRequested: @escaping () -> Void) {
            let assignedToken: UInt64 = Self.lock.withLock {
                let id = Self.nextToken
                Self.nextToken &+= 1
                Self.handlers[id] = onStopRequested
                if !Self.isRegistered {
                    Self.isRegistered = true
                    let center = CFNotificationCenterGetDarwinNotifyCenter()
                    let observerPtr = Unmanaged.passUnretained(Self.observerAnchor).toOpaque()
                    CFNotificationCenterAddObserver(
                        center,
                        observerPtr,
                        { _, _, _, _, _ in
                            DarwinStopObserver.dispatchStopSignal()
                        },
                        BroadcastIPC.stopNotificationName as CFString,
                        nil,
                        .deliverImmediately
                    )
                }
                return id
            }
            self.token = assignedToken
        }

        deinit {
            invalidate()
        }

        func invalidate() {
            Self.lock.withLock {
                guard let id = token else { return }
                token = nil
                Self.handlers.removeValue(forKey: id)
                if Self.handlers.isEmpty && Self.isRegistered {
                    Self.isRegistered = false
                    let center = CFNotificationCenterGetDarwinNotifyCenter()
                    let observerPtr = Unmanaged.passUnretained(Self.observerAnchor).toOpaque()
                    CFNotificationCenterRemoveObserver(
                        center,
                        observerPtr,
                        CFNotificationName(BroadcastIPC.stopNotificationName as CFString),
                        nil
                    )
                }
            }
        }

        private static func dispatchStopSignal() {
            let callbacks: [() -> Void] = lock.withLock {
                Array(handlers.values)
            }
            for callback in callbacks {
                callback()
            }
        }
    }
}
