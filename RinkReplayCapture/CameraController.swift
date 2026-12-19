import SwiftUI
import CoreImage
import AVFoundation
import UIKit

@MainActor
final class CameraController: NSObject, ObservableObject,
    AVCaptureFileOutputRecordingDelegate {

    let session = AVCaptureSession()
    let scout = PlayerScout()
    private let scoutOutput = AVCaptureVideoDataOutput()

    func prepareScout() async -> Bool {
        let session = session, out = scoutOutput, scout = scout
        guard !configuring, !isFinalizing else { return false }
        let recording = isRecording
        return await withCheckedContinuation { reply in
            queue.async {
                if session.outputs.contains(where: { $0 is AVCaptureVideoDataOutput }) {
                    reply.resume(returning: true)
                    return
                }
                guard !recording, session.canAddOutput(out) else {
                    reply.resume(returning: false)
                    return
                }
                session.beginConfiguration()
                scout.attach(out, to: session)
                session.commitConfiguration()
                reply.resume(returning: true)
            }
        }
    }
    private let movieOutput = AVCaptureMovieFileOutput()
    private let queue = DispatchQueue(label: "rink.camera")

    @Published var status = "Camera not started"
    @Published var position: AVCaptureDevice.Position = .back
    @Published var resolution = "4K"
    @Published var frameRate = 60
    @Published var audioEnabled = true
    @Published var isRecording = false
    @Published var isFinalizing = false
    @Published var elapsedTime = 0
    @Published var lastRecording: URL?
    @Published var actualQuality = "Not configured"
    @Published var zoomFactor: CGFloat = 1.0
    @Published var minimumZoom: CGFloat = 1.0
    @Published var maximumZoom: CGFloat = 10.0

    private weak var preview: AVCaptureVideoPreviewLayer?
    @Published var lensError: String?
    @Published private(set) var lensName = "Starting"
    @Published private(set) var configuring = false
    private var videoDirection: AVCaptureVideoOrientation = .portrait

    func attachPreview(_ layer: AVCaptureVideoPreviewLayer) {
        preview = layer
        applyDirection()
    }

    func orient(_ direction: AVCaptureVideoOrientation) {
        videoDirection = direction
        scout.orient(direction)
        applyDirection()
    }

    private func applyDirection() {
        guard let connection = preview?.connection,
              connection.isVideoOrientationSupported else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if connection.videoOrientation != videoDirection {
            connection.videoOrientation = videoDirection
        }
        CATransaction.commit()
    }

    func setZoom(_ requested: CGFloat) {
        let session = self.session

        queue.async {
            guard let device = session.inputs
                .compactMap({ $0 as? AVCaptureDeviceInput })
                .first(where: {
                    $0.device.hasMediaType(.video)
                })?.device else { return }

            let minimum = device.minAvailableVideoZoomFactor
            let maximum = min(
                device.maxAvailableVideoZoomFactor,
                10.0
            )

            let target = max(minimum, min(maximum, requested))

            do {
                try device.lockForConfiguration()
                device.cancelVideoZoomRamp()
                device.videoZoomFactor = target
                device.unlockForConfiguration()

                Task { @MainActor in
                    self.minimumZoom = minimum
                    self.maximumZoom = maximum
                    self.zoomFactor = target
                }
            } catch {
                Task { @MainActor in
                    self.status = "Zoom error: \(error.localizedDescription)"
                }
            }
        }
    }

    private var timer: Timer?
    private var recordingStart: Date?

    func start() async {
        guard !isRecording, !isFinalizing else { return }

        guard await AVCaptureDevice.requestAccess(for: .video) else {
            status = "Camera permission denied"
            return
        }

        if audioEnabled {
            audioEnabled = await AVCaptureDevice.requestAccess(for: .audio)
        }

        configure()
    }

    func configure() {
        guard !isRecording, !isFinalizing else { return }

        let session = self.session
        let output = self.movieOutput
        let position = self.position
        let analysis = scoutOutput, observer = scout
        let resolution = self.resolution
        let fps = self.frameRate
        let audio = self.audioEnabled

        guard !configuring else { return }
        configuring = true
        status = "Configuring camera"

        queue.async {
            session.beginConfiguration()

            let previousInputs = session.inputs
            for input in previousInputs {
                session.removeInput(input)
            }

            guard let device = AVCaptureDevice.default(
                .builtInWideAngleCamera,
                for: .video,
                position: position
            ),
            device.position == position,
            let input = try? AVCaptureDeviceInput(device: device),
            session.canAddInput(input) else {
                for previous in previousInputs where session.canAddInput(previous) {
                    session.addInput(previous)
                }
                let previousVideo = previousInputs.compactMap { $0 as? AVCaptureDeviceInput }
                    .first { $0.device.hasMediaType(.video) }?.device
                session.commitConfiguration()
                Task { @MainActor in
                    self.position = previousVideo?.position ?? .back
                    self.configuring = false
                    self.applyDirection()
                    self.status = previousVideo == nil ? "Camera unavailable" : "Camera active"
                    self.lensName = previousVideo == nil ? "Retry rear" : (self.position == .back ? "Rear" : "Front")
                    self.lensError = position == .back ? "Rear camera unavailable" : "Front camera unavailable"
                }
                return
            }

            session.addInput(input)

            if audio,
               let microphone = AVCaptureDevice.default(for: .audio),
               let audioInput = try? AVCaptureDeviceInput(
                   device: microphone
               ),
               session.canAddInput(audioInput) {
                session.addInput(audioInput)
            }

            if !session.outputs.contains(where: { $0 === output }),
               session.canAddOutput(output) {
                session.addOutput(output)
            }

            if observer.enabled && !session.outputs.contains(where: { $0 === analysis }) && session.canAddOutput(analysis) {
                observer.attach(analysis, to: session)
            }
            let targetWidth: Int32 =
                resolution == "4K" ? 3840 :
                resolution == "1080p" ? 1920 : 1280

            let targetHeight: Int32 =
                resolution == "4K" ? 2160 :
                resolution == "1080p" ? 1080 : 720

            let matchingFormat = device.formats.first { format in
                let dimensions =
                    CMVideoFormatDescriptionGetDimensions(
                        format.formatDescription
                    )

                return dimensions.width == targetWidth &&
                    dimensions.height == targetHeight &&
                    format.videoSupportedFrameRateRanges.contains {
                        $0.minFrameRate <= Double(fps) &&
                        $0.maxFrameRate >= Double(fps)
                    }
            }

            var quality = "Requested quality unavailable"

            if let format = matchingFormat {
                do {
                    if session.canSetSessionPreset(.inputPriority) {
                        session.sessionPreset = .inputPriority
                    }

                    try device.lockForConfiguration()

                    device.activeFormat = format

                    let duration = CMTime(
                        value: 1,
                        timescale: Int32(fps)
                    )

                    device.activeVideoMinFrameDuration = duration
                    device.activeVideoMaxFrameDuration = duration

                    device.unlockForConfiguration()

                    quality = "\(resolution) at \(fps) FPS"
                } catch {
                    quality = "Format configuration failed"
                }
            }

            session.commitConfiguration()

            if let connection = output.connection(with: .video) {
                if output.availableVideoCodecTypes.contains(.hevc) {
                    output.setOutputSettings(
                        [AVVideoCodecKey: AVVideoCodecType.hevc],
                        for: connection
                    )
                    quality += " HEVC"
                }
            }

            if !session.isRunning {
                session.startRunning()
            }

            Task { @MainActor in
                self.configuring = false
                self.position = device.position
                self.lensName = device.position == .back ? "Rear" : "Front"
                self.zoomFactor = device.videoZoomFactor
                self.applyDirection()
                self.actualQuality = quality
                self.status = "Camera active"
            }
        }
    }

    func switchCamera() {
        guard !isRecording, !isFinalizing else { return }

        guard !configuring else { return }
        position = lensName == "Rear" ? .front : .back
        configure()
    }

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    func startRecording() {
        guard !isRecording,
              !isFinalizing,
              status == "Camera active" else { return }

        let documents = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        )[0]

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"

        let filename =
            "Hockey_\(formatter.string(from: Date()))_\(UUID().uuidString.prefix(6)).mov"

        let url = documents.appendingPathComponent(filename)

        // Keep a single orientation for each movie, even when the preview rotates.
        let direction = videoDirection
        isRecording = true
        elapsedTime = 0
        status = "Starting recording"

        let output = self.movieOutput

        queue.async {
            guard let connection = output.connection(with: .video),
                  connection.isActive else {
                Task { @MainActor in
                    self.isRecording = false
                    self.status = "Video output unavailable"
                }
                return
            }

            if connection.isVideoOrientationSupported {
                connection.videoOrientation = direction
            }
            output.startRecording(
                to: url,
                recordingDelegate: self
            )
        }
    }

    func stopRecording() {
        guard isRecording, !isFinalizing else { return }

        isFinalizing = true
        status = "Saving recording"

        let output = self.movieOutput

        queue.async {
            if output.isRecording {
                output.stopRecording()
            }
        }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didStartRecordingTo fileURL: URL,
        from connections: [AVCaptureConnection]
    ) {
        Task { @MainActor in
            self.status = "Recording"
            self.recordingStart = Date()

            self.timer?.invalidate()

            self.timer = Timer.scheduledTimer(
                withTimeInterval: 1,
                repeats: true
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self,
                          let start = self.recordingStart else { return }

                    self.elapsedTime =
                        Int(Date().timeIntervalSince(start))
                }
            }

            if self.isFinalizing {
                let movieOutput = self.movieOutput

                self.queue.async {
                    if movieOutput.isRecording {
                        movieOutput.stopRecording()
                    }
                }
            }
        }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        let successful =
            error == nil ||
            ((error as NSError?)?.userInfo[
                AVErrorRecordingSuccessfullyFinishedKey
            ] as? Bool == true)

        Task { @MainActor in
            self.timer?.invalidate()
            self.timer = nil
            self.recordingStart = nil
            self.isRecording = false
            self.isFinalizing = false

            if successful {
                self.lastRecording = outputFileURL
                self.status = "Camera active"
            } else {
                self.status =
                    "Recording error: \(error?.localizedDescription ?? "Unknown")"
            }
        }
    }

    func stop() {
        if isRecording {
            stopRecording()
        }

        let session = self.session

        queue.async {
            session.stopRunning()
        }

        if !isRecording {
            status = "Camera stopped"
        }
    }
}

