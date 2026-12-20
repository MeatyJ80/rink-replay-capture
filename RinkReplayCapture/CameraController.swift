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

    func prepareScout(repair: Bool = false) async -> Bool {
        let session = session, out = scoutOutput, scout = scout
        guard !configuring, !isFinalizing else { return false }
        let recording = isRecording
        return await withCheckedContinuation { reply in
            queue.async {
                if repair && !recording && session.outputs.contains(where: { $0 === out }) {
                    scout.rebind(out)
                }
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

    var isWide: Bool { videoDirection == .landscapeLeft || videoDirection == .landscapeRight }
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
                    self.scout.ice.lens(device)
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

    @Published private(set) var alertProtection = false

    func protectAudio() {
        let audio = AVAudioSession.sharedInstance()
        do {
            try audio.setPrefersNoInterruptionsFromSystemAlerts(true)
            alertProtection = audio.prefersNoInterruptionsFromSystemAlerts
        } catch {
            alertProtection = false
        }
    }

    func resumeCapture() {
        let session = self.session
        queue.async {
            if !session.isInterrupted && !session.isRunning && !session.inputs.isEmpty {
                session.startRunning()
            }
        }
    }

    func start() async {
        guard !isRecording, !isFinalizing else { return }

        guard await AVCaptureDevice.requestAccess(for: .video) else {
            status = "Camera permission denied"
            return
        }

        if audioEnabled {
            audioEnabled = await AVCaptureDevice.requestAccess(for: .audio)
        }

        protectAudio()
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
                self.protectAudio()
                self.configuring = false
                self.position = device.position
                self.lensName = device.position == .back ? "Rear" : "Front"
                self.scout.ice.lens(device)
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
        guard !scout.ice.areaRequired else { return }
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
        protectAudio()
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
        let width = (feed.area != nil || feed.movie == nil) ? feed.mode.width : max(feed.mode.width, resolution == "4K" ? 3840 : resolution == "1080p" ? 1920 : 1280)
        let fps = feed.mode.fps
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
                            f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(fps) && $0.maxFrameRate >= Double(fps) }
                    }) else { cont.resume(returning: false); return }
                if session.outputs.contains(where: { $0 === analysis }) { session.removeOutput(analysis) }
                if session.outputs.contains(where: { $0 === movie }) { session.removeOutput(movie) }
                do {
                    try device.lockForConfiguration()
                    device.activeFormat = format
                    device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: Int32(fps))
                    device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: Int32(fps))
                    device.unlockForConfiguration()
                    feed.scout?.ice.lens(device)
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
        protectAudio()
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
    var mode = BroadcastMode.standard
    private var reduced = Set<StreamDestination>()
    private var lastLowPTS = -1.0
    var area: IceMap?
    private var polygon: [CGPoint] = []
    var movie: GameMovie?
    var scout: PlayerScout?
    let video = AVCaptureVideoDataOutput()
    let audio = AVCaptureAudioDataOutput()
    let work = DispatchQueue(label: "hockey.media", qos: .userInitiated)
    private var targets = [StreamDestination: RTMPStream]()
    private var graphic: CGImage?
    // Independent, bounded queues keep a blocked destination from starving the other.
    private var videoSlots = [StreamDestination: DispatchSemaphore]()
    private var audioSlots = [StreamDestination: DispatchSemaphore]()
    private let ci = CIContext(options: [.cacheIntermediates: false])
    private var pools: [Int: CVPixelBufferPool] = [:]
    private var lastSound = [StreamDestination: Date]()
    private var skips = [StreamDestination: Int]()
    private var blocked = false
    var areaChange: (@MainActor @Sendable (Bool) -> Void)?
    private var lastPicture = [StreamDestination: Date]()

    func health(_ service: StreamDestination) async -> (video: Bool, audio: Bool, drops: Int) {
        await withCheckedContinuation { c in
            work.async { c.resume(returning: (Date().timeIntervalSince(self.lastPicture[service] ?? .distantPast) < 4, Date().timeIntervalSince(self.lastSound[service] ?? .distantPast) < 4, self.skips[service] ?? 0)) }
        }
    }

    func lower(_ service: StreamDestination) {
        work.async { self.reduced.insert(service) }
    }
    func route(_ service: StreamDestination, _ stream: RTMPStream?) {
        work.async {
            self.lastPicture[service] = nil
            self.lastSound[service] = nil
            self.targets[service] = stream
            self.videoSlots[service] = stream == nil ? nil : DispatchSemaphore(value: 3)
            self.audioSlots[service] = stream == nil ? nil : DispatchSemaphore(value: 4)
        }
    }

    func overlay(_ image: CGImage?) {
        work.async { self.graphic = image }
    }

    // Coordinates are normalized from bottom left. Intersect four half-planes
    // with the frame before rasterizing, including when corners are offscreen.
    private func masked(_ image: CIImage, width: Int, height: Int) -> CIImage {
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let black = CIImage(color: CIColor.black).cropped(to: bounds)
        guard polygon.count >= 3,
              let context = CGContext(data: nil, width: 960, height: 540, bitsPerComponent: 8,
                bytesPerRow: 960, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return black }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 960, height: 540))
        context.setFillColor(gray: 1, alpha: 1)
        context.setShouldAntialias(false)
        context.addLines(between: polygon.map { CGPoint(x: $0.x*960, y: $0.y*540) })
        context.closePath()
        context.fillPath()
        guard let mask = context.makeImage() else { return black }
        let scaled = CIImage(cgImage: mask).transformed(by: CGAffineTransform(scaleX: CGFloat(width)/960, y: CGFloat(height)/540))
        return image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: black, kCIInputMaskImageKey: scaled
        ]).cropped(to: bounds)
    }
    private func compose(_ sample: CMSampleBuffer, width: Int, local: Bool = false) -> CMSampleBuffer? {
        guard let source = sample.imageBuffer else { return nil }
        let height = width * 9 / 16
        var pool = pools[width]
        if pool == nil {
            let props: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ]
            CVPixelBufferPoolCreate(nil, nil, props as CFDictionary, &pool)
            pools[width] = pool
        }
        var dest: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool,
            [kCVPixelBufferPoolAllocationThresholdKey as String: 12] as CFDictionary, &dest) == 0,
            let dest else { return nil }
        let scale = CGFloat(width) / CGFloat(CVPixelBufferGetWidth(source))
        var image = CIImage(cvPixelBuffer: source).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        if area != nil { image = masked(image, width: width, height: height) }
        if !local, let graphic {
            let factor = CGFloat(width) / CGFloat(graphic.width)
            let layer = CIImage(cgImage: graphic).transformed(by: CGAffineTransform(scaleX: factor, y: factor))
                .transformed(by: CGAffineTransform(translationX: 0, y: CGFloat(height) - factor * CGFloat(graphic.height)))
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
        var clean: CMSampleBuffer?
        if output === video, let area {
            polygon = area.visibleArea()
            let unavailable = polygon.count < 3
            if blocked != unavailable {
                blocked = unavailable
                if let change = areaChange { Task { @MainActor in change(unavailable) } }
            }
            if let movie, !movie.ended, let maskedFrame = compose(sample, width: mode.width, local: true) {
                clean = maskedFrame
                movie.push(maskedFrame, video: true)
            }
        } else {
            movie?.push(sample, video: output === video)
        }
        if output === video { scout?.submit(sample, rotated: true) }
        guard !targets.isEmpty else { return }
        if output === video {
            let pts = sample.presentationTimeStamp.seconds
            let takeLow = pts < lastLowPTS || pts - lastLowPTS >= 0.032
            var normal: CMSampleBuffer? = graphic == nil ? clean : nil
            var small: CMSampleBuffer?
            for (service, stream) in targets {
                let low = reduced.contains(service)
                if low && !takeLow { continue }
                guard let gate = videoSlots[service], gate.wait(timeout: .now()) == .success else { skips[service, default: 0] += 1; continue }
                if low {
                    if small == nil { small = compose(sample, width: 1280) }
                } else if normal == nil { normal = compose(sample, width: mode.width) }
                guard let frame = low ? small : normal else { gate.signal(); skips[service, default: 0] += 1; continue }
                lastPicture[service] = Date()
                Task {
                    defer { gate.signal() }
                    await stream.append(frame)
                }
            }
            if small != nil { lastLowPTS = pts }
        } else {
            guard sample.numSamples > 0, sample.numSamples <= 1_000_000, sample.presentationTimeStamp.isNumeric else { return }
            let count = AVAudioFrameCount(sample.numSamples)
            guard let desc = sample.formatDescription, let fmt = AVAudioFormat(cmAudioFormatDescription: desc) as AVAudioFormat?,
                  let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: count)
                else { return }
            pcm.frameLength = count
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(count),
                into: pcm.mutableAudioBufferList) == noErr else { return }
            let pts = sample.presentationTimeStamp
            let time = AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: pts.seconds),
                sampleTime: CMTimeConvertScale(pts, timescale: Int32(fmt.sampleRate), method: .default).value, atRate: fmt.sampleRate)
            for (service, stream) in targets {
                guard let gate = audioSlots[service], gate.wait(timeout: .now()) == .success else { continue }
                lastSound[service] = Date()
                Task {
                    defer { gate.signal() }
                    await stream.append(pcm, when: time)
                }
            }
        }
    }
}

