import LodyCore
import SwiftUI
import UIKit

@MainActor
struct E2EECheckpointReplaceService {
  var replace: @MainActor (RuntimeContract.E2eeReplaceCheckpointParams) async throws -> RuntimeContract.E2eeReplaceCheckpointResult
  var isLiveRuntime: Bool = false

  static var live: E2EECheckpointReplaceService {
    E2EECheckpointReplaceService(
      replace: { params in
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        return try await runtime.perform(RuntimeContract.Calls.E2eeReplaceCheckpoint.self, params)
      },
      isLiveRuntime: true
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
  @Published var generatedCode: String?
  @Published var copiedCode = false
  @Published var pairingStatus: String?
  @Published var recoveryBundleJson = ""
  @Published var recoveryPassword = ""
  @Published var busy = false
  @Published var completedEpoch: Int?
  @Published var errorMessage: String?

  let workspaceId: String
  private let service: E2EECheckpointReplaceService
  private var pollTask: Task<Void, Never>?

  init(workspaceId: String, service: E2EECheckpointReplaceService) {
    self.workspaceId = workspaceId
    self.service = service
  }

  deinit {
    pollTask?.cancel()
  }

  func stopPolling() {
    pollTask?.cancel()
    pollTask = nil
  }

  func copyGeneratedCode() {
    guard let code = generatedCode else { return }
    UIPasteboard.general.string = code
    copiedCode = true
  }

  func generateRequesterCode() async {
    guard !busy, let runtime = DataRuntime.current else { return }
    errorMessage = nil
    copiedCode = false
    busy = true
    defer { busy = false }
    do {
      let started = try await runtime.performE2EE(
        RuntimeContract.Calls.E2eePairStart.self,
        RuntimeContract.E2eePairStartParams(
          mode: .requester,
          workspaceId: workspaceId,
          pairingCode: nil,
          deviceLabel: UIDevice.current.name
        )
      )
      generatedCode = started.pairingCode
      pairingStatus = started.status
      startPairingPoll(sessionId: started.pairingSessionId)
    } catch {
      errorMessage = String(localized: "e2ee.checkpoint.failed", bundle: .lody)
    }
  }

  private func startPairingPoll(sessionId: String) {
    stopPolling()
    pollTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        guard let self, !Task.isCancelled else { return }
        guard let runtime = DataRuntime.current else { continue }
        do {
          let reply = try await runtime.performE2EE(
            RuntimeContract.Calls.E2eePairPoll.self,
            RuntimeContract.E2eePairPollParams(pairingSessionId: sessionId, workspaceId: self.workspaceId)
          )
          self.pairingStatus = reply.status
          if reply.status == "completed" {
            self.pairingCode = ""
            self.generatedCode = nil
            self.completedEpoch = E2EESessionStore.shared.state(for: self.workspaceId)?.epoch ?? 1
            self.stopPolling()
            return
          }
          if reply.status == "rejected" || reply.status == "expired" {
            self.errorMessage = reply.errorCode ?? String(localized: "e2ee.checkpoint.failed", bundle: .lody)
            self.stopPolling()
            return
          }
        } catch {
          // Retry transient poll errors.
        }
      }
    }
  }

  func submit() async {
    guard !busy else { return }
    errorMessage = nil
    switch method {
    case .pairingCode:
      let code = pairingCode.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !code.isEmpty else {
        errorMessage = String(localized: "e2ee.checkpoint.pairingRequired", bundle: .lody)
        return
      }
      if service.isLiveRuntime, let runtime = DataRuntime.current {
        busy = true
        defer { busy = false }
        do {
          let started = try await runtime.performE2EE(
            RuntimeContract.Calls.E2eePairStart.self,
            RuntimeContract.E2eePairStartParams(
              mode: .requester,
              workspaceId: workspaceId,
              pairingCode: code,
              deviceLabel: UIDevice.current.name
            )
          )
          pairingStatus = started.status
          startPairingPoll(sessionId: started.pairingSessionId)
        } catch {
          errorMessage = String(localized: "e2ee.checkpoint.failed", bundle: .lody)
        }
        return
      }
      busy = true
      do {
        let result = try await service.replace(.init(workspaceId: workspaceId, pairingCode: code))
        pairingCode = ""
        completedEpoch = result.epoch ?? 1
      } catch {
        errorMessage = String(localized: "e2ee.checkpoint.failed", bundle: .lody)
      }
      busy = false
    case .recoveryBundle:
      let bundle = recoveryBundleJson.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !bundle.isEmpty else {
        errorMessage = String(localized: "e2ee.checkpoint.bundleRequired", bundle: .lody)
        return
      }
      let password = recoveryPassword.isEmpty ? nil : recoveryPassword
      busy = true
      do {
        let result = try await service.replace(.init(workspaceId: workspaceId, recoveryBundleJson: bundle, password: password))
        recoveryBundleJson = ""
        recoveryPassword = ""
        completedEpoch = result.epoch ?? 1
      } catch {
        errorMessage = String(localized: "e2ee.checkpoint.failed", bundle: .lody)
      }
      busy = false
    }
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
            VStack(alignment: .leading, spacing: 12) {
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

              if let generated = model.generatedCode {
                VStack(alignment: .leading, spacing: 8) {
                  Text(generated)
                    .font(.system(.callout, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(12)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityIdentifier("e2ee.checkpoint.generatedCode")
                  Button(action: model.copyGeneratedCode) {
                    Label(
                      model.copiedCode
                        ? String(localized: "e2ee.pairing.copiedButton", bundle: .lody)
                        : String(localized: "e2ee.pairing.copyCodeButton", bundle: .lody),
                      systemImage: model.copiedCode ? "checkmark" : "doc.on.doc"
                    )
                    .frame(maxWidth: .infinity, minHeight: 44)
                  }
                  .buttonStyle(.bordered)
                }
              } else {
                Button {
                  Task { await model.generateRequesterCode() }
                } label: {
                  Text(String(localized: "e2ee.pairing.requesterGenerateButton", bundle: .lody))
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .disabled(model.busy)
                .accessibilityIdentifier("e2ee.checkpoint.generateCode")
              }

              if let status = model.pairingStatus, status == "awaiting_approval" || status == "awaiting_keys" {
                HStack(spacing: 8) {
                  ProgressView()
                  Text(String(localized: "e2ee.pairing.awaitingApproval", bundle: .lody))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
              }
            }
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

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    model.stopPolling()
  }
}
