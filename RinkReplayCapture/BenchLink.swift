import SwiftUI
import MultipeerConnectivity
import AVFoundation
import CoreImage
import Combine

struct GameReport: Codable {
    var home = "", away = "", period = "", clock = "", stream = "", dock = "", disk = "", battery = "", heat = "", message = "", start = ""
    var running = false, busy = false, mapping = false, follow = false, recording = false, connected = false, landscape = false
    var step = 0
    var area: [CGPoint]?
    var pins: [CGPoint?] = []
    var options = false, broadcast = false
    var quality = "", destinations = ""
    var diagnostic: CGPoint?
    var stamp = UUID()
}

final class PreviewRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@MainActor @Sendable (Data) -> Void)?
    private var latency = 0.0
    func adapt(_ delay:Double) { lock.withLock { latency = delay } }
    private var next = 0.0
    private var busy = false
    private let q = DispatchQueue(label: "rink.preview", qos: .utility)
    private let ci = CIContext(options: [.cacheIntermediates: false])
    var enabled: Bool { lock.withLock { callback != nil } }
    func set(_ action: (@MainActor @Sendable (Data) -> Void)?) { lock.withLock { callback = action } }
    func push(_ sample: CMSampleBuffer, direction: AVCaptureVideoOrientation, rotated: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard let send = callback, !busy, now >= next, let pixel = sample.imageBuffer else { lock.unlock(); return }
        let interval = GameRules.previewDelay(heat:ProcessInfo.processInfo.thermalState.rawValue,latency:latency)
        next = now + interval
        busy = true
        lock.unlock()
        q.async { [self] in
            defer { lock.withLock { busy = false } }
            var image = CIImage(cvPixelBuffer: pixel)
            if !rotated {
                switch direction {
                case .landscapeLeft: image = image.oriented(.down)
                case .portrait: image = image.oriented(.right)
                case .portraitUpsideDown: image = image.oriented(.left)
                default: break
                }
            }
            let scale = CGFloat(interval >= 0.30 ? 640 : 960) / max(image.extent.width, image.extent.height)
            image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            guard let cg = ci.createCGImage(image, from: image.extent),
                  let jpeg = UIImage(cgImage: cg).jpegData(compressionQuality: 0.43) else { return }
            Task { @MainActor in send(jpeg) }
        }
    }
}

