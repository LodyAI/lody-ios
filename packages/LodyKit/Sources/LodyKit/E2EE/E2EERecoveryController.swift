import LodyCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum RecoveryAuthMethod: String, CaseIterable, Identifiable {
  case password
  case file
  case passkey
  var id: String { rawValue }
}

extension DataRuntime {
  /// Recovery work gets its full contract deadline. Passkey work adds up to three system
  /// prompts (unlock, register, prove), each of which waits for a person for up to 120 s.
  func performRecovery(_ params: RuntimeContract.E2eeRecoveryParams) async throws -> RuntimeContract.E2eeRecoveryResult {
    typealias Call = RuntimeContract.Calls.E2eeRecovery
    let usesPasskey = params.method == .passkey || params.operation == .vaultAddPasskey
    let prompts = usesPasskey ? 3 * RuntimeContract.HostCalls.E2eePasskey.timeout : 0
    return try await performE2EE(Call.self, params, timeout: Call.timeout + prompts)
  }
}

@MainActor
final class E2EERecoveryModel: ObservableObject {
  @Published var vaultPlan: RuntimeContract.E2eeRecoveryVaultPlan?
  @Published var isLoadingPlan = false
  @Published var setupMethod: RecoveryAuthMethod = .password
  @Published var setupPassword = ""
  @Published var setupFileBase64 = ""
  @Published var setupFileName: String?
  @Published var setupPasskeyLabel = UIDevice.current.name
  @Published var restoreMethod: RecoveryAuthMethod = .password
  @Published var restorePassword = ""
  @Published var restoreFileBase64 = ""
  @Published var restoreFileName: String?
  @Published var replaceMethod: RecoveryAuthMethod = .password
  @Published var replacePassword = ""
  @Published var replaceFileBase64 = ""
  @Published var replaceFileName: String?
  @Published var replacePasskeyLabel = UIDevice.current.name
  @Published var replaceCompromised = false
  @Published var passkeys: [RuntimeContract.E2eeRecoveryPasskeySummary] = []
  @Published var securityEvents: [RuntimeContract.E2eeSecurityEventSummary] = []
  @Published var isBusy = false
  @Published var statusMessage: String?
  @Published var errorMessage: String?

  private let workspaceId: String?
  private let previewMode: Bool
  let onExportData: @MainActor @Sendable (Data, String, @escaping @MainActor @Sendable (Bool) -> Void) -> Void
  let onPickImportFile: @MainActor @Sendable (@escaping @MainActor @Sendable (String, Data) -> Void) -> Void

  init(
    workspaceId: String?,
    previewMode: Bool = false,
    onExportData: @escaping @MainActor @Sendable (Data, String, @escaping @MainActor @Sendable (Bool) -> Void) -> Void,
    onPickImportFile: @escaping @MainActor @Sendable (@escaping @MainActor @Sendable (String, Data) -> Void) -> Void
  ) {
    self.workspaceId = workspaceId
    self.previewMode = previewMode
    self.onExportData = onExportData
    self.onPickImportFile = onPickImportFile
    if previewMode {
      self.vaultPlan = RuntimeContract.E2eeRecoveryVaultPlan(
        hasVault: true,
        replacing: false,
        hasPassword: true,
        hasFile: false,
        passkeyCount: 0,
        passkeySupported: false,
        vaultId: "preview-vault",
        workspaces: [
          RuntimeContract.E2eeRecoveryVaultWorkspaceStatus(
            workspaceId: workspaceId ?? "ws-preview",
            name: "Preview Workspace",
            genesisHash: String(repeating: "a", count: 64),
            covered: true,
            backedUp: true
          ),
        ]
      )
    }
  }

  var passkeySupported: Bool {
    vaultPlan?.passkeySupported == true
  }

  /// Whether this device has confirmed the backup. `false` is not "no backup": the plan reads
  /// this device's own journal, so a backup made elsewhere is simply unverified here.
  var isCurrentWorkspaceBackedUp: Bool {
    guard let plan = vaultPlan else { return false }
    if let workspaceId {
      return plan.workspaces.first(where: { $0.workspaceId == workspaceId })?.backedUp == true
    }
    return plan.workspaces.contains(where: { $0.backedUp })
  }

  var needsLegacyFilePassword: Bool {
    guard restoreMethod == .file, !restoreFileBase64.isEmpty,
          let data = Data(base64Encoded: restoreFileBase64),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let version = obj["v"] as? Int,
          let kind = obj["kind"] as? String else {
      return false
    }
    return version == 2 && kind == "lody-e2ee-recovery-bundle"
  }