final class CameraPreviewView: UIView {
    override class var layerClass: AnyClass {
        AVCaptureVideoPreviewLayer.self
    }

    var previewLayer: AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }
}

struct CameraPreview: UIViewRepresentable {
    let camera: CameraController
    let direction: AVCaptureVideoOrientation

    func makeUIView(context: Context) -> CameraPreviewView {
        let view = CameraPreviewView()
        view.previewLayer.session = camera.session
        view.previewLayer.videoGravity = .resizeAspectFill
        camera.orient(direction)
        camera.attachPreview(view.previewLayer)
        return view
    }

    func updateUIView(
        _ uiView: CameraPreviewView,
        context: Context
    ) {
        camera.orient(direction)
    }
}

import HaishinKit
import RTMPHaishinKit
import VideoToolbox

// Live mode replaces the local movie output, then restores the recording configuration.
extension CameraController {
    func installLive(_ feed: HockeyFeed) async -> Bool {
        guard !configuring, !isRecording, !isFinalizing, status == "Camera active" else { return false }
        let session = session, movie = movieOutput, direction = videoDirection
        guard direction == .landscapeLeft || direction == .landscapeRight else { return false }
        let analysis = scoutOutput
        let width = feed.movie == nil ? 1280 : (resolution == "4K" ? 3840 : resolution == "1080p" ? 1920 : 1280)
        feed.scout = scout
        status = "Connecting"
        let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            queue.async {
                session.beginConfiguration()
                defer { session.commitConfiguration() }
                guard let device = session.inputs.compactMap({ $0 as? AVCaptureDeviceInput })
                    .first(where: { $0.device.hasMediaType(.video) })?.device,
                    session.inputs.contains(where: { ($0 as? AVCaptureDeviceInput)?.device.hasMediaType(.audio) == true }),
                    let format = device.formats.first(where: { f in
                        let size = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                        return Int(size.width) == width && Int(size.height) == width * 9 / 16 &&
                            f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }
                    }) else { cont.resume(returning: false); return }
                if session.outputs.contains(where: { $0 === analysis }) { session.removeOutput(analysis) }
                if session.outputs.contains(where: { $0 === movie }) { session.removeOutput(movie) }
                do {
                    try device.lockForConfiguration()
                    device.activeFormat = format
                    device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
                    device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
                    device.unlockForConfiguration()
                } catch { cont.resume(returning: false); return }
                for output in [feed.video as AVCaptureOutput, feed.audio as AVCaptureOutput] {
                    guard session.canAddOutput(output) else { cont.resume(returning: false); return }
                    session.addOutput(output)
                }
                guard let link = feed.video.connection(with: .video), link.isVideoOrientationSupported
                    else { cont.resume(returning: false); return }
                link.videoOrientation = direction
                let formats = feed.video.availableVideoPixelFormatTypes
                let pixel = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_32BGRA].first { formats.contains($0) }
                guard let pixel else { cont.resume(returning: false); return }
                feed.video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixel]
                feed.video.alwaysDiscardsLateVideoFrames = true
                feed.video.setSampleBufferDelegate(feed, queue: feed.work)
                feed.audio.setSampleBufferDelegate(feed, queue: feed.work)
                cont.resume(returning: true)
            }
        }
        applyDirection()
        return ok
    }

    func restoreMovie(_ feed: HockeyFeed, background: Bool) {
        let session = session
        queue.async {
            feed.video.setSampleBufferDelegate(nil, queue: nil)
            feed.audio.setSampleBufferDelegate(nil, queue: nil)
            session.beginConfiguration()
            for output in session.outputs where output === feed.video || output === feed.audio {
                session.removeOutput(output)
            }
            session.commitConfiguration()
        }
        if !background { configure() }
    }
}