final class BenchLink: NSObject, ObservableObject, MCSessionDelegate, MCNearbyServiceAdvertiserDelegate, MCNearbyServiceBrowserDelegate, @unchecked Sendable {
    static let service = "rink-bench"
    @Published var paired = false
    @Published var status = "Disconnected"
    @Published var pin = ""
    @Published var peers: [MCPeerID] = []
    @Published var report = GameReport()
    @Published var preview: UIImage?
    @Published var lastFrame = Date.distantPast
    @Published var received = Date.distantPast
    let commands = PassthroughSubject<String,Never>()
    private var host = false
    private var session: MCSession?
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?
    private var peer: MCPeerID?
    private var approvalSent = false
    private var handshake: Task<Void, Never>?
    private var resumeKey: String?
    private var expected: MCPeerID?
    private var reconnecting = false
    private var timeout: Task<Void,Never>?
    private(set) var latency = 0.0
    private var framePending = false
    private var lastSent = Date.distantPast
    private var issued: [UUID:Date] = [:]
    var started: Bool { session != nil }
    func close(_ reason: String = "Disconnected") {
        timeout?.cancel(); timeout = nil
        expected = nil; resumeKey = nil; reconnecting = false; latency = 0
        handshake?.cancel()
        handshake = nil
        approvalSent = false
        advertiser?.stopAdvertisingPeer()
        browser?.stopBrowsingForPeers()
        advertiser = nil; browser = nil
        session?.disconnect(); session = nil; peer = nil
        lastPulse = .distantPast; stopNotice = ""; paired = false; pin = ""; peers = []; preview = nil; framePending = false
        report = GameReport(); received = .distantPast; lastFrame = .distantPast
        issued.removeAll()
        status = reason
    }
    func begin(host: Bool) {
        close()
        self.host = host
        let id = MCPeerID(displayName: (host ? "Camera " : "iPad ") + String(Int.random(in: 1000...9999)))
        openSession(id)
    }
    private func recover(_ previous: MCSession, _ other: MCPeerID) {
        guard let token = resumeKey, paired else { close("Disconnected. Pair again."); return }
        let own = previous.myPeerID
        close()
        reconnecting = true; expected = other; resumeKey = token
        openSession(own)
        status = "Reconnecting to paired device…"
        timeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for:.seconds(25)) } catch { return }
            if let self, self.reconnecting { self.close("Reconnection timed out. Pair again.") }
        }
    }
    private func openSession(_ id: MCPeerID) {
        let link = MCSession(peer: id, securityIdentity: nil, encryptionPreference: .required)
        session = link; link.delegate = self
        if host {
            let a = MCNearbyServiceAdvertiser(peer: id, discoveryInfo: nil, serviceType: Self.service)
            advertiser = a; a.delegate = self; a.startAdvertisingPeer()
            status = "Choose \(id.displayName) on the iPad"
        } else {
            let b = MCNearbyServiceBrowser(peer: id, serviceType: Self.service)
            browser = b; b.delegate = self; b.startBrowsingForPeers()
            status = "Looking for nearby cameras…"
        }
    }
    func join(_ id: MCPeerID) {
        guard let session, peer == nil, expected == nil || expected == id else { return }
        peer = id; peers = []; status = "Connecting…"
        browser?.invitePeer(id, to: session, withContext: nil, timeout: 25)
    }
    func approve() {
        guard host, !pin.isEmpty, !paired else { return }
        guard let session else { return }
        approvalSent = true
        status = "Waiting for iPad confirmation…"
        repeatHandshake("approved", session)
    }
    private func repeatHandshake(_ message: String, _ link: MCSession) {
        handshake?.cancel()
        handshake = Task { @MainActor [weak self] in
            for _ in 0..<20 {
                guard let self, self.session === link, !self.paired, !Task.isCancelled else { return }
                self.send(message)
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            guard let self, self.session === link, !self.paired else { return }
            if self.host { self.close("No iPad confirmation. Pair again on both devices.") }
            else { self.status = "Waiting for approval on iPhone. If already approved, disconnect and pair again." }
        }
    }
    private(set) var lastPulse = Date.distantPast
    @Published var stopNotice = ""
    func requestStop() {
        guard paired, !host else { return }
        stopNotice = "Stop requested • awaiting phone"
        send("emergency")
    }
    func confirmRequest() { if host && paired { send("stopReceived") } }
    func retryPreview() {
        guard paired else { return }
        if host {
            framePending = false
            commands.send("preview")
        } else { send("preview") }
    }
    private func send(_ value: String) { transmit(Data(value.utf8)) }
    private func transmit(_ data: Data) {
        guard let session, let peer, session.connectedPeers.contains(peer) else { return }
        do { try session.send(data, toPeers: [peer], with: .reliable) }
        catch { recover(session,peer) }
    }
    func update(_ info: GameReport) {
        guard host, paired, let data = try? JSONEncoder().encode(info) else { return }
        issued = issued.filter { Date().timeIntervalSince($0.value) < 4 }
        issued[info.stamp] = Date()
        transmit(data)
    }
    func image(_ data: Data) {
        guard host, paired, !framePending || Date().timeIntervalSince(lastSent) > 3 else { return }
        framePending = true; lastSent = Date()
        transmit(data)
    }
    func command(_ value: String) {
        guard paired, !host, Date().timeIntervalSince(received) < 4 else { return }
        send(report.stamp.uuidString + "|" + value)
    }
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID, withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        DispatchQueue.main.async {
            guard self.advertiser === advertiser, self.peer == nil, self.expected == nil || self.expected == peerID, let link = self.session else { invitationHandler(false,nil); return }
            self.peer = peerID
            advertiser.stopAdvertisingPeer()
            self.status = "Connecting…"
            invitationHandler(true,link)
        }
    }
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        DispatchQueue.main.async { if self.advertiser === advertiser { self.close("Check Local Network permission and Wi-Fi.") } }
    }
    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        DispatchQueue.main.async { if self.browser === browser { self.close("Check Local Network permission and Wi-Fi.") } }
    }
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String:String]?) {
        DispatchQueue.main.async { if self.browser === browser && self.peer == nil && !self.peers.contains(peerID) {
            if self.reconnecting {
                if self.expected == peerID { self.join(peerID) }
            } else { self.peers.append(peerID) }
        } }
    }
    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        DispatchQueue.main.async { if self.browser === browser { self.peers.removeAll { $0 == peerID } } }
    }
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        DispatchQueue.main.async {
            guard self.session === session, self.peer == peerID else { return }
            if state == .notConnected { self.recover(session,peerID); return }
            if state == .connected && !self.paired {
                self.browser?.stopBrowsingForPeers()
                if self.reconnecting {
                    if !self.host, let key = self.resumeKey { self.repeatHandshake("resume|" + key,session) }
                    return
                }
                self.status = "Compare codes on both devices"
                if !self.host {
                    self.pin = String(Int.random(in: 100000...999999))
                    self.repeatHandshake(self.pin, session)
                }
            }
        }
    }
    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        guard data.count <= 1000000 else { return }
        DispatchQueue.main.async {
            guard self.session === session, self.peer == peerID else { return }
            if self.reconnecting && !self.paired {
                guard let key = self.resumeKey, peerID == self.expected else { return }
                if self.host && data == Data(("resume|" + key).utf8) {
                    if !self.approvalSent { self.approvalSent = true; self.repeatHandshake("resumed",session) }
                    return
                }
                if !self.host && data == Data("resumed".utf8) {
                    self.handshake?.cancel(); self.reconnecting = false
                    self.paired = true; self.status = "Connected"; self.send("ready"); return
                }
                if !self.host || !self.approvalSent || data != Data("ready".utf8) { return }
            }
            if !self.host && self.paired && data == Data("resumed".utf8) { self.send("ready"); return }
            if !self.host && self.paired && data.count == 42, let msg = String(data:data,encoding:.utf8), msg.hasPrefix("token|") {
                self.resumeKey = String(msg.dropFirst(6)); return
            }
            if !self.host && !self.pin.isEmpty && data == Data("approved".utf8) {
                self.handshake?.cancel()
                if !self.paired {
                    self.paired = true
                    self.status = "Connected • waiting for camera"
                }
                // The phone retries approval until it hears ready. Reply to repeats too.
                self.send("ready")
                return
            }
            if self.host && self.approvalSent && !self.paired && data == Data("ready".utf8) {
                self.handshake?.cancel()
                self.paired = true
                self.lastPulse = Date(); self.status = "iPad paired"
                self.reconnecting = false
                let token = UUID().uuidString
                self.resumeKey = token
                self.send("token|" + token)
                return
            }
            if !self.paired {
                let code = String(decoding: data.prefix(16), as: UTF8.self)
                if self.host && self.pin.isEmpty && code.count == 6 && code.allSatisfy({ $0.isNumber }) { self.pin = code }

                return
            }
            if self.host {
                guard data.count < 256, let text = String(data:data, encoding:.utf8) else { return }
                if text == "emergency" { self.commands.send(text); return }
                if text == "preview" { self.retryPreview(); return }
                if text == "ack" {
                    self.latency = 0.65*self.latency + 0.35*max(0,Date().timeIntervalSince(self.lastSent))
                    self.framePending = false; return
                }
                let parts = text.split(separator: "|", maxSplits: 1)
                guard parts.count == 2, let uuid = UUID(uuidString: String(parts[0])), let date = self.issued[uuid],
                      Date().timeIntervalSince(date) < 4 else { return }
                if parts[1] == "pulse" {
                    self.lastPulse = max(self.lastPulse, date)
                    return
                }
                self.commands.send(String(parts[1]))
            } else if data == Data("stopReceived".utf8) {
                self.stopNotice = "Phone received stop request"
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                    if self?.stopNotice == "Phone received stop request" { self?.stopNotice = "" }
                }
            } else if data.first == 255 {
                if let image = UIImage(data:data) {
                    self.send("ack")
                    self.preview = image
                    self.lastFrame = Date()
                    self.status = "Connected"
                }
            } else if let value = try? JSONDecoder().decode(GameReport.self, from:data) {
                self.report = value; self.received = Date(); self.send(value.stamp.uuidString + "|pulse")
            }
        }
    }
    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
}

