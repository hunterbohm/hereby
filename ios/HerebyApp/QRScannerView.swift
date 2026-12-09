@preconcurrency import AVFoundation
import SwiftUI
import UIKit

/// The camera, looking for a QR code. It reports each new code once.
struct QRScannerView: UIViewControllerRepresentable {
    enum Availability: Equatable {
        case ready
        /// No camera at all, as in the Simulator.
        case noCamera
        case refused
    }

    let onCode: (String) -> Void

    /// Asks for the camera the first time. Later calls answer from what the owner chose.
    static func availability() async -> Availability {
        guard AVCaptureDevice.default(for: .video) != nil else { return .noCamera }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return .ready
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video) ? .ready : .refused
        default: return .refused
        }
    }

    func makeUIViewController(context: Context) -> ScannerController {
        let controller = ScannerController()
        controller.onCode = onCode
        return controller
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {
        controller.onCode = onCode
    }

    static func dismantleUIViewController(_ controller: ScannerController, coordinator: ()) {
        controller.stop()
    }
}

final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: (String) -> Void = { _ in }

    private let camera = Camera()
    private var preview: AVCaptureVideoPreviewLayer?
    private var lastCode: String?

    /// Starting and stopping a capture session blocks, so both happen off the main thread on one queue.
    private final class Camera: @unchecked Sendable {
        let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "sh.hereby.ios.camera")

        func run(_ on: Bool) {
            queue.async { [session] in
                if on, !session.isRunning { session.startRunning() }
                if !on, session.isRunning { session.stopRunning() }
            }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device),
              camera.session.canAddInput(input) else { return }
        camera.session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard camera.session.canAddOutput(output) else { return }
        camera.session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        let layer = AVCaptureVideoPreviewLayer(session: camera.session)
        layer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(layer)
        preview = layer
        camera.run(true)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
    }

    func stop() { camera.run(false) }

    nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                                    from connection: AVCaptureConnection) {
        guard let code = (metadataObjects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
        MainActor.assumeIsolated {
            guard code != lastCode else { return }
            lastCode = code
            onCode(code)
        }
    }
}