@MainActor
final class LiveGame: ObservableObject {
    @Published var mode = BroadcastMode(rawValue: UserDefaults.standard.string(forKey: "stream.mode") ?? "") ?? .standard {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "stream.mode") }
    }
    private var reduced = Set<StreamDestination>()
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
    @Published private(set) var areaBlocked = false
    var summary: String {
        let remote: String = StreamDestination.allCases.compactMap { service in
            state[service].map { "\(service == .twitch ? "TW" : "YT") \($0)" }
        }.joined(separator: " · ")
        let line = combined ? (remote.isEmpty ? local : local + " • " + remote) : remote
        return areaBlocked ? "Rink lost • video masked • " + line : line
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

    func start(_ camera: CameraController, board: ScoreboardController, dock: DockController? = nil, localOnly: Bool = false) {
        let destinations: Set<StreamDestination> = localOnly ? [] : selected
        guard !saving, !active, !destinations.isEmpty || (localOnly && dock != nil) else { return }
        let area = camera.scout.ice
        if area.areaRequired && (camera.position != .back || !camera.isWide || area.visibleArea().count < 3) {
            issue = "Recording area unavailable. Face the rink in landscape, redraw the area or turn it off in Gimbal."
            return
        }
        guard camera.audioEnabled, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            issue = "Enable Record audio in Settings and allow microphone access first."
            return
        }
        let ready = destinations.filter { (try? $0.hasKey()) == true }
        guard ready.count == destinations.count else {
            issue = "Save a key for every selected destination first."
            return
        }
        if dock != nil && camera.position != .back {
            issue = "Switch to the rear camera for Record + Live."
            return
        }
        let source = HockeyFeed()
        source.mode = mode
        if area.areaRequired { source.area = area }
        reduced.removeAll()
        economy.removeAll()
        let token = UUID()
        generation = token
        areaBlocked = false
        source.areaChange = { [weak self] blocked in
            guard let self, self.generation == token else { return }
            self.areaBlocked = blocked
        }
        combined = dock != nil
        gameDock = dock
        if dock != nil {
            local = "Starting"
            let movie = GameMovie()
            source.movie = movie
            movie.progress = { [weak self] seconds, size in
                guard let self, self.generation == token, self.local != "Local failed" else { return }
                self.local = String(format: "REC %@ %02d:%02d", size, seconds / 60, seconds % 60)
            }
            movie.failure = { [weak self] in
                guard let self, self.generation == token else { return }
                self.local = "Local failed"
                if ready.contains(where: { self.state[$0] != "Failed" && self.state[$0] != "No key" }) { return }
                self.stop()
                self.issue = "Local recording failed. Check free storage and try 1080p."
            }
        }
        self.camera = camera
        self.feed = source
        active = true
        issue = nil
        state = Dictionary(uniqueKeysWithValues: destinations.map { ($0, "Starting") })
        draw(board)
        jobs.append(Task {
            guard token == generation, !Task.isCancelled else { return }
            let ok = await camera.installLive(source)
            guard token == generation else { return }
            guard ok else {
                stop()
                issue = "Start in landscape with the camera ready and microphone enabled. Check microphone access and try a lower resolution or 30 fps."
                return
            }
            if let dock {
                for _ in 0..<60 {
                    guard token == generation else { return }
                    if local.hasPrefix("REC") || local == "Local failed" { break }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                guard token == generation else { return }
                guard local.hasPrefix("REC") || local == "Local failed" else {
                    stop()
                    issue = "No video arrived. Try 1080p in landscape."
                    return
                }
                if dock.isConnected {
                    if dock.armNext && !dock.follows {
                        jobs.append(Task {
                            guard self.generation == token, dock.armNext else { return }
                            await dock.follow(camera)
                        })
                    }
                } else if !localOnly {
                    issue = "Recording started without tracking. Connect MOGO and choose Follow to add tracking."
                }
            }
            for service in destinations where !ready.contains(service) { state[service] = "No key" }
            for service in ready {
                jobs.append(Task { await self.send(service, feed: source, token: token) })
            }
        })
    }

    private var economy = Set<StreamDestination>()
    private func send(_ service: StreamDestination, feed: HockeyFeed, token: UUID) async {
        var retry = 0
        let delays = [2, 4, 8, 15, 30, 30, 30, 30]
        while generation == token && !Task.isCancelled {
            let healthy = await attempt(service, feed: feed, token: token)
            guard generation == token, !Task.isCancelled else { return }
            if healthy { retry = 0 }
            if state[service]?.hasPrefix("Switching") == true { try? await Task.sleep(for: .seconds(1)); continue }
            if retry >= delays.count {
                guard combined && local.hasPrefix("REC") else { break }
                state[service] = "Offline • retry in 60s"
                do { try await Task.sleep(for:.seconds(60)) } catch { return }
                continue
            }
            let delay = delays[retry]
            retry += 1
            state[service] = "Retry \(retry)/\(delays.count)"
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        }
        guard generation == token, !Task.isCancelled else { return }
        state[service] = "Failed"
        if state.values.allSatisfy({ $0 == "Failed" || $0 == "No key" }) {
            if combined && local != "Local failed" {
                issue = "Streams offline after retries. Local recording continues."
            } else {
                stop()
                issue = "Streaming stopped after retries. Check your connection and channel settings."
            }
        }
    }

    private func attempt(_ service: StreamDestination, feed: HockeyFeed, token: UUID) async -> Bool {
        var goodChecks = 0
        let connection = RTMPConnection()
        let stream = RTMPStream(connection: connection)
        state[service] = "Connecting"
        do {
            guard let key = String(data: try service.readKey(), encoding: .utf8), !key.isEmpty else {
                throw StreamDestination.KeyError.invalid
            }
            let profile = reduced.contains(service) ? BroadcastMode.standard : feed.mode
            var video = VideoCodecSettings(expectedFrameRate: Double(profile.fps))
            video.videoSize = CGSize(width: profile.width, height: profile.width * 9 / 16)
            video.bitRate = economy.contains(service) ? 2100000 : profile.rate(service)
            let monitor = UploadWatch(limit: video.bitRate)
            await stream.setBitRateStrategy(monitor)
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
            var priorDrops = 0
            var stalled = 0
            while !Task.isCancelled {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                guard await connection.connected, await stream.readyState == .publishing else { break }
                let frames = await stream.currentFPS
                let media = await feed.health(service)
                guard token == generation else { break }
                let slow = await monitor.congested || media.drops - priorDrops > 12
                priorDrops = media.drops
                guard generation == token, !Task.isCancelled else { break }
                if profile == .standard && slow && !economy.contains(service) {
                    economy.insert(service)
                    state[service] = "Switching to low bitrate"
                    break
                }
                if profile != .standard {
                    if slow || ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                        guard generation == token, !Task.isCancelled else { break }
                        reduced.insert(service)
                        feed.lower(service)
                        state[service] = "Switching to 720p"
                        break
                    }
                }
                if media.video && frames > 0 {
                    goodChecks += 1
                    stalled = 0
                    state[service] = media.audio ? "LIVE " + profile.rawValue + (economy.contains(service) ? " • 2.1 Mbps" : "") : "Video • No mic"
                    if media.drops > 0 { state[service, default: ""] += " • " + String(media.drops) + " skipped" }
                } else {
                    stalled += 1
                    state[service] = "Video stalled"
                    if stalled >= 3 {
                        if profile != .standard {
                            reduced.insert(service)
                            feed.lower(service)
                            state[service] = "Switching to 720p"
                        }
                        break
                    }
                }
            }
        } catch { /* Never expose server replies, URLs or keys in the UI. */ }
        feed.route(service, nil)
        Task.detached {
            _ = try? await stream.close()
            try? await connection.close()
        }
        return goodChecks >= 10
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
import CoreML

final class PlayerScout: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let worker = DispatchQueue(label: "rink.vision", qos: .userInitiated)
    private let samples = DispatchQueue(label: "rink.samples")
    private var direction = AVCaptureVideoOrientation.portrait
    private var busy = false
    private var last = 0.0
    let history = PlayHistory()
    let relay = PreviewRelay()
    let ice = IceMap()
    private let cue = PuckCue()
    // Optional Vision object detector. Only explicit skater labels can drive Follow.
    private lazy var hockeyRequest: VNCoreMLRequest? = {
        guard let file = Bundle.main.url(forResource:"HockeyDetector",withExtension:"mlmodelc"),
              let model = try? MLModel(contentsOf:file),
              let vision = try? VNCoreMLModel(for:model) else { return nil }
        let request = VNCoreMLRequest(model:vision)
        request.imageCropAndScaleOption = .scaleFit
        return request
    }()
    private var suggestion: (@MainActor @Sendable ([CGPoint]) -> Void)?
    func suggest(_ completion: @escaping @MainActor @Sendable ([CGPoint]) -> Void) {
        lock.withLock { suggestion = completion }
    }
    // Conservative draft for a wide, stationary camera. Never moves the dock.
    private func outline(_ pixel: CVPixelBuffer, flip: Bool) -> [CGPoint] {
        let format = CVPixelBufferGetPixelFormatType(pixel)
        let planar = CVPixelBufferGetPlaneCount(pixel) == 2
        guard planar || format == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(pixel,.readOnly) == kCVReturnSuccess else { return [] }
        defer { CVPixelBufferUnlockBaseAddress(pixel,.readOnly) }
        guard let addr = planar ? CVPixelBufferGetBaseAddressOfPlane(pixel,0) : CVPixelBufferGetBaseAddress(pixel) else { return [] }
        let bytes = addr.assumingMemoryBound(to:UInt8.self)
        let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(pixel,0) : CVPixelBufferGetBytesPerRow(pixel)
        let w = CVPixelBufferGetWidth(pixel), h = CVPixelBufferGetHeight(pixel)
        var rows: [(y:Int,lo:Int,hi:Int)] = []
        for y in 0..<72 {
            var xs: [Int] = []
            let row = (flip ? 71-y : y)*h/72*stride
            for x in 0..<128 {
                let col = (flip ? 127-x : x)*w/128
                let luma = planar ? bytes[row+col] : bytes[row+col*4+1]
                if luma > 165 { xs.append(x) }
            }
            if xs.count > 52, xs[2] < 52, xs[xs.count-3] > 76 {
                rows.append((y,xs[2],xs[xs.count-3]))
            }
        }
        var run = [(y:Int,lo:Int,hi:Int)](), best = run
        for r in rows {
            if let last = run.last, r.y-last.y > 2 { run = [] }
            run.append(r)
            if run.count > best.count { best = run }
        }
        guard best.count >= 14, best.count < 65, best[0].y > 1,
              best[0].y < 49, best[best.count-1].y > 30 else { return [] }
        let far = best.prefix(5), near = best.suffix(5)
        func pin(_ x:Int,_ y:Int) -> CGPoint { CGPoint(x:Double(x)/128,y:1-Double(y)/72) }
        let top = best[0].y, bottom = best[best.count-1].y
        return [pin(far.map{$0.lo}.sorted()[2],top),pin(far.map{$0.hi}.sorted()[2],top),
                pin(near.map{$0.hi}.sorted()[2],bottom),pin(near.map{$0.lo}.sorted()[2],bottom)]
    }
    // Accessed only on the serial Vision worker. World rays remove camera pan.
    private var previousFeet: [Ray] = []
    private var previousTime = 0.0
    private var lastPlay: Ray?
    private var playTime = 0.0
    private var assist = false
    func enablePuck(_ enabled: Bool) { lock.withLock { assist = enabled } }
    typealias Handler = @MainActor @Sendable (CGPoint?, Int, String) -> Void
    private var target: Handler?
    var enabled: Bool { relay.enabled || lock.withLock { target != nil } }
    func listen(_ action: Handler?) {
        if action != nil { history.clear() }
        lock.withLock {
            worker.async { [self] in
                previousFeet = []
                lastPlay = nil
                cue.reset()
            }
            target = action
        }
    }
    func orient(_ next: AVCaptureVideoOrientation) { lock.withLock { direction = next } }

    func rebind(_ output: AVCaptureVideoDataOutput) {
        output.setSampleBufferDelegate(nil, queue: nil)
        output.setSampleBufferDelegate(self, queue: samples)
    }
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
        relay.push(sample, direction: lock.withLock { direction }, rotated: rotated)
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if let completion = suggestion, let pixel = sample.imageBuffer {
            suggestion = nil
            let flip = !rotated && direction == .landscapeLeft
            lock.unlock()
            worker.async { [self] in
                let result = outline(pixel,flip:flip)
                Task { @MainActor in completion(result) }
            }
            return
        }
        guard let action = target, !busy, now - last >= 0.15,
              let pixel = CMSampleBufferGetImageBuffer(sample) else { lock.unlock(); return }
        busy = true
        last = now
        let pose = direction
        let usePuck = assist
        lock.unlock()
        let rink = ice.view()
        let calibrated = ice.count == 7
        let zone = ice.trackingPlanes()
        let area = zone == nil ? nil : ice.visibleArea()
        worker.async { [self] in
            defer { lock.withLock { busy = false } }
            guard calibrated, rink != nil, zone?.count == 4 else {
                Task { @MainActor in action(nil, -3, "") }; return
            }
            guard pose == .landscapeRight || pose == .landscapeLeft else {
                Task { @MainActor in action(nil, -1, "") }
                return
            }
            let request = VNDetectHumanRectanglesRequest()
            request.upperBodyOnly = false
            let handler = VNImageRequestHandler(cvPixelBuffer: pixel, orientation: rotated || pose == .landscapeRight ? .up : .down, options: [:])
            var detections: [VNDetectedObjectObservation] = []
            var detectedPuck: CGPoint?
            do {
                if let hockey = hockeyRequest {
                    try handler.perform([hockey])
                    guard let objects = hockey.results as? [VNRecognizedObjectObservation] else {
                        Task { @MainActor in action(nil,-2,"") }; return
                    }
                    for object in objects {
                        guard let label = object.labels.first, label.confidence >= 0.65 else { continue }
                        switch label.identifier.lowercased() {
                        case "skater","player": detections.append(object)
                        case "puck" where label.confidence > 0.80:
                            detectedPuck = CGPoint(x: object.boundingBox.midX, y: object.boundingBox.midY)
                        default: continue
                        }
                    }
                } else {
                    try handler.perform([request])
                    detections = (request.results ?? []).map { $0 as VNDetectedObjectObservation }
                }
            }
            catch { Task { @MainActor in action(nil, -2, "") }; return }
            guard ProcessInfo.processInfo.systemUptime - now < 0.55 else { return }
            guard let surface = rink, surface.marks.count == 7 else {
                Task { @MainActor in action(nil, -3, "") }
                return
            }
            var feet: [CGPoint] = []
            for detection in detections {
                let rect = detection.boundingBox
                guard detection.confidence >= 0.55, rect.height > 0.045, rect.height < 0.68,
                      rect.minY > 0.015, rect.maxY < 0.995 else { continue }
                // Vision coordinates start at bottom left. Test both sides of the skate area.
                let foot = CGPoint(x: rect.midX, y: rect.minY)
                let dx = rect.width * 0.20
                guard surface.playable(CGPoint(x: foot.x - dx, y: foot.y)),
                      surface.playable(CGPoint(x: foot.x + dx, y: foot.y)) else { continue }
                guard let zone, zone.allSatisfy({ simd_dot($0, surface.ray(foot)) > 0 }) else { continue }
                feet.append(foot)
            }
            let rays = feet.map { surface.ray($0) }
            let dt = now - previousTime
            let old = previousFeet
            previousFeet = rays
            previousTime = now
            let moving = rays.indices.filter { i in
                guard dt > 0, dt < 0.55,
                      let distance = old.map({ simd_distance($0, rays[i]) }).min() else { return false }
                return distance > max(0.008, 0.038 * dt) && distance < min(0.15, dt * 0.85)
            }
            var drift = 0.0
            var agreement = 0.0
            var continuous = false
            var bestCount = 0
            var bestPoint: CGPoint?
            var bestScore = -Double.infinity
            for i in moving {
                let group = feet.indices.filter { j in
                    abs(feet[j].x - feet[i].x) < 0.24 && abs(feet[j].y - feet[i].y) < 0.22
                }
                guard group.count >= 2, group.contains(where: { $0 != i && moving.contains($0) }) || group.count >= 3 else { continue }
                let n = CGFloat(group.count)
                let aim = CGPoint(x: group.reduce(CGFloat.zero) { $0 + feet[$1].x } / n,
                                  y: group.reduce(CGFloat.zero) { $0 + feet[$1].y } / n)
                guard surface.playable(aim) else { continue }
                // Estimate horizontal flow after subtracting camera rotation.
                var flow: [Double] = []
                var used = Set<Int>()
                for j in group where moving.contains(j) {
                    guard let k = old.indices.min(by: { simd_distance(old[$0],rays[j]) < simd_distance(old[$1],rays[j]) }),
                          used.insert(k).inserted else { continue }
                    let depth = simd_dot(old[k],surface.forward)
                    guard depth > 0.2, surface.focal > 0 else { continue }
                    let x = 0.5 + simd_dot(old[k],surface.right)/(2*surface.focal*depth)
                    flow.append((Double(feet[j].x)-x)/dt)
                }
                guard flow.count >= 2 || (group.count >= 3 && flow.count == 1 && abs(flow[0]) > 0.075) else { continue }
                let mean = flow.reduce(0,+)/Double(flow.count)
                let aligned = Double(flow.filter { $0 * mean > 0 }.count)/Double(flow.count)
                var score = Double(min(group.count, 3)) + 0.65*aligned - abs(Double(aim.x) - 0.5)
                if let prior = lastPlay, now - playTime < 0.8 {
                    let gap = simd_distance(prior, surface.ray(aim))
                    guard gap < 0.24 else { continue }
                    score -= 6 * gap
                }
                if score > bestScore {
                    continuous = lastPlay != nil && now - playTime < 0.45
                    drift = mean
                    agreement = aligned
                    bestScore = score
                    bestCount = group.count
                    bestPoint = aim
                }
            }
            if let targetPoint = bestPoint {
                lastPlay = surface.ray(targetPoint)
                playTime = now
            }
            if let point = bestPoint, !surface.playable(point) { bestPoint = nil }
            var detail = ""
            if bestCount < 2 { bestPoint = nil }
            var puckPoint: CGPoint?
            if let group = bestPoint {
                if let rink { detail = rink.zone(group) }
                if usePuck, let p = detectedPuck, abs(p.x-group.x) < 0.25, abs(p.y-group.y) < 0.22 {
                    puckPoint = p
                    detail = "Puck • " + detail
                } else if usePuck, let puck = cue.detect(pixel, flip: !rotated && pose == .landscapeLeft, ice: rink, group: group) {
                    puckPoint = puck
                    detail = "Puck assist " + detail
                }
            } else { cue.reset() }
            func valid(_ p: CGPoint) -> Bool {
                guard surface.playable(p) else { return false }
                if let zone {
                    let r = surface.ray(p)
                    return zone.count == 4 && zone.allSatisfy { simd_dot($0,r) > 0 }
                }
                return true
            }
            if let p = puckPoint, !valid(p) { puckPoint = nil }
            var left = 0.0, right = 1.0
            if let p = bestPoint {
                let framed = surface.framed(p)
                if valid(framed) { bestPoint = framed }
                if let a = bestPoint {
                    left = Double(a.x)
                    right = left
                    for _ in 0..<10 {
                        if left >= 0.01 && valid(CGPoint(x:left-0.01,y:Double(a.y))) { left -= 0.01 }
                        if right <= 0.99 && valid(CGPoint(x:right+0.01,y:Double(a.y))) { right += 0.01 }
                    }
                    if !valid(a) { bestPoint = nil }
                }
            }
            let evidence = PlayEvidence(time:now, players:bestCount, group:bestPoint, puck:puckPoint,
                drift:drift, agreement:agreement, continuous:continuous, leftBound:left, rightBound:right)
            let result = evidence.estimate()
            bestPoint = result.point.flatMap { GameRules.validTarget($0) && valid($0) ? $0 : nil }
            detail = result.level + " • " + detail
            history.push(pixel, flip:!rotated && pose == .landscapeLeft, input:evidence, point:bestPoint, area:area)
            if !usePuck { cue.reset() }
            Task { @MainActor [bestPoint, bestCount, detail] in
                guard ProcessInfo.processInfo.systemUptime - now < 0.28 else { action(nil, 0, ""); return }
                action(bestPoint, bestCount, detail)
            }
        }
    }
}