  func loadPlan() {
    guard !previewMode, !isLoadingPlan else { return }
    isLoadingPlan = true
    Task { @MainActor in
      defer { isLoadingPlan = false }
      guard let runtime = DataRuntime.current else { return }
      do {
        let result = try await runtime.performRecovery(
          RuntimeContract.E2eeRecoveryParams(
            operation: .vaultPlan,
            workspaceId: workspaceId
          )
        )
        if result.ok, let plan = result.vaultPlan {
          vaultPlan = plan
          if plan.passkeySupported != true {
            if setupMethod == .passkey { setupMethod = .password }
            if restoreMethod == .passkey { restoreMethod = .password }
            if replaceMethod == .passkey { replaceMethod = .password }
          }
        }
        let eventsResult = try await runtime.performRecovery(
          RuntimeContract.E2eeRecoveryParams(operation: .vaultSecurityEvents)
        )
        if eventsResult.ok, let events = eventsResult.securityEvents {
          securityEvents = events
        }
      } catch {
        // Non-fatal: keep setup/restore usable even if plan query fails.
      }
    }
  }

  func pickFileForReplace() {
    onPickImportFile { [weak self] name, data in
      self?.replaceFileName = name
      self?.replaceFileBase64 = data.base64EncodedString()
      self?.errorMessage = nil
    }
  }

  func pickFileForSetup() {
    onPickImportFile { [weak self] name, data in
      self?.setupFileName = name
      self?.setupFileBase64 = data.base64EncodedString()
      self?.errorMessage = nil
    }
  }

  func pickFileForRestore() {
    onPickImportFile { [weak self] name, data in
      self?.restoreFileName = name
      self?.restoreFileBase64 = data.base64EncodedString()
      self?.errorMessage = nil
    }
  }

  var canSubmitSetup: Bool {
    guard !isBusy else { return false }
    switch setupMethod {
    case .password:
      return !setupPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .file:
      if vaultPlan?.hasVault == true {
        return !setupFileBase64.isEmpty
      }
      return true
    case .passkey:
      return passkeySupported
    }
  }

  private func contractMethod(_ method: RecoveryAuthMethod) -> RuntimeContract.E2eeRecoveryParamsMethod {
    switch method {
    case .password: return .password
    case .file: return .file
    case .passkey: return .passkey
    }
  }

  func setupCloudVault() {
    guard canSubmitSetup else { return }
    isBusy = true
    errorMessage = nil
    statusMessage = nil
    let method = setupMethod
    let password = setupPassword
    let existingFileBase64 = setupFileBase64
    Task { @MainActor in
      defer {
        isBusy = false
        setupPassword = ""
        setupFileBase64 = ""
      }
      if previewMode {
        if method == .file {
          onExportData(Data("preview-recovery-file".utf8), "lody-recovery-preview.lody-recovery") { [weak self = self] saved in
            if saved {
              self?.statusMessage = String(localized: "e2ee.recovery.vaultSetupSuccess", bundle: .lody)
            }
          }
        } else {
          statusMessage = String(localized: "e2ee.recovery.vaultSetupSuccess", bundle: .lody)
        }
        return
      }
      do {
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        let result = try await runtime.performRecovery(
          RuntimeContract.E2eeRecoveryParams(
            operation: .vaultSetup,
            workspaceId: workspaceId,
            fileBase64: method == .file && !existingFileBase64.isEmpty ? existingFileBase64 : nil,
            password: method == .password ? password : nil,
            method: contractMethod(method),
            passkeyLabel: method == .passkey ? setupPasskeyLabel : nil
          )
        )
        guard result.ok else {
          errorMessage = E2EERecoveryMessage.text(code: result.errorCode)
          return
        }
        if let fileBase64 = result.fileBase64, let data = Data(base64Encoded: fileBase64) {
          let fileName = result.fileName ?? "lody-recovery.lody-recovery"
          onExportData(data, fileName) { [weak self = self] saved in
            if saved {
              self?.statusMessage = String(localized: "e2ee.recovery.vaultSetupSuccess", bundle: .lody)
              self?.loadPlan()
            }
          }
        } else {
          statusMessage = result.summary ?? String(localized: "e2ee.recovery.vaultSetupSuccess", bundle: .lody)
          loadPlan()
        }
      } catch {
        errorMessage = E2EERecoveryMessage.text(for: error)
      }
    }
  }

