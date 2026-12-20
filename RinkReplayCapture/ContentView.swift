import SwiftUI
import UIKit
import AVFoundation
import Security

struct ContentView: View {
    @EnvironmentObject private var dock: DockController
    @StateObject private var camera = CameraController()
    @StateObject private var board = ScoreboardController()

    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var bench = BenchLink()
    @AppStorage("rink.stopOnLinkLoss") private var stopOnLinkLoss = true
    @State private var linkTimedOut = false
    @State private var remoteNotice = ""
    @State private var thermal = ProcessInfo.processInfo.thermalState
    @StateObject private var network = PathStatus()
    @State private var gameDay = false
    @AppStorage("showTarget") private var showTarget = false
    @AppStorage("remoteBroadcast") private var remoteBroadcast = false
    @State private var showControls = true
    @State private var showSettings = false
    @State private var showScoreSettings = false
    @StateObject private var live = LiveGame()
    @State private var showLiveInfo = false
    @State private var mapping = false
    @AppStorage("rink.areaEnabled") private var areaEnabled = false
    @State private var markCount = 0
    @State private var showAIInfo = false
    @State private var zoomStart: CGFloat = 1
    @State private var zooming = false

    @State private var pose = UIDeviceOrientation.unknown

    private func readPose() {
        let next = UIDevice.current.orientation
        if next.isLandscape || next.isPortrait { pose = next }
    }

    private func direction(wide: Bool) -> AVCaptureVideoOrientation {
        if pose == .landscapeLeft { return .landscapeRight }
        if pose == .landscapeRight { return .landscapeLeft }
        if wide {
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
            return scene?.interfaceOrientation == .landscapeLeft ? .landscapeLeft : .landscapeRight
        }
        return .portrait
    }

    private var cameraBusy: Bool {
        camera.isRecording || camera.isFinalizing || live.active
    }

    private var recordingTime: String {
        let seconds = camera.elapsedTime

        return String(
            format: "%02d:%02d:%02d",
            seconds / 3600,
            (seconds / 60) % 60,
            seconds % 60
        )
    }

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width > geometry.size.height
            let turn = !wide && pose.isLandscape
            let landscape = wide || turn
            let size = geometry.size

            let w = turn ? size.height : size.width
            let h = turn ? size.width : size.height
            let window = max(1, min(w - 256, (h - 8) * 16 / 9))
            ZStack {
                Color.black.ignoresSafeArea()

                CameraPreview(camera: camera, direction: direction(wide: wide))
                    .frame(width: mapping && landscape ? window : nil, height: mapping && landscape ? window * 9 / 16 : nil)
                    .ignoresSafeArea(edges: mapping ? [] : .all)
                    .allowsHitTesting(!mapping)
                    .contentShape(Rectangle())
                    .gesture(
                        MagnifyGesture()
                            .onChanged { value in
                                if !zooming {
                                    zoomStart = camera.zoomFactor
                                    zooming = true
                                }

                                camera.setZoom(
                                    zoomStart * value.magnification
                                )
                            }
                            .onEnded { _ in
                                zooming = false
                            }
                    )
                    .simultaneousGesture(
                        TapGesture().onEnded {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showControls.toggle()
                            }
                        }
                    )

