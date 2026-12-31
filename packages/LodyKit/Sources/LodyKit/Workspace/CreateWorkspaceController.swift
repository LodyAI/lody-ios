import LodyCore
import SwiftUI
import UIKit

enum WorkspaceCreationKind: String, CaseIterable, Sendable {
  case standard
  case encrypted
}

/// The host decides which creation options the current runtime supports.
@MainActor
final class CreateWorkspaceModel: ObservableObject {
  enum Step: Equatable {
    case form
    case recovery(RuntimeContract.E2eeCreateWorkspaceResult)
  }

  let allowEncrypted: Bool
  @Published var kind: WorkspaceCreationKind {
    didSet {
      if !allowEncrypted && kind != .standard {
        kind = .standard
      }
    }
  }
  let requiresRecoveryPassword: Bool
  @Published var workspaceName = ""
  @Published var recoveryPassword = ""
  @Published var confirmPassword = ""
  @Published var availability: WorkspaceCreationAvailability?
  @Published var isCheckingAvailability = false
  @Published var isSubmitting = false {
    didSet {
      if isSubmitting != oldValue {
        onSubmittingChanged?(isSubmitting)
      }
    }
  }
  @Published var errorMessage: String?
  @Published var step: Step = .form
  @Published var recoverySaved = false

  var onStepChanged: (@MainActor (Step) -> Void)?
  var onSubmittingChanged: (@MainActor (Bool) -> Void)?
  var onStandardFailed: (@MainActor (String) -> Void)?

  @Published private var pendingSlot: String?
  private let hasPendingCreation: @MainActor (String) async -> Bool
  private let checkAvailability: @MainActor () async -> WorkspaceCreationAvailability?
  private let createStandardAction: @MainActor (String) async throws -> AuthWorkspace
  private let createEncryptedAction: @MainActor (RuntimeContract.E2eeCreateWorkspaceParams) async throws -> RuntimeContract.E2eeCreateWorkspaceResult
  let onExportRecovery: @MainActor (String, String, @escaping @MainActor (RuntimeContract.E2eeSaveFileResult) -> Void) -> Void
  let onStandardComplete: @MainActor (AuthWorkspace) -> Void
  let onEncryptedComplete: @MainActor (RuntimeContract.E2eeCreateWorkspaceResult) -> Void

  init(
    requiresRecoveryPassword: Bool = true,
    initialKind: WorkspaceCreationKind = .standard,
    allowEncrypted: Bool = false,
    initialAvailability: WorkspaceCreationAvailability? = nil,
    checkAvailability: @escaping @MainActor () async -> WorkspaceCreationAvailability? = { nil },
    hasPendingCreation: @escaping @MainActor (String) async -> Bool = { _ in false },
    createStandardAction: @escaping @MainActor (String) async throws -> AuthWorkspace,
    createEncryptedAction: @escaping @MainActor (RuntimeContract.E2eeCreateWorkspaceParams) async throws -> RuntimeContract.E2eeCreateWorkspaceResult,
    onExportRecovery: @escaping @MainActor (String, String, @escaping @MainActor (RuntimeContract.E2eeSaveFileResult) -> Void) -> Void,
    onStandardComplete: @escaping @MainActor (AuthWorkspace) -> Void,
    onEncryptedComplete: @escaping @MainActor (RuntimeContract.E2eeCreateWorkspaceResult) -> Void
  ) {
    self.requiresRecoveryPassword = requiresRecoveryPassword
    self.allowEncrypted = allowEncrypted
    self.kind = allowEncrypted ? initialKind : .standard
    self.availability = initialAvailability
    self.checkAvailability = checkAvailability
    self.hasPendingCreation = hasPendingCreation
    self.createStandardAction = createStandardAction
    self.createEncryptedAction = createEncryptedAction
    self.onExportRecovery = onExportRecovery
    self.onStandardComplete = onStandardComplete
    self.onEncryptedComplete = onEncryptedComplete
  }

  // Only the WebView can replay an existing sealed request. Billing's pendingWorkspace
  // is not a request identifier and never authorizes a new creation.
  var pendingSlotToCheck: String? {
    guard availability?.canCreateFree == false, kind == .encrypted else { return nil }
    let name = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? nil : E2EEKeychain.pendingCreationSlot(name: name)
  }

