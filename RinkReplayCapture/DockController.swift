import Spatial
import SwiftUI
import DockKit

@MainActor
final class DockController: ObservableObject {

    @Published private(set) var status = "Not connected"
    @Published private(set) var isSystemTracking = true
    @Published private(set) var isConnected = false

    private var accessory: DockAccessory?
    private var monitoringTask: Task<Void, Never>?
    private var generation = 0

    func startMonitoring() {
        monitoringTask?.cancel()
        generation += 1
        let currentGeneration = generation

        accessory = nil
        isConnected = false
        status = "Searching for DockKit gimbal..."

        monitoringTask = Task { [weak self] in
            do {
                let manager = DockAccessoryManager.shared

                for await event in try manager.accessoryStateChanges {

                    guard let self,
                          !Task.isCancelled,
                          self.generation == currentGeneration
                    else { return }

                    let state = String(describing: event.state)

                    if event.state == .docked,
                       let dock = event.accessory {

                        self.accessory = dock
                        self.isConnected = true
                        self.status = "Gimbal connected: \(state)"

                    } else {
                        self.accessory = nil
                        self.isConnected = false
                        self.status = "DockKit state: \(state)"
                    }
                }

                guard let self,
                      self.generation == currentGeneration,
                      !Task.isCancelled
                else { return }

                self.isConnected = false
                self.accessory = nil
                self.status = "Connection monitor ended. Tap reconnect."

            } catch {
                guard let self,
                      self.generation == currentGeneration,
                      !Task.isCancelled
                else { return }

                self.isConnected = false
                self.accessory = nil
                self.status = "DockKit error: \(error)"
            }
        }
    }

    func setSystemTracking(_ enabled: Bool) async {
        guard isConnected else {
            status = "Connect the gimbal first"
            return
        }

        do {
            if enabled {
                await stop()
            }

            try await DockAccessoryManager.shared
                .setSystemTrackingEnabled(enabled)

            isSystemTracking = enabled

            status = enabled
                ? "Apple tracking enabled"
                : "Manual control enabled"

        } catch {
            status = "Tracking error: \(error)"
        }
    }

    func move(
        pan: Double = 0,
        tilt: Double = 0
    ) async {

        guard let accessory else {
            status = "No gimbal connected"
            return
        }

        guard !isSystemTracking else {
            status = "Disable Apple tracking first"
            return
        }

        do {
            var velocity = Vector3D()
            velocity.x = max(-0.35, min(0.35, tilt))
            velocity.y = max(-0.35, min(0.35, pan))

            try await accessory.setAngularVelocity(velocity)

        } catch {
            status = "Motor error: \(error)"
        }
    }

    func stop() async {
        guard let accessory else { return }

        do {
            try await accessory.setAngularVelocity(Vector3D())
        } catch {
            status = "Stop error: \(error)"
        }
    }
}