  var canSubmitRestore: Bool {
    guard !isBusy else { return false }
    switch restoreMethod {
    case .password:
      return !restorePassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .file:
      if restoreFileBase64.isEmpty { return false }
      if needsLegacyFilePassword {
        return !restorePassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      }
      return true
    case .passkey:
      return passkeySupported
    }
  }

  func restoreFromCloudVault() {
    guard canSubmitRestore else { return }
    isBusy = true
    errorMessage = nil
    statusMessage = nil
    let method = restoreMethod
    let password = restorePassword
    let fileBase64 = restoreFileBase64
    Task { @MainActor in
      defer {
        isBusy = false
        restorePassword = ""
      }
      if previewMode {
        statusMessage = String(localized: "e2ee.recovery.restoreSuccess", bundle: .lody)
        return
      }
      do {
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        let result = try await runtime.performRecovery(
          RuntimeContract.E2eeRecoveryParams(
            operation: .vaultRestore,
            workspaceId: workspaceId,
            fileBase64: method == .file ? fileBase64 : nil,
            password: !password.isEmpty ? password : nil,
            method: contractMethod(method)
          )
        )
        if result.ok {
          restoreFileBase64 = ""
          statusMessage = result.summary ?? String(localized: "e2ee.recovery.restoreSuccess", bundle: .lody)
          loadPlan()
        } else {
          errorMessage = E2EERecoveryMessage.text(code: result.errorCode)
        }
      } catch {
        errorMessage = E2EERecoveryMessage.text(for: error)
      }
    }
  }

  func addPasskeyToVault() {
    guard !isBusy, passkeySupported else { return }
    isBusy = true
    errorMessage = nil
    statusMessage = nil
    let unlockMethod = setupMethod
    let password = setupPassword
    let fileBase64 = setupFileBase64
    let label = setupPasskeyLabel
    Task { @MainActor in
      defer { isBusy = false }
      guard !previewMode else {
        statusMessage = String(localized: "e2ee.recovery.passkeyAdded", bundle: .lody)
        return
      }
      do {
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        let result = try await runtime.performRecovery(
          RuntimeContract.E2eeRecoveryParams(
            operation: .vaultAddPasskey,
            fileBase64: unlockMethod == .file && !fileBase64.isEmpty ? fileBase64 : nil,
            password: unlockMethod == .password && !password.isEmpty ? password : nil,
            method: contractMethod(unlockMethod),
            passkeyLabel: label
          )
        )
        if result.ok {
          passkeys = result.passkeys ?? passkeys
          statusMessage = String(localized: "e2ee.recovery.passkeyAdded", bundle: .lody)
          loadPlan()
        } else {
          errorMessage = E2EERecoveryMessage.text(code: result.errorCode)
        }
      } catch {
        errorMessage = E2EERecoveryMessage.text(for: error)
      }
    }
  }

  func removePasskeyFromVault(entryId: String) {
    guard !isBusy else { return }
    isBusy = true
    errorMessage = nil
    statusMessage = nil
    let unlockMethod = setupMethod
    let password = setupPassword
    let fileBase64 = setupFileBase64
    Task { @MainActor in
      defer { isBusy = false }
      guard !previewMode else { return }
      do {
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        let result = try await runtime.performRecovery(
          RuntimeContract.E2eeRecoveryParams(
            operation: .vaultRemovePasskey,
            fileBase64: unlockMethod == .file && !fileBase64.isEmpty ? fileBase64 : nil,
            password: unlockMethod == .password && !password.isEmpty ? password : nil,
            method: contractMethod(unlockMethod),
            entryId: entryId
          )
        )
        if result.ok {
          passkeys = result.passkeys ?? []
          statusMessage = String(localized: "e2ee.recovery.passkeyRemoved", bundle: .lody)
          loadPlan()
        } else {
          errorMessage = E2EERecoveryMessage.text(code: result.errorCode)
        }
      } catch {
        errorMessage = E2EERecoveryMessage.text(for: error)
      }
    }
  }

