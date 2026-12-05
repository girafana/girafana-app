#if os(iOS)
import AVFoundation
import SwiftUI

/// Scans the code an Apple TV shows, in Girafana itself. Sign-in details only ever go to a code
/// scanned here: a link from anywhere else can't carry them off.
struct AppleTVCodeScanner: View {
    let onInvite: (TVPairing.Invite) -> Void

    @Environment(\.openURL) private var openURL
    @State private var access: CameraAccess?
    @State private var sawOtherCode = false
    @State private var hintReset: Task<Void, Never>?

    var body: some View {
        Group {
            switch access {
            case nil:
                ProgressView()
            case .granted:
                VStack(spacing: 20) {
                    QRCodeCameraView(onCode: handle)
                        .aspectRatio(1, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .accessibilityHidden(true)

                    Text(sawOtherCode
                        ? "That’s not the code from your Apple TV."
                        : "Point your iPhone at the code on your Apple TV’s sign-in screen.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(24)
                .frame(maxHeight: .infinity, alignment: .top)
            case .denied:
                ContentUnavailableView {
                    Label("Camera Access Is Off", systemImage: "camera")
                } description: {
                    Text("To scan the code on your Apple TV, turn on Camera for Girafana in Settings.")
                } actions: {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                }
            case .unavailable:
                ContentUnavailableView {
                    Image(systemName: "video.slash")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                } description: {
                    Text("No camera is available. You can still sign in on your Apple TV with the remote.")
                }
            }
        }
        .task { access = await CameraAccess.request() }
        .onDisappear { hintReset?.cancel() }
    }

    private func handle(_ text: String) {
        if let url = URL(string: text), let invite = TVPairing.Invite(url: url) {
            onInvite(invite)
            return
        }
        guard !sawOtherCode else { return }
        sawOtherCode = true
        hintReset = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { sawOtherCode = false }
        }
    }
}

enum CameraAccess {
    case granted
    case denied
    case unavailable

    static func request() async -> CameraAccess {
        guard AVCaptureDevice.default(for: .video) != nil else { return .unavailable }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return .granted
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video) ? .granted : .denied
        default:
            return .denied
        }
    }
}

/// The camera, looking for QR codes.
private struct QRCodeCameraView: UIViewRepresentable {
    let onCode: @MainActor (String) -> Void

    func makeUIView(context: Context) -> CameraView {
        let view = CameraView()
        view.onCode = onCode
        view.start()
        return view
    }

    func updateUIView(_ view: CameraView, context: Context) {
        view.onCode = onCode
    }

    static func dismantleUIView(_ view: CameraView, coordinator: ()) {
        view.stop()
    }

    final class CameraView: UIView, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: (@MainActor (String) -> Void)?
        private let capture = CaptureSession()
        private var rotation: AVCaptureDevice.RotationCoordinator?
        private var rotationObservation: NSKeyValueObservation?

        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

        func start() {
            guard let preview = layer as? AVCaptureVideoPreviewLayer,
                  let camera = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: camera)
            else { return }
            let session = capture.session
            let output = AVCaptureMetadataOutput()
            session.beginConfiguration()
            guard session.canAddInput(input), session.canAddOutput(output) else {
                session.commitConfiguration()
                return
            }
            session.addInput(input)
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = output.availableMetadataObjectTypes.contains(.qr) ? [.qr] : []
            session.commitConfiguration()
            preview.videoGravity = .resizeAspectFill
            preview.session = session
            followRotation(of: camera, in: preview)
            capture.start()
        }

        func stop() {
            rotationObservation = nil
            rotation = nil
            capture.stop()
        }

        /// The preview shows the sensor's picture as it comes, which is upright only on an iPhone
        /// held upright. On an iPad, an iPhone on its side or an unfolded one, it has to be turned
        /// to match the screen, again each time the device turns.
        private func followRotation(of camera: AVCaptureDevice, in preview: AVCaptureVideoPreviewLayer) {
            let rotation = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: preview)
            self.rotation = rotation
            rotationObservation = rotation.observe(
                \.videoRotationAngleForHorizonLevelPreview,
                options: [.initial, .new]
            ) { [weak self] rotation, _ in
                let angle = rotation.videoRotationAngleForHorizonLevelPreview
                Task { @MainActor in self?.turnPreview(to: angle) }
            }
        }

        private func turnPreview(to angle: CGFloat) {
            guard let connection = (layer as? AVCaptureVideoPreviewLayer)?.connection,
                  connection.isVideoRotationAngleSupported(angle)
            else { return }
            connection.videoRotationAngle = angle
        }

        nonisolated func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard let text = metadataObjects
                .compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue })
                .first
            else { return }
            // The delegate queue is the main queue.
            MainActor.assumeIsolated { onCode?(text) }
        }
    }
}

/// Starting and stopping a capture session blocks, so it happens on a queue of its own.
private final class CaptureSession: @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "app.girafana.qr-camera")

    func start() {
        queue.async { if !self.session.isRunning { self.session.startRunning() } }
    }

    func stop() {
        queue.async { if self.session.isRunning { self.session.stopRunning() } }
    }
}
#endif
