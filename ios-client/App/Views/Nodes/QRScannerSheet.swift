import AVFoundation
import SwiftUI
import UIKit

struct QRScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSize
    @State private var input = ""
    @State private var error: String?
    @State private var cameraUnavailable = false
    @State private var usePaste = false
    @State private var scanID = UUID()
    let title: String
    let onRead: (String) -> String?

    var body: some View {
        NavigationStack {
            FlyxPage {
                #if targetEnvironment(simulator)
                pastePanel(message: "模拟器没有摄像头，可粘贴二维码中的链接。")
                #else
                if cameraUnavailable || usePaste {
                    pastePanel(message: cameraUnavailable ? "摄像头不可用，可在系统设置中授权，或直接粘贴链接。" : "粘贴二维码中的链接。")
                } else {
                    FlyxCard {
                        CameraReader { value in
                            if let value { accept(value) }
                            else { cameraUnavailable = true }
                        }
                        .id(scanID)
                        .frame(height: verticalSize == .compact ? 180 : 300)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        Text("将二维码置于取景框中。").font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                        if let error {
                            Text(error).font(.footnote).foregroundStyle(FlyxTheme.bad)
                            Button("重新扫描") { self.error = nil; scanID = UUID() }
                        }
                        Button("使用粘贴") { usePaste = true; error = nil }
                    }
                }
                #endif
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消", action: dismiss.callAsFunction) } }
            .accessibilityIdentifier("qrScanner.sheet")
        }
    }

    private func pastePanel(message: String) -> some View {
        FlyxCard {
            FlyxEmpty(title: "粘贴链接", message: message, icon: "qrcode")
            SecureField("链接", text: $input)
                .privacySensitive()
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .flyxInputSurface()
                .accessibilityIdentifier("qrScanner.input")
            Button("从剪贴板粘贴") { input = UIPasteboard.general.string ?? "" }
            if let error { Text(error).font(.footnote).foregroundStyle(FlyxTheme.bad) }
            Button("使用链接") { accept(input) }
                .buttonStyle(FlyxPrimaryButtonStyle()).disabled(input.isEmpty)
                .accessibilityIdentifier("qrScanner.submit")
        }
    }

    private func accept(_ value: String) {
        if let message = onRead(value) { error = message }
        else {
            FlyxFeedback.completed()
            dismiss()
        }
    }
}

#if !targetEnvironment(simulator)
private struct CameraReader: UIViewRepresentable {
    let callback: (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(callback: callback) }

    func makeUIView(context: Context) -> CameraPreview {
        let preview = CameraPreview()
        preview.backgroundColor = .black
        preview.previewLayer.videoGravity = .resizeAspectFill
        preview.previewLayer.session = context.coordinator.session
        context.coordinator.preview = preview
        context.coordinator.start()
        return preview
    }

    func updateUIView(_ uiView: CameraPreview, context: Context) {}
    static func dismantleUIView(_ uiView: CameraPreview, coordinator: Coordinator) { coordinator.stop() }

    final class CameraPreview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        private var rotation: AVCaptureDevice.RotationCoordinator?
        private var observation: NSKeyValueObservation?

        func followRotation(of device: AVCaptureDevice) {
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
            rotation = coordinator
            observation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) {
                [weak self] _, _ in
                DispatchQueue.main.async { self?.updateRotation() }
            }
        }

        private func updateRotation() {
            guard let angle = rotation?.videoRotationAngleForHorizonLevelPreview,
                  let connection = previewLayer.connection, connection.isVideoRotationAngleSupported(angle) else { return }
            connection.videoRotationAngle = angle
        }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
        let session = AVCaptureSession()
        @MainActor weak var preview: CameraPreview?
        private let queue = DispatchQueue(label: "io.flyxmesh.ios.camera")
        private let callback: (String?) -> Void
        private var stopped = false
        private var delivered = false

        init(callback: @escaping (String?) -> Void) { self.callback = callback }

        func start() {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: queue.async { self.configure() }
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { [weak self] allowed in
                    guard let self else { return }
                    queue.async { if allowed { self.configure() } else { self.deliver(nil) } }
                }
            default: queue.async { self.deliver(nil) }
            }
        }

        func stop() {
            queue.async {
                self.stopped = true
                if self.session.isRunning { self.session.stopRunning() }
            }
        }

        private func configure() {
            guard !stopped else { return }
            guard let camera = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: camera) else { deliver(nil); return }
            let output = AVCaptureMetadataOutput()
            session.beginConfiguration()
            guard session.canAddInput(input), session.canAddOutput(output) else {
                session.commitConfiguration()
                deliver(nil)
                return
            }
            session.addInput(input)
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: queue)
            guard output.availableMetadataObjectTypes.contains(.qr) else {
                session.commitConfiguration()
                deliver(nil)
                return
            }
            output.metadataObjectTypes = [.qr]
            session.commitConfiguration()
            session.startRunning()
            DispatchQueue.main.async { [weak self] in self?.preview?.followRotation(of: camera) }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            if let value = objects.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }).first {
                deliver(value)
            }
        }

        private func deliver(_ value: String?) {
            guard !stopped, !delivered else { return }
            delivered = true
            if session.isRunning { session.stopRunning() }
            DispatchQueue.main.async { [callback] in callback(value) }
        }
    }
}
#endif