  func startOrContinueVaultReplacement() {
    guard !isBusy else { return }
    let isReplacing = vaultPlan?.replacing == true
    let method = replaceMethod
    let password = replacePassword
    let fileBase64 = replaceFileBase64
    let label = replacePasskeyLabel
    let compromised = replaceCompromised
    if method == .password && password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return
    }
    if isReplacing && method == .file && fileBase64.isEmpty {
      return
    }
    isBusy = true
    errorMessage = nil
    statusMessage = nil
    Task { @MainActor in
      defer {
        isBusy = false
        replacePassword = ""
        replaceFileBase64 = ""
      }
      guard !previewMode else {
        statusMessage = String(localized: "e2ee.recovery.replaceSuccess", bundle: .lody)
        return
      }
      do {
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        let result = try await runtime.performRecovery(
          RuntimeContract.E2eeRecoveryParams(
            operation: isReplacing ? .vaultContinueReplacement : .vaultReplace,
            workspaceId: workspaceId,
            fileBase64: isReplacing && method == .file ? fileBase64 : nil,
            password: method == .password ? password : nil,
            method: contractMethod(method),
            passkeyLabel: method == .passkey ? label : nil,
            compromised: compromised
          )
        )
        if let exportBase64 = result.fileBase64, let data = Data(base64Encoded: exportBase64) {
          let name = result.fileName ?? "lody-recovery-replacement.lody-recovery"
          onExportData(data, name) { [weak self = self] _ in
            self?.loadPlan()
          }
        }
        if result.ok {
          statusMessage = result.summary ?? String(localized: "e2ee.recovery.replaceSuccess", bundle: .lody)
          loadPlan()
        } else {
          errorMessage = E2EERecoveryMessage.text(code: result.errorCode)
          loadPlan()
        }
      } catch {
        errorMessage = E2EERecoveryMessage.text(for: error)
      }
    }
  }

  func abandonVaultReplacement() {
    guard !isBusy else { return }
    isBusy = true
    errorMessage = nil
    statusMessage = nil
    Task { @MainActor in
      defer { isBusy = false }
      guard !previewMode else { return }
      do {
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        let result = try await runtime.performRecovery(
          RuntimeContract.E2eeRecoveryParams(
            operation: .vaultAbandonReplacement,
            workspaceId: workspaceId
          )
        )
        if result.ok {
          statusMessage = result.summary ?? String(localized: "e2ee.recovery.replaceAbandoned", bundle: .lody)
          loadPlan()
        } else {
          errorMessage = E2EERecoveryMessage.text(code: result.errorCode)
        }
      } catch {
        errorMessage = E2EERecoveryMessage.text(for: error)
      }
    }
  }
}

private struct E2EERecoveryView: View {
  @ObservedObject var model: E2EERecoveryModel

