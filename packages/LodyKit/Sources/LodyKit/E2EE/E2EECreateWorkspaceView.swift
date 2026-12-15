import LodyCore
import SwiftUI

@MainActor
final class E2EECreateWorkspaceModel: ObservableObject {
  enum Step: Equatable {
    case form
    case recovery(RuntimeContract.E2eeCreateWorkspaceResult)
  }

  let requiresRecoveryPassword: Bool
  @Published var workspaceName = ""
  @Published var recoveryPassword = ""
  @Published var confirmPassword = ""
  @Published var isSubmitting = false
  @Published var errorMessage: String?
  @Published var step: Step = .form
  @Published var recoverySaved = false

  private let createAction: @MainActor (String, String?) async throws -> RuntimeContract.E2eeCreateWorkspaceResult
  let onExportRecovery: @MainActor (String, String, @escaping @MainActor (Bool) -> Void) -> Void
  let onComplete: @MainActor (RuntimeContract.E2eeCreateWorkspaceResult) -> Void

  init(
    requiresRecoveryPassword: Bool = false,
    createAction: @escaping @MainActor (String, String?) async throws -> RuntimeContract.E2eeCreateWorkspaceResult,
    onExportRecovery: @escaping @MainActor (String, String, @escaping @MainActor (Bool) -> Void) -> Void,
    onComplete: @escaping @MainActor (RuntimeContract.E2eeCreateWorkspaceResult) -> Void
  ) {
    self.requiresRecoveryPassword = requiresRecoveryPassword
    self.createAction = createAction
    self.onExportRecovery = onExportRecovery
    self.onComplete = onComplete
  }

  var canSubmit: Bool {
    let trimmed = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !isSubmitting else { return false }
    if requiresRecoveryPassword && recoveryPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
    return recoveryPassword == confirmPassword
  }

  var passwordMismatch: Bool {
    !recoveryPassword.isEmpty && !confirmPassword.isEmpty && recoveryPassword != confirmPassword
  }

  func submit() {
    guard canSubmit else { return }
    let name = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
    let password = recoveryPassword.isEmpty ? nil : recoveryPassword
    isSubmitting = true
    errorMessage = nil
    Task { @MainActor in
      defer { isSubmitting = false }
      do {
        let result = try await createAction(name, password)
        recoveryPassword = ""
        confirmPassword = ""
        step = .recovery(result)
      } catch {
        errorMessage = error.localizedDescription
      }
    }
  }

  func exportRecoveryFile() {
    guard case .recovery(let result) = step,
          let json = result.recoveryBundleJson else { return }
    let fileName = result.recoveryFileName ?? "lody-recovery-\(result.workspaceId).lodykey.json"
    onExportRecovery(json, fileName) { [weak self] saved in
      if saved {
        self?.recoverySaved = true
      }
    }
  }

  func finish() {
    guard case .recovery(let result) = step, recoverySaved else { return }
    onComplete(result)
  }
}

struct E2EECreateWorkspaceView: View {
  @ObservedObject var model: E2EECreateWorkspaceModel

  var body: some View {
    Group {
      switch model.step {
      case .form:
        formView
      case .recovery(let result):
        recoveryView(result)
      }
    }
  }

