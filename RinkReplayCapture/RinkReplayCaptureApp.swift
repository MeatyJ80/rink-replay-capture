import SwiftUI

@main
struct RinkReplayCaptureApp: App {
    @StateObject private var dock = DockController()

    var body: some Scene {
        WindowGroup {
            Group {
                if UIDevice.current.userInterfaceIdiom == .pad { TabletHome() }
                else { ContentView() }
            }.environmentObject(dock)
        }
    }
}