  var body: some View {
    Form {
      if let status = model.statusMessage {
        Section {
          Label(status, systemImage: "checkmark.circle.fill")
            .foregroundColor(.green)
            .font(.footnote)
            .accessibilityIdentifier("e2ee-recovery-status-banner")
        }
      }
      if let error = model.errorMessage {
        Section {
          Text(error)
            .foregroundColor(.red)
            .font(.footnote)
        }
      }

      Section(header: Text(String(localized: "e2ee.recovery.vaultStatusHeader", bundle: .lody))) {
        if model.isLoadingPlan && model.vaultPlan == nil {
          HStack {
            Spacer()
            ProgressView()
            Spacer()
          }
        } else if let plan = model.vaultPlan {
          HStack {
            Text(String(localized: "e2ee.recovery.vaultStateLabel", bundle: .lody))
            Spacer()
            Text(
              plan.hasVault
                ? String(localized: "e2ee.recovery.vaultStateConfigured", bundle: .lody)
                : String(localized: "e2ee.recovery.vaultStateNotConfigured", bundle: .lody)
            )
            .foregroundColor(plan.hasVault ? .green : .secondary)
          }
          if plan.hasVault {
            HStack {
              Text(String(localized: "e2ee.recovery.vaultMethodsLabel", bundle: .lody))
              Spacer()
              Text(methodsDescription(plan))
                .foregroundColor(.secondary)
            }
            HStack {
              Text(String(localized: "e2ee.recovery.workspaceBackupLabel", bundle: .lody))
              Spacer()
              Text(
                model.isCurrentWorkspaceBackedUp
                  ? String(localized: "e2ee.recovery.workspaceBackedUp", bundle: .lody)
                  : String(localized: "e2ee.recovery.workspaceUnverified", bundle: .lody)
              )
              .foregroundColor(model.isCurrentWorkspaceBackedUp ? .green : .secondary)
            }
          }
        }
      }

      Section(
        header: Text(String(localized: "e2ee.recovery.exportHeader", bundle: .lody)),
        footer: Text(String(localized: "e2ee.recovery.exportFooter", bundle: .lody))
      ) {
        Picker(
          String(localized: "e2ee.recovery.methodLabel", bundle: .lody),
          selection: $model.setupMethod
        ) {
          Text(String(localized: "e2ee.recovery.methodPassword", bundle: .lody))
            .tag(RecoveryAuthMethod.password)
          Text(String(localized: "e2ee.recovery.methodFile", bundle: .lody))
            .tag(RecoveryAuthMethod.file)
          if model.passkeySupported {
            Text(String(localized: "e2ee.recovery.methodPasskey", bundle: .lody))
              .tag(RecoveryAuthMethod.passkey)
          }
        }
        .pickerStyle(.segmented)

        if model.setupMethod == .password {
          SecureField(
            String(localized: "e2ee.create.passwordPlaceholder", bundle: .lody),
            text: $model.setupPassword
          )
          .accessibilityIdentifier("e2ee-recovery-export-password")
        } else if model.setupMethod == .passkey {
          if model.vaultPlan?.hasVault != true {
            TextField(
              String(localized: "e2ee.recovery.passkeyLabelPlaceholder", bundle: .lody),
              text: $model.setupPasskeyLabel
            )
            .accessibilityIdentifier("e2ee-recovery-passkey-label")
          }
        } else if model.vaultPlan?.hasVault == true {
          Button(action: model.pickFileForSetup) {
            HStack {
              Label(
                model.setupFileName ?? String(localized: "e2ee.recovery.pickFileButton", bundle: .lody),
                systemImage: "doc.badge.plus"
              )
              Spacer()
            }
            .frame(minHeight: 44)
          }
        }

        Button(action: model.setupCloudVault) {
          Label(
            String(localized: "e2ee.recovery.exportButton", bundle: .lody),
            systemImage: "icloud.and.arrow.up"
          )
          .frame(minHeight: 44)
        }
        .disabled(!model.canSubmitSetup)
        .accessibilityIdentifier("e2ee-recovery-export-button")
      }

      Section(
        header: Text(String(localized: "e2ee.recovery.importHeader", bundle: .lody)),
        footer: Text(String(localized: "e2ee.recovery.importFooter", bundle: .lody))
      ) {
        Picker(
          String(localized: "e2ee.recovery.methodLabel", bundle: .lody),
          selection: $model.restoreMethod
        ) {
          Text(String(localized: "e2ee.recovery.methodPassword", bundle: .lody))
            .tag(RecoveryAuthMethod.password)
          Text(String(localized: "e2ee.recovery.methodFile", bundle: .lody))
            .tag(RecoveryAuthMethod.file)
          if model.passkeySupported {
            Text(String(localized: "e2ee.recovery.methodPasskey", bundle: .lody))
              .tag(RecoveryAuthMethod.passkey)
          }
        }
        .pickerStyle(.segmented)

        if model.restoreMethod == .file {
          Button(action: model.pickFileForRestore) {
            HStack {
              Label(
                model.restoreFileName ?? String(localized: "e2ee.recovery.pickFileButton", bundle: .lody),
                systemImage: "doc.badge.plus"
              )
              Spacer()
            }
            .frame(minHeight: 44)
          }
          .accessibilityIdentifier("e2ee-recovery-pick-button")
        }

        if model.restoreMethod == .password || model.needsLegacyFilePassword {
          SecureField(
            String(localized: "e2ee.create.passwordPlaceholder", bundle: .lody),
            text: $model.restorePassword
          )
          .accessibilityIdentifier("e2ee-recovery-import-password")
        }

        Button(action: model.restoreFromCloudVault) {
          HStack {
            Spacer()
            if model.isBusy { ProgressView().padding(.trailing, 6) }
            Text(String(localized: "e2ee.recovery.restoreButton", bundle: .lody))
              .fontWeight(.semibold)
            Spacer()
          }
          .frame(minHeight: 44)
        }
        .disabled(!model.canSubmitRestore)
        .accessibilityIdentifier("e2ee-recovery-restore-button")
      }

      if let plan = model.vaultPlan, plan.hasVault {
        if model.passkeySupported {
          Section(header: Text(String(localized: "e2ee.recovery.passkeysHeader", bundle: .lody))) {
            TextField(
              String(localized: "e2ee.recovery.passkeyLabelPlaceholder", bundle: .lody),
              text: $model.setupPasskeyLabel
            )
            Button(action: model.addPasskeyToVault) {
              Label(
                String(localized: "e2ee.recovery.addPasskeyButton", bundle: .lody),
                systemImage: "person.badge.key"
              )
              .frame(minHeight: 44)
            }
            .disabled(model.isBusy)
            .accessibilityIdentifier("e2ee-recovery-add-passkey-button")

            ForEach(model.passkeys, id: \.entryId) { passkey in
              HStack {
                Text(passkey.label)
                Spacer()
                Button(role: .destructive) {
                  model.removePasskeyFromVault(entryId: passkey.entryId)
                } label: {
                  Text(String(localized: "e2ee.recovery.removePasskeyButton", bundle: .lody))
                }
                .disabled(model.isBusy)
              }
              .frame(minHeight: 44)
            }
          }
        }

        Section(
          header: Text(String(localized: "e2ee.recovery.replaceHeader", bundle: .lody)),
          footer: Text(String(localized: "e2ee.recovery.replaceFooter", bundle: .lody))
        ) {
          Picker(
            String(localized: "e2ee.recovery.methodLabel", bundle: .lody),
            selection: $model.replaceMethod
          ) {
            Text(String(localized: "e2ee.recovery.methodPassword", bundle: .lody))
              .tag(RecoveryAuthMethod.password)
            Text(String(localized: "e2ee.recovery.methodFile", bundle: .lody))
              .tag(RecoveryAuthMethod.file)
            if model.passkeySupported {
              Text(String(localized: "e2ee.recovery.methodPasskey", bundle: .lody))
                .tag(RecoveryAuthMethod.passkey)
            }
          }
          .pickerStyle(.segmented)

          if model.replaceMethod == .password {
            SecureField(
              String(localized: "e2ee.create.passwordPlaceholder", bundle: .lody),
              text: $model.replacePassword
            )
          } else if model.replaceMethod == .file && plan.replacing {
            Button(action: model.pickFileForReplace) {
              HStack {
                Label(
                  model.replaceFileName ?? String(localized: "e2ee.recovery.pickFileButton", bundle: .lody),
                  systemImage: "doc.badge.plus"
                )
                Spacer()
              }
              .frame(minHeight: 44)
            }
          } else if model.replaceMethod == .passkey && !plan.replacing {
            TextField(
              String(localized: "e2ee.recovery.passkeyLabelPlaceholder", bundle: .lody),
              text: $model.replacePasskeyLabel
            )
          }

          Toggle(
            String(localized: "e2ee.recovery.replaceCompromisedToggle", bundle: .lody),
            isOn: $model.replaceCompromised
          )

          Button(action: model.startOrContinueVaultReplacement) {
            Label(
              plan.replacing
                ? String(localized: "e2ee.recovery.continueReplaceButton", bundle: .lody)
                : String(localized: "e2ee.recovery.replaceButton", bundle: .lody),
              systemImage: "arrow.triangle.2.circlepath"
            )
            .frame(minHeight: 44)
          }
          .disabled(model.isBusy)
          .accessibilityIdentifier("e2ee-recovery-replace-button")

          if plan.replacing {
            Button(role: .destructive, action: model.abandonVaultReplacement) {
              Label(
                String(localized: "e2ee.recovery.abandonReplaceButton", bundle: .lody),
                systemImage: "xmark.circle"
              )
              .frame(minHeight: 44)
            }
            .disabled(model.isBusy)
            .accessibilityIdentifier("e2ee-recovery-abandon-replace-button")
          }
        }
      }

      if !model.securityEvents.isEmpty {
        Section(header: Text(String(localized: "e2ee.recovery.securityEventsHeader", bundle: .lody))) {
          ForEach(Array(model.securityEvents.enumerated()), id: \.offset) { _, event in
            HStack {
              Text(securityEventTitle(event.kind))
              Spacer()
              Text(
                Date(timeIntervalSince1970: Double(event.occurredAt) / 1000.0),
                style: .relative
              )
              .font(.caption)
              .foregroundColor(.secondary)
            }
          }
        }
      }
    }
  }

