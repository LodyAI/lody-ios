import LodyCore
import SwiftUI

/// What is at stake comes first, then what to do.
struct E2EERecoverySetupView: View {
  @ObservedObject var model: E2EERecoverySetupModel
  @State private var confirmsDiscard = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    Group {
      if let action = model.action, action.draft.action != .backUp {
        E2EERecoveryActionView(model: action) {
          if action.hasPendingSaveFile { confirmsDiscard = true } else { model.back() }
        }
      } else {
        setup
      }
    }
    .alert(E2EEGuide.text("e2ee.recovery.unsavedFileTitle"), isPresented: $confirmsDiscard) {
      Button(E2EEGuide.text("e2ee.recovery.saveFileButton")) { Task { await model.action?.submit() } }
      Button(E2EEGuide.text("e2ee.recovery.discardFileButton"), role: .destructive, action: model.skip)
    } message: {
      Text(E2EEGuide.text("e2ee.recovery.unsavedFileBody"))
    }
  }

  private var setup: some View {
    ScrollView {
      Group {
        if let action = model.action, !model.isReplacing, !model.cannotAdd, !model.hasNoMethod, let method = model.method {
          E2EERecoverySetupForm(model: model, action: action, method: method) {
            if action.hasPendingSaveFile { confirmsDiscard = true } else { model.skip() }
          }
          .id("\(method.rawValue)-\(action.draft.opensBackup)")
          .transition(.e2eeSwap)
        } else {
          waiting
        }
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 16)
      .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: model.method)
      .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: model.action?.draft.opensBackup)
    }
    .scrollDismissesKeyboard(.interactively)
  }

  /// Before a way can be offered, or when this phone has none to offer.
  private var waiting: some View {
    VStack(alignment: .leading, spacing: 16) {
      E2EESetupHeading(title: E2EEGuide.text("e2ee.setup.title"))
      if let error = model.loadError {
        Text(error).accessibilityIdentifier("e2ee-setup-load-error")
        Button { Task { await model.load() } } label: {
          Text(String(localized: "common.retry", bundle: .lody)).fontWeight(.semibold).frame(maxWidth: .infinity)
        }
        .buttonStyle(LodyProminentButtonStyle(minHeight: 50, cornerRadius: 14))
        .accessibilityIdentifier("e2ee-setup-retry")
      } else if model.isReplacing {
        Text(E2EEGuide.text("e2ee.recovery.replacingFooter"))
        E2EESetupReplacement(model: model)
      } else if model.hasNoMethod {
        Text(E2EEGuide.text("e2ee.recovery.noUsableMethod"))
        E2EESetupReplacement(model: model)
      } else if model.cannotAdd {
        Text(E2EEGuide.text("e2ee.setup.addElsewhere", model.workspaceName))
        if model.methods.count == 1 { E2EESetupReplacement(model: model) }
      } else {
        HStack(spacing: 10) {
          ProgressView()
          Text(E2EEGuide.text("e2ee.setup.preparing", model.workspaceName)).foregroundStyle(.secondary)
        }
      }
      E2EESetupSkip(action: model.skip)
    }
    .font(.subheadline)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct E2EESetupReplacement: View {
  @ObservedObject var model: E2EERecoverySetupModel

  var body: some View {
    if let replacement = model.replacement {
      Button(action: model.openReplacement) {
        Text(replacement.title).frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
      }
      .font(.callout)
      .foregroundStyle(Color(uiColor: .lodyInk))
      .accessibilityIdentifier("e2ee-setup-replacement")
    }
  }
}

private struct E2EESetupHeading: View {
  let title: String

  var body: some View {
    Text(title)
      .font(.title2.bold())
      .foregroundStyle(Color(uiColor: .lodyInk))
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityAddTraits(.isHeader)
  }
}

private struct E2EESetupSkip: View {
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Text(E2EEGuide.text("e2ee.setup.notNow")).frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
    }
    .font(.callout)
    .foregroundStyle(Color(uiColor: .lodySecondary))
    .accessibilityIdentifier("e2ee-setup-skip")
  }
}

