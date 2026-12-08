import LodyCore
import SwiftUI
import UIKit

@MainActor
final class E2EEPairingModel: ObservableObject {
  enum Mode: String, CaseIterable {
    case requester
    case approver
  }

  @Published var mode: Mode
  @Published var workspaceId: String?
  @Published var codeInput = ""
  @Published var approverCodeInput = ""
  @Published var pairingSessionId: String?
  @Published var generatedCode: String?
  @Published var qrPayload: String?
  @Published var requesterGeneratedCode: String?
  @Published var requesterQrPayload: String?
  @Published var copiedRequesterCode = false
  @Published var status = "idle"
  @Published var safetyNumber: String?
  @Published var peerDeviceLabel: String?
  @Published var isBusy = false
  @Published var errorMessage: String?
  @Published var showScanner = false
  @Published var scannerTarget: Mode = .requester
  @Published var copiedCode = false
  @Published var pendingAutoPairRequests: [RuntimeContract.E2eeAutoPairRecord] = []
  @Published var pendingManualPairRequests: [RuntimeContract.E2eeAccountPairingPendingSummary] = []
  @Published var pendingAutoPairId: String?

  private let previewMode: Bool
  private var pollTask: Task<Void, Never>?

  init(initialMode: Mode = .requester, workspaceId: String? = nil, initialCode: String? = nil, previewMode: Bool = false) {
    self.mode = initialMode
    self.workspaceId = workspaceId
    self.previewMode = previewMode
    if let initialCode, !initialCode.isEmpty {
      self.codeInput = initialCode
    }
    if previewMode && initialMode == .approver {
      let sample = "7H4K-9M2P-Q8R5-S3T6-V1W4-X9Y2-Z5A8"
      self.generatedCode = sample
      self.qrPayload = "lody://pair/7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"
      self.pairingSessionId = "preview-pair-session"
      self.status = "awaiting_requester"
    }
  }

  deinit {
    pollTask?.cancel()
  }

  func stopPolling() {
    pollTask?.cancel()
    pollTask = nil
  }

  func loadPendingAutoPair() {
    guard !previewMode, mode == .approver else { return }
    Task { @MainActor in
      guard let runtime = DataRuntime.current else { return }
      if let result = try? await runtime.performE2EE(
        RuntimeContract.Calls.E2eeAutoPair.self,
        RuntimeContract.E2eeAutoPairParams(
          operation: .pending,
          workspaceId: workspaceId
        )
      ), result.ok, let records = result.records {
        pendingAutoPairRequests = records
      }
      if let pendingManual = try? await runtime.performE2EE(
        RuntimeContract.Calls.E2eePairListPending.self,
        RuntimeContract.E2eePairListPendingParams()
      ) {
        pendingManualPairRequests = pendingManual.requests.filter { $0.status == .pending }
      }
    }
  }

  func selectAutoPairForCodeApproval(id: String) {
    pendingAutoPairId = id
    scannerTarget = .approver
    showScanner = true
  }

