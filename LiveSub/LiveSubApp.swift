import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        // 強制主 App 介面維持直向；若系統針對非主應用場景查詢則不額外限制。
        if let role = window?.windowScene?.session.role, role != .windowApplication {
            return .all
        }
        return .portrait
    }
}

@main
struct LiveSubApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        SourceLanguage.migrateLegacySelectionIfNeeded()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
