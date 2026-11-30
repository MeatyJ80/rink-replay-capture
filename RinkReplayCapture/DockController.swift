import Spatial
import SwiftUI
import DockKit

/// Experimental DockKit controller. Requires an actual DockKit-compatible accessory.
/// This file intentionally does not use private Bluetooth protocols.
@MainActor
final class DockController: ObservableObject {
    @Published private(set) var status = "Not connected"
    @Published private(set) var isSystemTracking = true
    @Published private(set) var isConnected = false

    private var accessory: DockAccessory?
    private var monitoringTask: Task<Void, Never>?

    func startMonitoring() {
        guard monitoringTask == nil else { return }
        status = "Looking for a DockKit accessory…"
        monitoringTask = Task { [weak self] in
            do {
                for await event in try DockAccessoryManager.shared.accessoryStateChanges {
                    guard let self else { return }
                    if event.state == .docked, let dock = event.accessory {
                        self.accessory = dock
                        self.isConnected = true
                        self.status = "DockKit accessory connected"
                        do {
                            try await DockAccessoryManager.shared.setSystemTrackingEnabled(true)
                            self.isSystemTracking = true
                        } catch {
                            self.status = "Connected; tracking error: \(error.localizedDescription)"
                        }
                    } else {
                        self.accessory = nil
                        self.isConnected = false
                        self.status = "Waiting for gimbal connection"
                    }
                }
            } catch {
                self?.status = "DockKit connection error: \(error.localizedDescription)"
            }
        }
    }

    func setSystemTracking(_ enabled: Bool) async {
        guard isConnected else { status = "Connect the gimbal first"; return }
        do {
            try await DockAccessoryManager.shared.setSystemTrackingEnabled(enabled)
            isSystemTracking = enabled
            status = enabled ? "Apple system tracking enabled" : "Manual control enabled"
        } catch {
            status = "Tracking change failed: \(error.localizedDescription)"
        }
    }

    func move(pan: Double = 0, tilt: Double = 0) async {
        guard let accessory else { status = "No gimbal connected"; return }
        guard !isSystemTracking else { status = "Switch to manual before moving"; return }
        do {
            var velocity = Vector3D()
            velocity.x = tilt
            velocity.y = pan
            try await accessory.setAngularVelocity(velocity)
        } catch {
            status = "Gimbal motion failed: \(error.localizedDescription)"
        }
    }

    func stop() async { await move() }
}
