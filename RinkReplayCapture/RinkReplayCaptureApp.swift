import SwiftUI

@main
struct RinkReplayCaptureApp: App {
    @StateObject private var dock = DockController()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(dock)
        }
    }
}