final class HockeyFeed: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    var movie: GameMovie?
    var scout: PlayerScout?
    let video = AVCaptureVideoDataOutput()
    let audio = AVCaptureAudioDataOutput()
    let work = DispatchQueue(label: "hockey.media", qos: .userInitiated)
    private var targets = [StreamDestination: RTMPStream]()
    private var graphic: CGImage?
    private let slots = DispatchSemaphore(value: 4)
    private let ci = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private var lastSound = Date.distantPast
    private var lastPicture = Date.distantPast

    func healthy() async -> Bool {
        await withCheckedContinuation { c in
            work.async { c.resume(returning: Date().timeIntervalSince(self.lastSound) < 4 && Date().timeIntervalSince(self.lastPicture) < 4) }
        }
    }

    func route(_ service: StreamDestination, _ stream: RTMPStream?) {
        work.async { self.targets[service] = stream }
    }

    func overlay(_ image: CGImage?) {
        work.async { self.graphic = image }
    }

    private func compose(_ sample: CMSampleBuffer) -> CMSampleBuffer? {
        guard let source = sample.imageBuffer else { return nil }
        if pool == nil {
            let props: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 1280, kCVPixelBufferHeightKey as String: 720,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ]
            CVPixelBufferPoolCreate(nil, nil, props as CFDictionary, &pool)
        }
        var dest: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool,
            [kCVPixelBufferPoolAllocationThresholdKey as String: 12] as CFDictionary, &dest) == 0,
            let dest else { return nil }
        let scale = 1280.0 / CGFloat(CVPixelBufferGetWidth(source))
        var image = CIImage(cvPixelBuffer: source).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        if let graphic {
            let layer = CIImage(cgImage: graphic).transformed(by: CGAffineTransform(translationX: 0, y: 720 - CGFloat(graphic.height)))
            image = layer.composited(over: image)
        }
        ci.render(image, to: dest)
        var desc: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: dest, formatDescriptionOut: &desc)
        guard let desc else { return nil }
        var timing = CMSampleTimingInfo(duration: sample.duration, presentationTimeStamp: sample.presentationTimeStamp, decodeTimeStamp: .invalid)
        var result: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: dest, formatDescription: desc,
            sampleTiming: &timing, sampleBufferOut: &result)
        return result
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        movie?.push(sample, video: output === video)
        if output === video { scout?.submit(sample, rotated: true) }
        guard !targets.isEmpty, slots.wait(timeout: .now()) == .success else { return }
        let streams = Array(targets.values)
        if output === video {
            guard let frame = compose(sample) else { slots.signal(); return }
            lastPicture = Date()
            Task { [slots] in
                defer { slots.signal() }
                for stream in streams { await stream.append(frame) }
            }
        } else {
            let count = AVAudioFrameCount(sample.numSamples)
            guard let desc = sample.formatDescription, let fmt = AVAudioFormat(cmAudioFormatDescription: desc) as AVAudioFormat?,
                  let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: count)
                else { slots.signal(); return }
            pcm.frameLength = count
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(count),
                into: pcm.mutableAudioBufferList) == noErr else { slots.signal(); return }
            let pts = sample.presentationTimeStamp
            let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: pts.seconds),
                sampleTime: CMTimeConvertScale(pts, timescale: Int32(fmt.sampleRate), method: .default).value, atRate: fmt.sampleRate)
            lastSound = Date()
            Task { [slots] in
                defer { slots.signal() }
                for stream in streams { await stream.append(pcm, when: time) }
            }
        }
    }
}