struct PairPanel: View {
    @ObservedObject var link: BenchLink
    let host: Bool
    var body: some View {
        VStack(spacing: 12) {
            Label(link.status, systemImage: "ipad.and.iphone").font(.headline)
            if !link.started {
                Text(host ? "Open Remote on your iPad. Both devices need Wi-Fi and Bluetooth on and Local Network access." : "On the iPhone open Game day → Remote → Pair iPad.")
                Button(host ? "Pair iPad" : "Find camera") { link.begin(host: host) }.buttonStyle(.borderedProminent)
            }
            if !link.peers.isEmpty { Text("Tap your camera below").foregroundStyle(.mint) }
            ForEach(link.peers, id: \.self) { item in
                Button(item.displayName) { link.join(item) }.buttonStyle(.borderedProminent)
            }
            if !link.pin.isEmpty && !link.paired {
                Text(link.pin).font(.largeTitle.monospacedDigit().bold())
                if host {
                    Text("Approve only if this code matches your iPad. It can view video, control the camera and start broadcasts.")
                    Button(link.status.hasPrefix("Waiting for iPad") ? "Resend approval" : "Codes match • Allow remote") {
                        link.approve()
                    }.buttonStyle(.borderedProminent)
                } else { Text("Approve on the iPhone.") }
            }
            if link.started { Button("Disconnect", role: .destructive) { link.close() }.buttonStyle(.bordered) }
        }.padding(8)
    }
}