// Called only on HockeyFeed.work. Local frames never wait for the network.
final class GameMovie: @unchecked Sendable {
    private var writer: AVAssetWriter?
    private var picture: AVAssetWriterInput?
    private var sound: AVAssetWriterInput?
    private var first: CMTime?
    fileprivate private(set) var ended = false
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
        guard pts.isNumeric, pts.seconds.isFinite else { return }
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
                    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: width >= 3840 ? 36000000 : 12000000]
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
        let elapsed = CMTimeSubtract(pts,first).seconds
        guard elapsed.isFinite, elapsed >= 0, elapsed < 864000 else { return }
        let second = Int(elapsed)
        if second != lastSecond, let image = sample.imageBuffer {
            lastSecond = second
            let size = CVPixelBufferGetHeight(image)
            let label = size == 2160 ? "4K" : "\(size)p"
            Task { @MainActor in self.progress?(second, label) }
        }
    }
    func finish(_ done: @escaping @MainActor @Sendable (URL?, Bool) -> Void) {
        guard !ended else {
            if writer?.status == .writing { writer?.cancelWriting() }
            Task { @MainActor in done(nil, false) }
            return
        }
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

import CoreMotion
import simd

private typealias Ray = SIMD3<Double>
private struct IceView {
    let forward: Ray
    let focal: Double
    let marks: [Ray]
    let right: Ray
    let rate: Double
    var up: Ray { simd_cross(right, forward) }
    func ray(_ point: CGPoint) -> Ray {
        let x = (Double(point.x) - 0.5) * 2 * focal
        let y = (Double(point.y) - 0.5) * 1.125 * focal
        return simd_normalize(forward + right * x + up * y)
    }
    func playable(_ point: CGPoint) -> Bool {
        guard marks.count == 7 else { return false }
        let p = ray(point)
        for i in 0..<4 {
            let edge = simd_cross(marks[i], marks[(i+1)%4])
            let center = simd_dot(edge, marks[4])
            // Exclude the outer strip near boards. Use a larger buffer facing the stands.
            let margin = i == 0 ? 0.16 : 0.08
            guard abs(center) > 0.00001, simd_dot(edge, p) / center > margin else { return false }
        }
        return true
    }
    func inside(_ p: Ray) -> Bool {
        guard marks.count == 7 else { return true }
        for i in 0..<4 {
            let edge = simd_normalize(simd_cross(marks[i], marks[(i + 1) % 4]))
            let sign = simd_dot(edge, marks[4]) > 0 ? 1.0 : -1.0
            let tolerance = min(0.002, abs(simd_dot(edge, marks[4])) * 0.025)
            if sign * simd_dot(edge, p) < -tolerance { return false }
        }
        return true
    }
    func framed(_ point: CGPoint) -> CGPoint {
        guard marks.count == 7, focal > 0 else { return point }
        let aim = ray(point)
        let anchors = marks.suffix(3)
        guard let near = anchors.max(by: { simd_dot($0, aim) < simd_dot($1, aim) }) else { return point }
        let depth = simd_dot(near, forward)
        guard depth > 0.5 else { return point }
        let x = 0.5 + simd_dot(near, right) / (2 * focal * depth)
        let delta = CGFloat(x) - point.x
        guard abs(delta) < 0.18 else { return point }
        return CGPoint(x: point.x + 0.15 * delta, y: point.y)
    }
    func zone(_ p: CGPoint) -> String {
        guard marks.count == 7 else { return "" }
        let r = ray(p)
        let scores = marks.suffix(3).map { simd_dot(r, $0) }
        if scores[1] > scores[0] && scores[1] > scores[2] { return "Left end" }
        return scores[2] > scores[0] ? "Right end" : "Center"
    }
}

final class IceMap: @unchecked Sendable {
    private let motion = CMMotionManager()
    private let lock = NSLock()
    private var marks: [Ray] = []
    private var backup: [Ray] = []
    private var region: [Ray] = []
    var areaRequired: Bool { UserDefaults.standard.bool(forKey: "rink.areaEnabled") }
    func disableArea() {
        lock.withLock { region = [] }
        UserDefaults.standard.set(false, forKey: "rink.areaEnabled")
        if count == 0 && !areaRequired { motion.stopDeviceMotionUpdates() }
    }
    private func planes(_ points: [Ray]) -> [Ray] {
        guard points.count == 4 else { return [] }
        let center = points.reduce(Ray.zero, +)
        guard simd_length(center) > 1 else { return [] }
        var result: [Ray] = []
        for i in 0..<4 {
            let cross = simd_cross(points[i],points[(i+1)%4])
            guard simd_length(cross) > 0.01 else { return [] }
            let normal = simd_normalize(cross) * (simd_dot(cross, center) > 0 ? 1.0 : -1.0)
            guard simd_dot(normal,points[(i+2)%4]) > 0.01,
                  simd_dot(normal,points[(i+3)%4]) > 0.01 else { return [] }
            result.append(normal)
        }
        return result
    }
    fileprivate func trackingPlanes() -> [Ray]? {
        areaRequired ? planes(lock.withLock { region }) : nil
    }
    func saveRink() -> String? {
        guard let v = view(), v.rate < 0.055, abs(v.right.z) < 0.25 else {
            return "Hold still in landscape and try again"
        }
        let edges = Array(v.marks.prefix(4))
        guard planes(edges).count == 4 else { return "Undo and mark corners clockwise from far left" }
        var candidate = v.marks
        if candidate.count == 4 {
            let center = simd_normalize(edges.reduce(Ray.zero, +))
            let left = simd_normalize(edges[0] + edges[3])
            let right = simd_normalize(edges[1] + edges[2])
            candidate += [center, left, right]
        }
        guard candidate.count == 7, limits(candidate, forward: candidate[4]) != nil else {
            return "Check left and right marks around center ice"
        }
        guard limits(candidate, forward: v.forward) != nil else { return "Aim back at center ice and retry" }
        lock.withLock {
            region = edges
            marks = candidate
            backup = []
        }
        UserDefaults.standard.set(true, forKey: "rink.areaEnabled")
        return nil
    }
    func visibleArea(draft: Bool = false) -> [CGPoint] {
        guard let v = view(), v.rate < 0.45, abs(v.right.z) < 0.35,
              let sample = motion.deviceMotion, abs(sample.timestamp - ProcessInfo.processInfo.systemUptime) < 0.16
        else { return [] }
        let edges = planes(draft ? Array(v.marks.prefix(4)) : lock.withLock { region })
        guard edges.count == 4 else { return [] }
        var poly = [CGPoint.zero, CGPoint(x:1,y:0), CGPoint(x:1,y:1), CGPoint(x:0,y:1)]
        for edge in edges {
            func side(_ p: CGPoint) -> Double {
                let x = (Double(p.x)-0.5)*2*v.focal
                let y = (Double(p.y)-0.5)*1.125*v.focal
                return simd_dot(edge, v.forward + v.right*x + v.up*y)
            }
            guard var prev = poly.last else { return [] }
            var next: [CGPoint] = []
            for point in poly {
                let a = side(prev), b = side(point)
                guard a.isFinite, b.isFinite else { return [] }
                if (a >= 0) != (b >= 0) {
                    let t = CGFloat(a / (a-b))
                    next.append(CGPoint(x:prev.x + t*(point.x-prev.x), y:prev.y + t*(point.y-prev.y)))
                }
                if b >= 0 { next.append(point) }
                prev = point
            }
            poly = next
        }
        return poly
    }
    private var focal = 0.65
    static let steps = ["Far left boards", "Far right boards", "Near right boards", "Near left boards", "Center ice", "Left goal", "Right goal"]
    func lens(_ device: AVCaptureDevice) {
        let f = tan(Double(device.activeFormat.videoFieldOfView) * .pi / 360) / Double(device.videoZoomFactor)
        lock.withLock { focal = f }
    }
    func clearTracking() {
        lock.withLock { marks.removeAll(); backup.removeAll() }
        if !areaRequired { motion.stopDeviceMotionUpdates() }
    }
    func reset() {
        lock.withLock { marks.removeAll(); backup.removeAll(); region.removeAll() }
        motion.stopDeviceMotionUpdates()
    }
    func begin() {
        lock.withLock { backup = marks; marks.removeAll() }
        activate()
    }
    func activate() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 30
        motion.startDeviceMotionUpdates(using: .xArbitraryZVertical)
    }
    var count: Int { lock.withLock { marks.count } }
    func applySuggestion(_ points:[CGPoint]) -> Bool {
        guard points.count == 4, let v = view(), v.rate < 0.04 else { return false }
        let rays = points.map { v.ray($0) }
        guard planes(rays).count == 4 else { return false }
        return lock.withLock {
            guard marks.isEmpty else { return false }
            marks = rays
            return true
        }
    }
    func undo() { lock.withLock { if !marks.isEmpty { marks.removeLast() } } }
    fileprivate func view() -> IceView? {
        guard let sample = motion.deviceMotion, abs(ProcessInfo.processInfo.systemUptime - sample.timestamp) < 0.6 else { return nil }
        let m = sample.attitude.rotationMatrix
        let f = Ray(-m.m31, -m.m32, -m.m33)
        guard abs(f.z) < 0.98 else { return nil }
        let axis = Ray(m.m21, m.m22, m.m23)
        let horizontal = simd_cross(f, Ray(0,0,1))
        let right = simd_dot(axis, horizontal) > 0 ? axis : -axis
        let spin = sample.rotationRate
        let rate = simd_length(Ray(spin.x, spin.y, spin.z))
        return lock.withLock { IceView(forward: f, focal: focal, marks: marks, right: right, rate: rate) }
    }
    // Signed azimuth around gravity, relative to the center mark. Positive is right.
    func panWindow() -> (angle: Double, left: Double, right: Double)? {
        guard trackingPlanes()?.count == 4,
              let v = view(), v.marks.count == 7, v.rate < 0.30,
              abs(v.right.z) < 0.25, abs(v.forward.z) < 0.85,
              let sample = motion.deviceMotion,
              abs(ProcessInfo.processInfo.systemUptime - sample.timestamp) < 0.16 else { return nil }
        return limits(v.marks, forward: v.forward)
    }
    private func limits(_ points: [Ray], forward: Ray) -> (angle: Double, left: Double, right: Double)? {
        guard points.count == 7 else { return nil }
        let center = points[4]
        func azimuth(_ r: Ray) -> Double {
            atan2(center.y*r.x - center.x*r.y, center.x*r.x + center.y*r.y)
        }
        let a = points.map(azimuth)
        let x = azimuth(forward)
        guard a[0] < 0, a[3] < 0, a[1] > 0, a[2] > 0,
              a.allSatisfy({ abs($0) < 1.56 }) else { return nil }
        let left = max(a[5], max(a[0], a[3])) + 0.055
        let right = min(a[6], min(a[1], a[2])) - 0.055
        guard left < -0.04, right > 0.04, x >= left, x <= right else { return nil }
        return (x, left, right)
    }
    func cancelSetup() {
        lock.withLock { marks = backup; backup.removeAll() }
        if count == 0 && !areaRequired { motion.stopDeviceMotionUpdates() }
    }

    func projected() -> [CGPoint?] {
        guard let v = view(), v.focal > 0 else { return [] }
        return v.marks.map { r -> CGPoint? in
            let depth = simd_dot(r, v.forward)
            guard depth > 0.05 else { return nil }
            let x = 0.5 + simd_dot(r, v.right) / (2.0 * v.focal * depth)
            let y = 0.5 - simd_dot(r, v.up) / (1.125 * v.focal * depth)
            return CGPoint(x: x, y: y)
        }
    }
    func box(_ a: CGPoint, _ b: CGPoint) -> String? {
        guard count <= 1 else { return "Undo to one corner before dragging" }
        let l = max(0,min(a.x,b.x)), r = min(1,max(a.x,b.x))
        let t = min(1,max(a.y,b.y)), bottom = max(0,min(a.y,b.y))
        guard r-l >= 0.18, t-bottom >= 0.08 else { return "Drag a bigger box across the rink" }
        guard let v = view(), v.rate < 0.10 else { return "Hold phone steady and drag again" }
        let corners = [CGPoint(x:l,y:t), CGPoint(x:r,y:t), CGPoint(x:r,y:bottom), CGPoint(x:l,y:bottom)]
        let rays = corners.map { v.ray($0) }
        guard planes(rays).count == 4 else { return "Widen the box" }
        lock.withLock { marks = rays }
        return nil
    }
    func mark(at point: CGPoint = CGPoint(x: 0.5, y: 0.5)) -> String? {
        guard (0...1).contains(point.x), (0...1).contains(point.y) else { return "Tap the next corner inside the live image" }
        guard let v = view() else { return "Hold steady • waiting for motion data" }
        guard v.rate < 0.10 else { return "Wait for gimbal to stop and tap again" }
        let r = v.ray(point)
        if v.marks.contains(where: { simd_dot(r, $0) > 0.99995 }) { return "Same spot. Tap the next corner on video." }
        if v.marks.count == 4 {
            for i in 0..<4 {
                let normal = simd_cross(v.marks[i], v.marks[(i+1)%4])
                let side = simd_dot(normal, r)
                if abs(side) < 0.00001 || side * simd_dot(normal, v.marks[(i+2)%4]) <= 0 || side * simd_dot(normal, v.marks[(i+3)%4]) <= 0 {
                    return "Check corners or tap center again"
                }
            }
        }
        if v.marks.count >= 5 {
            let check = IceView(forward: r, focal: v.focal, marks: Array(v.marks.prefix(5)) + [r,r], right: v.right, rate: v.rate)
            if !check.inside(r) { return "Tap inside the boards" }
        }
        if v.marks.count < 7 { lock.withLock { marks.append(r) } }
        return nil
    }
}