  private func securityEventTitle(_ kind: RuntimeContract.E2eeSecurityEventSummaryKind) -> String {
    switch kind {
    case .personalDeviceRecovered:
      return String(localized: "e2ee.recovery.eventRecovered", bundle: .lody)
    case .vaultReplacementReserved:
      return String(localized: "e2ee.recovery.eventReplaceReserved", bundle: .lody)
    case .vaultReplacementFinished:
      return String(localized: "e2ee.recovery.eventReplaceFinished", bundle: .lody)
    }
  }

  private func methodsDescription(_ plan: RuntimeContract.E2eeRecoveryVaultPlan) -> String {
    var parts: [String] = []
    if plan.hasPassword {
      parts.append(String(localized: "e2ee.recovery.methodPassword", bundle: .lody))
    }
    if plan.hasFile {
      parts.append(String(localized: "e2ee.recovery.methodFile", bundle: .lody))
    }
    if plan.passkeyCount > 0 {
      parts.append(String(localized: "e2ee.recovery.methodPasskey", bundle: .lody))
    }
    return parts.isEmpty ? "—" : parts.joined(separator: " · ")
  }
}

/// Native iOS 16.4+ Cloud Recovery Vault screen supporting upstream Argon2id
/// Recovery Password, binary `vault-v1` Recovery File, and legacy `.lodykey.json`
/// bundles via `UIDocumentPickerViewController` (temporary export files use
/// `.completeFileProtection` and are deleted immediately).
@MainActor
final class E2EERecoveryController: UIViewController, UIDocumentPickerDelegate {
  private let workspaceId: String?
  private let previewMode: Bool
  private var model: E2EERecoveryModel!
  private var hostingController: UIHostingController<E2EERecoveryView>?
  private var tempExportURL: URL?
  private var exportCompletion: (@MainActor @Sendable (Bool) -> Void)?
  private var importCompletion: (@MainActor @Sendable (String, Data) -> Void)?