  func checkPendingCreation() async {
    pendingSlot = nil
    guard let slot = pendingSlotToCheck, await hasPendingCreation(slot),
          !Task.isCancelled, slot == pendingSlotToCheck else { return }
    pendingSlot = slot
  }

  var canResume: Bool {
    pendingSlot != nil && pendingSlot == pendingSlotToCheck
  }

  var isBlockedByLimit: Bool {
    availability?.canCreateFree == false && !canResume
  }

  static func normalizedPassword(_ raw: String) -> String {
    raw.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  var normalizedRecoveryPassword: String {
    Self.normalizedPassword(recoveryPassword)
  }

  var normalizedConfirmPassword: String {
    Self.normalizedPassword(confirmPassword)
  }

  var passwordTooShort: Bool {
    allowEncrypted
      && kind == .encrypted
      && !normalizedRecoveryPassword.isEmpty
      && normalizedRecoveryPassword.unicodeScalars.count < E2EERecoveryDraft.passwordLength
  }

  var passwordMismatch: Bool {
    allowEncrypted
      && kind == .encrypted
      && !normalizedRecoveryPassword.isEmpty
      && !normalizedConfirmPassword.isEmpty
      && normalizedRecoveryPassword != normalizedConfirmPassword
  }

  var canSubmit: Bool {
    let trimmed = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !isSubmitting, !isBlockedByLimit else { return false }
    if !allowEncrypted || kind == .standard { return true }
    if requiresRecoveryPassword || !normalizedRecoveryPassword.isEmpty || !normalizedConfirmPassword.isEmpty {
      guard normalizedRecoveryPassword.unicodeScalars.count >= E2EERecoveryDraft.passwordLength else { return false }
      return normalizedRecoveryPassword == normalizedConfirmPassword
    }
    return false
  }

  func loadAvailability() async {
    guard !isCheckingAvailability else { return }
    isCheckingAvailability = true
    defer { isCheckingAvailability = false }
    if let next = await checkAvailability() {
      availability = next
    }
  }

  func submit() {
    guard canSubmit else { return }
    let name = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
    isSubmitting = true
    errorMessage = nil

    if !allowEncrypted || kind == .standard {
      Task { @MainActor in
        defer { isSubmitting = false }
        do {
          let created = try await createStandardAction(name)
          onStandardComplete(created)
        } catch {
          if let failure = error as? AuthFailure,
             let code = failure.code?.lowercased(),
             code.contains("limit") {
            errorMessage = String(localized: "workspace.create.freeLimitGeneric", bundle: .lody)
          } else {
            errorMessage = String(localized: "workspace.create.failed", bundle: .lody)
          }
          if let errorMessage { onStandardFailed?(errorMessage) }
        }
      }
      return
    }

    let params = RuntimeContract.E2eeCreateWorkspaceParams(
      name: name, recoveryPassword: normalizedRecoveryPassword, resumeOnly: canResume ? true : nil
    )
    Task { @MainActor in
      defer { isSubmitting = false }
      do {
        let result = try await createEncryptedAction(params)
        recoveryPassword = ""
        confirmPassword = ""
        step = .recovery(result)
        onStepChanged?(.recovery(result))
      } catch {
        let code = (error as NSError).userInfo[DataRuntime.failureCodeKey] as? String
        if code == "free_workspace_limit_reached" {
          pendingSlot = nil
          errorMessage = isBlockedByLimit ? nil : String(localized: "workspace.create.freeLimitGeneric", bundle: .lody)
        } else {
          // A late availability reply may have arrived before the runtime saved its request.
          if isBlockedByLimit { await checkPendingCreation() }
          if !isBlockedByLimit {
            errorMessage = E2EERecoveryMessage.text(for: error) ?? String(localized: "workspace.create.failed", bundle: .lody)
          }
        }
      }
    }
  }

  func exportRecoveryFile() {
    guard case .recovery(let result) = step,
          let json = result.recoveryBundleJson else { return }
    errorMessage = nil
    let fileName = result.recoveryFileName ?? "lody-recovery-\(String(result.workspaceId.prefix(8))).lodykey.json"
    onExportRecovery(json, fileName) { [weak self] saveResult in
      guard let self else { return }
      if saveResult.ok {
        self.recoverySaved = true
        self.errorMessage = nil
      } else if saveResult.errorCode == "e2ee_recovery_file_cancelled" {
        self.errorMessage = nil
      } else {
        self.errorMessage = E2EERecoveryMessage.text(code: saveResult.errorCode ?? "e2ee_recovery_file_failed")
      }
    }
  }

  func finish() {
    guard case .recovery(let result) = step, recoverySaved else { return }
    onEncryptedComplete(result)
  }
}

struct CreateWorkspaceView: View {
  @ObservedObject var model: CreateWorkspaceModel
  @State private var showsAbout = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  /// For blocks that push the ones below them down, so Reduce Motion changes them at once.
  private var pushing: Animation? { reduceMotion ? nil : .smooth(duration: 0.3) }

