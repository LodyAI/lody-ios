import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

/// Generates a crisp, non-interpolated QR code `UIImage` for an E2EE 0.21
/// `lody://pair/<28-char>` payload using `CoreImage`.
enum E2EEQRCodeGenerator {
  static func image(for payload: String, scale: CGFloat = 8) -> UIImage? {
    let context = CIContext()
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(payload.utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage else { return nil }
    let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
    return UIImage(cgImage: cgImage)
  }
}

/// Camera-backed QR scanner for `lody://pair/<28-char>` pairing payloads.
/// Falls back cleanly with an explanatory message when camera hardware is unavailable (e.g. Simulator).
struct E2EEPairingQRScannerView: View {
  let onScanned: (String) -> Void
  let onCancel: () -> Void

  var body: some View {
    NavigationView {
      ZStack {
        if AVCaptureDevice.default(for: .video) != nil {
          E2EEQRCameraRepresentable(onScanned: onScanned)
            .ignoresSafeArea()
          VStack {
            Spacer()
            Text(String(localized: "e2ee.pairing.scannerHint", bundle: .lody))
              .font(.footnote)
              .foregroundColor(.white)
              .padding(.horizontal, 16)
              .padding(.vertical, 10)
              .background(Color.black.opacity(0.65))
              .cornerRadius(12)
              .padding(.bottom, 36)
          }
        } else {
          VStack(spacing: 12) {
            Image(systemName: "camera.fill")
              .font(.largeTitle)
              .foregroundColor(.secondary)
            Text(String(localized: "e2ee.pairing.cameraUnavailable", bundle: .lody))
              .font(.body)
              .multilineTextAlignment(.center)
              .foregroundColor(.secondary)
              .padding(.horizontal, 24)
          }
        }
      }
      .navigationTitle(String(localized: "e2ee.pairing.scanTitle", bundle: .lody))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(String(localized: "common.cancel", bundle: .lody), action: onCancel)
        }
      }
    }
  }
}

private struct E2EEQRCameraRepresentable: UIViewControllerRepresentable {
  let onScanned: (String) -> Void

  func makeUIViewController(context: Context) -> E2EEQRCameraController {
    E2EEQRCameraController(onScanned: onScanned)
  }

  func updateUIViewController(_ uiViewController: E2EEQRCameraController, context: Context) {}
}

@MainActor
private final class E2EEQRCameraController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
  private let onScanned: (String) -> Void
  private let session = AVCaptureSession()
  private let captureQueue = DispatchQueue(label: "ai.lody.e2ee.qr-camera", qos: .userInitiated)
  private var previewLayer: AVCaptureVideoPreviewLayer?
  private var didEmit = false

  init(onScanned: @escaping (String) -> Void) {
    self.onScanned = onScanned
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .black
    configureSession()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    previewLayer?.frame = view.bounds
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    if !session.isRunning {
      nonisolated(unsafe) let capture = session
      captureQueue.async {
        capture.startRunning()
      }
    }
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    if session.isRunning {
      nonisolated(unsafe) let capture = session
      captureQueue.async {
        capture.stopRunning()
      }
    }
  }

  private func configureSession() {
    guard let device = AVCaptureDevice.default(for: .video),
          let input = try? AVCaptureDeviceInput(device: device),
          session.canAddInput(input) else { return }
    session.addInput(input)
    let output = AVCaptureMetadataOutput()
    guard session.canAddOutput(output) else { return }
    session.addOutput(output)
    output.setMetadataObjectsDelegate(self, queue: .main)
    output.metadataObjectTypes = [.qr]
    let layer = AVCaptureVideoPreviewLayer(session: session)
    layer.videoGravity = .resizeAspectFill
    layer.frame = view.bounds
    view.layer.addSublayer(layer)
    previewLayer = layer
  }

  nonisolated func metadataOutput(
    _ output: AVCaptureMetadataOutput,
    didOutput metadataObjects: [AVMetadataObject],
    from connection: AVCaptureConnection
  ) {
    guard let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
          let raw = readable.stringValue,
          !raw.isEmpty else { return }
    Task { @MainActor [weak self] in
      guard let self, !self.didEmit else { return }
      self.didEmit = true
      nonisolated(unsafe) let capture = self.session
      self.captureQueue.async {
        capture.stopRunning()
      }
      self.onScanned(raw)
    }
  }
}