@MainActor
final class LiveGame: ObservableObject {
    @Published var selected = Set<StreamDestination>() {
        didSet {
            if selected.isEmpty { oneTap = false }
            UserDefaults.standard.set(selected.map(\.rawValue), forKey: "game.destinations")
        }
    }
    @Published var oneTap = false {
        didSet { UserDefaults.standard.set(oneTap, forKey: "game.armed") }
    }
    @Published private(set) var combined = false
    @Published private(set) var saving = false
    @Published private(set) var local = ""
    private weak var gameDock: DockController?
    init() {
        let names = UserDefaults.standard.stringArray(forKey: "game.destinations") ?? []
        selected = Set(names.compactMap { StreamDestination(rawValue: $0) })
        oneTap = !selected.isEmpty && UserDefaults.standard.bool(forKey: "game.armed")
    }
    var channels: String {
        StreamDestination.allCases.filter { selected.contains($0) }.map(\.rawValue).joined(separator: " + ")
    }
    var recordTitle: String {
        if combined { return "Stop all" }
        if saving { return "Saving…" }
        if !oneTap { return "Record" }
        return "Record + " + StreamDestination.allCases.filter { selected.contains($0) }.map { $0 == .twitch ? "TW" : "YT" }.joined(separator: "+")
    }
    @Published private(set) var state = [StreamDestination: String]()
    @Published private(set) var active = false
    @Published var issue: String?
    private var feed: HockeyFeed?
    private var jobs: [Task<Void, Never>] = []
    private var generation = UUID()
    private weak var camera: CameraController?
    var summary: String {
        let remote: String = StreamDestination.allCases.compactMap { service in
            state[service].map { "\(service == .twitch ? "TW" : "YT") \($0)" }
        }.joined(separator: " · ")
        return combined ? local + " • " + remote : remote
    }

