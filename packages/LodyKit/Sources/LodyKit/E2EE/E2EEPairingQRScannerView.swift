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

/// Reads the pairing code out of a scanned `lody://pair/<28-char>` payload; any other QR code gives nil.
enum E2EEPairingQRPayload {
  private static let prefix = "lody://pair/"
  private static let alphabet = Set("0123456789ABCDEFGHIJKLMNOPQRSTVWXYZ")

  static func payload(for code: String?) -> String? {
    guard let code, let normalized = self.code(in: prefix + code) else { return nil }
    return prefix + normalized
  }

  static func code(in payload: String) -> String? {
    let text = payload.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.lowercased().hasPrefix(prefix) else { return nil }
    let code = text.dropFirst(prefix.count).replacingOccurrences(of: "-", with: "").uppercased()
    // The runtime checks the version and checksum.
    return code.count == 28 && code.allSatisfy { alphabet.contains($0) } ? code : nil
  }
}

enum E2EEScannerAccess: Equatable {
  case asking
  case allowed
  case denied
  case restricted
  case unavailable

  static func of(_ status: AVAuthorizationStatus, hasCamera: Bool) -> E2EEScannerAccess {
    guard hasCamera else { return .unavailable }
    switch status {
    case .authorized: return .allowed
    case .notDetermined: return .asking
    case .restricted: return .restricted
    default: return .denied
    }
  }

  static var current: E2EEScannerAccess {
    of(AVCaptureDevice.authorizationStatus(for: .video), hasCamera: AVCaptureDevice.default(for: .video) != nil)
  }

  /// Why there is no camera picture.
  var message: String? {
    switch self {
    case .asking, .allowed: nil
    case .denied: String(localized: "e2ee.pairing.cameraDenied", bundle: .lody)
    case .restricted: String(localized: "e2ee.pairing.cameraRestricted", bundle: .lody)
    case .unavailable: String(localized: "e2ee.pairing.cameraUnavailable", bundle: .lody)
    }
  }
}

/// Camera-backed QR scanner for `lody://pair/<28-char>` pairing payloads. The page underneath has the
/// code field, so typing the code closes the scanner and opens that field.
struct E2EEPairingQRScannerView: View {
  let hint: String
  /// Returns false when the QR code is not a Lody pairing code; scanning goes on.
  let onScanned: (String) -> Bool
  let onClose: () -> Void
  let onTypeCode: () -> Void
  @State private var access = E2EEScannerAccess.current
  @State private var wrongCode = false
  @Environment(\.scenePhase) private var scenePhase

  init(
    hint: String, onScanned: @escaping (String) -> Bool, onClose: @escaping () -> Void, onTypeCode: @escaping () -> Void
  ) {
    self.hint = hint
    self.onScanned = onScanned
    self.onClose = onClose
    self.onTypeCode = onTypeCode
  }

