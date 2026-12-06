import SwiftUI

@main
struct LiveSubApp: App {
    init() {
        SourceLanguage.migrateLegacySelectionIfNeeded()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