    func draw(_ b: ScoreboardController) {
        guard let feed else { return }
        guard b.showScoreboard else { feed.overlay(nil); return }
        let renderer = ImageRenderer(content:
            HStack(spacing: 6) {
                TeamScoreBox(team: b.home, score: b.homeScore, homeTeam: true, showLogo: b.showLogos)
                VStack {
                    if b.showClock { Text(b.clockText).monospacedDigit() }
                    Text("P \(b.period)").font(.caption.bold())
                }.foregroundStyle(.white).padding(6).background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 7))
                TeamScoreBox(team: b.away, score: b.awayScore, homeTeam: false, showLogo: b.showLogos)
            }.opacity(b.opacity).frame(width: 640, height: 70)
        )
        renderer.scale = 2
        feed.overlay(renderer.cgImage)
    }

    func start(_ camera: CameraController, board: ScoreboardController, dock: DockController? = nil) {
        guard !saving, !active, !selected.isEmpty else { return }
        guard camera.audioEnabled, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            issue = "Enable Record audio in Settings and allow microphone access first."
            return
        }
        guard selected.allSatisfy({ (try? $0.hasKey()) == true }) else {
            issue = "Save a key for every selected destination first."
            return
        }
        if dock != nil && camera.position != .back {
            issue = "Switch to the rear camera for Record + Live."
            return
        }
        let source = HockeyFeed()
        let token = UUID()
        generation = token
        combined = dock != nil
        gameDock = dock
        if dock != nil {
            local = "Starting"
            let movie = GameMovie()
            source.movie = movie
            movie.progress = { [weak self] seconds, size in
                guard let self, self.generation == token else { return }
                self.local = String(format: "REC %@ %02d:%02d", size, seconds / 60, seconds % 60)
            }
            movie.failure = { [weak self] in
                guard let self, self.generation == token else { return }
                self.stop()
                self.issue = "Local recording failed. Check free storage and try 1080p."
            }
        }
        self.camera = camera
        self.feed = source
        active = true
        issue = nil
        state = Dictionary(uniqueKeysWithValues: selected.map { ($0, "Starting") })
        draw(board)
        jobs.append(Task {
            let ok = await camera.installLive(source)
            guard token == generation else { return }
            guard ok else {
                stop()
                issue = "Start in landscape with the camera ready and microphone enabled. Check microphone access or try 1080p for Record + Live."
                return
            }
            if let dock {
                for _ in 0..<60 {
                    guard token == generation else { return }
                    if local.hasPrefix("REC") { break }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                guard token == generation else { return }
                guard local.hasPrefix("REC") else {
                    stop()
                    issue = "No video arrived. Try 1080p in landscape."
                    return
                }
                if dock.isConnected {
                    jobs.append(Task { guard self.generation == token else { return }; await dock.follow(camera) })
                } else {
                    issue = "Recording started without tracking. Connect MOGO and choose Follow to add tracking."
                }
            }
            for service in selected {
                jobs.append(Task { await self.send(service, feed: source, token: token) })
            }
        })
    }

    private func send(_ service: StreamDestination, feed: HockeyFeed, token: UUID) async {
        guard generation == token else { return }
        let connection = RTMPConnection()
        let stream = RTMPStream(connection: connection)
        state[service] = "Connecting"
        do {
            guard let key = String(data: try service.readKey(), encoding: .utf8), !key.isEmpty else {
                throw StreamDestination.KeyError.invalid
            }
            var video = VideoCodecSettings(expectedFrameRate: 30)
            video.videoSize = CGSize(width: 1280, height: 720)
            video.bitRate = 3_500_000
            video.maxKeyFrameIntervalDuration = 2
            video.allowFrameReordering = false
            try await stream.setVideoSettings(video)
            var audio = AudioCodecSettings()
            audio.bitRate = 96_000
            try await stream.setAudioSettings(audio)
            try Task.checkCancellation()
            _ = try await connection.connect(service.server)
            try Task.checkCancellation()
            _ = try await stream.publish(key)
            try Task.checkCancellation()
            feed.route(service, stream)
            state[service] = "Sending"
            var stalled = 0
            while !Task.isCancelled {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                guard await connection.connected, await stream.readyState == .publishing else { break }
                let frames = await stream.currentFPS
                let healthy = await feed.healthy()
                guard token == generation else { break }
                if healthy && frames > 0 {
                    stalled = 0
                    state[service] = "LIVE"
                } else {
                    stalled += 1
                    if stalled >= 5 { break }
                }
            }
        } catch { /* Never expose server replies, URLs or keys in the UI. */ }
        feed.route(service, nil)
        if token == generation {
            state[service] = "Failed"
            if state.values.allSatisfy({ $0 == "Failed" }) {
                if combined {
                    issue = "Streaming failed. Local recording continues. Check your channel and upload connection."
                    return
                }
                stop()
                issue = "Broadcast stopped. Check your keys, channel permissions, microphone and upload connection."
            }
        }
        Task.detached {
            _ = try? await stream.close()
            try? await connection.close()
        }
    }

    func stop(background: Bool = false) {
        guard active else { return }
        generation = UUID()
        jobs.forEach { $0.cancel() }
        jobs.removeAll()
        if let feed {
            for service in StreamDestination.allCases { feed.route(service, nil) }
            if let movie = feed.movie, let camera {
                saving = true
                let taskID = UIApplication.shared.beginBackgroundTask(expirationHandler: nil)
                feed.work.async { [self] in
                    movie.finish { [self] url, audio in
                        saving = false
                        if let url {
                            camera.lastRecording = url
                            if !audio { issue = "Saved video without audio. Check microphone access." }
                        } else if issue == nil { issue = "Movie could not be saved. Check storage." }
                        if taskID != .invalid { UIApplication.shared.endBackgroundTask(taskID) }
                    }
                }
            }
            if let dock = gameDock { Task { await dock.halt() } }
            gameDock = nil
            combined = false
            camera?.restoreMovie(feed, background: background)
        }
        feed = nil
        active = false
        state = [:]
    }
}