                if areaEnabled && !mapping && landscape {
                    TimelineView(.periodic(from: .now, by: 0.12)) { _ in
                        AreaShade(points: camera.scout.ice.visibleArea(), draft: false)
                            .frame(width: max(w,h*16/9), height: max(h,w*9/16))
                            .frame(width: w,height:h).clipped()
                    }.allowsHitTesting(false)
                }
                if showTarget && dock.follows && landscape && !mapping {
                    if let p = dock.target {
                        let width = max(w,h*16/9)
                        let height = max(h,w*9/16)
                        Image(systemName:"scope").font(.largeTitle).foregroundStyle(.yellow)
                            .position(x:w/2 + (p.x-0.5)*width,y:h/2 + (0.5-p.y)*height)
                            .allowsHitTesting(false)
                    }
                }
                if mapping {
                    RinkGuide(ice: camera.scout.ice, suggest: suggestIce, dock: dock, mapping: $mapping, count: $markCount, wide: landscape, window: window)
                        .overlay(alignment:.top) { if !remoteNotice.isEmpty { Text(remoteNotice).font(.caption).padding(4).background(.black).foregroundStyle(.yellow).allowsHitTesting(false) } }
                        .onDisappear { scanToken = UUID(); remoteNotice = "" }
                } else {
                VStack(spacing: 8) {
                    if board.showScoreboard {
                        ScoreboardView(board: board)
                    }

                    if showControls || cameraBusy {
                        statusBar
                        if dock.follows {
                            Text("Confidence • " + dock.confidence).font(.caption.bold())
                                .foregroundStyle(dock.confidence == "High" ? Color.green : dock.confidence == "Medium" ? Color.yellow : Color.orange)
                                .padding(4).background(.black.opacity(0.75),in:Capsule())
                        }
                        if !reviewMessage.isEmpty {
                            Button(reviewMessage) { reviewMessage = "" }.font(.caption.bold()).foregroundStyle(.white)
                                .padding(5).background(.black.opacity(0.85),in:Capsule())
                        }
                        if thermal.rawValue >= 2 { Text(heat).bold().padding(6).background(.red, in: Capsule()).foregroundStyle(.white) }
                    }

                    Spacer(minLength: 0)

                    if showControls {
                        if landscape {
                            landscapeControls
                        } else {
                            portraitControls
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                }
            }
            .frame(width: turn ? size.height : size.width, height: turn ? size.width : size.height)
            .rotationEffect(.degrees(turn ? (pose == .landscapeLeft ? 90 : -90) : 0))
            .position(x: size.width / 2, y: size.height / 2)
        }
        .task(id: board.syncing) { await board.runSync() }
        .sheet(isPresented:$gameDay) {
            GameDay(camera:camera,board:board,dock:dock,live:live,bench:bench,network:network) {
                gameDay = false
                startGame()
            }
        }
        .onReceive(bench.commands) { remoteAction($0) }
        .onReceive(Timer.publish(every: 0.75, on: .main, in: .common).autoconnect()) { _ in reportGame() }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
            thermal = ProcessInfo.processInfo.thermalState
        }
        .onChange(of: bench.paired) { _, on in
            UIDevice.current.isBatteryMonitoringEnabled = true
            linkTimedOut = false
            if on {
                showSettings = false; gameDay = false
                beginPreview()
                reportGame()
            } else {
                if stopOnLinkLoss { Task { await dock.emergencyStop() } }
                camera.scout.relay.set(nil)
                remoteNotice = ""
            }
        }
        .onAppear {
            UIDevice.current.isBatteryMonitoringEnabled = true
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            readPose()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            readPose()
        }
        .alert("Camera", isPresented: Binding(get: { camera.lensError != nil },
            set: { if !$0 { camera.lensError = nil } })) {
            Button("OK", role: .cancel) { camera.lensError = nil }
        } message: { Text(camera.lensError ?? "") }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  raw == AVAudioSession.InterruptionType.ended.rawValue,
                  scenePhase == .active else { return }
            camera.protectAudio()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.wasInterruptedNotification, object:camera.session)) { _ in
            if dock.follows || dock.armNext { Task { await dock.emergencyStop() } }
            reviewMessage = "Camera interrupted • check recording and Follow"
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.interruptionEndedNotification, object:camera.session)) { _ in
            guard scenePhase == .active else { return }
            if live.active || camera.isRecording { camera.resumeCapture() }
            else if !cameraBusy { Task { await camera.start() } }
            reviewMessage = "Camera interruption ended • verify video and resume Follow"
        }
        .onReceive(board.objectWillChange) { _ in
            if live.active { Task { @MainActor in live.draw(board) } }
        }
        .alert("Live broadcast", isPresented: Binding(get: { live.issue != nil && !showLiveInfo }, set: { if !$0 { live.issue = nil } })) {
            Button("OK") { live.issue = nil }
        } message: { Text(live.issue ?? "") }
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showSettings) {
            settingsView
        }
        .sheet(isPresented: $showScoreSettings) {
            ScoreboardSettingsView(board: board)
        }
        .sheet(isPresented: $showLiveInfo) {
            NavigationStack {
                StreamingSettings(live: live, camera: camera, board: board)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Close") { showLiveInfo = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showAIInfo) {
            GimbalPanel(mapping: $mapping, count: $markCount, busy: cameraBusy, dock: dock, camera: camera)
        }
        .task {
            UIApplication.shared.isIdleTimerDisabled = true
            await camera.start()
            dock.startMonitoring()
        }
        .onDisappear {
            UIDevice.current.endGeneratingDeviceOrientationNotifications()
            UIApplication.shared.isIdleTimerDisabled = false

            Task {
                await dock.halt()
            }
        }
        .onChange(of: camera.isFinalizing) { _, finishing in
            if !finishing && scenePhase == .active && !live.active && !camera.session.isRunning {
                Task { await camera.start() }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                UIApplication.shared.isIdleTimerDisabled = true

                Task {
                    camera.protectAudio()
                    if !live.active && !camera.isRecording && !dock.follows && (!camera.session.isRunning || camera.status != "Camera active") {
                        await camera.start()
                    }
                    if !dock.isConnected && !dock.follows { dock.startMonitoring() }
                }
            } else if phase == .background {
                UIApplication.shared.isIdleTimerDisabled = false
                board.syncing = false
                mapping = false
                markCount = 0
                camera.scout.ice.reset()
                bench.close()
                live.stop(background: true)
                camera.stop()
                board.stopClock()

                Task {
                    await dock.halt()
                }
            }
        }
    }


    private func startGame() {
        guard !mapping, scenePhase == .active else { return }
        if let reason = Readiness(camera,live,dock).reason {
            remoteNotice = reason
            if !cameraBusy { live.issue = reason }
            return
        }
        live.issue = nil
        if live.oneTap || areaEnabled {
            live.start(camera,board:board,dock:dock,localOnly:!live.oneTap)
        } else { camera.startRecording() }
    }

    private var remoteTitle: String {
        (areaEnabled ? "Area • " : "") + (live.oneTap ? "Record + broadcast to " + live.channels + " • " + live.mode.rawValue : "Record on iPhone")
    }
    private var heat: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "Normal"
        case .fair: return "Warm"
        case .serious: return "Hot • cool phone"
        case .critical: return "Critical heat"
        default: return "Unknown"
        }
    }
    @State private var reviewMessage = ""
    @State private var scanToken = UUID()
    private func suggestIce() {
        guard mapping, markCount == 0, camera.isWide, !cameraBusy else { return }
        let token = UUID()
        scanToken = token
        remoteNotice = "Hold steady • finding ice"
        Task { @MainActor in
            guard await camera.prepareScout(), scanToken == token, mapping else {
                remoteNotice = "Camera unavailable. Tap the four corners."
                return
            }
            camera.scout.suggest { points in
                guard mapping, scanToken == token, markCount == 0, camera.isWide else { return }
                scanToken = UUID()
                if camera.scout.ice.applySuggestion(points) {
                    markCount = 4
                    remoteNotice = "Check the four suggested corners. Undo to correct."
                } else { remoteNotice = "Ice unclear. Tap corners manually." }
            }
            try? await Task.sleep(for:.seconds(2))
            if token == scanToken && mapping {
                scanToken = UUID()
                remoteNotice = "No frame. Tap corners manually."
            }
        }
    }
    private func flagPlay() {
        reviewMessage = "Saving review…"
        camera.scout.history.save { message in
            reviewMessage = message
            remoteNotice = message
            reportGame()
        }
    }
    private func beginPreview(repair: Bool = false) {
        camera.scout.relay.set { [weak bench] data in bench?.image(data) }
        Task { @MainActor in
            for _ in 0..<3 {
                guard bench.paired else { return }
                if await camera.prepareScout(repair: repair && !cameraBusy && !live.active && !mapping && !dock.follows) { return }
                try? await Task.sleep(for: .milliseconds(600))
            }
            if bench.paired { remoteNotice = "Camera video unavailable. Pair before recording or try 1080p." }
        }
    }
    private func reportGame() {
        guard bench.paired else { return }
        camera.scout.relay.adapt(bench.latency)
        let expired = Date().timeIntervalSince(bench.lastPulse) > 5
        if expired && !linkTimedOut && stopOnLinkLoss {
            Task { await dock.emergencyStop() }
            remoteNotice = "Remote timed out. Check gimbal before resuming."
        }
        linkTimedOut = expired
        var r = GameReport()
        r.home = board.home.name + " \(board.homeScore)"
        r.away = board.away.name + " \(board.awayScore)"
        r.period = board.period
        r.clock = "P" + board.period + " " + board.clockText
        r.running = board.clockRunning
        r.connected = dock.isConnected
        r.follow = dock.follows
        r.dock = dock.status
        r.mapping = mapping
        r.step = markCount
        if mapping { r.pins = camera.scout.ice.projected() }
        if mapping && markCount >= 4 || !mapping && areaEnabled {
            r.area = camera.scout.ice.visibleArea(draft: mapping)
        }
        r.busy = cameraBusy
        r.landscape = camera.isWide
        r.options = remoteBroadcast
        r.broadcast = live.oneTap
        r.destinations = live.channels
        r.quality = live.mode.rawValue
        r.diagnostic = showTarget ? dock.target : nil
        let blocked = cameraBusy || mapping ? nil : Readiness(camera,live,dock).reason
        let panelOpen = gameDay || showSettings || showAIInfo || showScoreSettings || showLiveInfo
        r.start = blocked == nil && !panelOpen && !mapping && !live.saving && !camera.configuring ? remoteTitle : ""
        r.message = panelOpen ? "Close the open panel on the iPhone." : (blocked ?? live.issue ?? remoteNotice)
        r.heat = heat
        r.stream = live.active ? live.summary : camera.isRecording ? "REC " + recordingTime : camera.status
        let battery = UIDevice.current.batteryLevel
        r.battery = battery < 0 ? "Battery —" : "\(Int(battery * 100))%"
        if let values = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()),
           let bytes = values[.systemFreeSize] as? NSNumber {
            r.disk = String(format: "%.1f GB free", bytes.doubleValue / 1e9)
        }
        bench.update(r)
    }
    private func remoteAction(_ value: String) {
        guard bench.paired else { return }
        if value == "emergency" {
            bench.confirmRequest()
            Task { await dock.emergencyStop() }
            return
        }
        guard scenePhase == .active else { return }
        if value == "preview" { beginPreview(repair: true); return }
        if stopOnLinkLoss && Date().timeIntervalSince(bench.lastPulse) > 5 && value != "stop" && value != "halt" { return }
        remoteNotice = ""
        defer { reportGame() }
        if value == "flag" { flagPlay(); return }
        
        if value == "halt" { Task { await dock.halt() }; return }
        if value == "stop" {
            if live.active { live.stop() }
            else if camera.isRecording { camera.stopRecording() }
            return
        }
        guard !gameDay && !showSettings && !showScoreSettings && !showLiveInfo && !showAIInfo else {
            remoteNotice = "Close the open panel on the iPhone first."
            return
        }
        if ["left","right","up","down"].contains(value) {
            guard dock.isConnected else { return }
            let x: Double = value == "left" ? -1 : value == "right" ? 1 : 0
            let y: Double = value == "up" ? 1 : value == "down" ? -1 : 0
            Task { await dock.nudge(x,y) }
            return
        }
        let ice = camera.scout.ice
        if mapping {
            if value == "suggest" { suggestIce(); return }
            if value == "cancel" { ice.cancelSetup(); mapping = false }
            if (value == "area" && ice.count == 4) || (value == "accept" && ice.count == 7) {
                if let error = ice.saveRink() { remoteNotice = error }
                else { dock.armRink(); mapping = false; remoteNotice = "Rink saved" }
            }
            if value == "undo" { ice.undo() }
            let parts = value.split(separator:":")
            if parts.first == "box", parts.count == 6, Int(parts[1]) == ice.count, camera.isWide {
                let numbers = parts.dropFirst(2).compactMap { Double($0) }
                if numbers.count == 4 && numbers.allSatisfy({ $0.isFinite }) {
                    remoteNotice = ice.box(CGPoint(x:numbers[0],y:numbers[1]), CGPoint(x:numbers[2],y:numbers[3])) ?? "Check all four corners"
                }
            } else if parts.first == "pin" && Int(parts.dropFirst().first ?? "") != ice.count {
                remoteNotice = "Pin changed. Tap the next corner again."
            } else if parts.count == 4, parts[0] == "pin", Int(parts[1]) == ice.count, camera.isWide,
               let x = Double(parts[2]), let y = Double(parts[3]), (0...1).contains(x), (0...1).contains(y) {
                remoteNotice = ice.mark(at: CGPoint(x:x,y:y)) ?? ""
            }
            markCount = ice.count
            return
        }
        if !cameraBusy && !live.saving && !camera.configuring {
            if value == "camera" {
                guard !areaEnabled && !dock.follows else { remoteNotice = "Turn off the rink area and Follow first"; return }
                camera.switchCamera(); return
            }
            if value == "local" { live.oneTap = false; return }
            if value == "broadcast" && remoteBroadcast {
                guard Readiness(camera,live,dock).hasKeys else { remoteNotice = "Set channels and keys on iPhone"; return }
                live.oneTap = true; return
            }
            if let mode = BroadcastMode(rawValue:value) { live.mode = mode; return }
        }
        if value == "overlay" { board.showScoreboard.toggle(); return }
        if value == "puck" { dock.puckAssist.toggle(); return }
        switch value {
        case "h+", "h-", "a+", "a-": board.changeScore(homeTeam:value.hasPrefix("h"),amount:value.hasSuffix("+") ? 1 : -1)
        case "clock": board.showClock = true; board.toggleClock()
        case "period:1","period:2","period:3","period:OT": board.period = String(value.dropFirst(7))
        case "z1","z2","z3": camera.setZoom(value == "z1" ? 1 : value == "z2" ? 2 : 3)
        case "halt": Task { await dock.halt() }
        case "follow": if dock.isConnected { Task { await dock.follow(camera) } }
        case "map":
            guard !cameraBusy, !camera.configuring, camera.position == .back, camera.isWide else { remoteNotice = "Use rear camera in landscape before recording."; return }
            if dock.isConnected { Task { await dock.setSystemTracking(false); await dock.halt() } }
            ice.begin(); markCount = 0; mapping = true
        default:
            guard value == "start:" + remoteTitle, !cameraBusy, !live.saving, !camera.configuring,
                  camera.isWide, camera.status == "Camera active" else { return }
            startGame()
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Button { if areaEnabled || dock.follows { live.issue = "Turn off the rink area and Follow before switching cameras." } else { camera.switchCamera() } } label: {
                Label(camera.configuring ? "Starting" : camera.lensName, systemImage: "camera.rotate.fill")
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .background(.white.opacity(0.16), in: Capsule())
            }
            .accessibilityHint("Switch between rear and front cameras")
            .disabled(cameraBusy || camera.configuring)
            if !cameraBusy {
                Button { gameDay = true } label: {
                    Label("Game day", systemImage:"checklist").font(.caption.bold()).padding(.horizontal,10).frame(minHeight:44)
                        .background(Color.mint,in:Capsule()).foregroundStyle(.black)
                }
            }
            if bench.paired { Image(systemName: "ipad").foregroundStyle(.cyan) }
            Label(
                (dock.follows || dock.armNext || dock.status.hasPrefix("Stopped")) ? dock.status : dock.isConnected ? "Gimbal" : "No gimbal",
                systemImage: dock.isConnected
                    ? "checkmark.circle.fill"
                    : "exclamationmark.circle"
            )
            .foregroundStyle(
                dock.isConnected ? Color.green : Color.orange
            )

            Spacer(minLength: 4)

            if camera.isRecording {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 8, height: 8)

                    Text(recordingTime)
                        .monospacedDigit()
                }
                .foregroundStyle(.red)
            } else if camera.isFinalizing {
                Text("Saving...")
            }

            Spacer(minLength: 4)

            if live.active {
                Button { live.stop() } label: {
                    Text(live.summary + "  ■ STOP").lineLimit(3).minimumScaleFactor(0.75).padding(8).background(Color.red, in: Capsule())
                }
            } else {
                Text(live.oneTap ? "RECORD WILL BROADCAST • " + live.channels : (areaEnabled ? "AREA • " + live.mode.rawValue : camera.actualQuality))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            }
        }
        .font(.caption2.bold())
        .foregroundStyle(.white)
        .padding(8)
        .background(
            Color.black.opacity(0.65),
            in: RoundedRectangle(cornerRadius: 8)
        )
    }

    private var gameControls: some View {
        HStack(spacing: 12) {
            controlButton("sportscourt.fill",title:"Scoreboard") { showScoreSettings = true }
            controlButton("gearshape",title:"Settings") { showSettings = true }
            recordButton
            controlButton("dot.radiowaves.left.and.right",title:live.active ? "On Air" : "Broadcast") { showLiveInfo = true }
        }
    }

    private var landscapeControls: some View {
        VStack(spacing: 6) {
            HStack {
                setupButton
                trackingMenu
                Spacer(minLength: 0)
            }
            HStack {
                zoomControls
                Spacer(minLength: 8)
                gameControls
            }
        }
    }

    private var portraitControls: some View {
        VStack(spacing: 12) {
            HStack { setupButton; trackingMenu }
            zoomControls
            gameControls
        }.padding(.bottom,10)
    }

    @ViewBuilder private var setupButton: some View {
            if !cameraBusy && !dock.follows {
                Button {
                    guard !camera.configuring, !cameraBusy else { return }
                    mapping = true
                    if dock.isConnected {
                        Task { await dock.setSystemTracking(false); await dock.halt() }
                    }
                    camera.scout.ice.begin()
                    markCount = 0
                } label: {
                    Label(markCount == 7 ? "Rink ready" : "Set up rink", systemImage: markCount == 7 ? "checkmark.circle.fill" : "viewfinder")
                        .font(.caption.bold()).padding(.horizontal, 12).frame(minHeight: 44)
                        .foregroundStyle(.black).background(markCount == 7 ? Color.mint : Color.cyan, in: Capsule())
                }
                .disabled(camera.configuring || camera.position != .back || live.saving)
            }

    }

    private var trackingMenu: some View {
        HStack(spacing: 6) {
            Button { showAIInfo = true } label: {
                Label(dock.follows ? "Following" : "Tracking", systemImage: "scope")
                    .font(.caption.bold()).foregroundStyle(.white).padding(12)
                    .background(.black.opacity(0.75), in: Capsule())
            }
            if dock.follows {
                Button { flagPlay() } label: {
                    Label("Bad Tracking",systemImage:"flag.fill").font(.caption.bold())
                        .foregroundStyle(.black).padding(10).background(.yellow,in:Capsule())
                }
                Button { Task { await dock.halt() } } label: {
                    Label("Stop tracking", systemImage: "stop.fill").labelStyle(.iconOnly)
                        .foregroundStyle(.white).padding(14).background(.red, in: Circle())
                }
            }
        }
    }

    private var zoomControls: some View {
        HStack(spacing: 8) {
            ForEach(
                [1.0, 2.0, 3.0, 5.0],
                id: \.self
            ) { factor in
                Button {
                    camera.setZoom(CGFloat(factor))
                } label: {
                    Text("\(Int(factor))x")
                        .font(.caption.bold())
                        .foregroundStyle(
                            abs(
                                camera.zoomFactor - CGFloat(factor)
                            ) < 0.15
                                ? Color.yellow
                                : Color.white
                        )
                        .frame(width: 38, height: 38)
                        .background(
                            Color.black.opacity(0.5),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
            }

            Text(
                String(
                    format: "%.1fx",
                    Double(camera.zoomFactor)
                )
            )
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.white)
        }
        .padding(5)
        .background(
            Color.black.opacity(0.65),
            in: Capsule()
        )
    }

    private var recordButton: some View {
        Button {
            if live.combined { live.stop() }
            else if camera.isRecording { camera.stopRecording() }
            else { startGame() }
        } label: {
            VStack(spacing: 4) {
                ZStack {
                    Circle()
                        .stroke(Color.white, lineWidth: 3)
                        .frame(width: 64, height: 64)

                    RoundedRectangle(
                        cornerRadius: (live.combined || camera.isRecording) ? 6 : 28
                    )
                    .fill(Color.red)
                    .frame(
                        width: (live.combined || camera.isRecording) ? 28 : 52,
                        height: (live.combined || camera.isRecording) ? 28 : 52
                    )
                }

                Text(
                    camera.isFinalizing
                        ? "Saving"
                        : camera.isRecording
                            ? "Stop"
                            : live.combined ? "Stop all" : live.oneTap ? "Start + Live" : "Start Game"
                )
                .font(.caption2.bold())
                .foregroundStyle(.white)
            }
        }
        .buttonStyle(.plain)
        .disabled(
            (live.active && !live.combined) || live.saving || camera.isFinalizing ||
            (!live.combined && !camera.isRecording &&
             camera.status != "Camera active")
        )
    }

    private func controlButton(
        _ symbol: String,
        title: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 20))
                    .frame(width: 42, height: 42)
                    .background(
                        Color.black.opacity(0.7),
                        in: Circle()
                    )

                Text(title)
                    .font(.caption2.bold())
            }
            .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }

    private var settingsView: some View {
        NavigationStack {
            Form {
                Section("Remote") {
                    Toggle("Allow iPad to arm saved channels",isOn:$remoteBroadcast)
                    PairPanel(link: bench, host: true)
                    Toggle("Stop gimbal if iPad disconnects", isOn: $stopOnLinkLoss)
                    Text("Update both devices. Recording and streaming continue if the remote disconnects.").font(.caption)
                }
                Section("Game interruptions") {
                    Label(camera.alertProtection ? "Alert protection requested" : "Alert protection unavailable",
                          systemImage: camera.alertProtection ? "bell.slash" : "exclamationmark.triangle")
                    Text("Use Banner for incoming calls and turn on a Focus to silence alerts. Answering calls or leaving the app can interrupt the game.")
                        .font(.footnote)
                }

                Section("Camera") {
                    Picker(
                        "Resolution",
                        selection: $camera.resolution
                    ) {
                        Text("720p").tag("720p")
                        Text("1080p").tag("1080p")
                        Text("4K").tag("4K")
                    }

                    Picker(
                        "Frame rate",
                        selection: $camera.frameRate
                    ) {
                        Text("30 FPS").tag(30)
                        Text("60 FPS").tag(60)
                    }

                    Toggle(
                        "Record audio",
                        isOn: $camera.audioEnabled
                    )

                    Button("Apply Camera Settings") {
                        Task {
                            await camera.start()
                        }
                    }

                    Button(camera.position == .back ? "Use Front Camera" : "Use Rear Camera") {
                        camera.switchCamera()
                    }
                }
                .disabled(cameraBusy || camera.configuring || areaEnabled || dock.follows)
                if cameraBusy || areaEnabled || dock.follows { Text("Stop capture and Follow, then turn off the rink area before changing camera format.").font(.caption) }

                Section("Tracking") {
                    Toggle("Show tracking target",isOn:$showTarget)
                    Text("The yellow marker shows the estimated play target in the preview only.")
                    Button("Stop gimbal",role:.destructive) { Task { await dock.emergencyStop() } }
                }
                Section("Tracking review") {
                    NavigationLink("Review saved plays") { PlayReview() }
                    Text("During Follow, Bad Tracking saves up to 10 seconds of sampled images and target data locally. No audio or automatic uploads. Swipe left on a review to delete it.")
                }
                Section("Recordings") {
                    if let recording = camera.lastRecording {
                        ShareLink(item: recording) {
                            Label(
                                "Share Last Recording",
                                systemImage: "square.and.arrow.up"
                            )
                        }
                    } else {
                        Text("No recent recording")
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Text("Rink Replay Hockey 4.0")
                    Text(camera.status)
                        .font(.caption)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        showSettings = false
                    }
                }
            }
        }
    }
}

