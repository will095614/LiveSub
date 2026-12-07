import CoreFoundation
import Foundation
import OSLog

/// 主 App 與 Broadcast Extension 之間的跨進程控制通道（三路獨立互為備援）：
/// 1. Darwin Notification（同時註冊 CFNotificationCenter 與 notify_register_dispatch 於主執行緒佇列）
/// 2. Loopback Socket 控制指令（透過既有音訊連線即時送達 "STOP"）
/// 3. App Group 停止旗標（同步寫入共享 UserDefaults + 容器標記檔，避免 iOS 18 cfprefsd 快取延遲）
enum BroadcastIPC {
    static let appGroupID = "group.com.will095614.LiveSub"
    static let stopNotificationName = "com.will095614.LiveSub.stopBroadcast"
    static let socketStopCommand = Data([0x53, 0x54, 0x4F, 0x50]) // "STOP"

    private static let stopFlagKey = "livesub.stopBroadcastRequested"
    private static let stopTimestampKey = "livesub.stopBroadcastTimestamp"
    private static let stopMarkerFilename = "livesub_stop_request.ts"
    private static let logger = Logger(subsystem: "com.will095614.LiveSub", category: "ipc")

    private struct SharedStorage {
        let groupID: String
        let defaults: UserDefaults?
        let markerURL: URL
    }

    /// 一次性快取解析後的 App Group 容器與 UserDefaults，避免在音訊回呼中反覆呼叫 containerURL。
    /// 若免費簽名未佈建 App Group 容器則為 nil，絕不觸發沙盒錯誤。
    private static let sharedStorage: SharedStorage? = {
        for groupID in candidateAppGroupIDs() {
            if let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) {
                let defaults = UserDefaults(suiteName: groupID)
                let markerURL = containerURL.appendingPathComponent(stopMarkerFilename, isDirectory: false)
                logger.info("BroadcastIPC resolved App Group storage: \(groupID, privacy: .public)")
                return SharedStorage(groupID: groupID, defaults: defaults, markerURL: markerURL)
            }
        }
        logger.notice("BroadcastIPC App Group container unavailable; relying on Darwin + socket channels")
        return nil
    }()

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

    /// 開始新翻譯階段時同步清除前一次的停止旗標與標記檔，避免誤傷新啟動的廣播。
    static func clearStopFlag() {
        guard let storage = sharedStorage else { return }
        if let defaults = storage.defaults {
            defaults.set(false, forKey: stopFlagKey)
            defaults.set(0.0, forKey: stopTimestampKey)
            defaults.synchronize()
        }
        try? FileManager.default.removeItem(at: storage.markerURL)
    }

    /// 主 App 按下「停止」時呼叫：
    /// 1. 立即同步寫入 App Group 停止標記檔與 UserDefaults（< 1ms，供 Extension 即時／備援讀取）
    /// 2. 立即透過 Darwin Notification 喚醒 Extension 結束廣播
    static func requestStopBroadcast() {
        let timestamp = Date().timeIntervalSince1970

        if let storage = sharedStorage {
            // 先寫入容器檔案（繞過 iOS 18 cfprefsd 跨進程快取延遲），再同步更新 UserDefaults。
            if let data = String(format: "%.6f", timestamp).data(using: .utf8) {
                try? data.write(to: storage.markerURL, options: [.atomic])
            }
            if let defaults = storage.defaults {
                defaults.set(true, forKey: stopFlagKey)
                defaults.set(timestamp, forKey: stopTimestampKey)
                defaults.synchronize()
            }
        }

        let hasAppGroup = (sharedStorage != nil)
        let notifyStatus = stopNotificationName.withCString { cName in
            notify_post(cName)
        }
        if notifyStatus != UInt32(NOTIFY_STATUS_OK) {
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            CFNotificationCenterPostNotification(
                center,
                CFNotificationName(stopNotificationName as CFString),
                nil,
                nil,
                true
            )
            logger.notice("BroadcastIPC notify_post failed (status=\(notifyStatus), hasAppGroup=\(hasAppGroup)); posted via CFNotificationCenter fallback")
        } else {
            logger.info("BroadcastIPC stop requested (notify_post=OK, hasAppGroup=\(hasAppGroup))")
        }
    }

    /// Extension 檢查是否存在針對本次廣播（含啟動前短暫競態視窗）的停止請求。
    /// 同時檢查容器檔案與 UserDefaults，確保 iOS 18 跨進程零延遲可見。
    static func isStopRequested(since broadcastStartTimestamp: TimeInterval) -> Bool {
        guard let storage = sharedStorage else { return false }
        let threshold = broadcastStartTimestamp - 0.5

        if FileManager.default.fileExists(atPath: storage.markerURL.path),
           let raw = try? String(contentsOf: storage.markerURL, encoding: .utf8),
           let fileTimestamp = TimeInterval(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           fileTimestamp >= threshold {
            return true
        }

        if let defaults = storage.defaults {
            defaults.synchronize()
            if defaults.bool(forKey: stopFlagKey) {
                let timestamp = defaults.double(forKey: stopTimestampKey)
                if timestamp >= threshold {
                    return true
                }
            }
        }
        return false
    }

    /// 執行緒與記憶體皆安全的雙重 Darwin Notification 監聽器：
    /// 同時註冊 CFNotificationCenter（Main RunLoop）與 notify_register_dispatch（DispatchQueue.main），
    /// 任一路送達皆立刻在主執行緒觸發（呼叫端以原子旗標去重），避免單一路徑因環境差異失靈。
    final class DarwinStopObserver {
        private static let cfLock = NSLock()
        private static var cfHandlers: [UInt64: () -> Void] = [:]
        private static var cfNextToken: UInt64 = 1
        private static var cfIsRegistered = false
        private static let cfObserverAnchor = NSObject()

        private let stateLock = NSLock()
        private var notifyToken: Int32 = Int32(NOTIFY_TOKEN_INVALID)
        private var cfToken: UInt64?
        private var isInvalidated = false

        init(onStopRequested: @escaping () -> Void) {
            // 1. 註冊 CFNotificationCenter Darwin observer（iOS 18 跨進程穩定路徑，交付於 Main RunLoop）
            let assignedCFToken: UInt64 = Self.cfLock.withLock {
                let id = Self.cfNextToken
                Self.cfNextToken &+= 1
                Self.cfHandlers[id] = onStopRequested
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

            // 2. 同時註冊 notify_register_dispatch 於 DispatchQueue.main 作為雙重保險
            var token: Int32 = Int32(NOTIFY_TOKEN_INVALID)
            let status = BroadcastIPC.stopNotificationName.withCString { cName in
                notify_register_dispatch(cName, &token, DispatchQueue.main) { [weak self] _ in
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
                BroadcastIPC.logger.info("DarwinStopObserver registered (cf=true, notifyDispatch=true, token=\(token))")
            } else {
                BroadcastIPC.logger.notice("DarwinStopObserver registered (cf=true, notifyDispatch=false, status=\(status))")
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
                Self.cfLock.withLock {
                    Self.cfHandlers.removeValue(forKey: cfID)
                    if Self.cfHandlers.isEmpty && Self.cfIsRegistered {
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
            let callbacks: [() -> Void] = cfLock.withLock {
                Array(cfHandlers.values)
            }
            for callback in callbacks {
                callback()
            }
        }
    }
}