import Vision

final class PlayerScout: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let worker = DispatchQueue(label: "rink.vision", qos: .userInitiated)
    private let samples = DispatchQueue(label: "rink.samples")
    private var direction = AVCaptureVideoOrientation.portrait
    private var busy = false
    private var last = 0.0
    typealias Handler = @MainActor @Sendable (CGPoint?, Int) -> Void
    private var target: Handler?
    var enabled: Bool { lock.withLock { target != nil } }
    func listen(_ action: Handler?) { lock.withLock { target = action } }
    func orient(_ next: AVCaptureVideoOrientation) { lock.withLock { direction = next } }

    func attach(_ output: AVCaptureVideoDataOutput, to session: AVCaptureSession) {
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: samples)
        session.addOutput(output)
        if let link = output.connection(with: .video), link.isVideoOrientationSupported {
            link.videoOrientation = .landscapeRight
        }
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        submit(sampleBuffer, rotated: false)
    }
    func submit(_ sample: CMSampleBuffer, rotated: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard let action = target, !busy, now - last >= 0.15,
              let pixel = CMSampleBufferGetImageBuffer(sample) else { lock.unlock(); return }
        busy = true
        last = now
        let pose = direction
        lock.unlock()
        worker.async { [self] in
            defer { lock.withLock { busy = false } }
            guard pose == .landscapeRight || pose == .landscapeLeft else {
                Task { @MainActor in action(nil, -1) }
                return
            }
            let request = VNDetectHumanRectanglesRequest()
            request.upperBodyOnly = false
            let handler = VNImageRequestHandler(cvPixelBuffer: pixel, orientation: rotated || pose == .landscapeRight ? .up : .down, options: [:])
            do { try handler.perform([request]) }
            catch { Task { @MainActor in action(nil, -2) }; return }
            guard ProcessInfo.processInfo.systemUptime - now < 0.55 else { return }
            var boxes: [CGRect] = []
            for detection in request.results ?? [] {
                guard detection.confidence >= 0.45 else { continue }
                let rect: CGRect = detection.boundingBox
                guard rect.height > 0.045, rect.height < 0.82 else { continue }
                guard rect.midY > 0.10, rect.midY < 0.88 else { continue }
                boxes.append(rect)
            }
            var bestCount = 0
            var bestPoint: CGPoint?
            for anchor in boxes {
                var sumX: CGFloat = 0
                var sumY: CGFloat = 0
                var count = 0
                for box in boxes {
                    guard abs(box.midX - anchor.midX) < 0.24 else { continue }
                    guard abs(box.midY - anchor.midY) < 0.22 else { continue }
                    sumX += box.midX
                    sumY += box.midY
                    count += 1
                }
                if count > bestCount {
                    bestCount = count
                    bestPoint = CGPoint(x: sumX / CGFloat(count), y: sumY / CGFloat(count))
                }
            }
            Task { @MainActor [bestPoint, bestCount] in action(bestPoint, bestCount) }
        }
    }
}