enum StreamDestination: String, CaseIterable {
    case twitch = "Twitch"
    case youtube = "YouTube"

    var server: String {
        switch self {
        case .twitch: return "rtmps://ingest.global-contribute.live-video.net:443/app"
        case .youtube: return "rtmps://a.rtmps.youtube.com:443/live2"
        }
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "RinkReplayCapture") + ".streamKeys",
            kSecAttrAccount as String: rawValue,
            kSecAttrSynchronizable as String: false
        ]
    }

    func hasKey() throws -> Bool {
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw KeyError.unavailable }
        return true
    }

    // For the publisher only. Never interpolate into diagnostics or view state.
    func readKey() throws -> Data {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let bytes = result as? Data, !bytes.isEmpty else { throw KeyError.unavailable }
        return bytes
    }

    enum KeyError: Error { case unavailable, invalid }

    func save(_ input: String) throws {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !key.contains("://"), !key.contains(where: { $0.isWhitespace }) else {
            throw KeyError.invalid
        }
        let values: [String: Any] = [
            kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            let item = query.merging(values) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeyError.unavailable }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeyError.unavailable
        }
    }
}

struct StreamingSettings: View {
    @ObservedObject var live: LiveGame
    @ObservedObject var camera: CameraController
    @ObservedObject var board: ScoreboardController
    @State private var confirm = false
    @Environment(\.dismiss) private var dismiss