  var body: some View {
    NavigationStack {
      content
        .navigationTitle(String(localized: "e2ee.pairing.scanTitle", bundle: .lody))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button(String(localized: "common.cancel", bundle: .lody), action: onClose)
              .tint(access == .allowed ? .white : nil)
          }
          // Before iOS 26 a bar without a background ignores the dark scheme, and the title stays black.
          if access == .allowed {
            ToolbarItem(placement: .principal) {
              Text(String(localized: "e2ee.pairing.scanTitle", bundle: .lody)).font(.headline).foregroundStyle(.white)
            }
          }
        }
    }
    .task {
      guard access == .asking else { return }
      _ = await AVCaptureDevice.requestAccess(for: .video)
      access = .current
    }
    .onChange(of: scenePhase) { phase in
      if phase == .active { access = .current }
    }
  }

  @ViewBuilder
  private var content: some View {
    if access == .allowed {
      E2EEQRCameraRepresentable(onScanned: read)
        .ignoresSafeArea()
        // White controls read on a dark picture, and the shade keeps them readable on a bright one.
        .overlay(alignment: .top) {
          LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom)
            .frame(height: 140)
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) { caption }
        .toolbarColorScheme(.dark, for: .navigationBar)
    } else if let message = access.message {
      VStack(spacing: 16) {
        Image(systemName: "camera.fill")
          .font(.largeTitle)
          .foregroundColor(.secondary)
          .accessibilityHidden(true)
        if access == .denied {
          Text(String(localized: "e2ee.pairing.cameraTitle", bundle: .lody))
            .font(.title3.weight(.semibold))
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)
        }
        Text(message)
          .multilineTextAlignment(.center)
          .foregroundColor(.secondary)
          .accessibilityIdentifier("e2ee-scanner-message")
        Button(action: onTypeCode) {
          Text(String(localized: "e2ee.pairing.typeCodeButton", bundle: .lody)).fontWeight(.semibold)
        }
        .buttonStyle(LodyProminentButtonStyle())
        .accessibilityIdentifier("e2ee-scanner-type-code")
        if access == .denied {
          Button {
            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
            UIApplication.shared.open(url)
          } label: {
            Text(String(localized: "native.chat.attachment.openSettings", bundle: .lody)).frame(minHeight: 44)
          }
          .accessibilityIdentifier("e2ee-scanner-open-settings")
        }
      }
      .padding(.horizontal, 24)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      Color.black.ignoresSafeArea()
    }
  }

  private var caption: some View {
    VStack(spacing: 12) {
      Text(wrongCode ? String(localized: "e2ee.pairing.error.notPairingCode", bundle: .lody) : hint)
        .font(.subheadline)
        .multilineTextAlignment(.center)
        .foregroundStyle(.primary)
        .accessibilityIdentifier("e2ee-scanner-caption")
      Button(action: onTypeCode) {
        Text(String(localized: "e2ee.pairing.typeCodeButton", bundle: .lody))
          .fontWeight(.semibold)
          .foregroundStyle(Color.primary)
          .frame(minHeight: 44)
          .contentShape(Rectangle())
      }
      .accessibilityIdentifier("e2ee-scanner-type-code")
    }
    .padding(.horizontal, 16)
    .padding(.top, 12)
    .lodyGlass(tint: .black.opacity(0.45), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    // The camera stays dark in either theme, and so does what floats on it.
    .environment(\.colorScheme, .dark)
    .padding(.horizontal, 24)
    .padding(.bottom, 36)
  }

  /// One frame can hold several QR codes, so any pairing code among them counts.
  private func read(_ payloads: [String]) -> Bool {
    if payloads.contains(where: onScanned) { return true }
    if !wrongCode {
      wrongCode = true
      UIAccessibility.post(
        notification: .announcement, argument: String(localized: "e2ee.pairing.error.notPairingCode", bundle: .lody)
      )
    }
    return false
  }
}

private struct E2EEQRCameraRepresentable: UIViewControllerRepresentable {
  let onScanned: ([String]) -> Bool

  func makeUIViewController(context: Context) -> E2EEQRCameraController {
    E2EEQRCameraController(onScanned: onScanned)
  }

  func updateUIViewController(_ uiViewController: E2EEQRCameraController, context: Context) {}
}

@MainActor
private final class E2EEQRCameraController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
  private let onScanned: ([String]) -> Bool
  private let session = AVCaptureSession()
  private let captureQueue = DispatchQueue(label: "ai.lody.e2ee.qr-camera", qos: .userInitiated)
  private var previewLayer: AVCaptureVideoPreviewLayer?
  private var accepted = false

  init(onScanned: @escaping ([String]) -> Bool) {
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
    let payloads = metadataObjects.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }
    guard !payloads.isEmpty else { return }
    Task { @MainActor [weak self] in
      guard let self, !self.accepted, self.onScanned(payloads) else { return }
      self.accepted = true
      nonisolated(unsafe) let capture = self.session
      self.captureQueue.async {
        capture.stopRunning()
      }
    }
  }
}
