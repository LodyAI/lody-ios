import LodyCore
import SwiftUI
import UIKit

@MainActor
final class E2EEMachineOfferModel: ObservableObject {
  @Published var label = ""
  @Published var offerId: String?
  @Published var cliCommand: String?
  @Published var status = "idle"
  @Published var machineName: String?
  @Published var autoApproved = false
  @Published var isBusy = false
  @Published var copied = false
  @Published var errorMessage: String?

  /// `conflict`: the ledger changed during the approval, or another computer used the command.
  static let unusableStatuses: Set<String> = ["conflict", "expired", "cancelled"]
  static let finalStatuses = unusableStatuses.union(["approved", "mac_verification_failed", "claim_secret_lost"])

  /// Held strictly in memory for the lifetime of this screen; cleared on close/cancel.
  private var inMemoryClaimSecret: String?
  private let workspaceId: String
  private let previewMode: Bool
  private var pollTask: Task<Void, Never>?

  init(workspaceId: String, previewMode: Bool = false) {
    self.workspaceId = workspaceId
    self.previewMode = previewMode
    if previewMode {
      self.offerId = "offer-preview-1"
      self.cliCommand = "lody machine pair --offer eyJ2ZXJzaW9uIjoyLCJwcmV2aWV3Ijp0cnVlfQ"
      self.status = "pending"
    }
  }

  deinit {
    pollTask?.cancel()
  }

  func generateOffer() {
    guard !isBusy else { return }
    isBusy = true
    errorMessage = nil
    copied = false
    autoApproved = false
    Task { @MainActor in
      defer { isBusy = false }
      if previewMode {
        offerId = "offer-preview-1"
        cliCommand = "lody machine pair --offer eyJ2ZXJzaW9uIjoyLCJwcmV2aWV3Ijp0cnVlfQ"
        inMemoryClaimSecret = String(repeating: "a", count: 64)
        status = "pending"
        return
      }
      do {
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eeMachineOffer.self,
          RuntimeContract.E2eeMachineOfferParams(
            operation: .create,
            workspaceId: workspaceId,
            label: trimmedLabel.isEmpty ? nil : trimmedLabel,
            deploymentUrl: BackendEnvironment.convex,
            ingressUrl: BackendEnvironment.worker
          )
        )
        offerId = result.offerId
        cliCommand = result.cliCommand
        inMemoryClaimSecret = result.claimSecret
        status = result.status
        startPolling()
      } catch {
        errorMessage = error.localizedDescription
      }
    }
  }

  func copyCommand() {
    guard let command = cliCommand else { return }
    UIPasteboard.general.string = command
    copied = true
  }

  func cancelAndClearSecret() {
    pollTask?.cancel()
    pollTask = nil
    inMemoryClaimSecret = nil
    let activeOfferId = offerId
    offerId = nil
    cliCommand = nil
    guard !previewMode, let activeOfferId, let runtime = DataRuntime.current else { return }
    let wsId = workspaceId
    Task { @MainActor in
      _ = try? await runtime.performE2EE(
        RuntimeContract.Calls.E2eeMachineOffer.self,
        RuntimeContract.E2eeMachineOfferParams(operation: .cancel, workspaceId: wsId, offerId: activeOfferId)
      )
    }
  }

  private func startPolling() {
    pollTask?.cancel()
    guard let activeOfferId = offerId else { return }
    pollTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        guard let self, !Task.isCancelled else { return }
        guard let runtime = DataRuntime.current else { continue }
        do {
          let result = try await runtime.performE2EE(
            RuntimeContract.Calls.E2eeMachineOffer.self,
            RuntimeContract.E2eeMachineOfferParams(
              operation: .poll,
              workspaceId: self.workspaceId,
              offerId: activeOfferId
            )
          )
          self.status = result.status
          self.machineName = result.machineName ?? result.machineId
          self.autoApproved = result.autoApproved ?? false
          if Self.finalStatuses.contains(result.status) {
            self.inMemoryClaimSecret = nil
            self.pollTask?.cancel()
            self.pollTask = nil
            return
          }
        } catch {
          // Retry on transient poll error.
        }
      }
    }
  }
}

private struct E2EEMachineOfferView: View {
  @ObservedObject var model: E2EEMachineOfferModel
  let onShare: (String) -> Void