    private var destinations: String {
        StreamDestination.allCases.filter { live.selected.contains($0) }.map(\.rawValue).joined(separator: " and ")
    }
    private var blockedReason: String? {
        if live.saving { return "Saving game…" }
        if camera.isRecording { return "Stop local recording before going live." }
        if camera.isFinalizing { return "Finishing your recording…" }
        if camera.configuring { return "Getting the camera ready…" }
        if !camera.isWide { return "Turn the phone sideways to broadcast." }
        if live.selected.isEmpty { return "Choose Twitch or YouTube above to enable Go Live." }
        return nil
    }

    var body: some View {
        Form {
            Section("Stream quality") {
                Picker("Quality", selection: $live.mode) {
                    ForEach(BroadcastMode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
                }.pickerStyle(.segmented).disabled(live.active)
                Text("HD switches to 720p30 on sustained congestion or high heat. This briefly reconnects the stream. Combined recording uses the selected stream frame rate and at least the stream resolution.")
                    .font(.footnote)
            }
            Section("Destinations") {
                ForEach(StreamDestination.allCases, id: \.rawValue) { service in
                    Toggle(service.rawValue, isOn: Binding(get: { live.selected.contains(service) }, set: { enabled in
                        if enabled { live.selected.insert(service) } else { live.selected.remove(service) }
                    })).disabled(live.active)
                }
                if live.active {
                    Text(live.summary)
                    Button(live.combined ? "Stop all" : "Stop broadcast", role: .destructive) { live.stop() }
                } else {
                    Toggle("Record + Live", isOn: $live.oneTap)
                        .disabled(live.selected.isEmpty || camera.isRecording || live.saving)
                    if live.oneTap {
                        Text("Record starts a \(live.mode.fps) fps movie, broadcasts immediately to \(destinations) after all selected keys are saved. This setting stays on. Close this screen and tap Record in landscape.")
                            .font(.subheadline.bold()).foregroundStyle(.orange)
                    }
                    if !live.oneTap {
                    Button {
                        confirm = true
                    } label: {
                        Label(live.selected.isEmpty ? "Go Live" : "Go Live on \(destinations)", systemImage: "dot.radiowaves.left.and.right")
                            .font(.headline.bold())
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, minHeight: 56)
                            .foregroundStyle(.white)
                            .background(blockedReason == nil ? Color(red: 0.0, green: 0.48, blue: 0.23) : Color.gray, in: RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    .disabled(blockedReason != nil)
                    }
                    if let reason = blockedReason {
                        Text(reason).font(.subheadline)
                    } else if let issue = live.issue {
                        Text(issue).foregroundStyle(.orange)
                    } else if !live.oneTap {
                        Text("Hold your phone sideways and tap Go Live above. Record only saves video to your phone.")
                            .font(.subheadline)
                    }
                    Toggle("Show scoreboard on stream", isOn: $board.showScoreboard)
                    Text("\(live.mode.rawValue) • Microphone required. Keep the app open while streaming.")
                        .font(.footnote)
                }
            }
            .confirmationDialog("Broadcast camera and microphone to \(destinations)?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Start on \(destinations)", role: .destructive) {
                    live.start(camera, board: board)
                    if live.active { dismiss() }
                }
                Button("Cancel", role: .cancel) {}
            }
            ForEach(StreamDestination.allCases, id: \.rawValue) { destination in
                StreamKeySection(destination: destination).disabled(live.active)
            }
        }
        .navigationTitle("Live broadcast")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct StreamKeySection: View {
    let destination: StreamDestination
    @Environment(\.scenePhase) private var phase
    @State private var draft = ""
    @State private var saved: Bool?
    @State private var notice = ""
    @State private var confirming = false

    var body: some View {
        Section(destination.rawValue) {
            Text(destination.server).font(.caption).foregroundStyle(.secondary)
            Text(saved == true ? "Saved on this iPhone" : saved == false ? "No key saved" : "Key status unavailable")
            SecureField("Paste stream key", text: $draft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button(saved == true ? "Replace key" : "Save key") {
                do {
                    try destination.save(draft)
                    draft = ""
                    saved = true
                    notice = "Key saved. Connection untested."
                } catch StreamDestination.KeyError.invalid {
                    notice = "Enter only the key, without spaces or a server address."
                } catch {
                    notice = "Could not save the key. Unlock your iPhone and try again."
                }
            }
            .disabled(draft.isEmpty || saved == nil)
            if saved == true {
                Button("Remove key", role: .destructive) { confirming = true }
                    .confirmationDialog("Remove the \(destination.rawValue) key from this iPhone?",
                                        isPresented: $confirming, titleVisibility: .visible) {
                        Button("Remove from iPhone", role: .destructive) {
                            do {
                                try destination.remove()
                                draft = ""
                                saved = false
                                notice = "Removed from this iPhone."
                            } catch { notice = "Could not remove the key. Try again." }
                        }
                    }
            }
            if !notice.isEmpty { Text(notice).font(.footnote) }
        }
        .onAppear { saved = try? destination.hasKey() }
        .onDisappear { draft = "" }
        .onChange(of: phase) { _, next in
            if next == .background { draft = "" }
            if next == .active { saved = try? destination.hasKey() }
        }
    }
}

private struct GimbalPanel: View {
    @Binding var mapping: Bool
    @Binding var count: Int
    let busy: Bool
    @ObservedObject var dock: DockController
    @ObservedObject var camera: CameraController
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section("MOGO • DockKit") {
                    Text(dock.status)
                    if !dock.isConnected {
                        Text("Power on the stand and pair your iPhone using DockKit. Mount the phone sideways.")
                        Button("Reconnect") { dock.startMonitoring() }
                    }
                    Toggle("Follow on next Record", isOn: $dock.armNext)
                        .disabled(count != 7 || !dock.isConnected || dock.follows || busy)
                    Button("Follow player group • Beta") {
                        Task {
                            await dock.follow(camera)
                            if dock.follows { dismiss() }
                        }
                    }.disabled(!dock.isConnected || dock.follows)
                    Text("Mark four corners or add center and both goals. Aim at center before saving. Follow looks for movement in groups on the ice. It may pause during faceoffs and board battles. Check the map for drift. Tap the red stop square to stop following.")
                        .font(.footnote)
                    Text("Follow stays off until the rink boundary is saved.").font(.footnote)
                }
                Section("Recording area") {
                    Text("Center the rear camera on the ice. Tap Set up rink and drag around the ice, or tap four corners clockwise. Check the outline, then tap Use 4 + arm. The operator preview still sees the full frame.")
                    if camera.scout.ice.areaRequired {
                        Button("Turn off area and record full frame", role: .destructive) {
                            camera.scout.ice.disableArea(); camera.scout.ice.clearTracking(); count = 0
                            Task { await dock.halt() }
                            dismiss()
                        }.disabled(busy)
                    }
                    Text("Uses the live video resolution and requires microphone access. Redraw after leaving the app or moving the stand.").font(.footnote)
                }
                Section("Rink setup") {
                    Toggle("Puck assist • Experimental", isOn: $dock.puckAssist)
                    Text("Uses small moving dark spots near players to help frame play. Skates and sticks can trigger it.")
                        .font(.footnote)
                    Button(count == 7 ? "Remap rink" : "Mark rink boundaries") {
                        Task {
                            if dock.isConnected { await dock.setSystemTracking(false); await dock.halt() }
                            camera.scout.ice.begin()
                            count = 0
                            mapping = true
                            dismiss()
                        }
                    }.disabled(busy || camera.position != .back)
                    if count == 7 {
                        Button("Clear rink", role: .destructive) { camera.scout.ice.reset(); camera.scout.ice.disableArea(); count = 0; Task { await dock.emergencyStop() } }.disabled(busy)
                    }
                    Text("Motion sensors adjust the rink map as you pan and pause puck assist on fast turns. Use the rear camera before recording. Keep the stand in place and the phone level. Remap if alignment drifts. Going to the background clears the map.")
                        .font(.footnote)
                }
                Section("Manual override") {
                    HStack {
                        nudge("left", -1, 0)
                        nudge("up", 0, 1)
                        nudge("down", 0, -1)
                        nudge("right", 1, 0)
                    }.buttonStyle(.bordered).disabled(!dock.isConnected)
                    Text("Tap an arrow for a short movement. This turns off automatic tracking.").font(.footnote)
                }
                Section("Player tracking") {
                    Slider(value: $dock.sensitivity, in: 0.4...1.8, step: 0.1) { Text("Sensitivity") }
                    Text("Sensitivity \(Int((dock.sensitivity * 100).rounded()))%")
                    Text("Hockey Follow pans between the marked ends. Manual arrows bypass these limits.")
                    Toggle("Widen after losing play",isOn:$dock.widenOnLoss)
                    Text("Gradually zooms out to 1× after losing the group. Disabled with a recording area.").font(.caption)
                    Toggle("Reverse pan", isOn: $dock.reversePan)
                    Toggle("Reverse tilt", isOn: $dock.reverseTilt)
                }
            }
            .navigationTitle("Gimbal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Stop", role: .destructive) {
                        Task { await dock.setSystemTracking(false); await dock.halt() }
                    }.disabled(!dock.isConnected)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
    private func nudge(_ name: String, _ x: Double, _ y: Double) -> some View {
        Button { Task { await dock.nudge(x, y) } } label: {
            Image(systemName: "arrow." + name).frame(maxWidth: .infinity, minHeight: 36)
        }.accessibilityLabel("Move " + name)
    }
}

struct RinkDiagram: View {
    let count: Int
    private let spots = [CGPoint(x:12,y:12), CGPoint(x:94,y:12), CGPoint(x:94,y:52),
                         CGPoint(x:12,y:52), CGPoint(x:53,y:32), CGPoint(x:20,y:32), CGPoint(x:86,y:32)]
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16).fill(Color.white.opacity(0.96)).frame(width: 96, height: 54)
            ForEach([37,53,69], id: \.self) { x in
                Rectangle().fill(x == 53 ? Color.red : Color.blue).frame(width: 1, height: 52)
                    .position(x: CGFloat(x), y: 32)
            }
            Circle().stroke(Color.blue).frame(width: 16, height: 16)
            ForEach(0..<7, id: \.self) { i in
                Circle().fill(i == count ? Color.yellow : i < count ? Color.mint : Color.gray)
                    .overlay(Circle().stroke(Color.black, lineWidth: i == count ? 2 : 1))
                    .frame(width: i == count ? 16 : 8, height: i == count ? 16 : 8)
                    .position(spots[i])
            }
        }.frame(width: 106, height: 64)
    }
}