  func declineAutoPair(id: String) {
    guard !isBusy else { return }
    isBusy = true
    errorMessage = nil
    Task { @MainActor in
      defer { isBusy = false }
      if previewMode {
        pendingAutoPairRequests.removeAll { $0.id == id }
        if pendingAutoPairId == id { pendingAutoPairId = nil }
        return
      }
      do {
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eeAutoPair.self,
          RuntimeContract.E2eeAutoPairParams(
            operation: .respond,
            id: id,
            workspaceId: workspaceId,
            terminal: .declined
          )
        )
        if result.ok {
          pendingAutoPairRequests.removeAll { $0.id == id }
          if pendingAutoPairId == id { pendingAutoPairId = nil }
        } else {
          errorMessage = result.errorCode ?? "e2ee_auto_pair_failed"
        }
      } catch {
        errorMessage = error.localizedDescription
      }
    }
  }

  func startRequester() {
    let trimmed = codeInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !isBusy else { return }
    isBusy = true
    errorMessage = nil
    Task { @MainActor in
      defer { isBusy = false }
      if previewMode {
        pairingSessionId = "preview-m1"
        safetyNumber = "48291 03745 91824 65012 37489 10293"
        status = "awaiting_approval"
        return
      }
      do {
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eePairStart.self,
          RuntimeContract.E2eePairStartParams(
            mode: .requester,
            workspaceId: workspaceId,
            pairingCode: trimmed,
            deviceLabel: UIDevice.current.name
          )
        )
        pairingSessionId = result.pairingSessionId
        safetyNumber = result.safetyNumber
        status = result.status
        startPollLoop()
      } catch {
        errorMessage = error.localizedDescription
      }
    }
  }

  func startRequesterShowingCode() {
    guard !isBusy else { return }
    isBusy = true
    errorMessage = nil
    copiedRequesterCode = false
    Task { @MainActor in
      defer { isBusy = false }
      if previewMode {
        requesterGeneratedCode = "7H4K-9M2P-Q8R5-S3T6-V1W4-X9Y2-Z5A8"
        requesterQrPayload = "lody://pair/7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"
        pairingSessionId = "preview-req-shows"
        safetyNumber = "48291 03745 91824 65012 37489 10293"
        status = "awaiting_approval"
        return
      }
      do {
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eePairStart.self,
          RuntimeContract.E2eePairStartParams(
            mode: .requester,
            workspaceId: workspaceId,
            pairingCode: nil,
            deviceLabel: UIDevice.current.name
          )
        )
        pairingSessionId = result.pairingSessionId
        requesterGeneratedCode = result.pairingCode
        requesterQrPayload = result.qrPayload
        safetyNumber = result.safetyNumber
        status = result.status
        startPollLoop()
      } catch {
        errorMessage = error.localizedDescription
      }
    }
  }

  func startApproverWithCode() {
    let trimmed = approverCodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !isBusy else { return }
    isBusy = true
    errorMessage = nil
    Task { @MainActor in
      defer { isBusy = false }
      if previewMode {
        pairingSessionId = "preview-approver-code"
        safetyNumber = "48291 03745 91824 65012 37489 10293"
        peerDeviceLabel = "Web Browser"
        status = "request_received"
        return
      }
      do {
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eePairStart.self,
          RuntimeContract.E2eePairStartParams(
            mode: .approver,
            workspaceId: workspaceId,
            pairingCode: trimmed
          )
        )
        pairingSessionId = result.pairingSessionId
        safetyNumber = result.safetyNumber
        peerDeviceLabel = result.deviceLabel
        status = result.status
        if result.status != "request_received" {
          startPollLoop()
        }
      } catch {
        errorMessage = error.localizedDescription
      }
    }
  }

  func copyRequesterPairingCode() {
    guard let code = requesterGeneratedCode else { return }
    UIPasteboard.general.string = code
    copiedRequesterCode = true
  }

  func startApprover() {
    guard !isBusy else { return }
    isBusy = true
    errorMessage = nil
    Task { @MainActor in
      defer { isBusy = false }
      if previewMode {
        let sample = "7H4K-9M2P-Q8R5-S3T6-V1W4-X9Y2-Z5A8"
        generatedCode = sample
        qrPayload = "lody://pair/7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"
        pairingSessionId = "preview-m2"
        status = "awaiting_requester"
        return
      }
      do {
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eePairStart.self,
          RuntimeContract.E2eePairStartParams(mode: .approver, workspaceId: workspaceId)
        )
        pairingSessionId = result.pairingSessionId
        generatedCode = result.pairingCode
        qrPayload = result.qrPayload
        status = result.status
        startPollLoop()
      } catch {
        errorMessage = error.localizedDescription
      }
    }
  }

  func decideApprover(approve: Bool) {
    guard let sessionId = pairingSessionId, !isBusy else { return }
    isBusy = true
    errorMessage = nil
    stopPolling()
    Task { @MainActor in
      defer { isBusy = false }
      if previewMode {
        status = approve ? "approved" : "rejected"
        return
      }
      do {
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        let autoPairIdToComplete = approve ? pendingAutoPairId : nil
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eePairApprove.self,
          RuntimeContract.E2eePairApproveParams(
            pairingSessionId: sessionId,
            workspaceId: workspaceId,
            approve: approve,
            autoPairId: autoPairIdToComplete
          )
        )
        status = result.status
        if approve, let completedId = autoPairIdToComplete {
          pendingAutoPairRequests.removeAll { $0.id == completedId }
          pendingAutoPairId = nil
        }
      } catch {
        errorMessage = error.localizedDescription
      }
    }
  }

  func copyPairingCode() {
    guard let code = generatedCode else { return }
    UIPasteboard.general.string = code
    copiedCode = true
  }

  private func startPollLoop() {
    stopPolling()
    guard let sessionId = pairingSessionId else { return }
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
          self.status = reply.status
          if let sn = reply.safetyNumber { self.safetyNumber = sn }
          if let label = reply.deviceLabel { self.peerDeviceLabel = label }
          if let err = reply.errorCode { self.errorMessage = err }
          if reply.status == "completed" || reply.status == "rejected" || reply.status == "expired" || reply.status == "request_received" {
            self.stopPolling()
            return
          }
        } catch {
          // Keep polling on transient network errors.
        }
      }
    }
  }
}