  private var trimmedName: String {
    model.workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var monogram: String {
    guard let first = trimmedName.first else { return "" }
    return String(first).uppercased()
  }

  private var submitTitle: String {
    if model.canResume { return String(localized: "common.retry", bundle: .lody) }
    if model.isSubmitting { return E2EEGuide.text("workspace.create.submitting", trimmedName) }
    if trimmedName.isEmpty { return String(localized: "workspace.create.submitButton", bundle: .lody) }
    return E2EEGuide.text("workspace.create.submitNamed", trimmedName)
  }

  private var recoverySaveButtonTitle: String {
    if model.recoverySaved {
      return String(localized: "e2ee.create.recoverySavedButton", bundle: .lody)
    }
    return String(localized: "e2ee.create.saveRecoveryButton", bundle: .lody)
  }

  var body: some View {
    ZStack {
      switch model.step {
      case .form:
        formView.transition(.e2eeSwap)
      case .recovery:
        recoveryView.modifier(E2EEStateTransition())
      }
    }
    .animation(.smooth(duration: 0.3), value: model.step)
    .background(Color(uiColor: .lodyGround).ignoresSafeArea())
  }

  private var formView: some View {
    ScrollView {
      VStack(spacing: 20) {
        // Live workspace monogram preview
        ZStack {
          RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(Color(uiColor: .lodyAccent))
            .frame(width: 64, height: 64)
          if monogram.isEmpty {
            Image(systemName: "building.2.fill")
              .font(.system(size: 26, weight: .semibold))
              .foregroundStyle(Color(uiColor: .systemBackground))
          } else {
            Text(monogram)
              .font(.system(size: 28, weight: .bold, design: .rounded))
              .foregroundStyle(Color(uiColor: .systemBackground))
          }
        }
        .padding(.top, 12)
        .accessibilityHidden(true)

        // Name input card
        VStack(alignment: .leading, spacing: 8) {
          Text(String(localized: "workspace.create.nameSection", bundle: .lody))
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Color(uiColor: .lodySecondary))
            .padding(.leading, 2)

          HStack(spacing: 8) {
            TextField(
              "",
              text: $model.workspaceName,
              prompt: Text(String(localized: "workspace.create.namePlaceholder", bundle: .lody))
                .foregroundColor(Color(uiColor: .placeholderText))
            )
            .font(.system(size: 16))
            .foregroundStyle(Color(uiColor: .lodyInk))
            .tint(Color(uiColor: .lodyAccent))
            .textInputAutocapitalization(.words)
            .autocorrectionDisabled()
            .submitLabel(.done)
            .disabled(model.isSubmitting)
            .onSubmit {
              if model.canSubmit { model.submit() }
            }
            .accessibilityIdentifier("workspace-create-name-field")

            if !model.workspaceName.isEmpty && !model.isSubmitting {
              Button {
                model.workspaceName = ""
              } label: {
                Image(systemName: "xmark.circle.fill")
                  .font(.system(size: 16))
                  .foregroundStyle(Color(uiColor: .tertiaryLabel))
              }
              .buttonStyle(.plain)
            }
          }
          .padding(.horizontal, 14)
          .frame(minHeight: 48)
          .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .fill(Color(uiColor: .tertiarySystemFill))
          )
          .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .strokeBorder(Color(uiColor: .separator), lineWidth: 0.5)
          )
        }

        if model.allowEncrypted {
          accessSection
        }

        if model.isBlockedByLimit, let availability = model.availability {
          HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(Color.orange)
              .accessibilityHidden(true)
            Text(
              String.localizedStringWithFormat(
                String(localized: "workspace.create.freeLimitReached", bundle: .lody),
                availability.current,
                availability.limit
              )
            )
            .font(.footnote)
            .foregroundStyle(Color(uiColor: .lodyInk))
          }
          .padding(14)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .fill(Color.orange.opacity(0.14))
          )
          .accessibilityIdentifier("workspace-create-limit-notice")
          .transition(.opacity)
        }