// Lightweight multi-frame cue, never drives the camera without skaters.
private final class PuckCue {
    private var prior: [CGPoint] = []
    private var candidate: CGPoint?
    private var velocity: CGPoint?
    private var time = 0.0
    func reset() { prior = []; candidate = nil; velocity = nil }
    func detect(_ pixel: CVPixelBuffer, flip: Bool, ice: IceView?, group: CGPoint) -> CGPoint? {
        if let ice, ice.rate > 0.09 { reset(); return nil }
        guard CVPixelBufferGetPlaneCount(pixel) == 2,
              CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixel, 0) else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let w = CVPixelBufferGetWidthOfPlane(pixel, 0)
        let h = CVPixelBufferGetHeightOfPlane(pixel, 0)
        let row = CVPixelBufferGetBytesPerRowOfPlane(pixel, 0)
        let step = max(1, w / 900)
        let dx = step * 5
        let dy = step * 4 * row
        var points: [CGPoint] = []
        let now = ProcessInfo.processInfo.systemUptime
        if now - time > 0.45 { reset() }
        time = now
        guard GameRules.validTarget(group) else { reset(); return nil }
        let gx = flip ? 1-group.x : group.x
        let gy = flip ? group.y : 1-group.y
        let left = max(dx,Int((gx-0.30)*CGFloat(w)))
        let right = min(w-dx,Int((gx+0.30)*CGFloat(w))+1)
        let top = max(dx,Int((gy-0.28)*CGFloat(h)))
        let bottom = min(h-dx,Int((gy+0.28)*CGFloat(h))+1)
        for y in stride(from: top, to: bottom, by: step) {
            for x in stride(from: left, to: right, by: step) {
                let k = y * row + x
                guard bytes[k] < 85, bytes[k-dx] > 155, bytes[k+dx] > 155,
                      bytes[k-dy] > 155, bytes[k+dy] > 155, bytes[k+1] < 115 else { continue }
                let u = CGFloat(x) / CGFloat(w), v = CGFloat(y) / CGFloat(h)
                let p = CGPoint(x: flip ? 1-u : u, y: flip ? v : 1-v)
                guard abs(p.x-group.x) < 0.30, abs(p.y-group.y) < 0.28 else { continue }
                if let ice, !ice.playable(p) { continue }
                if let last = points.last, hypot(p.x-last.x, p.y-last.y) < 0.009 { continue }
                points.append(p)
                if points.count == 60 { reset(); return nil }
            }
        }
        defer { prior = points }
        var best: CGPoint?
        var score: CGFloat = 1
        for p in points {
            let d = prior.map { hypot(p.x-$0.x, p.y-$0.y) }.min() ?? 1
            guard d > 0.004, d < 0.11 else { continue }
            let ref = candidate ?? group
            let distance = hypot(p.x-ref.x, p.y-ref.y)
            if distance < score { score = distance; best = p }
        }
        defer { candidate = best }
        guard let previous = candidate, let next = best, score < 0.11 else {
            velocity = nil
            return nil
        }
        let travelX = next.x - previous.x
        let travelY = next.y - previous.y
        defer { velocity = CGPoint(x: travelX, y: travelY) }
        guard let last = velocity else { return nil }
        let dot = travelX * last.x + travelY * last.y
        let magnitude = hypot(travelX,travelY) * hypot(last.x,last.y)
        guard dot > magnitude * 0.65, hypot(travelX-last.x,travelY-last.y) < 0.045 else { return nil }
        return next
    }
}

