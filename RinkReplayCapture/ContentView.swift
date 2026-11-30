import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var dock: DockController
    @State private var speed = 0.2

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    Label(dock.status, systemImage: dock.isConnected ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
                        .font(.subheadline)
                        .foregroundStyle(dock.isConnected ? .green : .secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    // Initial prototype: camera preview / recording will be added after verifying DockKit access.
                    ZStack {
                        RoundedRectangle(cornerRadius: 20).fill(.black)
                        VStack(spacing: 10) {
                            Image(systemName: "video.fill").font(.largeTitle)
                            Text("Camera preview coming next")
                            Text("First we verify direct DockKit motor control")
                                .font(.caption)
                        }
                        .foregroundStyle(.white)
                    }
                    .frame(height: 230)

                    Toggle("Apple automatic tracking", isOn: Binding(
                        get: { dock.isSystemTracking },
                        set: { value in Task { await dock.setSystemTracking(value) } }
                    ))
                    .disabled(!dock.isConnected)

                    VStack(spacing: 8) {
                        Text("Manual motor speed")
                        Slider(value: $speed, in: 0.05...0.35)
                        Text("Hold a direction to move; release to stop")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HoldMotionButton(symbol: "arrow.up", pan: 0, tilt: -1, speed: speed)
                        HStack {
                            HoldMotionButton(symbol: "arrow.left", pan: -1, tilt: 0, speed: speed)
                            HoldMotionButton(symbol: "stop.fill", pan: 0, tilt: 0, speed: speed)
                            HoldMotionButton(symbol: "arrow.right", pan: 1, tilt: 0, speed: speed)
                        }
                        HoldMotionButton(symbol: "arrow.down", pan: 0, tilt: 1, speed: speed)
                    }
                    .disabled(!dock.isConnected || dock.isSystemTracking)

                    Text("Prototype only: no video recording or hockey AI control yet.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding()
            }
            .navigationTitle("Rink Replay Capture")
            .task { dock.startMonitoring() }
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
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 0, maximumDistance: 40, pressing: { isPressing in
                guard isPressing != pressed else { return }
                pressed = isPressing
                Task {
                    if isPressing {
                        await dock.move(pan: pan * speed, tilt: tilt * speed)
                    } else {
                        await dock.stop()
                    }
                }
            }, perform: {})
            .accessibilityLabel(symbol)
    }
}