        if model.allowEncrypted && model.kind == .encrypted {
          VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "e2ee.create.requiredPassword", bundle: .lody))
              .font(.system(size: 13, weight: .medium))
              .foregroundStyle(Color(uiColor: .lodySecondary))
              .padding(.leading, 2)
            Text(String(localized: "e2ee.create.passwordWhy", bundle: .lody))
              .font(.subheadline)
              .foregroundStyle(Color(uiColor: .lodyInk))
              .padding(.leading, 2)

            SecureField(
              "",
              text: $model.recoveryPassword,
              prompt: Text(String(localized: "e2ee.create.passwordPlaceholder", bundle: .lody))
                .foregroundColor(Color(uiColor: .placeholderText))
            )
            .font(.system(size: 16))
            .foregroundStyle(Color(uiColor: .lodyInk))
            .disabled(model.isSubmitting)
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(uiColor: .tertiarySystemFill)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color(uiColor: .separator), lineWidth: 0.5))
            .accessibilityIdentifier("workspace-create-password-field")

            SecureField(
              "",
              text: $model.confirmPassword,
              prompt: Text(String(localized: "e2ee.create.confirmPasswordPlaceholder", bundle: .lody))
                .foregroundColor(Color(uiColor: .placeholderText))
            )
            .font(.system(size: 16))
            .foregroundStyle(Color(uiColor: .lodyInk))
            .disabled(model.isSubmitting)
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(uiColor: .tertiarySystemFill)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color(uiColor: .separator), lineWidth: 0.5))
            .accessibilityIdentifier("workspace-create-confirm-field")

            // An error takes the place of its hint, so nothing below it moves.
            VStack(alignment: .leading, spacing: 4) {
              if model.passwordTooShort {
                Text(E2EEGuide.text("e2ee.create.passwordTooShort", E2EERecoveryDraft.passwordLength))
                  .foregroundStyle(Color.red)
                  .accessibilityIdentifier("workspace-create-password-too-short")
              } else {
                Text(String(localized: "e2ee.create.passwordRule", bundle: .lody))
              }
              if model.passwordMismatch {
                Text(String(localized: "e2ee.create.passwordMismatch", bundle: .lody))
                  .foregroundStyle(Color.red)
              } else {
                Text(String(localized: "e2ee.create.passwordKeep", bundle: .lody))
              }
            }
            .font(.footnote)
            .foregroundStyle(Color(uiColor: .lodySecondary))
            .padding(.leading, 2)
            .animation(.smooth(duration: 0.3), value: model.passwordTooShort)
            .animation(.smooth(duration: 0.3), value: model.passwordMismatch)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .modifier(E2EEStateTransition())
        }

        if let error = model.errorMessage {
          Text(error)
            .font(.footnote)
            .foregroundStyle(Color.red)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .accessibilityIdentifier("workspace-create-error")
            .transition(.opacity)
        }

        Button(action: model.submit) {
          E2EEBusyLabel(title: submitTitle, busy: model.isSubmitting)
            .font(.system(size: 16, weight: .semibold))
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 12)
            .foregroundStyle(model.canSubmit ? Color(uiColor: .systemBackground) : Color(uiColor: .secondaryLabel))
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(
              RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(model.canSubmit ? Color(uiColor: .lodyAccent) : Color(uiColor: .tertiarySystemFill))
            )
        }
        .buttonStyle(.plain)
        .disabled(!model.canSubmit)
        .animation(.smooth(duration: 0.3), value: model.isSubmitting)
        .accessibilityIdentifier("workspace-create-submit-button")
      }
      .padding(.horizontal, 20)
      .padding(.bottom, 28)
      .animation(pushing, value: model.kind)
      .animation(pushing, value: model.isBlockedByLimit)
      .animation(pushing, value: model.errorMessage)
    }
    .onChange(of: model.kind) { _ in UISelectionFeedbackGenerator().selectionChanged() }
    .scrollDismissesKeyboard(.interactively)
    .task(id: model.pendingSlotToCheck) { await model.checkPendingCreation() }
  }

  private var accessSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Text(String(localized: "workspace.create.typeSection", bundle: .lody))
          .font(.system(size: 13, weight: .medium))
        Button { showsAbout = true } label: {
          Image(systemName: "info.circle")
            .font(.system(size: 14))
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(-12)
        .accessibilityLabel(String(localized: "workspace.create.aboutLabel", bundle: .lody))
        .accessibilityIdentifier("workspace-create-about")
        .popover(isPresented: $showsAbout) {
          Text(String(localized: "workspace.create.about", bundle: .lody))
            .font(.subheadline)
            .fixedSize(horizontal: false, vertical: true)
            .padding(16)
            .frame(width: 280)
            .presentationCompactAdaptation(.popover)
        }
        Spacer(minLength: 12)
        Text(String(localized: "workspace.create.permanent", bundle: .lody))
          .font(.footnote)
      }
      .foregroundStyle(Color(uiColor: .lodySecondary))
      .padding(.leading, 2)

      VStack(spacing: 0) {
        kindRow(.standard, symbol: "cloud")
        kindRow(.encrypted, symbol: "lock")
      }
      .background(
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .fill(Color(uiColor: .tertiarySystemFill))
      )
      .accessibilityElement(children: .contain)
      .accessibilityLabel(String(localized: "workspace.create.typeSection", bundle: .lody))
      .accessibilityIdentifier("workspace-create-mode-picker")
    }
  }

  private func kindRow(_ kind: WorkspaceCreationKind, symbol: String) -> some View {
    let selected = model.kind == kind
    let title = kind == .encrypted
      ? String(localized: "workspace.create.typeEncrypted", bundle: .lody)
      : String(localized: "workspace.create.typeStandard", bundle: .lody)
    let detail = kind == .encrypted
      ? String(localized: "workspace.create.encryptedDescription", bundle: .lody)
      : String(localized: "workspace.create.standardDescription", bundle: .lody)
    return Button { model.kind = kind } label: {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 8) {
            Image(systemName: symbol).frame(width: 20)
            Text(title)
          }
          .font(.body.weight(.medium))
          .foregroundStyle(Color(uiColor: .lodyInk))
          VStack(alignment: .leading, spacing: 2) {
            Text(detail).foregroundStyle(Color(uiColor: .lodySecondary))
            if kind == .encrypted {
              Text(String(localized: "workspace.create.noRecovery", bundle: .lody))
                .foregroundStyle(Color(uiColor: .lodyInk))
            }
          }
          .font(.subheadline)
          .multilineTextAlignment(.leading)
          .padding(.leading, 28)
        }
        Spacer(minLength: 0)
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
          .font(.system(size: 22))
          .foregroundStyle(selected ? Color(uiColor: .lodyAccent) : Color(uiColor: .tertiaryLabel))
          .modifier(E2EESymbolReplace())
          .animation(.smooth(duration: 0.3), value: selected)
      }
      .padding(14)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(model.isSubmitting)
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityIdentifier("workspace-create-kind-\(kind.rawValue)")
  }

  /// Why a file is needed, before asking for it. The saved state keeps the same height.
  private var backupNotice: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Image(systemName: model.recoverySaved ? "checkmark.shield" : "exclamationmark.triangle")
        .foregroundStyle(model.recoverySaved ? Color.green : Color.orange)
        .modifier(E2EESymbolReplace())
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(
          model.recoverySaved
            ? String(localized: "e2ee.create.recoverySavedButton", bundle: .lody)
            : E2EEGuide.text("e2ee.create.notBackedUp", trimmedName)
        )
        .font(.headline)
        .foregroundStyle(Color(uiColor: .lodyInk))
        .id(model.recoverySaved)
        .transition(.e2eeSwap)
        // Both texts are laid out, so saving does not move what is below.
        ZStack(alignment: .topLeading) {
          Text(E2EEGuide.text("e2ee.create.onlyDevice", trimmedName)).opacity(model.recoverySaved ? 0 : 1)
            .accessibilityHidden(model.recoverySaved)
          Text(E2EEGuide.text("e2ee.create.backedUp", trimmedName)).opacity(model.recoverySaved ? 1 : 0)
            .accessibilityHidden(!model.recoverySaved)
        }
        .font(.subheadline)
        .foregroundStyle(Color(uiColor: .lodySecondary))
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .fill((model.recoverySaved ? Color.green : Color.orange).opacity(0.12))
    )
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("workspace-create-backup-notice")
  }

  private var recoveryView: some View {
    ScrollView {
      VStack(spacing: 16) {
        backupNotice

        VStack(alignment: .leading, spacing: 8) {
          Label(
            String(localized: "e2ee.create.recoveryRequiredTitle", bundle: .lody),
            systemImage: "key"
          )
          .font(.headline)
          .foregroundStyle(Color(uiColor: .lodyInk))
          VStack(alignment: .leading, spacing: 6) {
            Text(String(localized: "e2ee.create.recoveryPlace", bundle: .lody))
            Text(String(localized: "e2ee.create.recoveryNeeds", bundle: .lody))
          }
          .font(.subheadline)
          .foregroundStyle(Color(uiColor: .lodySecondary))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(uiColor: .tertiarySystemFill)))

        Button(action: model.exportRecoveryFile) {
          HStack(spacing: 8) {
            Image(systemName: model.recoverySaved ? "checkmark.circle.fill" : "square.and.arrow.up")
              .foregroundStyle(model.recoverySaved ? Color.green : Color(uiColor: .systemBackground))
              .modifier(E2EESymbolReplace())
            Text(recoverySaveButtonTitle)
              .font(.system(size: 16, weight: .semibold))
              .foregroundStyle(model.recoverySaved ? Color(uiColor: .lodyInk) : Color(uiColor: .systemBackground))
              .id(model.recoverySaved)
              .transition(.e2eeSwap)
          }
          .frame(maxWidth: .infinity, minHeight: 50)
          .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
              .fill(model.recoverySaved ? Color(uiColor: .tertiarySystemFill) : Color(uiColor: .lodyAccent))
          )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("workspace-create-save-recovery-button")

        if let error = model.errorMessage {
          Text(error)
            .font(.footnote)
            .foregroundStyle(Color.red)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .accessibilityIdentifier("workspace-create-recovery-error")
            .transition(.opacity)
        }

        Button(action: model.finish) {
          Text(E2EEGuide.text("e2ee.create.doneButton", trimmedName))
            .font(.system(size: 16, weight: .semibold))
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 12)
            .foregroundStyle(model.recoverySaved ? Color(uiColor: .systemBackground) : Color(uiColor: .secondaryLabel))
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(
              RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(model.recoverySaved ? Color(uiColor: .lodyAccent) : Color(uiColor: .tertiarySystemFill))
            )
        }
        .buttonStyle(.plain)
        .disabled(!model.recoverySaved)
        .accessibilityIdentifier("workspace-create-done-button")
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 16)
      .animation(.smooth(duration: 0.3), value: model.recoverySaved)
      .animation(pushing, value: model.errorMessage)
    }
  }
}

