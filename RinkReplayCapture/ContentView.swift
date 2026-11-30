import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var dock: DockController
    @StateObject private var camera = CameraController()
    @State private var speed = 0.05
    @Environment(\.scenePhase) private var scenePhase

    var cameraBusy: Bool {
        camera.isRecording || camera.isFinalizing
    }

    var recordingTime: String {
        let seconds = camera.elapsedTime
        return String(
            format: "%02d:%02d:%02d",
            seconds / 3600,
            (seconds / 60) % 60,
            seconds % 60
        )
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {

                    Label(
                        dock.status,
                        systemImage: dock.isConnected
                            ? "checkmark.circle.fill"
                            : "antenna.radiowaves.left.and.right"
                    )
                    .foregroundStyle(
                        dock.isConnected
                            ? Color.green : Color.secondary
                    )

                    ZStack(alignment: .topLeading) {
                        CameraPreview(session: camera.session)
                            .frame(height: 260)
                            .background(Color.black)
                            .clipShape(
                                RoundedRectangle(cornerRadius: 16)
                            )

                        if camera.isRecording {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Color.red)
                                    .frame(width: 10, height: 10)

                                Text("REC \(recordingTime)")
                                    .monospacedDigit()
                                    .font(.caption.bold())
                            }
                            .foregroundStyle(.white)
                            .padding(8)
                            .background(.black.opacity(0.7))
                            .clipShape(Capsule())
                            .padding(12)
                        }
                    }

                    Text(camera.actualQuality)
                        .font(.caption.bold())

                    Text(camera.status)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 35) {
                        Button {
                            camera.switchCamera()
                        } label: {
                            VStack {
                                Image(systemName: "camera.rotate")
                                    .font(.title2)
                                Text("Flip")
                                    .font(.caption)
                            }
                        }
                        .disabled(
                            cameraBusy ||
                            camera.status != "Camera active"
                        )

                        Button {
                            camera.toggleRecording()
                        } label: {
                            VStack(spacing: 6) {
                                ZStack {
                                    Circle()
                                        .stroke(Color.red, lineWidth: 3)
                                        .frame(width: 76, height: 76)

                                    RoundedRectangle(
                                        cornerRadius:
                                            camera.isRecording ? 6 : 30
                                    )
                                    .fill(Color.red)
                                    .frame(
                                        width:
                                            camera.isRecording ? 30 : 60,
                                        height:
                                            camera.isRecording ? 30 : 60
                                    )
                                }

                                Text(
                                    camera.isFinalizing
                                        ? "Saving..."
                                        : camera.isRecording
                                            ? "Stop" : "Record"
                                )
                                .font(.caption.bold())
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(
                            camera.isFinalizing ||
                            (!camera.isRecording &&
                             camera.status != "Camera active")
                        )

                        VStack {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .font(.title2)
                            Text("Live")
                                .font(.caption)
                            Text("Coming soon")
                                .font(.system(size: 9))
                        }
                        .foregroundStyle(.secondary)
                    }

                    if let recording = camera.lastRecording {
                        ShareLink(item: recording) {
                            Label(
                                "Share Last Recording",
                                systemImage: "square.and.arrow.up"
                            )
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)

                        Text(recording.lastPathComponent)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    GroupBox("Recording Settings") {
                        VStack(spacing: 12) {
                            Picker(
                                "Resolution",
                                selection: $camera.resolution
                            ) {
                                Text("720p").tag("720p")
                                Text("1080p").tag("1080p")
                                Text("4K").tag("4K")
                            }
                            .pickerStyle(.segmented)

                            Picker(
                                "Frame rate",
                                selection: $camera.frameRate
                            ) {
                                Text("30 FPS").tag(30)
                                Text("60 FPS").tag(60)
                            }
                            .pickerStyle(.segmented)

                            Toggle(
                                "Record game audio",
                                isOn: $camera.audioEnabled
                            )

                            Button("Apply Camera Settings") {
                                Task {
                                    await camera.start()
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                        .disabled(cameraBusy)
                    }

                    GroupBox("Gimbal Controls") {
                        VStack(spacing: 12) {
                            Button {
                                dock.startMonitoring()
                            } label: {
                                Label(
                                    "Check Gimbal Connection",
                                    systemImage: "arrow.clockwise"
                                )
                            }
                            .buttonStyle(.bordered)

                            Toggle(
                                "Apple automatic tracking",
                                isOn: Binding(
                                    get: { dock.isSystemTracking },
                                    set: { value in
                                        Task {
                                            await dock.setSystemTracking(value)
                                        }
                                    }
                                )
                            )
                            .disabled(!dock.isConnected)

                            VStack(spacing: 8) {
                                Text("Manual motor speed")

                                Slider(
                                    value: $speed,
                                    in: 0.05...0.35
                                )

                                HoldMotionButton(
                                    symbol: "arrow.up",
                                    pan: 0,
                                    tilt: -1,
                                    speed: speed
                                )

                                HStack {
                                    HoldMotionButton(
                                        symbol: "arrow.left",
                                        pan: -1,
                                        tilt: 0,
                                        speed: speed
                                    )

                                    HoldMotionButton(
                                        symbol: "stop.fill",
                                        pan: 0,
                                        tilt: 0,
                                        speed: speed
                                    )

                                    HoldMotionButton(
                                        symbol: "arrow.right",
                                        pan: 1,
                                        tilt: 0,
                                        speed: speed
                                    )
                                }

                                HoldMotionButton(
                                    symbol: "arrow.down",
                                    pan: 0,
                                    tilt: 1,
                                    speed: speed
                                )
                            }
                            .disabled(
                                !dock.isConnected ||
                                dock.isSystemTracking
                            )
                        }
                    }

                    Text("Rink Replay Capture V3")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding()
            }
            .navigationTitle("Rink Replay")
            .task {
                await camera.start()
                dock.startMonitoring()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task {
                        await camera.start()
                        dock.startMonitoring()
                    }
                } else if phase == .background {
                    camera.stop()
                    Task {
                        await dock.stop()
                    }
                }
            }
        }
    }
}

struct HoldMotionButton: View {
    @EnvironmentObject private var dock: DockController

    let symbol: String
    let pan: Double
    let tilt: Double
    let speed: Double

    @State private var pressed = false

    var body: some View {
        Image(systemName: symbol)
            .font(.title2)
            .frame(width: 68, height: 54)
            .background(
                .regularMaterial,
                in: RoundedRectangle(cornerRadius: 12)
            )
            .contentShape(Rectangle())
            .onLongPressGesture(
                minimumDuration: 0,
                maximumDistance: 40,
                pressing: { isPressing in
                    guard isPressing != pressed else { return }
                    pressed = isPressing

                    Task {
                        if isPressing {
                            await dock.move(
                                pan: pan * speed,
                                tilt: tilt * speed
                            )
                        } else {
                            await dock.stop()
                        }
                    }
                },
                perform: {}
            )
            .accessibilityLabel(symbol)
    }
}