struct AreaShade: View {
    let points: [CGPoint]
    let draft: Bool
    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let boundary = Path { path in
                for (index, p) in points.enumerated() {
                    let v = CGPoint(x:p.x*size.width, y:(1-p.y)*size.height)
                    if index == 0 { path.move(to:v) } else { path.addLine(to:v) }
                }
                if points.count >= 3 { path.closeSubpath() }
            }
            ZStack {
                Path { path in
                    path.addRect(CGRect(origin:.zero,size:size))
                    path.addPath(boundary)
                }.fill(Color.black.opacity(0.68),style:FillStyle(eoFill:true))
                boundary.fill(Color.mint.opacity(draft ? 0.20 : 0.035))
                boundary.stroke(Color.mint,lineWidth:2)
                if points.count < 3 {
                    Text(draft ? "Check corners" : "Area unavailable • video masked")
                        .font(.caption.bold()).foregroundStyle(.yellow).padding(6).background(.black)
                }
            }
        }.allowsHitTesting(false)
    }
}

private struct RinkGuide: View {
    let ice: IceMap
    let suggest: () -> Void
    @ObservedObject var dock: DockController
    @Binding var mapping: Bool
    @Binding var count: Int
    let wide: Bool
    let window: CGFloat
    @State private var hint: String?
    @State private var dragBox: CGRect?
    private var done: Bool { count == 7 }
    private func cancel() {
        ice.cancelSetup()
        count = ice.count
        mapping = false
    }
    private func save() {
        hint = ice.saveRink()
        guard hint == nil else { return }
        count = ice.count
        dock.armRink()
        mapping = false
    }
    private func mark(_ point: CGPoint) {
        guard !done else { return }
        hint = ice.mark(at: point)
        count = ice.count
        if hint == nil { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    }
    private var guide: some View {
        VStack(spacing: 6) {
            Text(done ? "REVIEW" : "STEP \(count + 1) OF 7").font(.caption.bold()).foregroundStyle(.cyan)
            RinkDiagram(count: count)
            Text(done ? "Rink marked" : String(count+1) + " • " + IceMap.steps[min(count, 6)]).font(.headline)
            Text(hint ?? (done ? "Check the pins. Aim back at center ice." : count < 4 ? "Drag a box or tap corners clockwise." : count == 4 ? "Use four corners now or tap center ice and both goals for precision." : "Tap the middle of the goal line."))
                .foregroundStyle(hint == nil ? Color.white : Color.yellow).font(.caption)
            Button("Cancel", action: cancel).frame(minHeight: 44)
        }.multilineTextAlignment(.center).frame(width: 114)
    }
    private var imageArea: some View {
        let height = window * 9 / 16
        return ZStack {
            Color.clear
            TimelineView(.periodic(from: .now, by: 0.12)) { _ in
                let pins = ice.projected()
                ZStack {
                    Color.clear
                    if pins.count >= 4 {
                        AreaShade(points: ice.visibleArea(draft: true), draft: true)
                        Path { path in
                            for i in 0..<4 {
                                if let a = pins[i], let b = pins[(i+1)%4] {
                                    path.move(to: CGPoint(x:a.x * window, y:a.y * height))
                                    path.addLine(to: CGPoint(x:b.x * window, y:b.y * height))
                                }
                            }
                        }.stroke(.mint, style: StrokeStyle(lineWidth: 2, dash: [6,4]))
                    }
                    ForEach(pins.indices, id: \.self) { i in
                        if let p = pins[i] {
                            Text("\(i + 1)").font(.caption.bold()).foregroundStyle(.black)
                                .frame(width: 22, height: 22).background(.mint, in: Circle())
                                .position(x:p.x * window, y:p.y * height)
                        }
                    }
                }
            }
            if let rect = dragBox {
                Rectangle().fill(Color.mint.opacity(0.18)).overlay(Rectangle().stroke(Color.mint,lineWidth:2))
                    .frame(width:rect.width,height:rect.height).position(x:rect.midX,y:rect.midY)
            }
            Image(systemName: "scope").font(.title).foregroundStyle(.yellow).shadow(radius: 2).allowsHitTesting(false)
        }
        .frame(width: window, height: height).clipped().contentShape(Rectangle())
        .gesture(SpatialTapGesture(coordinateSpace: .local).onEnded { value in
            mark(CGPoint(x: value.location.x / window, y: 1 - value.location.y / height))
        })
        .simultaneousGesture(DragGesture(minimumDistance: 18, coordinateSpace: .local)
            .onChanged { value in
                if count <= 1 {
                    dragBox = CGRect(origin: value.startLocation, size: value.translation).standardized
                }
            }
            .onEnded { value in
                dragBox = nil
                guard count <= 1 else { return }
                let a = value.startLocation, b = value.location
                hint = ice.box(CGPoint(x: a.x / window, y: 1 - a.y / height),
                               CGPoint(x: b.x / window, y: 1 - b.y / height))
                count = ice.count
            })
        .overlay(Rectangle().stroke(Color.white.opacity(0.5)).allowsHitTesting(false))
    }
    private var tools: some View {
        VStack(spacing: 8) {
            if dock.isConnected {
                if count != 4 { Text("Aim MOGO").font(.caption) }
                HStack(spacing: 4) { arrow("left",-1,0); arrow("right",1,0) }
                HStack(spacing: 4) { arrow("up",0,1); arrow("down",0,-1) }
            }
            Button {
                if done { save() }
                else { mark(CGPoint(x:0.5,y:0.5)) }
            } label: {
                Text(done ? "Use rink + arm" : "Mark crosshair").font(.subheadline.bold())
                    .multilineTextAlignment(.center).frame(width: 106, height: 52)
                    .foregroundStyle(.black).background(done ? Color.mint : Color.yellow, in: RoundedRectangle(cornerRadius: 12))
            }
            if count == 4 {
                Button("Use 4 + arm") { save() }.buttonStyle(.borderedProminent).tint(.teal)
            }
            if count == 0 {
                Button("Find ice", action:suggest).buttonStyle(.borderedProminent)
            } else {
            Button { ice.undo(); count = ice.count; hint = nil } label: {
                Label("Undo", systemImage: "arrow.uturn.backward").frame(minHeight: 44)
            }.disabled(count == 0)
            }
        }.frame(width: 114)
    }
    var body: some View {
        ZStack {
            if wide {
                HStack(spacing: 0) {
                    guide
                    Spacer(minLength: 0)
                    tools
                }.padding(.horizontal, 6)
                imageArea
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "iphone.landscape").font(.largeTitle)
                    Text("Turn your phone sideways to mark the rink.")
                    Button("Cancel", action: cancel).buttonStyle(.bordered)
                }.padding().background(.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 18))
            }
        }.foregroundStyle(.white)
    }
    private func arrow(_ name: String, _ x: Double, _ y: Double) -> some View {
        Button { Task { await dock.nudge(x,y) } } label: {
            Image(systemName: "arrow." + name).frame(width: 48, height: 44)
                .background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
        }.accessibilityLabel("Aim " + name)
    }
}