  private var formView: some View {
    Form {
      Section {
        HStack(spacing: 12) {
          Image(systemName: "lock.shield.fill")
            .font(.title2)
            .foregroundColor(.accentColor)
            .accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 4) {
            Text(String(localized: "e2ee.create.bannerTitle", bundle: .lody))
              .font(.headline)
            Text(String(localized: "e2ee.create.bannerBody", bundle: .lody))
              .font(.footnote)
              .foregroundColor(.secondary)
          }
        }
        .padding(.vertical, 4)
      }

      Section(header: Text(String(localized: "e2ee.create.workspaceSection", bundle: .lody))) {
        TextField(
          String(localized: "e2ee.create.namePlaceholder", bundle: .lody),
          text: $model.workspaceName
        )
        .textInputAutocapitalization(.words)
        .autocorrectionDisabled()
        .accessibilityIdentifier("e2ee-create-name-field")
      }

      Section(
        header: Text(model.requiresRecoveryPassword
              ? String(localized: "e2ee.create.requiredPassword", bundle: .lody)
              : String(localized: "e2ee.create.recoverySection", bundle: .lody)),
        footer: Text(String(localized: "e2ee.create.recoveryFooter", bundle: .lody))
      ) {
        SecureField(
          String(localized: "e2ee.create.passwordPlaceholder", bundle: .lody),
          text: $model.recoveryPassword
        )
        .accessibilityIdentifier("e2ee-create-password-field")
        SecureField(
          String(localized: "e2ee.create.confirmPasswordPlaceholder", bundle: .lody),
          text: $model.confirmPassword
        )
        .accessibilityIdentifier("e2ee-create-confirm-field")
        if model.passwordMismatch {
          Text(String(localized: "e2ee.create.passwordMismatch", bundle: .lody))
            .font(.footnote)
            .foregroundColor(.red)
        }
      }

      if let error = model.errorMessage {
        Section {
          Text(error)
            .font(.footnote)
            .foregroundColor(.red)
        }
      }

      Section {
        Button(action: model.submit) {
          HStack {
            Spacer()
            if model.isSubmitting {
              ProgressView()
                .padding(.trailing, 6)
            }
            Text(String(localized: "e2ee.create.submitButton", bundle: .lody))
              .fontWeight(.semibold)
            Spacer()
          }
          .frame(minHeight: 44)
        }
        .disabled(!model.canSubmit)
        .accessibilityIdentifier("e2ee-create-submit-button")
      }
    }
  }

  private func recoveryView(_ result: RuntimeContract.E2eeCreateWorkspaceResult) -> some View {
    Form {
      Section {
        VStack(alignment: .leading, spacing: 8) {
          Label(
            String(localized: "e2ee.create.recoveryRequiredTitle", bundle: .lody),
            systemImage: "key.fill"
          )
          .font(.headline)
          Text(String(localized: "e2ee.create.recoveryRequiredBody", bundle: .lody))
            .font(.footnote)
            .foregroundColor(.secondary)
        }
        .padding(.vertical, 4)
      }

      Section(header: Text(String(localized: "e2ee.create.identitySection", bundle: .lody))) {
        VStack(alignment: .leading, spacing: 4) {
          Text(String(localized: "e2ee.create.safetyNumberLabel", bundle: .lody))
            .font(.caption)
            .foregroundColor(.secondary)
          Text(result.safetyNumber)
            .font(.system(.callout, design: .monospaced))
            .accessibilityIdentifier("e2ee-create-safety-number")
        }
        VStack(alignment: .leading, spacing: 4) {
          Text(String(localized: "e2ee.create.genesisLabel", bundle: .lody))
            .font(.caption)
            .foregroundColor(.secondary)
          Text(String(result.genesisHash.prefix(24)) + "…")
            .font(.system(.caption, design: .monospaced))
            .foregroundColor(.secondary)
        }
      }

      Section {
        Button(action: model.exportRecoveryFile) {
          HStack {
            Image(systemName: model.recoverySaved ? "checkmark.circle.fill" : "square.and.arrow.up")
              .foregroundColor(model.recoverySaved ? .green : .accentColor)
            Text(
              model.recoverySaved
                ? String(localized: "e2ee.create.recoverySavedButton", bundle: .lody)
                : String(localized: "e2ee.create.saveRecoveryButton", bundle: .lody)
            )
            .fontWeight(.semibold)
          }
          .frame(minHeight: 44)
        }
        .accessibilityIdentifier("e2ee-create-save-recovery-button")
      }

      Section {
        Button(action: model.finish) {
          HStack {
            Spacer()
            Text(String(localized: "e2ee.create.doneButton", bundle: .lody))
              .fontWeight(.semibold)
            Spacer()
          }
          .frame(minHeight: 44)
        }
        .disabled(!model.recoverySaved)
        .accessibilityIdentifier("e2ee-create-done-button")
      }
    }
  }
}
