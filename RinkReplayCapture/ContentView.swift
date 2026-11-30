import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var dock: DockController
    @StateObject private var camera = CameraController()
    @State private var speed = 0.05
    @Environment(\.scenePhase) private var scenePhase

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
                        dock.isConnected ? Color.green : Color.secondary
                    )

                    CameraPreview(session: camera.session)
                        .frame(height: 260)
                        .background(Color.black)
                        .clipShape(RoundedRectangle(cornerRadius: 16))

                    HStack {
                        Text(camera.status)
                            .font(.caption)

                        Spacer()

                        Button {
                            camera.switchCamera()
                        } label: {
                            Label(
                                "Flip Camera",
                                systemImage: "camera.rotate"
                            )
                        }
                        .disabled(camera.status != "Camera active")
                    }

                    Button {
                        dock.startMonitoring()
                    } label: {
                        Label(
                            "Check Gimbal Connection",
                            systemImage: "arrow.clockwise"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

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

                    VStack(spacing: 10) {
                        Text("Manual motor speed")

                        Slider(value: $speed, in: 0.05...0.35)

                        Text("Hold to move. Release to stop.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HoldMotionButton(
                            symbol: "arrow.up",
                            pan: 0, tilt: -1, speed: speed
                        )

                        HStack {
                            HoldMotionButton(
                                symbol: "arrow.left",
                                pan: -1, tilt: 0, speed: speed
                            )

                            HoldMotionButton(
                                symbol: "stop.fill",
                                pan: 0, tilt: 0, speed: speed
                            )

                            HoldMotionButton(
                                symbol: "arrow.right",
                                pan: 1, tilt: 0, speed: speed
                            )
                        }

                        HoldMotionButton(
                            symbol: "arrow.down",
                            pan: 0, tilt: 1, speed: speed
                        )
                    }
                    .disabled(
                        !dock.isConnected || dock.isSystemTracking
                    )

                    Text("Rink Replay Capture V2")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text("Camera and gimbal connection test")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding()
            }
            .navigationTitle("Rink Replay Capture")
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
                } else {
                    camera.stop()
                    Task { await dock.stop() }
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
