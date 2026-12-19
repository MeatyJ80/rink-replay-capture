import SwiftUI
import UIKit
import AVFoundation
import Security

struct ContentView: View {
    @EnvironmentObject private var dock: DockController
    @StateObject private var camera = CameraController()
    @StateObject private var board = ScoreboardController()

    @Environment(\.scenePhase) private var scenePhase

    @State private var showControls = true
    @State private var showSettings = false
    @State private var showScoreSettings = false
    @State private var showLiveInfo = false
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
        camera.isRecording || camera.isFinalizing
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

            ZStack {
                Color.black.ignoresSafeArea()

                CameraPreview(camera: camera, direction: direction(wide: wide))
                    .ignoresSafeArea()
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

                VStack(spacing: 8) {
                    if board.showScoreboard {
                        ScoreboardView(board: board)
                    }

                    if showControls || cameraBusy {
                        statusBar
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
            .frame(width: turn ? size.height : size.width, height: turn ? size.width : size.height)
            .rotationEffect(.degrees(turn ? (pose == .landscapeLeft ? 90 : -90) : 0))
            .position(x: size.width / 2, y: size.height / 2)
        }
        .onAppear {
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
                StreamingSettings()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showLiveInfo = false }
                        }
                    }
            }
        }
        .alert(
            "Hockey AI",
            isPresented: $showAIInfo
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Hockey-specific AI and RinkScan are not active yet. Apple tracking and manual mode are available.")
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
                await dock.stop()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                UIApplication.shared.isIdleTimerDisabled = true

                Task {
                    await camera.start()
                    dock.startMonitoring()
                }
            } else if phase == .background {
                UIApplication.shared.isIdleTimerDisabled = false
                camera.stop()
                board.stopClock()

                Task {
                    await dock.stop()
                }
            }
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Button { camera.switchCamera() } label: {
                Label(camera.configuring ? "Starting" : camera.lensName, systemImage: "camera.rotate.fill")
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .background(.white.opacity(0.16), in: Capsule())
            }
            .accessibilityHint("Switch between rear and front cameras")
            .disabled(cameraBusy || camera.configuring)
            Label(
                dock.isConnected ? "Gimbal" : "No gimbal",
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

            Text(camera.actualQuality)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
        }
        .font(.caption2.bold())
        .foregroundStyle(.white)
        .padding(8)
        .background(
            Color.black.opacity(0.65),
            in: RoundedRectangle(cornerRadius: 8)
        )
    }

    private var landscapeControls: some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                trackingMenu

                controlButton(
                    "number.square.fill",
                    title: "Score"
                ) {
                    showScoreSettings = true
                }
            }

            Spacer(minLength: 0)

            zoomControls

            Spacer(minLength: 0)

            VStack(spacing: 12) {
                controlButton(
                    "gearshape",
                    title: "Settings"
                ) {
                    showSettings = true
                }

                recordButton

                controlButton(
                    "dot.radiowaves.left.and.right",
                    title: "Live"
                ) {
                    showLiveInfo = true
                }
            }
        }
    }

    private var portraitControls: some View {
        VStack(spacing: 18) {
            trackingMenu

            zoomControls

            HStack(spacing: 24) {
                controlButton(
                    "number.square.fill",
                    title: "Score"
                ) {
                    showScoreSettings = true
                }

                controlButton(
                    "gearshape",
                    title: "Settings"
                ) {
                    showSettings = true
                }

                recordButton

                controlButton(
                    "dot.radiowaves.left.and.right",
                    title: "Live"
                ) {
                    showLiveInfo = true
                }
            }
        }
        .padding(.bottom, 12)
    }

    private var trackingMenu: some View {
        Menu {
            Button {
                showAIInfo = true
            } label: {
                Label(
                    "Hockey AI - Coming Soon",
                    systemImage: "brain"
                )
            }

            Button {
                Task {
                    await dock.setSystemTracking(true)
                }
            } label: {
                Label(
                    "Apple Tracking",
                    systemImage: "person.crop.rectangle"
                )
            }

            Button {
                Task {
                    await dock.setSystemTracking(false)
                    await dock.stop()
                }
            } label: {
                Label(
                    "Manual / Override",
                    systemImage: "hand.raised"
                )
            }

            Button {
                dock.startMonitoring()
            } label: {
                Label(
                    "Reconnect Gimbal",
                    systemImage: "arrow.clockwise"
                )
            }
        } label: {
            HStack(spacing: 6) {
                Image(
                    systemName: dock.isSystemTracking
                        ? "scope"
                        : "hand.raised"
                )

                Text(
                    !dock.isConnected
                        ? "CONNECT"
                        : dock.isSystemTracking
                            ? "APPLE AUTO"
                            : "MANUAL"
                )
            }
            .font(.caption.bold())
            .foregroundStyle(.white)
            .padding(12)
            .background(
                Color.black.opacity(0.75),
                in: Capsule()
            )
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
            camera.toggleRecording()
        } label: {
            VStack(spacing: 4) {
                ZStack {
                    Circle()
                        .stroke(Color.white, lineWidth: 3)
                        .frame(width: 64, height: 64)

                    RoundedRectangle(
                        cornerRadius: camera.isRecording ? 6 : 28
                    )
                    .fill(Color.red)
                    .frame(
                        width: camera.isRecording ? 28 : 52,
                        height: camera.isRecording ? 28 : 52
                    )
                }

                Text(
                    camera.isFinalizing
                        ? "Saving"
                        : camera.isRecording
                            ? "Stop"
                            : "Record"
                )
                .font(.caption2.bold())
                .foregroundStyle(.white)
            }
        }
        .buttonStyle(.plain)
        .disabled(
            camera.isFinalizing ||
            (!camera.isRecording &&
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
                Section("Live") {
                    NavigationLink("Stream keys") { StreamingSettings() }
                }

                Section("Recording") {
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
                .disabled(cameraBusy)

                Section("Scoreboard") {
                    Toggle(
                        "Show scoreboard",
                        isOn: $board.showScoreboard
                    )

                    Text("Embedded video graphics are not active yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Gimbal") {
                    Text(dock.status)

                    Button("Reconnect Gimbal") {
                        dock.startMonitoring()
                    }

                    Button("Stop Gimbal Movement") {
                        Task {
                            await dock.setSystemTracking(false)
                            await dock.stop()
                        }
                    }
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

                Section("Development") {
                    Label(
                        "RinkScan - Planned",
                        systemImage: "viewfinder"
                    )

                    Label(
                        "Hockey AI - Planned",
                        systemImage: "brain"
                    )

                    Label(
                        "RTMP Streaming - Planned",
                        systemImage: "antenna.radiowaves.left.and.right"
                    )

                    Label(
                        "Instant Replay - Planned",
                        systemImage: "backward.end"
                    )
                }

                Section {
                    Text("Rink Replay Hockey 3.1 • Camera rotation update")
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
        case .twitch: return "rtmp://live.twitch.tv/app"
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

private struct StreamingSettings: View {
    var body: some View {
        Form {
            Section {
                Text("Save keys on this iPhone for future broadcasts. Live video is not available in this build.")
            }
            ForEach(StreamDestination.allCases, id: \.rawValue) { destination in
                StreamKeySection(destination: destination)
            }
        }
        .navigationTitle("Stream keys")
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