enum BroadcastMode: String, CaseIterable, Sendable {
    case standard = "720p30"
    case full = "1080p30"
    case sport = "1080p60"
    var width: Int { self == .standard ? 1280 : 1920 }
    var fps: Int { self == .sport ? 60 : 30 }
    func rate(_ dest: StreamDestination) -> Int {
        switch self {
        case .standard: return 3500000
        case .full: return dest == .twitch ? 4500000 : 7000000
        case .sport: return dest == .twitch ? 6000000 : 9500000
        }
    }
}

actor UploadWatch: StreamBitRateStrategy {
    let mamimumVideoBitRate: Int
    let mamimumAudioBitRate = 96000
    private var strikes = 0
    private(set) var congested = false
    init(limit: Int) { mamimumVideoBitRate = limit }
    func adjustBitrate(_ event: NetworkMonitorEvent, stream: some StreamConvertible) async {
        switch event {
        case .publishInsufficientBWOccured(_):
            strikes += 1
            if strikes >= 2 { congested = true }
        case .status: strikes = max(0, strikes - 1)
        default: break
        }
    }
}

// Replay uses the same estimator as live capture and has no DockKit dependency.
struct PlayEvidence: Codable, Sendable {
    let time: Double
    let players: Int
    let group: CGPoint?
    let puck: CGPoint?
    let drift: Double
    let agreement: Double
    let continuous: Bool
    let leftBound: Double
    let rightBound: Double
    func estimate() -> (point: CGPoint?, level: String) {
        guard var point = group, GameRules.validTarget(point), players >= 2, agreement.isFinite, drift.isFinite,
              leftBound.isFinite, rightBound.isFinite, leftBound >= 0, rightBound <= 1,
              leftBound <= rightBound else { return (nil, "Low") }
        let strong = continuous && agreement >= 0.66 && (players >= 3 || puck != nil)
        if let puck, GameRules.validTarget(puck) {
            point.x += max(-0.04, min(0.04, (puck.x-point.x)*0.20))
        }
        if continuous && agreement >= 0.60 {
            let lead = max(-0.045, min(0.045, drift * (strong ? 0.17 : 0.08)))
            point.x += CGFloat(lead)
        }
        point.x = min(CGFloat(rightBound), max(CGFloat(leftBound), point.x))
        return (point, strong ? "High" : "Medium")
    }
}