private struct E2EERecoverySetupForm: View {
  @ObservedObject var model: E2EERecoverySetupModel
  @ObservedObject var action: E2EERecoveryActionModel
  let method: RecoveryAuthMethod
  let skip: () -> Void
  @State private var submitted = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  /// The account already has a backup, which only has to include this workspace.
  private var adding: Bool { action.draft.opensBackup }
  private var workspace: String { model.workspaceName }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      E2EESetupHeading(title: title)
      if adding || method != .password { notice }
      if adding || method == .password {
        Text(explanation).font(.subheadline).foregroundStyle(Color(uiColor: .lodySecondary))
      }
      details
      if let error = action.error {
        Text(error)
          .font(.footnote)
          .foregroundStyle(Color.red)
          .frame(maxWidth: .infinity, alignment: .leading)
          .accessibilityIdentifier("e2ee-setup-error")
          .transition(.opacity)
      }
      VStack(spacing: 4) {
        Button(action: submit) {
          HStack(spacing: 8) {
            if !action.isBusy, method != .password { Image(systemName: method.symbol).accessibilityHidden(true) }
            if action.isBusy { ProgressView() }
            Text(submitTitle).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
          }
          .font(.callout)
          .frame(maxWidth: .infinity)
        }
        .buttonStyle(LodyProminentButtonStyle(minHeight: 50, cornerRadius: 14))
        .disabled(action.isBusy || (adding && method == .password && !action.canSubmit))
        .accessibilityIdentifier("e2ee-setup-continue")
        otherMethods
        if adding, model.methods.count == 1 { E2EESetupReplacement(model: model).disabled(action.isBusy) }
        E2EESetupSkip(action: skip).disabled(action.isBusy)
      }
    }
    .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: action.error)
    .onChange(of: action.refusals) { _ in UINotificationFeedbackGenerator().notificationOccurred(.error) }
  }

  private var title: String {
    if adding { return E2EEGuide.text("e2ee.setup.add.title", workspace) }
    switch method {
    case .passkey: return E2EEGuide.text("e2ee.setup.title")
    case .password: return E2EEGuide.text("e2ee.setup.password.title")
    case .file: return E2EEGuide.text("e2ee.create.recoveryRequiredTitle")
    }
  }

  private var explanation: String {
    guard adding else { return E2EEGuide.text("e2ee.setup.password.text", workspace) }
    switch method {
    case .passkey: return E2EEGuide.text("e2ee.setup.add.passkey")
    case .password: return E2EEGuide.text("e2ee.setup.add.password")
    case .file: return E2EEGuide.text("e2ee.setup.add.file")
    }
  }

  private var submitTitle: String {
    if action.isBusy, method == .password { return E2EEGuide.text("e2ee.setup.password.working") }
    if action.hasPendingSaveFile { return E2EEGuide.text("e2ee.recovery.saveFileButton") }
    switch method {
    case .passkey: return E2EEGuide.text(adding ? "e2ee.setup.add.withPasskey" : "e2ee.setup.passkey.start")
    case .password: return adding ? E2EEGuide.text("e2ee.setup.add.withPassword", workspace) : E2EEGuide.text("e2ee.setup.password.save")
    case .file: return E2EEGuide.text(adding ? "e2ee.setup.add.withFile" : "e2ee.create.saveRecoveryButton")
    }
  }

  private var notice: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.orange).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(E2EEGuide.text("e2ee.create.notBackedUp", workspace))
          .font(.headline)
          .foregroundStyle(Color(uiColor: .lodyInk))
        Text(E2EEGuide.text("e2ee.create.onlyDevice", workspace))
          .font(.subheadline)
          .foregroundStyle(Color(uiColor: .lodySecondary))
      }
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.orange.opacity(0.12)))
    .accessibilityElement(children: .combine)
    .accessibilityIdentifier("e2ee-setup-notice")
  }

  @ViewBuilder
  private var details: some View {
    switch method {
    case .passkey where !adding:
      E2EEStepsView(steps: [
        .init(title: E2EEGuide.text("e2ee.setup.passkey.save"), detail: E2EEGuide.text("e2ee.setup.passkey.saveDetail")),
        .init(title: E2EEGuide.text("e2ee.setup.passkey.test"), detail: E2EEGuide.text("e2ee.setup.passkey.testDetail")),
      ])
      .modifier(Well())
    case .file where !adding:
      Text(E2EEGuide.text("e2ee.setup.file.text"))
        .font(.subheadline)
        .foregroundStyle(Color(uiColor: .lodyInk))
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(Well())
    case .password:
      passwords
    case .passkey, .file:
      EmptyView()
    }
  }

  private struct Well: ViewModifier {
    func body(content: Content) -> some View {
      content
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(uiColor: .tertiarySystemFill)))
    }
  }

  private var tooShort: Bool {
    action.draft.newPassword.precomposedStringWithCanonicalMapping.unicodeScalars.count < E2EERecoveryDraft.passwordLength
  }

  private var passwords: some View {
    VStack(alignment: .leading, spacing: 8) {
      if adding {
        SecureField("", text: $action.draft.openPassword, prompt: prompt("e2ee.create.passwordPlaceholder"))
          .textContentType(.password)
          .e2eeField()
          .onSubmit(submit)
          .accessibilityIdentifier("e2ee-setup-password")
      } else {
        SecureField("", text: $action.draft.newPassword, prompt: prompt("e2ee.create.passwordPlaceholder"))
          .textContentType(.newPassword)
          .e2eeField()
          .accessibilityIdentifier("e2ee-setup-password")
        // An error takes the place of its hint, so nothing below it moves.
        hint(
          submitted && tooShort ? E2EEGuide.text("e2ee.create.passwordTooShort", E2EERecoveryDraft.passwordLength) : nil,
          "e2ee.create.passwordRule"
        )
        SecureField("", text: $action.draft.confirmPassword, prompt: prompt("e2ee.create.confirmPasswordPlaceholder"))
          .textContentType(.newPassword)
          .e2eeField()
          .onSubmit(submit)
          .padding(.top, 8)
          .accessibilityIdentifier("e2ee-setup-password-again")
        hint(
          submitted && !tooShort && action.draft.newPassword != action.draft.confirmPassword ? E2EEGuide.text("e2ee.create.passwordMismatch") : nil,
          "e2ee.create.passwordKeep"
        )
      }
    }
    .disabled(action.isBusy)
  }

  private func prompt(_ key: String) -> Text {
    Text(E2EEGuide.text(key)).foregroundColor(Color(uiColor: .placeholderText))
  }

  private func hint(_ error: String?, _ key: String) -> some View {
    ZStack(alignment: .topLeading) {
      Text(E2EEGuide.text(key)).opacity(error == nil ? 1 : 0).accessibilityHidden(error != nil)
      if let error { Text(error).foregroundStyle(Color.red).transition(.e2eeSwap) }
    }
    .font(.footnote)
    .foregroundStyle(Color(uiColor: .lodySecondary))
    .padding(.leading, 2)
  }

  @ViewBuilder
  private var otherMethods: some View {
    let others = model.methods.filter { $0 != method }
    if !others.isEmpty, !action.hasPendingSaveFile {
      Menu {
        ForEach(others) { other in
          Button { model.pick(other) } label: { Label(instead(other), systemImage: other.symbol) }
        }
      } label: {
        HStack(spacing: 4) {
          Text(E2EEGuide.text("e2ee.setup.otherMethods"))
          Image(systemName: "chevron.up.chevron.down").font(.caption2).accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
      }
      .font(.callout)
      .foregroundStyle(Color(uiColor: .lodyInk))
      .disabled(action.isBusy)
      .accessibilityIdentifier("e2ee-setup-other-methods")
    }
  }

  private func instead(_ other: RecoveryAuthMethod) -> String {
    switch other {
    case .passkey: return E2EEGuide.text("e2ee.setup.instead.passkey")
    case .password: return E2EEGuide.text("e2ee.setup.instead.password")
    case .file: return E2EEGuide.text(adding ? "e2ee.setup.instead.file" : "e2ee.setup.instead.saveFile")
    }
  }

  private func submit() {
    if method == .file, adding {
      action.pickFile()
      return
    }
    submitted = true
    guard action.canSubmit else { return }
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    Task { await action.submit() }
  }
}