private struct PlayReview: View {
    @State private var files: [URL] = []
    @State private var frames: [PlaySample] = []
    @State private var index = 0.0
    @State private var playing = false
    @State private var error = ""
    @State private var chosen: URL?
    @State private var started = Date()
    var body: some View {
        List {
            if !frames.isEmpty {
                Section("Target replay") {
                    let frame = frames[min(Int(index),frames.count-1)]
                    let result = frame.input.estimate()
                    if let image = UIImage(data:frame.jpeg) {
                        Image(uiImage:image).resizable().aspectRatio(16/9,contentMode:.fit)
                            .overlay {
                                GeometryReader { geo in
                                    if let p = frame.recorded {
                                        Circle().stroke(.yellow,lineWidth:2).frame(width:24,height:24)
                                            .position(x:p.x*geo.size.width,y:(1-p.y)*geo.size.height)
                                    }
                                    if let p = result.point {
                                        Image(systemName:"scope").foregroundStyle(.mint)
                                            .position(x:p.x*geo.size.width,y:(1-p.y)*geo.size.height)
                                    }
                                }
                            }
                    }
                    Text("Yellow circle • original target   Green • recalculated").font(.caption)
                    Text("\(frame.input.players) moving • \(result.level) confidence")
                    if frames.count > 1 {
                        Slider(value:$index,in:0...Double(frames.count-1),step:1,onEditingChanged: { editing in
                            if editing { playing = false }
                        })
                        Button(playing ? "Pause" : "Replay from start") {
                            if !playing { index = 0; started = Date() }
                            playing.toggle()
                        }
                    }
                    if let chosen { ShareLink(item:chosen) { Text("Share frames and tracking data") } }
                }
            }
            Section("Saved on this iPhone") {
                if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                if files.isEmpty { Text("During Follow, tap Bad Tracking to save up to ten seconds of sampled frames. No audio.") }
                ForEach(files,id:\.self) { url in
                    Button {
                        playing = false
                        chosen = url
                        frames = []
                        index = 0
                        error = ""
                        Task {
                            let saved = await Task.detached(priority:.utility) {
                                try? JSONDecoder().decode([PlaySample].self,from:Data(contentsOf:url))
                            }.value
                            guard chosen == url else { return }
                            frames = saved ?? []
                            if frames.isEmpty { error = "Could not read review" }
                        }
                    } label: {
                        Text((try? url.resourceValues(forKeys:[.creationDateKey]).creationDate?.formatted()) ?? url.lastPathComponent)
                    }.swipeActions {
                        Button("Delete",role:.destructive) {
                            do {
                                try FileManager.default.removeItem(at:url)
                                if chosen == url { chosen = nil; playing = false; frames = [] }
                                files = PlayHistory.files()
                            } catch { self.error = "Could not delete review" }
                        }
                    }
                }
            }
        }
        .onAppear { files = PlayHistory.files() }
        .onReceive(Timer.publish(every:0.08,on:.main,in:.common).autoconnect()) { now in
            guard playing, let first = frames.first else { return }
            let time = first.input.time + now.timeIntervalSince(started)
            index = Double(frames.lastIndex(where: { $0.input.time <= time }) ?? 0)
            if Int(index) >= frames.count-1 { playing = false }
        }
        .navigationTitle("Tracking review")
    }
}