/// Sheet controller presenting workspace creation on an opaque `.lodyGround` surface.
@MainActor
final class CreateWorkspaceController: UIViewController {
  static var encryptionAvailable: Bool {
    guard let runtime = DataRuntime.current, !NativeHomeFixture.active else { return false }
    return runtime.activeBackend.callsReady
  }

  static func present(initialKind: WorkspaceCreationKind = .standard, allowEncrypted: Bool = encryptionAvailable) {
    let detent: Double = allowEncrypted ? 0.9 : 0.55
    LodyShell.shared.presentNative(
      CreateWorkspaceController(initialKind: initialKind, allowEncrypted: allowEncrypted),
      title: String(localized: "workspace.create.title", bundle: .lody),
      detents: [detent],
      grabber: true
    )
  }

  private let initialKind: WorkspaceCreationKind
  private let allowEncrypted: Bool
  private let previewMode: Bool
  private let previewAvailability: WorkspaceCreationAvailability?
  private var model: CreateWorkspaceModel!
  private var hostingController: UIHostingController<CreateWorkspaceView>?
  private var initialAccountId: String?
  private var authObserver: NSObjectProtocol?
  private lazy var cancelItem = LodyFormController.barButton(
    symbol: "xmark",
    label: String(localized: "common.cancel", bundle: .lody)
  ) { [weak self] in
    self?.close()
  }