private struct E2EEPairingView: View {
  @ObservedObject var model: E2EEPairingModel

  var body: some View {
    Form {
      Section {
        Picker(String(localized: "e2ee.pairing.modeLabel", bundle: .lody), selection: $model.mode) {
          Text(String(localized: "e2ee.pairing.modeJoin", bundle: .lody))
            .tag(E2EEPairingModel.Mode.requester)
          Text(String(localized: "e2ee.pairing.modeAddDevice", bundle: .lody))
            .tag(E2EEPairingModel.Mode.approver)
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("e2ee-pairing-mode-picker")
      }

      if model.mode == .requester {
        requesterSection
      } else {
        approverSection
      }

      if let error = model.errorMessage {
        Section {
          Text(error)
            .font(.footnote)
            .foregroundColor(.red)
        }
      }
    }
    .sheet(isPresented: $model.showScanner) {
      E2EEPairingQRScannerView(
        onScanned: { payload in
          if model.scannerTarget == .approver {
            model.approverCodeInput = payload
          } else {
            model.codeInput = payload
          }
          model.showScanner = false
        },
        onCancel: {
          model.showScanner = false
        }
      )
    }
  }

  @ViewBuilder
  private var requesterSection: some View {
    Section(
      header: Text(String(localized: "e2ee.pairing.enterCodeHeader", bundle: .lody)),
      footer: Text(String(localized: "e2ee.pairing.enterCodeFooter", bundle: .lody))
    ) {
      TextField(
        String(localized: "e2ee.pairing.codePlaceholder", bundle: .lody),
        text: $model.codeInput
      )
      .font(.system(.callout, design: .monospaced))
      .autocorrectionDisabled()
      .textInputAutocapitalization(.characters)
      .accessibilityIdentifier("e2ee-pairing-code-field")

      Button {
        model.scannerTarget = .requester
        model.showScanner = true
      } label: {
        Label(
          String(localized: "e2ee.pairing.scanQRButton", bundle: .lody),
          systemImage: "qrcode.viewfinder"
        )
        .frame(minHeight: 44)
      }
      .accessibilityIdentifier("e2ee-pairing-scan-qr-button")

      Button(action: model.startRequester) {
        HStack {
          Spacer()
          if model.isBusy {
            ProgressView().padding(.trailing, 6)
          }
          Text(String(localized: "e2ee.pairing.continueButton", bundle: .lody))
            .fontWeight(.semibold)
          Spacer()
        }
        .frame(minHeight: 44)
      }
      .disabled(model.codeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isBusy)
      .accessibilityIdentifier("e2ee-pairing-submit-button")
    }

    Section(
      header: Text(String(localized: "e2ee.pairing.requesterShowCodeHeader", bundle: .lody)),
      footer: Text(String(localized: "e2ee.pairing.requesterShowCodeFooter", bundle: .lody))
    ) {
      if let code = model.requesterGeneratedCode {
        if let payload = model.requesterQrPayload, let qrImage = E2EEQRCodeGenerator.image(for: payload) {
          HStack {
            Spacer()
            Image(uiImage: qrImage)
              .interpolation(.none)
              .resizable()
              .frame(width: 200, height: 200)
              .padding(12)
              .background(Color.white)
              .cornerRadius(12)
            Spacer()
          }
          .padding(.vertical, 8)
        }

        Text(code)
          .font(.system(.callout, design: .monospaced))
          .multilineTextAlignment(.center)
          .frame(maxWidth: .infinity)
          .accessibilityIdentifier("e2ee-pairing-requester-code")

        Button(action: model.copyRequesterPairingCode) {
          Label(
            model.copiedRequesterCode
              ? String(localized: "e2ee.pairing.copiedButton", bundle: .lody)
              : String(localized: "e2ee.pairing.copyCodeButton", bundle: .lody),
            systemImage: model.copiedRequesterCode ? "checkmark" : "doc.on.doc"
          )
          .frame(minHeight: 44)
        }
        .accessibilityIdentifier("e2ee-pairing-requester-copy-button")
      } else {
        Button(action: model.startRequesterShowingCode) {
          HStack {
            Spacer()
            if model.isBusy {
              ProgressView().padding(.trailing, 6)
            }
            Text(String(localized: "e2ee.pairing.requesterGenerateButton", bundle: .lody))
              .fontWeight(.semibold)
            Spacer()
          }
          .frame(minHeight: 44)
        }
        .disabled(model.isBusy)
        .accessibilityIdentifier("e2ee-pairing-requester-generate-button")
      }
    }

    if let safety = model.safetyNumber {
      Section(header: Text(String(localized: "e2ee.pairing.statusHeader", bundle: .lody))) {
        VStack(alignment: .leading, spacing: 6) {
          Text(String(localized: "e2ee.pairing.awaitingApproval", bundle: .lody))
            .font(.subheadline)
            .fontWeight(.medium)
          Text(safety)
            .font(.system(.callout, design: .monospaced))
            .accessibilityIdentifier("e2ee-pairing-safety-number")
        }
        .padding(.vertical, 4)
      }
    }
  }

  @ViewBuilder
  private var approverSection: some View {
    Section(
      header: Text(String(localized: "e2ee.pairing.showCodeHeader", bundle: .lody)),
      footer: Text(String(localized: "e2ee.pairing.showCodeFooter", bundle: .lody))
    ) {
      if let code = model.generatedCode {
        if let payload = model.qrPayload, let qrImage = E2EEQRCodeGenerator.image(for: payload) {
          HStack {
            Spacer()
            Image(uiImage: qrImage)
              .interpolation(.none)
              .resizable()
              .frame(width: 200, height: 200)
              .padding(12)
              .background(Color.white)
              .cornerRadius(12)
              .accessibilityIdentifier("e2ee-pairing-qr-image")
            Spacer()
          }
          .padding(.vertical, 8)
        }

        Text(code)
          .font(.system(.callout, design: .monospaced))
          .multilineTextAlignment(.center)
          .frame(maxWidth: .infinity)
          .accessibilityIdentifier("e2ee-pairing-generated-code")

        Button(action: model.copyPairingCode) {
          Label(
            model.copiedCode
              ? String(localized: "e2ee.pairing.copiedButton", bundle: .lody)
              : String(localized: "e2ee.pairing.copyCodeButton", bundle: .lody),
            systemImage: model.copiedCode ? "checkmark" : "doc.on.doc"
          )
          .frame(minHeight: 44)
        }
        .accessibilityIdentifier("e2ee-pairing-copy-button")
      } else {
        Button(action: model.startApprover) {
          HStack {
            Spacer()
            if model.isBusy {
              ProgressView().padding(.trailing, 6)
            }
            Text(String(localized: "e2ee.pairing.generateButton", bundle: .lody))
              .fontWeight(.semibold)
            Spacer()
          }
          .frame(minHeight: 44)
        }
        .disabled(model.isBusy)
        .accessibilityIdentifier("e2ee-pairing-generate-button")
      }
    }

    Section(
      header: Text(String(localized: "e2ee.pairing.approverEnterCodeHeader", bundle: .lody)),
      footer: Text(String(localized: "e2ee.pairing.approverEnterCodeFooter", bundle: .lody))
    ) {
      TextField(
        String(localized: "e2ee.pairing.codePlaceholder", bundle: .lody),
        text: $model.approverCodeInput
      )
      .font(.system(.callout, design: .monospaced))
      .autocorrectionDisabled()
      .textInputAutocapitalization(.characters)
      .accessibilityIdentifier("e2ee-pairing-approver-code-field")

      Button {
        model.scannerTarget = .approver
        model.showScanner = true
      } label: {
        Label(
          String(localized: "e2ee.pairing.scanQRButton", bundle: .lody),
          systemImage: "qrcode.viewfinder"
        )
        .frame(minHeight: 44)
      }
      .accessibilityIdentifier("e2ee-pairing-approver-scan-button")

      Button(action: model.startApproverWithCode) {
        HStack {
          Spacer()
          if model.isBusy {
            ProgressView().padding(.trailing, 6)
          }
          Text(String(localized: "e2ee.pairing.approverSubmitButton", bundle: .lody))
            .fontWeight(.semibold)
          Spacer()
        }
        .frame(minHeight: 44)
      }
      .disabled(model.approverCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isBusy)
      .accessibilityIdentifier("e2ee-pairing-approver-submit-button")
    }

    if !model.pendingAutoPairRequests.isEmpty {
      Section(header: Text(String(localized: "e2ee.pairing.autoPairPendingHeader", bundle: .lody))) {
        ForEach(model.pendingAutoPairRequests, id: \.id) { req in
          VStack(alignment: .leading, spacing: 6) {
            Text(req.deviceName)
              .font(.headline)
            Text(String(req.id.prefix(12)) + "…")
              .font(.system(.caption, design: .monospaced))
              .foregroundColor(.secondary)
            HStack(spacing: 12) {
              Button {
                model.selectAutoPairForCodeApproval(id: req.id)
              } label: {
                Text(String(localized: "e2ee.pairing.autoPairApproveWithCodeButton", bundle: .lody))
                  .font(.footnote.weight(.semibold))
              }
              .disabled(model.isBusy)
              Button(role: .destructive) {
                model.declineAutoPair(id: req.id)
              } label: {
                Text(String(localized: "e2ee.pairing.declineButton", bundle: .lody))
                  .font(.footnote.weight(.semibold))
              }
              .disabled(model.isBusy)
            }
          }
          .padding(.vertical, 4)
        }
      }
    }

    if !model.pendingManualPairRequests.isEmpty {
      Section(header: Text(String(localized: "e2ee.pairing.manualPendingHeader", bundle: .lody))) {
        ForEach(model.pendingManualPairRequests, id: \.requestId) { req in
          VStack(alignment: .leading, spacing: 4) {
            Text(req.deviceName)
              .font(.headline)
            if let location = req.approximateLocation, !location.isEmpty {
              Text(location)
                .font(.caption)
                .foregroundColor(.secondary)
            }
          }
          .padding(.vertical, 2)
        }
      }
    }

    if model.status == "request_received" {
      Section(header: Text(String(localized: "e2ee.pairing.incomingRequestHeader", bundle: .lody))) {
        if let label = model.peerDeviceLabel {
          Text(label).font(.headline)
        }
        if let safety = model.safetyNumber {
          Text(safety)
            .font(.system(.callout, design: .monospaced))
        }
        Button {
          model.decideApprover(approve: true)
        } label: {
          Text(String(localized: "e2ee.pairing.approveButton", bundle: .lody))
            .fontWeight(.semibold)
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .accessibilityIdentifier("e2ee-pairing-approve-button")

        Button(role: .destructive) {
          model.decideApprover(approve: false)
        } label: {
          Text(String(localized: "e2ee.pairing.declineButton", bundle: .lody))
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .accessibilityIdentifier("e2ee-pairing-decline-button")
      }
    }
  }
}

/// Native controller hosting bidirectional E2EE 0.21 28-character Crockford & QR device pairing.
@MainActor
final class E2EEPairingController: UIViewController {
  private let model: E2EEPairingModel
  private var hostingController: UIHostingController<E2EEPairingView>?

  init(
    initialMode: E2EEPairingModel.Mode = .requester,
    workspaceId: String? = nil,
    initialCode: String? = nil,
    previewMode: Bool = false
  ) {
    let pendingCode = initialCode ?? E2EESessionStore.shared.consumePendingPairing()?.code
    self.model = E2EEPairingModel(
      initialMode: initialMode,
      workspaceId: workspaceId,
      initialCode: pendingCode,
      previewMode: previewMode
    )
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "e2ee.pairing.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemGroupedBackground
    let hosting = UIHostingController(rootView: E2EEPairingView(model: model))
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
    model.loadPendingAutoPair()
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    model.stopPolling()
  }
}