struct PlaySample: Codable, Sendable {
    let input: PlayEvidence
    let recorded: CGPoint?
    let jpeg: Data
}
final class PlayHistory: @unchecked Sendable {
    private let queue = DispatchQueue(label: "rink.replay", qos: .utility)
    private let gate = DispatchSemaphore(value: 1)
    private let context = CIContext(options: [.cacheIntermediates:false])
    private var samples: [PlaySample] = []
    static var folder: URL {
        FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
            .appendingPathComponent("PlayReview",isDirectory:true)
    }
    static func files() -> [URL] {
        let urls = try? FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)
        return (urls ?? []).filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
    func clear() { queue.async { [self] in samples.removeAll() } }
    func push(_ pixel: CVPixelBuffer, flip: Bool, input: PlayEvidence, point: CGPoint?, area: [CGPoint]?) {
        guard gate.wait(timeout:.now()) == .success else { return }
        queue.async { [self] in
            defer { gate.signal() }
            var image = CIImage(cvPixelBuffer:pixel)
            if flip { image = image.oriented(.down) }
            let scale = 640/image.extent.width
            image = image.transformed(by:CGAffineTransform(scaleX:scale,y:scale))
            let w = 640, h = 360
            guard let cg = context.createCGImage(image,from:image.extent),
                  let ctx = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
            let frame = CGRect(x:0,y:0,width:w,height:h)
            ctx.setFillColor(gray:0,alpha:1)
            ctx.fill(frame)
            if let area {
                guard area.count >= 3 else { return }
                ctx.addLines(between:area.map { CGPoint(x:$0.x*640,y:$0.y*360) })
                ctx.closePath()
                ctx.clip()
            }
            ctx.draw(cg,in:frame)
            guard let result = ctx.makeImage(), let jpeg = UIImage(cgImage:result).jpegData(compressionQuality:0.55) else { return }
            samples.removeAll { input.time - $0.input.time > 10 }
            samples.append(PlaySample(input:input,recorded:point,jpeg:jpeg))
        }
    }
    func save(_ done: @escaping @MainActor @Sendable (String) -> Void) {
        queue.async { [self] in
            let now = ProcessInfo.processInfo.systemUptime
            let frames = samples.filter { now - $0.input.time <= 10 }
            guard !frames.isEmpty else { Task { @MainActor in done("No recent Follow frames") }; return }
            do {
                let dir = Self.folder
                try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
                var location = dir
                var flags = URLResourceValues()
                flags.isExcludedFromBackup = true
                try location.setResourceValues(flags)
                let file = dir.appendingPathComponent("Play-\(Int(Date().timeIntervalSince1970*1000)).json")
                try JSONEncoder().encode(frames).write(to:file,options:[.atomic,.completeFileProtection])
                Task { @MainActor in done("Saved \(frames.count) frames • Settings → Tracking review") }
            } catch { Task { @MainActor in done("Could not save review. Check iPhone storage.") } }
        }
    }
}
