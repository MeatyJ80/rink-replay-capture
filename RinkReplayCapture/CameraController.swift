import SwiftUI
import AVFoundation
import UIKit

@MainActor
final class CameraController: ObservableObject {
    let session = AVCaptureSession()

    @Published var status = "Camera not started"
    @Published var position: AVCaptureDevice.Position = .back

    private let queue = DispatchQueue(label: "rink.camera")

    func start() async {
        let allowed = await AVCaptureDevice.requestAccess(for: .video)

        guard allowed else {
            status = "Camera permission denied"
            return
        }

        configure()
    }

    func configure() {
        let session = self.session
        let position = self.position

        status = "Starting camera"

        queue.async {
            session.beginConfiguration()
            session.sessionPreset = .high

            for input in session.inputs {
                session.removeInput(input)
            }

            guard let device = AVCaptureDevice.default(
                .builtInWideAngleCamera,
                for: .video,
                position: position
            ),
            let input = try? AVCaptureDeviceInput(device: device),
            session.canAddInput(input) else {
                session.commitConfiguration()
                Task { @MainActor in
                    self.status = "Camera unavailable"
                }
                return
            }

            session.addInput(input)
            session.commitConfiguration()

            if !session.isRunning {
                session.startRunning()
            }

            Task { @MainActor in
                self.status = "Camera active"
            }
        }
    }

    func switchCamera() {
        position = position == .back ? .front : .back
        configure()
    }

    func stop() {
        let session = self.session
        queue.async {
            session.stopRunning()
        }
        status = "Camera stopped"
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
    let session: AVCaptureSession

    func makeUIView(context: Context) -> CameraPreviewView {
        let view = CameraPreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(
        _ uiView: CameraPreviewView,
        context: Context
    ) {}
}