// Called only on HockeyFeed.work. Local frames never wait for the network.
final class GameMovie: @unchecked Sendable {
    private var writer: AVAssetWriter?
    private var picture: AVAssetWriterInput?
    private var sound: AVAssetWriterInput?
    private var first: CMTime?
    private var ended = false
    private var lastSecond = -1
    private var hasAudio = false
    var progress: (@MainActor @Sendable (Int, String) -> Void)?
    var failure: (@MainActor @Sendable () -> Void)?

    private func fail() {
        guard !ended else { return }
        ended = true
        Task { @MainActor in self.failure?() }
    }

    func push(_ sample: CMSampleBuffer, video: Bool) {
        guard !ended else { return }
        let pts = sample.presentationTimeStamp
        if video && writer == nil {
            guard let image = sample.imageBuffer else { return }
            let width = CVPixelBufferGetWidth(image)
            let height = CVPixelBufferGetHeight(image)
            do {
                let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("Hockey_\(UUID().uuidString).mov")
                let file = try AVAssetWriter(outputURL: url, fileType: .mov)
                file.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
                let v = AVAssetWriterInput(mediaType: .video, outputSettings: [
                    AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
                    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: width >= 3840 ? 32000000 : 9000000]
                ])
                let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000,
                    AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96000
                ])
                v.expectsMediaDataInRealTime = true
                a.expectsMediaDataInRealTime = true
                guard file.canAdd(v) else { fail(); return }
                file.add(v)
                guard file.canAdd(a) else { fail(); return }
                file.add(a)
                guard file.startWriting() else { fail(); return }
                file.startSession(atSourceTime: pts)
                writer = file
                first = pts
                picture = v
                sound = a
            } catch { fail(); return }
        }
        guard let writer, let first, pts >= first, let input = (video ? picture : sound) else { return }
        guard writer.status == .writing else { fail(); return }
        guard input.isReadyForMoreMediaData else { return }
        guard input.append(sample) else { fail(); return }
        if !video { hasAudio = true; return }
        let second = Int(CMTimeSubtract(pts, first).seconds)
        if second != lastSecond, let image = sample.imageBuffer {
            lastSecond = second
            let size = CVPixelBufferGetHeight(image)
            let label = size == 2160 ? "4K" : "\(size)p"
            Task { @MainActor in self.progress?(second, label) }
        }
    }
    func finish(_ done: @escaping @MainActor @Sendable (URL?, Bool) -> Void) {
        ended = true
        guard let writer, writer.status == .writing, lastSecond >= 0 else {
            Task { @MainActor in done(nil, false) }
            return
        }
        picture?.markAsFinished()
        sound?.markAsFinished()
        let audio = hasAudio
        writer.finishWriting {
            let url = writer.status == .completed ? writer.outputURL : nil
            Task { @MainActor in done(url, audio) }
        }
    }
}