  init(
    initialKind: WorkspaceCreationKind = .standard,
    allowEncrypted: Bool = CreateWorkspaceController.encryptionAvailable,
    previewMode: Bool = false,
    previewAvailability: WorkspaceCreationAvailability? = nil
  ) {
    self.initialKind = allowEncrypted ? initialKind : .standard
    self.allowEncrypted = allowEncrypted
    self.previewMode = previewMode
    self.previewAvailability = previewAvailability
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "workspace.create.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    if let authObserver { NotificationCenter.default.removeObserver(authObserver) }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    // Keep the sheet surface fully opaque so Liquid Glass translucency never washes out form text.
    view.backgroundColor = .lodyGround

    let isPreview = previewMode
    let isHomeFixture = !isPreview && NativeHomeFixture.active
    initialAccountId = AuthSession.shared.snapshot.account?.user.id
    let resolvedPreviewAvailability = previewAvailability
      ?? WorkspaceCreationAvailability(canCreateFree: true, current: 1, limit: 2, hasPendingWorkspace: false)

    model = CreateWorkspaceModel(
      requiresRecoveryPassword: true,
      initialKind: initialKind,
      allowEncrypted: allowEncrypted,
      initialAvailability: (isPreview || isHomeFixture) ? resolvedPreviewAvailability : nil,
      checkAvailability: {
        if isPreview || isHomeFixture {
          return resolvedPreviewAvailability
        }
        return await WorkspaceBilling.workspaceCreationAvailability()
      },
      hasPendingCreation: { [weak self] slot in
        guard !isPreview, !isHomeFixture, let account = self?.initialAccountId,
              let runtime = try? DataRuntime.requireCurrent(user: account),
              runtime.backendKind == .webview else { return false }
        return await Task.detached {
          (try? E2EEKeychain.shared.readSlot(accountId: account, workspaceId: nil, slot: slot)) != nil
        }.value
      },
      createStandardAction: { name in
        if isPreview {
          return AuthWorkspace(
            id: "ws-standard-preview",
            name: name,
            slug: AuthAPI.makeWorkspaceSlug(name: name, randomSuffix: { "preview" }),
            image: nil,
            contentMode: .plaintext
          )
        }
        if isHomeFixture {
          let createdId = "ws-fixture-\(UUID().uuidString.prefix(8).lowercased())"
          try await NativeHomeFixture.request("createWorkspace", ["workspaceId": createdId, "name": name])
          return AuthWorkspace(
            id: createdId,
            name: name,
            slug: AuthAPI.makeWorkspaceSlug(name: name, randomSuffix: { "fixture" }),
            image: nil,
            contentMode: .plaintext
          )
        }
        return try await AuthSession.shared.createWorkspace(name: name)
      },
      createEncryptedAction: { [weak self] params in
        if isPreview || isHomeFixture {
          let previewWorkspaceId = "ws-e2ee-preview"
          return RuntimeContract.E2eeCreateWorkspaceResult(
            workspaceId: previewWorkspaceId,
            genesisHash: String(repeating: "a1b2c3d4", count: 8),
            deviceId: String(repeating: "e5f60718", count: 8),
            safetyNumber: "48291 03745 91824 65012 37489 10293",
            recoveryBundleJson: "{\"v\":2,\"kind\":\"lody-e2ee-recovery-bundle\",\"cipher\":{\"alg\":\"AES-256-GCM\"}}",
            recoveryFileName: "lody-recovery-\(String(previewWorkspaceId.prefix(8))).lodykey.json"
          )
        }
        let runtime = try DataRuntime.requireCurrent()
        if params.resumeOnly == true {
          guard runtime.backendKind == .webview, runtime.userId == self?.initialAccountId else {
            throw DataRuntime.notReady
          }
        }
        return try await runtime.performE2EE(RuntimeContract.Calls.E2eeCreateWorkspace.self, params)
      },
      onExportRecovery: { [weak self] json, fileName, completion in
        self?.presentRecoveryExport(json: json, fileName: fileName, completion: completion)
      },
      onStandardComplete: { [weak self] created in
        // Closed while it was being created: the workspace is listed, but the user has moved on.
        guard self?.viewIfLoaded?.window != nil else { return }
        if !isPreview && !isHomeFixture {
          if let initial = self?.initialAccountId,
             AuthSession.shared.snapshot.account?.user.id == initial {
            CatalogSession.shared.selectWorkspace(created.id)
          }
        }
        self?.close()
      },
      onEncryptedComplete: { [weak self] result in
        if !isPreview && !isHomeFixture {
          let createdWorkspaceId = result.workspaceId
          let initial = self?.initialAccountId
          Task { @MainActor in
            await AuthSession.shared.restore()
            if let initial, AuthSession.shared.snapshot.account?.user.id == initial {
              CatalogSession.shared.selectWorkspace(createdWorkspaceId)
            }
          }
        }
        self?.close()
      }
    )
    model.onStepChanged = { [weak self] _ in
      self?.syncNavigationChrome()
    }
    model.onStandardFailed = { [weak self] message in
      guard self?.viewIfLoaded?.window == nil else { return }
      LodyToastOverlay.shared.show(message: message, kind: .error)
    }
    model.onSubmittingChanged = { [weak self] _ in
      self?.syncNavigationChrome()
    }

    if !isPreview && !isHomeFixture {
      authObserver = NotificationCenter.default.addObserver(forName: .lodyAuthDidChange, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, let initial = self.initialAccountId else { return }
          if AuthSession.shared.snapshot.account?.user.id != initial {
            self.close()
          }
        }
      }
    }

