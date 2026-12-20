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
    @Published private(set) var confidence = "Low"
    @Published var widenOnLoss = false
    private var lostSince: Double?
    private var lastWiden = 0.0
    @Published private(set) var target: CGPoint?
    @Published var armNext = false
    private var monitor: Task<Void, Never>?
    private var candidate: CGPoint?
    private var command = 0.0
    private var origin = 0.0
    private var deadline = 0.0
    private var motionHoldSince: Double?
    // Stop immediately on untrusted motion; never search outside the saved rink.
    // Brief gaps may recover, but a sustained gap disarms Follow.
    private func holdForRinkCheck() async {
        let now = ProcessInfo.processInfo.systemUptime
        if let since = motionHoldSince {
            if now - since >= 0.8 { await trip("Check motion and rink limits") }
            return
        }
        target = nil
        motionHoldSince = now
        command = 0
        candidate = nil
        filtered = nil
        confidence = "Low"
        status = "Holding • verifying rink limits"
        await stop()
    }
    private func trip(_ reason: String) async {
        clearFollow()
        status = "Stopped • " + reason
        await Task { @MainActor in await self.stop() }.value
    }
    private func watch(_ ice: IceMap, _ id: Int) {
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                guard let self, self.epoch == id, self.follows else { return }
                guard let w = ice.panWindow() else {
                    await self.holdForRinkCheck()
                    continue
                }
                self.motionHoldSince = nil
                if self.command != 0 {
                    let room = self.command > 0 ? w.right - w.angle : w.angle - w.left
                    if room <= 0.02 + abs(self.command) * 0.25 {
                        self.command = 0; self.target = nil; self.candidate = nil
                        self.status = "Holding • near rink edge"
                        await self.stop()
                        continue
                    }
                    self.origin = self.command > 0 ? max(self.origin, w.angle) : min(self.origin, w.angle)
                    let delta = w.angle - self.origin
                    if delta * (self.command > 0 ? 1.0 : -1.0) < -0.025 {
                        await self.trip("Wrong direction"); return
                    }
                    if ProcessInfo.processInfo.systemUptime >= self.deadline {
                        self.command = 0
                        self.filtered = nil
                        self.candidate = nil
                        self.target = nil; self.status = "Holding • waiting for fresh frames"
                        await self.stop()
                        continue
                    }
                }
            }
        }
    }
    private weak var scout: PlayerScout?
    private var safety: Task<Void, Never>?
    private var epoch = 0
    private var filtered: CGPoint?
    private var sending = false

    private func clearFollow() {
        monitor?.cancel()
        confidence = "Low"
        lostSince = nil
        candidate = nil
        command = 0
        target = nil; armNext = false
        motionHoldSince = nil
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
    func armRink() {
        armNext = isConnected
        status = isConnected ? "Follow armed • press Record" : "Rink saved • connect gimbal"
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
        guard camera.scout.ice.panWindow() != nil else {
            await trip("Map rink and face center"); return
        }
        scout = camera.scout
        follows = true
        status = "Looking for players"
        watch(camera.scout.ice, id)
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
                guard let w = self.scout?.ice.panWindow() else {
                    await self.holdForRinkCheck()
                    return
                }
                self.motionHoldSince = nil
                guard let point, count >= 2, GameRules.validTarget(point),
                      let last = self.candidate, abs(last.x - point.x) < 0.15 else {
                    let now = ProcessInfo.processInfo.systemUptime
                    if self.lostSince == nil { self.lostSince = now }
                    if self.widenOnLoss, let camera, camera.zoomFactor > 1.05,
                       !camera.scout.ice.areaRequired, now - (self.lostSince ?? now) > 1.5,
                       now - self.lastWiden > 0.5 {
                        self.lastWiden = now
                        camera.setZoom(max(1, camera.zoomFactor * 0.92))
                    }
                    self.confidence = "Low"
                    self.candidate = point
                    self.filtered = nil
                    self.target = nil
                    self.status = count == -2 ? "Detection unavailable" : count == -1 ? "Use landscape" : count == -3 ? "Check rink map" : "Holding • looking for play"
                    self.command = 0
                    await self.stop()
                    return
                }
                self.candidate = point
                self.lostSince = nil
                self.confidence = detail.hasPrefix("High") ? "High" : "Medium"
                let old = self.filtered ?? point
                let p = CGPoint(x: old.x * 0.7 + point.x * 0.3, y: point.y)
                self.target = p
                self.filtered = p
                let error = Double(p.x) - 0.5
                let sign = error < 0 ? -1.0 : 1.0
                let room = error < 0 ? w.angle - w.left : w.right - w.angle
                let speed = min(self.confidence == "High" ? 0.12 : 0.065, max(0, abs(error) - 0.10) * self.sensitivity * 0.65)
                let limited = min(speed, max(0, room - 0.035) * 0.60)
                if limited < 0.018 || self.command * sign < 0 || error * (Double(point.x) - 0.5) <= 0 {
                    self.command = 0
                    self.status = room < 0.05 ? "Holding • rink limit" : "Holding • play centered"
                    await self.stop()
                    return
                }
                if self.command == 0 { self.origin = w.angle }
                self.command = sign * min(limited, abs(self.command) + 0.035)
                self.deadline = ProcessInfo.processInfo.systemUptime + 0.38
                self.status = "Following • \(count) " + detail
                await self.move(pan: self.command * (self.reversePan ? -1 : 1))
                if self.epoch != id || self.command == 0 { await self.stop() }
            }
        }
    }
    func nudge(_ x: Double, _ y: Double) async {
        let expected = epoch + 1
        await setSystemTracking(false)
        guard expected == epoch, !Task.isCancelled, !isSystemTracking, isConnected else { return }
        brakeAfter(220)
        await move(pan: x * (reversePan ? -0.22 : 0.22), tilt: y * (reverseTilt ? -0.18 : 0.18))
    }
    func emergencyStop() async {
        if isConnected { await setSystemTracking(false) }
        else { clearFollow() }
    }
    func halt() async {
        if isSystemTracking && isConnected {
            await setSystemTracking(false)
        } else {
            clearFollow()
            await stop()
        }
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

                        let fresh = !self.isConnected
                        self.accessory = dock
                        self.isConnected = true
                        self.status = "Gimbal connected: \(state)"
                        if fresh { await self.setSystemTracking(false) }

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

                await self.halt()
                self.isConnected = false
                self.accessory = nil
                self.status = "Connection monitor ended. Tap reconnect."

            } catch {
                guard let self,
                      self.generation == currentGeneration,
                      !Task.isCancelled
                else { return }

                await self.halt()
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
            if !enabled { status = "Manual control enabled"; await stop(); return }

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
            clearFollow()
            status = "Stop error: \(error)"
        }
    }
}
