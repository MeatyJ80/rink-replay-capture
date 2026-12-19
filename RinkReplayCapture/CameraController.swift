import SwiftUI
import AVFoundation
import UIKit

@MainActor
final class CameraController: NSObject, ObservableObject,
    AVCaptureFileOutputRecordingDelegate {

    let session = AVCaptureSession()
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
