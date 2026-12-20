import SwiftUI
import AVFoundation
import Network

final class PathStatus: ObservableObject, @unchecked Sendable {
    @Published var available = false
    @Published var expensive = false
    private let monitor = NWPathMonitor()
    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async { [weak self] in
                self?.available = path.status == .satisfied
                self?.expensive = path.isExpensive || path.isConstrained
            }
        }
        monitor.start(queue:DispatchQueue(label:"rink.path"))
    }
    deinit { monitor.cancel() }
}

@MainActor
struct Readiness {
    let camera: CameraController
    let live: LiveGame
    let dock: DockController
    let free: Int64?
    let valid: Bool
    let hasKeys: Bool
    let mapped: Bool
    let mic: Bool
    init(_ camera: CameraController,_ live: LiveGame,_ dock: DockController) {
        self.camera = camera; self.live = live; self.dock = dock
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath:NSHomeDirectory())
        free = (attrs?[.systemFreeSize] as? NSNumber)?.int64Value
        mapped = camera.scout.ice.areaRequired
        valid = camera.scout.ice.panWindow() != nil && camera.scout.ice.visibleArea().count >= 3
        hasKeys = !live.selected.isEmpty && live.selected.allSatisfy { (try? $0.hasKey()) == true }
        mic = camera.audioEnabled && AVCaptureDevice.authorizationStatus(for:.audio) == .authorized &&
            camera.session.inputs.contains { ($0 as? AVCaptureDeviceInput)?.device.hasMediaType(.audio) == true }
    }
    var ready: Bool { camera.status == "Camera active" && !camera.configuring && camera.session.isRunning && !camera.session.isInterrupted }
    var reason: String? {
        GameRules.blocked(busy:camera.isRecording || camera.isFinalizing || live.active || live.saving,
            camera:ready,wide:camera.isWide,rear:camera.position == .back,mic:mic,mapped:mapped,mapValid:valid,
            follow:dock.armNext || dock.follows,connected:dock.isConnected,broadcast:live.oneTap,keys:hasKeys,
            free:free,heat:ProcessInfo.processInfo.thermalState.rawValue)
    }
}

struct GameDay: View {
    @ObservedObject var camera: CameraController
    @ObservedObject var board: ScoreboardController
    @ObservedObject var dock: DockController
    @ObservedObject var live: LiveGame
    @ObservedObject var bench: BenchLink
    @ObservedObject var network: PathStatus
    let start: () -> Void
    @Environment(\.dismiss) private var dismiss
    private func row(_ name:String,_ detail:String,_ ok:Bool?) -> some View {
        HStack {
            Image(systemName:ok == true ? "checkmark.circle.fill" : ok == nil ? "minus.circle" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok == true ? Color.mint : ok == nil ? Color.secondary : Color.orange)
            Text(name).font(.subheadline.weight(.semibold))
            Spacer()
            Text(detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }.accessibilityElement(children:.combine)
    }
    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from:.now,by:2)) { tick in
                let check = Readiness(camera,live,dock)
                List {
                    Section {
                        NavigationLink { GameImport(board:board) } label: {
                            Label("Import game",systemImage:"square.and.arrow.down")
                        }
                        NavigationLink { ScoreboardSettingsView(board:board) } label: { Label("Scoreboard",systemImage:"sportscourt") }
                        NavigationLink { StreamingSettings(live:live,camera:camera,board:board) } label: { Label("Broadcast",systemImage:"antenna.radiowaves.left.and.right") }
                        NavigationLink { PairPanel(link:bench,host:true).padding().navigationTitle("Remote") } label: { Label("Remote",systemImage:"ipad") }
                    } header: { Text(board.home.name + "  vs  " + board.away.name) }
                    Section("Pregame checks") {
                        row("Camera",camera.lensName + (camera.isWide ? " • Landscape" : " • Portrait"),check.ready)
                        row("Gimbal",dock.isConnected ? "Connected" : "Optional",dock.isConnected ? true : nil)
                        row("Boundaries",check.mapped ? (check.valid ? "Aligned" : "Check center or remap") : "Full frame",check.mapped ? check.valid : nil)
                        row("Tracking",dock.follows ? "Following" : dock.armNext ? "Armed" : "Manual",dock.armNext || dock.follows ? check.valid && dock.isConnected : nil)
                        row("Microphone",check.mic ? "Input attached" : "Check audio settings",check.mic)
                        row("Storage",check.free.map { String(format:"%.1f GB free",Double($0)/1e9) } ?? "Unknown",(check.free ?? 0) >= 10_000_000_000)
                        row("Internet",network.available ? (network.expensive ? "Metered or limited" : "Path available") : "No path",network.available)
                        row("Destinations",live.oneTap ? (check.hasKeys ? live.channels + " • keys saved" : "Missing key") : "Local only",live.oneTap ? check.hasKeys : nil)
                        row("Scoreboard",board.showScoreboard ? "Check teams and score" : "Hidden",board.showScoreboard ? board.home.name != "Home" && board.away.name != "Away" : nil)
                        let fresh = tick.date.timeIntervalSince(bench.lastPulse) < 5
                        row("iPad remote",bench.paired ? (fresh ? "Responding" : "No response") : "Optional",bench.paired ? fresh : nil)
                    }
                    Section("Phone health") {
                        let level = UIDevice.current.batteryLevel
                        row("Battery",level < 0 ? "Unknown" : String(Int(level*100)) + "%",level >= 0.25)
                        let hot = ProcessInfo.processInfo.thermalState.rawValue >= 2
                        row("Temperature",hot ? "Cool phone" : "Normal or warm",!hot)
                        Text("Checks confirm local inputs and network availability. Verify audio, video and upload speed with a short test. Leave enough storage for the whole game.").font(.caption)
                    }
                }.safeAreaInset(edge:.bottom) {
                    VStack(spacing:6) {
                        if let reason = check.reason { Text(reason).foregroundStyle(.orange).font(.caption) }
                        if live.oneTap && !network.available { Text("Offline • recording can start while the stream retries").font(.caption) }
                        Button(action:start) {
                            Text(live.oneTap ? "Start Game • Go live on " + live.channels : "Start Game • Record only").bold().frame(maxWidth:.infinity,minHeight:38)
                        }.buttonStyle(.borderedProminent).tint(live.oneTap ? .red : .blue).disabled(check.reason != nil)
                    }.padding(12).background(.regularMaterial)
                }
            }
            .navigationTitle("Game day").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