  init(workspaceId: String? = nil, previewMode: Bool = false) {
    self.workspaceId = workspaceId
    self.previewMode = previewMode
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "e2ee.recovery.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    cleanupTempExportFile()
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemGroupedBackground
    model = E2EERecoveryModel(
      workspaceId: workspaceId,
      previewMode: previewMode,
      onExportData: { [weak self] data, fileName, completion in
        self?.presentExport(data: data, fileName: fileName, completion: completion)
      },
      onPickImportFile: { [weak self] completion in
        self?.presentImport(completion: completion)
      }
    )
    let hosting = UIHostingController(rootView: E2EERecoveryView(model: model))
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
    model.loadPlan()
  }

  private func presentExport(
    data: Data,
    fileName: String,
    completion: @escaping @MainActor @Sendable (Bool) -> Void
  ) {
    if previewMode {
      completion(true)
      return
    }
    cleanupTempExportFile()
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("lody-e2ee-recovery-\(UUID().uuidString)", isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      let url = dir.appendingPathComponent(fileName)
      try data.write(to: url, options: [.atomic, .completeFileProtection])
      tempExportURL = url
      exportCompletion = completion
      importCompletion = nil
      let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
      picker.delegate = self
      present(picker, animated: true)
    } catch {
      cleanupTempExportFile()
      completion(false)
    }
  }

  private func presentImport(completion: @escaping @MainActor @Sendable (String, Data) -> Void) {
    if previewMode {
      completion("lody-recovery-preview.lody-recovery", Data("preview-recovery-file".utf8))
      return
    }
    importCompletion = completion
    exportCompletion = nil
    let picker = UIDocumentPickerViewController(
      forOpeningContentTypes: [.data, .item, .json],
      asCopy: true
    )
    picker.delegate = self
    present(picker, animated: true)
  }

  nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    Task { @MainActor [weak self] in
      guard let self else { return }
      if let done = self.exportCompletion {
        self.exportCompletion = nil
        self.cleanupTempExportFile()
        done(!urls.isEmpty)
        return
      }
      if let done = self.importCompletion, let url = urls.first {
        self.importCompletion = nil
        if let data = try? Data(contentsOf: url) {
          done(url.lastPathComponent, data)
        }
      }
    }
  }

  nonisolated func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    Task { @MainActor [weak self] in
      guard let self else { return }
      self.cleanupTempExportFile()
      let done = self.exportCompletion
      self.exportCompletion = nil
      self.importCompletion = nil
      done?(false)
    }
  }

  private func cleanupTempExportFile() {
    guard let url = tempExportURL else { return }
    tempExportURL = nil
    try? FileManager.default.removeItem(at: url)
    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
  }
}