  var body: some View {
    Form {
      Section {
        VStack(alignment: .leading, spacing: 6) {
          Label(
            String(localized: "e2ee.machineOffer.bannerTitle", bundle: .lody),
            systemImage: "desktopcomputer.and.arrow.down"
          )
          .font(.headline)
          Text(String(localized: "e2ee.machineOffer.bannerBody", bundle: .lody))
            .font(.footnote)
            .foregroundColor(.secondary)
        }
        .padding(.vertical, 4)
      }

      if let command = model.cliCommand {
        Section(header: Text(String(localized: "e2ee.machineOffer.commandHeader", bundle: .lody))) {
          Text(command)
            .font(.system(.caption, design: .monospaced))
            .lineLimit(4)
            .accessibilityIdentifier("e2ee-machine-offer-command")

          Button(action: model.copyCommand) {
            Label(
              model.copied
                ? String(localized: "e2ee.machineOffer.copiedButton", bundle: .lody)
                : String(localized: "e2ee.machineOffer.copyButton", bundle: .lody),
              systemImage: model.copied ? "checkmark" : "doc.on.doc"
            )
            .frame(minHeight: 44)
          }
          .accessibilityIdentifier("e2ee-machine-offer-copy-button")

          Button {
            onShare(command)
          } label: {
            Label(
              String(localized: "e2ee.machineOffer.shareButton", bundle: .lody),
              systemImage: "square.and.arrow.up"
            )
            .frame(minHeight: 44)
          }
          .accessibilityIdentifier("e2ee-machine-offer-share-button")
        }

        Section(header: Text(String(localized: "e2ee.machineOffer.statusHeader", bundle: .lody))) {
          statusRow
        }
      } else {
        Section(header: Text(String(localized: "e2ee.machineOffer.labelSection", bundle: .lody))) {
          TextField(
            String(localized: "e2ee.machineOffer.labelPlaceholder", bundle: .lody),
            text: $model.label
          )
          .accessibilityIdentifier("e2ee-machine-offer-label-field")

          Button(action: model.generateOffer) {
            HStack {
              Spacer()
              if model.isBusy {
                ProgressView().padding(.trailing, 6)
              }
              Text(String(localized: "e2ee.machineOffer.generateButton", bundle: .lody))
                .fontWeight(.semibold)
              Spacer()
            }
            .frame(minHeight: 44)
          }
          .disabled(model.isBusy)
          .accessibilityIdentifier("e2ee-machine-offer-generate-button")
        }
      }

      if let error = model.errorMessage {
        Section {
          Text(error)
            .font(.footnote)
            .foregroundColor(.red)
        }
      }
    }
  }

  @ViewBuilder
  private var statusRow: some View {
    switch model.status {
    case "approved":
      Label(
        String(localized: "e2ee.machineOffer.statusApproved", bundle: .lody),
        systemImage: "checkmark.shield.fill"
      )
      .foregroundColor(.green)
      .accessibilityIdentifier("e2ee-machine-offer-status")
    case "mac_verification_failed":
      VStack(alignment: .leading, spacing: 4) {
        Label(
          String(localized: "e2ee.machineOffer.statusMacFailed", bundle: .lody),
          systemImage: "exclamationmark.shield.fill"
        )
        .foregroundColor(.red)
        Text(String(localized: "e2ee.machineOffer.statusMacFailedHint", bundle: .lody))
          .font(.footnote)
          .foregroundColor(.secondary)
      }
      .accessibilityIdentifier("e2ee-machine-offer-status")
    case "claim_secret_lost":
      VStack(alignment: .leading, spacing: 6) {
        Label(
          String(localized: "e2ee.machineOffer.statusSecretLost", bundle: .lody),
          systemImage: "key.slash.fill"
        )
        .foregroundColor(.orange)
        Button(String(localized: "e2ee.machineOffer.regenerateButton", bundle: .lody), action: model.generateOffer)
      }
      .accessibilityIdentifier("e2ee-machine-offer-status")
    case let status where E2EEMachineOfferModel.unusableStatuses.contains(status):
      VStack(alignment: .leading, spacing: 6) {
        Label(
          String(localized: "e2ee.machineOffer.statusUnusable", bundle: .lody),
          systemImage: "exclamationmark.triangle.fill"
        )
        .foregroundColor(.orange)
        Button(String(localized: "e2ee.machineOffer.regenerateButton", bundle: .lody), action: model.generateOffer)
      }
      .accessibilityIdentifier("e2ee-machine-offer-status")
    default:
      HStack(spacing: 10) {
        ProgressView()
        Text(String(localized: "e2ee.machineOffer.statusPending", bundle: .lody))
          .font(.footnote)
          .foregroundColor(.secondary)
      }
      .accessibilityIdentifier("e2ee-machine-offer-status")
    }
  }
}

/// Generates a remote machine `--offer` command with an in-memory 256-bit `claimSecret`,
/// verifies `claimMac` via upstream `verifyRemoteMachineClaimMacV1`, and wipes `claimSecret`
/// immediately when the screen closes.
@MainActor
final class E2EEMachineOfferController: UIViewController {
  private let model: E2EEMachineOfferModel
  private var hostingController: UIHostingController<E2EEMachineOfferView>?

  init(workspaceId: String, previewMode: Bool = false) {
    self.model = E2EEMachineOfferModel(workspaceId: workspaceId, previewMode: previewMode)
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "e2ee.machineOffer.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemGroupedBackground
    let hosting = UIHostingController(
      rootView: E2EEMachineOfferView(model: model) { [weak self] command in
        let sheet = UIActivityViewController(activityItems: [command], applicationActivities: nil)
        self?.present(sheet, animated: true)
      }
    )
    hosting.view.backgroundColor = .clear
    hosting.view.translatesAutoresizingMaskIntoConstraints = false
    addChild(hosting)
    view.addSubview(hosting.view)
    NSLayoutConstraint.activate([
      hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
      hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    hosting.didMove(toParent: self)
    hostingController = hosting
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    if isMovingFromParent || isBeingDismissed {
      model.cancelAndClearSecret()
    }
  }
}
