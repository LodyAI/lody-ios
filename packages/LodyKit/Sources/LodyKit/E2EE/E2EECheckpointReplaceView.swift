import LodyCore
import SwiftUI
import UIKit

@MainActor
struct E2EECheckpointReplaceService {
  var replace: @MainActor (RuntimeContract.E2eeReplaceCheckpointParams) async throws -> RuntimeContract.E2eeReplaceCheckpointResult

  static var live: E2EECheckpointReplaceService {
    E2EECheckpointReplaceService(
      replace: { params in
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        return try await runtime.perform(RuntimeContract.Calls.E2eeReplaceCheckpoint.self, params)
      }
    )
  }
}

@MainActor
final class E2EECheckpointReplaceViewModel: ObservableObject {
  enum Method: String, CaseIterable {
    case pairingCode
    case recoveryBundle
  }

  @Published var method: Method = .pairingCode
  @Published var pairingCode = ""
  @Published var recoveryBundleJson = ""
  @Published var recoveryPassword = ""
  @Published var busy = false
  @Published var completedEpoch: Int?
  @Published var errorMessage: String?

  let workspaceId: String
  private let service: E2EECheckpointReplaceService

  init(workspaceId: String, service: E2EECheckpointReplaceService) {
    self.workspaceId = workspaceId
    self.service = service
  }

  func submit() async {
    guard !busy else { return }
    errorMessage = nil
    let params: RuntimeContract.E2eeReplaceCheckpointParams
    switch method {
    case .pairingCode:
      let code = pairingCode.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !code.isEmpty else {
        errorMessage = String(localized: "e2ee.checkpoint.pairingRequired", bundle: .lody)
        return
      }
      params = .init(workspaceId: workspaceId, pairingCode: code)
    case .recoveryBundle:
      let bundle = recoveryBundleJson.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !bundle.isEmpty else {
        errorMessage = String(localized: "e2ee.checkpoint.bundleRequired", bundle: .lody)
        return
      }
      let password = recoveryPassword.isEmpty ? nil : recoveryPassword
      params = .init(workspaceId: workspaceId, recoveryBundleJson: bundle, password: password)
    }

    busy = true
    do {
      let result = try await service.replace(params)
      pairingCode = ""
      recoveryBundleJson = ""
      recoveryPassword = ""
      completedEpoch = result.epoch ?? 1
    } catch {
      errorMessage = String(localized: "e2ee.checkpoint.failed", bundle: .lody)
    }
    busy = false
  }
}

struct E2EECheckpointReplaceView: View {
  @ObservedObject var model: E2EECheckpointReplaceViewModel
  let onDone: () -> Void

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 20) {
        if let epoch = model.completedEpoch {
          VStack(alignment: .leading, spacing: 12) {
            Label(
              String(localized: "e2ee.checkpoint.successTitle", bundle: .lody),
              systemImage: "checkmark.shield.fill"
            )
            .font(.headline)
            .foregroundStyle(Color(uiColor: .systemGreen))
            Text(String(format: String(localized: "e2ee.checkpoint.successBody", bundle: .lody), epoch))
              .font(.subheadline)
              .foregroundStyle(.secondary)
            Button(action: onDone) {
              Text(String(localized: "common.done", bundle: .lody))
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("e2ee.checkpoint.done")
          }
        } else {
          VStack(alignment: .leading, spacing: 8) {
            Label(
              String(localized: "e2ee.checkpoint.heading", bundle: .lody),
              systemImage: "arrow.triangle.2.circlepath.circle"
            )
            .font(.headline)
            Text(String(localized: "e2ee.checkpoint.body", bundle: .lody))
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }

          Picker(String(localized: "e2ee.checkpoint.method", bundle: .lody), selection: $model.method) {
            Text(String(localized: "e2ee.checkpoint.method.pairing", bundle: .lody))
              .tag(E2EECheckpointReplaceViewModel.Method.pairingCode)
            Text(String(localized: "e2ee.checkpoint.method.recovery", bundle: .lody))
              .tag(E2EECheckpointReplaceViewModel.Method.recoveryBundle)
          }
          .pickerStyle(.segmented)

          if model.method == .pairingCode {
            TextField(
              String(localized: "e2ee.checkpoint.pairingPlaceholder", bundle: .lody),
              text: $model.pairingCode
            )
            .font(.system(.body, design: .monospaced))
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
            .padding(12)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
            .accessibilityIdentifier("e2ee.checkpoint.pairingInput")
          } else {
            VStack(alignment: .leading, spacing: 10) {
              TextEditor(text: $model.recoveryBundleJson)
                .font(.system(.footnote, design: .monospaced))
                .frame(minHeight: 110)
                .padding(8)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
              SecureField(
                String(localized: "e2ee.checkpoint.passwordPlaceholder", bundle: .lody),
                text: $model.recoveryPassword
              )
              .padding(12)
              .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
            }
          }

          if let errorMessage = model.errorMessage {
            Text(errorMessage)
              .font(.footnote)
              .foregroundStyle(Color(uiColor: .systemRed))
          }

          Button {
            Task { await model.submit() }
          } label: {
            HStack {
              if model.busy { ProgressView().padding(.trailing, 4) }
              Text(String(localized: "e2ee.checkpoint.submit", bundle: .lody))
                .fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
          }
          .buttonStyle(.borderedProminent)
          .disabled(model.busy)
          .accessibilityIdentifier("e2ee.checkpoint.submit")
        }
      }
      .padding(20)
    }
    .background(Color(uiColor: .lodyGround))
  }
}

@MainActor
final class E2EECheckpointReplaceController: UIViewController {
  private let model: E2EECheckpointReplaceViewModel

  init(workspaceId: String, service: E2EECheckpointReplaceService = .live) {
    self.model = E2EECheckpointReplaceViewModel(workspaceId: workspaceId, service: service)
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "e2ee.checkpoint.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyGround
    let host = UIHostingController(
      rootView: E2EECheckpointReplaceView(model: model) { [weak self] in
        if let nav = self?.navigationController, nav.viewControllers.count > 1 {
          nav.popViewController(animated: true)
        } else {
          self?.dismiss(animated: true)
        }
      }
    )
    addChild(host)
    host.view.translatesAutoresizingMaskIntoConstraints = false
    host.view.backgroundColor = .clear
    view.addSubview(host.view)
    NSLayoutConstraint.activate([
      host.view.topAnchor.constraint(equalTo: view.topAnchor),
      host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    host.didMove(toParent: self)
  }
}