    if previewMode {
      if model.requiresRecoveryPassword {
        model.recoveryPassword = "preview-password"
        model.confirmPassword = model.recoveryPassword
      }
      model.workspaceName = (allowEncrypted && initialKind == .encrypted) ? "Acme" : "Design Studio"
    }

    let hosting = UIHostingController(rootView: CreateWorkspaceView(model: model))
    hosting.view.backgroundColor = .lodyGround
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
    syncNavigationChrome()

    if !previewMode && !isHomeFixture {
      Task { @MainActor [weak self] in
        await self?.model.loadAvailability()
      }
    }
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    syncNavigationChrome()
  }

  private func syncNavigationChrome() {
    let lockedInRecovery: Bool
    if case .recovery = model?.step {
      lockedInRecovery = true
    } else {
      lockedInRecovery = false
    }
    // Creating an encrypted workspace answers with a recovery file that exists nowhere else.
    let creatingEncrypted = model?.isSubmitting == true && model?.kind == .encrypted
    let locked = lockedInRecovery || creatingEncrypted
    isModalInPresentation = locked
    parent?.isModalInPresentation = locked
    navigationController?.isModalInPresentation = locked
    navigationController?.parent?.isModalInPresentation = locked
    let items: [UIBarButtonItem] = locked ? [] : [cancelItem]
    if let parent {
      parent.navigationItem.leftBarButtonItems = items
    } else {
      navigationItem.leftBarButtonItems = items
    }
  }

  private func close() {
    view.endEditing(true)
    if parent is LodyPageController {
      LodyShell.shared.close(from: self)
    } else {
      dismiss(animated: true)
    }
  }

  private func presentRecoveryExport(
    json: String,
    fileName: String,
    completion: @escaping @MainActor (RuntimeContract.E2eeSaveFileResult) -> Void
  ) {
    if previewMode {
      completion(.init(ok: true))
      return
    }
    let data = Data(json.utf8)
    Task { @MainActor [weak self] in
      guard let self else { return }
      let result = await E2EERecoveryFileSaver.shared.execute(
        .init(fileName: fileName, dataBase64: data.base64EncodedString()),
        from: self
      )
      completion(result)
    }
  }
}