struct TabletHome: View {
    @State private var camera = false
    @StateObject private var link = BenchLink()
    @State private var confirm = ""
    @State private var expanded = false
    @State private var lastRetry = Date.distantPast
    @State private var now = Date()
    @Environment(\.scenePhase) var phase
    private var info: GameReport { link.report }
    private var stale: Bool { now.timeIntervalSince(link.received) > 4 }
    private var oldFrame: Bool { now.timeIntervalSince(link.lastFrame) > 2 }
    var body: some View {
        if camera { ContentView().overlay(alignment:.topTrailing) { EmptyView() } }
        else {
            NavigationStack {
                Group {
                    if !link.paired {
                        VStack(spacing: 24) {
                            Image(systemName: "video.badge.waveform").font(.system(size: 54)).foregroundStyle(.cyan)
                            Text("Rink Replay Remote").font(.largeTitle.bold())
                            PairPanel(link: link, host: false)
                            if !link.started { Button("Use iPad as camera instead") { camera = true } }
                        }.frame(maxWidth: 520)
                    } else {
                        GeometryReader { geo in
                            let wide = geo.size.width > geo.size.height
                            let layout = wide ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 12))
                            layout {
                                VStack(spacing: 12) {
                                    Text(info.home + "    •    " + info.clock + "    •    " + info.away)
                                        .font(.title3.bold()).minimumScaleFactor(0.6).lineLimit(1)
                                    monitor
                                    Text(stale ? "Connection interrupted" : info.stream).font(.headline).foregroundStyle(stale ? .orange : .mint)
                                    Text(info.dock + "   •   " + info.battery + "   •   " + info.disk + "   •   " + info.heat)
                                        .font(.subheadline).foregroundStyle(info.heat == "Normal" ? Color.secondary : Color.orange)
                                    if oldFrame || stale {
                                        Button("Retry preview") { link.retryPreview() }.buttonStyle(.borderedProminent)
                                    }
                                    if !link.stopNotice.isEmpty { Text(link.stopNotice).foregroundStyle(.orange) }
                                    if !info.message.isEmpty { Text(info.message).foregroundStyle(.orange) }
                                }.frame(maxWidth:.infinity)
                                if !expanded || info.mapping { ScrollView { controls }.frame(width: wide ? 304 : nil).disabled(stale) }
                            }.padding(14)
                        }
                    }
                }
                .navigationTitle("Rink Replay")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if link.paired {
                        Button("Stop gimbal", role: .destructive) { link.requestStop() }
                        Button(expanded ? "Controls" : "Expand") { expanded.toggle() }.disabled(info.mapping)
                        Button("Disconnect") { link.close() }
                    }
                }
                .confirmationDialog(confirm, isPresented: Binding(get: { !confirm.isEmpty }, set: { if !$0 { confirm = "" } }), titleVisibility: .visible) {
                    let requested = confirm
                    if requested == "Stop capture?" {
                        Button("Stop",role:.destructive) { link.command("stop") }
                    } else if !requested.isEmpty && requested == info.start {
                        Button("Start",role:.destructive) { guard requested == link.report.start else { return }; link.command("start:" + requested) }
                    }
                    Button("Cancel", role:.cancel) {}
                }
            }
            .preferredColorScheme(.dark)
            .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { tick in
                now = tick
                if link.paired && phase == .active && oldFrame && tick.timeIntervalSince(lastRetry) >= 4 {
                    lastRetry = tick
                    link.retryPreview()
                }
            }
            .onChange(of: link.paired) { _, on in UIApplication.shared.isIdleTimerDisabled = on }
            .onChange(of: phase) { _, value in if value == .background { link.close() } }
        }
    }
    @State private var outline: CGRect?
    private var monitor: some View {
        Color.black.aspectRatio(16/9, contentMode: .fit)
            .overlay {
                GeometryReader { box in
                    ZStack {
                        if let frame = link.preview {
                            Image(uiImage: frame).resizable().scaledToFit().frame(width: box.size.width, height: box.size.height)
                        }
                        if let p = info.diagnostic, !oldFrame {
                            Image(systemName:"scope").font(.title).foregroundStyle(.yellow)
                                .position(x:p.x*box.size.width,y:(1-p.y)*box.size.height)
                        }
                        if let rect = outline {
                            Rectangle().stroke(Color.mint,lineWidth:3).frame(width:rect.width,height:rect.height)
                                .position(x:rect.midX,y:rect.midY)
                        }
                        if let area = info.area { AreaShade(points: area, draft: info.mapping) }
                        if info.mapping {
                            ForEach(info.pins.indices, id: \.self) { i in
                                if let p = info.pins[i] {
                                    Text("\(i+1)").font(.headline).foregroundStyle(.black).padding(6).background(.mint,in:Circle())
                                        .position(x:p.x * box.size.width, y:p.y * box.size.height)
                                }
                            }
                        }
                        if oldFrame { Text(stale ? "Waiting for phone status" : "Phone connected • waiting for video").padding().background(.black.opacity(0.7)) }
                    }.frame(width:box.size.width,height:box.size.height).clipped().contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                            .onChanged { v in
                                if info.mapping && info.step <= 1 {
                                    outline = CGRect(origin:v.startLocation,size:v.translation).standardized
                                }
                            }
                            .onEnded { v in
                                outline = nil
                                guard info.mapping, info.step < 7, !oldFrame, !stale, info.landscape else { return }
                                let a = v.startLocation, b = v.location
                                let w = box.size.width, h = box.size.height
                                guard w > 0, h > 0 else { return }
                                let drag = info.step <= 1 && max(abs(a.x-b.x),abs(a.y-b.y)) > 18
                                var fields = [drag ? "box" : "pin", String(info.step), String(Double(a.x/w)), String(Double(1-a.y/h))]
                                if drag { fields += [String(Double(b.x/w)), String(Double(1-b.y/h))] }
                                link.command(fields.joined(separator:":"))
                            })
                }
            }.clipShape(RoundedRectangle(cornerRadius:14))
    }
    private func key(_ title: String, _ command: String) -> some View {
        Button { link.command(command) } label: { Text(title).frame(maxWidth:.infinity,minHeight:32) }.buttonStyle(.bordered)
    }
    private var controls: some View {
        VStack(spacing: 10) {
            if info.mapping {
                RinkDiagram(count: info.step)
                Text(info.step < 7 ? "Tap " + IceMap.steps[info.step] + " on preview" : "Check pins and return to center ice").bold()
                HStack { key("Undo","undo"); key("Cancel","cancel") }
                if info.step == 0 { key("Find ice","suggest").disabled(oldFrame) }
                if info.step == 4 { key("Use 4 + arm Follow","area") }
                if info.step < 4 { Text("Drag across the preview to draw a box, or tap four corners clockwise. Leave headroom.").font(.caption) }
                if info.step == 7 { key("Use rink + arm Follow","accept") }
            } else {
                Button { confirm = info.busy ? "Stop capture?" : info.start } label: {
                    Text(info.busy ? "Stop capture" : info.start).bold().frame(maxWidth:.infinity,minHeight:44)
                }.buttonStyle(.borderedProminent).tint(.red)
                    .disabled(!info.busy && (oldFrame || !info.landscape || info.start.isEmpty))
                if !info.landscape { Text("Turn iPhone sideways").foregroundStyle(.orange) }
                if oldFrame { Text("Waiting for current video before starting or moving.").font(.caption) }
                if !info.busy {
                    DisclosureGroup("Camera and broadcast") {
                        key("Switch camera","camera")
                        Menu("Quality • " + info.quality) {
                            ForEach(BroadcastMode.allCases,id:\.self) { mode in
                                Button(mode.rawValue) { link.command(mode.rawValue) }
                            }
                        }
                        if info.broadcast { key("Use local recording only","local") }
                        else if info.options && !info.destinations.isEmpty { key("Arm " + info.destinations,"broadcast") }
                        else { Text("Select destinations and allow broadcast arming on iPhone.").font(.caption) }
                    }
                }
                HStack { key("Toggle score overlay","overlay"); key("Toggle puck assist","puck") }
                if info.follow { key("Bad Tracking","flag").tint(.orange) }
                HStack { key("Home −","h-"); key("Home +","h+") }
                HStack { key("Away −","a-"); key("Away +","a+") }
                HStack { key(info.running ? "Pause" : "Run clock","clock"); Menu("Period " + info.period) {
                    ForEach(["1","2","3","OT"],id:\.self) { p in Button(p) { link.command("period:"+p) } }
                }.buttonStyle(.bordered) }
                HStack { key("1×","z1"); key("2×","z2"); key("3×","z3") }
                if !info.busy { key(info.step == 7 ? "Remap rink" : "Set up rink","map").disabled(!info.landscape || oldFrame) }
                key(info.follow ? "Stop tracking" : "Follow players",info.follow ? "halt" : "follow").disabled(!info.connected || (!info.follow && (oldFrame || info.step != 7)))
                if !info.connected || info.step != 7 { Text("Follow needs a paired gimbal and saved rink.").font(.caption) }
            }
            HStack { key("←","left"); key("↑","up"); key("↓","down"); key("→","right") }.disabled(!info.connected || oldFrame)
        }
    }
}

