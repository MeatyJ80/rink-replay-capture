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

    @Published private(set) var follows = false
    @Published var puckAssist = UserDefaults.standard.bool(forKey: "game.puck") {
        didSet {
            UserDefaults.standard.set(puckAssist, forKey: "game.puck")
            scout?.enablePuck(puckAssist)
        }
    }
    @Published var sensitivity = 1.0
    @Published var reversePan = false
    @Published var reverseTilt = false
    @Published var followTilt = false
    private weak var scout: PlayerScout?
    private var safety: Task<Void, Never>?
    private var epoch = 0
    private var filtered: CGPoint?
    private var sending = false

    private func clearFollow() {
        epoch += 1
        safety?.cancel()
        scout?.listen(nil)
        follows = false
        filtered = nil
    }
    private func brakeAfter(_ milliseconds: Int) {
        safety?.cancel()
        safety = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(milliseconds)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.filtered = nil
            await self.stop()
            if self.follows { self.status = "Waiting for camera frames" }
        }
    }
    func follow(_ camera: CameraController) async {
        guard camera.position == .back else { status = "Choose the rear camera first"; return }
        let next = epoch + 1
        await setSystemTracking(false)
        guard epoch == next, !Task.isCancelled, isConnected, !isSystemTracking else { return }
        let id = epoch
        let ready = await camera.prepareScout()
        guard id == epoch, !Task.isCancelled else { return }
        guard ready else { status = "Enable tracking before recording or try 1080p"; return }
        scout = camera.scout
        follows = true
        status = "Looking for players"
        brakeAfter(1200)
        camera.scout.ice.activate()
        camera.scout.enablePuck(puckAssist)
        camera.scout.listen { [weak self, weak camera] point, count, detail in
            guard let self, self.epoch == id, self.follows else { return }
            guard camera?.position == .back else {
                self.clearFollow()
                Task { await self.stop() }
                return
            }
            guard !self.sending else { return }
            self.sending = true
            Task { @MainActor in
                defer { self.sending = false }
                guard self.epoch == id else { return }
                guard let point else {
                    self.safety?.cancel()
                    let moving = self.filtered != nil
                    self.filtered = nil
                    self.status = count == -3 ? "Check rink calibration" : count == -1 ? "Turn phone sideways" : count == -2 ? "Vision unavailable" : "Looking for players"
                    if moving { await self.stop() }
                    return
                }
                let old = self.filtered ?? point
                let p = CGPoint(x: old.x * 0.64 + point.x * 0.36, y: old.y * 0.64 + point.y * 0.36)
                self.filtered = p
                func speed(_ error: Double) -> Double {
                    max(0, abs(error) - 0.075) * (error < 0 ? -1 : 1)
                }
                let pan = speed(Double(p.x) - 0.5) * self.sensitivity * (self.reversePan ? -1 : 1)
                let tilt = speed(Double(p.y) - 0.5) * self.sensitivity * (self.reverseTilt ? -0.5 : 0.5)
                self.status = detail.isEmpty ? "Following • \(count)" : "\(detail) • \(count)"
                self.brakeAfter(500)
                await self.move(pan: pan, tilt: self.followTilt ? tilt : 0)
            }
        }
    }
    func nudge(_ x: Double, _ y: Double) async {
        await setSystemTracking(false)
        guard !isSystemTracking, isConnected else { return }
        brakeAfter(220)
        await move(pan: x * (reversePan ? -0.22 : 0.22), tilt: y * (reverseTilt ? -0.18 : 0.18))
    }
    func halt() async {
        clearFollow()
        if !isSystemTracking { await stop() }
    }
    func startMonitoring() {
        clearFollow()
        if let old = accessory, !isSystemTracking { Task { try? await old.setAngularVelocity(Vector3D()) } }
        monitoringTask?.cancel()
        generation += 1
        let currentGeneration = generation

        accessory = nil
        isConnected = false
        status = "Searching for DockKit gimbal..."

        monitoringTask = Task { [weak self] in
            do {
                let manager = DockAccessoryManager.shared

                let changes = try manager.accessoryStateChanges
                for await event in changes {

                    guard let self,
                          !Task.isCancelled,
                          self.generation == currentGeneration
                    else { return }

                    if event.state == .docked && self.isConnected && self.follows { continue }
                    if self.follows { await self.halt() }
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
        clearFollow()
        let id = epoch
        guard isConnected else {
            status = "Connect the gimbal first"
            return
        }

        do {
            if !isSystemTracking { await stop() }
            guard id == epoch else { return }

            try await DockAccessoryManager.shared
                .setSystemTrackingEnabled(enabled)

            guard id == epoch else { return }
            isSystemTracking = enabled

            status = enabled
                ? "Apple tracking enabled"
                : "Manual control enabled"

        } catch {
            isSystemTracking = true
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
            clearFollow()
            await stop()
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
