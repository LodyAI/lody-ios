import LodyCore
import SwiftUI
import UIKit

struct E2EELostAccessView: View {
  struct Actions {
    var useDevice: () -> Void
    var open: (String) -> Void
    var removeLostDevice: () -> Void
    var createWorkspace: () -> Void
    var deleteWorkspace: () -> Void
    var close: () -> Void
  }

  @ObservedObject var model: E2EELostAccessModel
  let actions: Actions
  @State private var copied = false

  private var workspace: String { model.workspace }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 20) { content }
        .id(model.step)
        .modifier(E2EEStateTransition())
        .padding(20)
        .frame(maxWidth: 520, alignment: .leading)
        .frame(maxWidth: .infinity)
    }
    .scrollDismissesKeyboard(.interactively)
    .lodyBottomBar(ground: Color(uiColor: .lodyGround)) {
      VStack(spacing: 4) { buttons }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity)
    }
    .background(Color(uiColor: .lodyGround))
    .animation(.smooth(duration: 0.3), value: model.step)
    .animation(.smooth(duration: 0.3), value: model.isReady)
    .animation(.smooth(duration: 0.3), value: model.error)
    .onChange(of: model.step) { _ in
      copied = false
      UIAccessibility.post(notification: .screenChanged, argument: nil)
    }
    .onChange(of: model.standing) { standing in
      guard let standing else { return }
      UINotificationFeedbackGenerator().notificationOccurred(standing == .opened ? .success : .warning)
    }
    .onReceive(
      NotificationCenter.default.publisher(for: .lodyE2EESessionStoreDidChange)
        .merge(with: NotificationCenter.default.publisher(for: .lodyE2EERefreshDidChange))
        .receive(on: RunLoop.main)
    ) { _ in
      model.objectWillChange.send()
      model.sync()
    }
  }

  @ViewBuilder
  private var content: some View {
    switch model.step {
    case .ask: ask
    case .password: password
    case .restored: restored
    case .help: help
    case .locked:
      heading(E2EEGuide.text("e2ee.away.locked.title", workspace), E2EEGuide.text("e2ee.away.locked.text"))
      Text(E2EEGuide.text("e2ee.away.locked.note")).font(.footnote).foregroundStyle(.secondary)
      errorText
    }
  }

  @ViewBuilder
  private var buttons: some View {
    switch model.step {
    case .ask: EmptyView()
    case .password:
      primary(E2EEGuide.text("e2ee.invite.join.openWorkspace", workspace), busy: model.opening != nil, id: "e2ee-lost-submit") {
        submitPassword()
      }
      .disabled(model.password.isEmpty)
      plain("e2ee.away.typed.other", id: "e2ee-lost-other-methods", action: model.back).disabled(model.opening != nil)
    case .restored: restoredButtons
    case .help:
      if let me = model.me {
        copyButton(message(for: me))
        if me.isOwner {
          plain("e2ee.away.owner.nobody", workspace, id: "e2ee-lost-nobody") { model.go(.locked) }
        }
      } else {
        primary(String(localized: "common.retry", bundle: .lody), busy: model.isReadingTeam, id: "e2ee-lost-retry-team") {
          Task { await model.readTeam() }
        }
      }
    case .locked:
      primary(E2EEGuide.text("e2ee.away.locked.create"), id: "e2ee-lost-create", action: actions.createWorkspace)
      plain("e2ee.away.locked.later", id: "e2ee-lost-later", action: actions.close)
      if model.me?.isOwner == true {
        plain("e2ee.lostAccess.delete", id: "e2ee-lost-delete", action: actions.deleteWorkspace)
          .disabled(model.isCheckingDeletion)
      }
    }
  }

  // MARK: What is left

  @ViewBuilder
  private var ask: some View {
    heading(E2EEGuide.text("e2ee.away.ask.title"))
    if !model.isReady {
      ProgressView().frame(maxWidth: .infinity, minHeight: 120)
    } else {
      if let error = model.loadError {
        VStack(alignment: .leading, spacing: 12) {
          Text(error).font(.subheadline).accessibilityIdentifier("e2ee-lost-load-error")
          Button(String(localized: "common.retry", bundle: .lody)) { Task { await model.load() } }
            .font(.subheadline.weight(.semibold))
            .frame(minHeight: 44)
            .accessibilityIdentifier("e2ee-lost-retry")
        }
      }
      VStack(spacing: 0) {
        ForEach(model.methods) { method in
          choice(method.title, symbol: method.symbol, busy: model.opening == method, id: "e2ee-lost-\(method.rawValue)") {
            model.choose(method)
          }
        }
      }
      .modifier(Well())
      otherWays
      if model.opening != nil {
        Text(E2EEGuide.text("e2ee.lostAll.unlocking")).font(.subheadline).foregroundStyle(.secondary)
      } else if model.error == nil, model.needsPasskeyElsewhere {
        Text(E2EEGuide.text("e2ee.recovery.passkeyOnlyElsewhere")).font(.subheadline).foregroundStyle(.secondary)
      }
      errorText
    }
  }

  private var otherWays: some View {
    VStack(spacing: 0) {
      choice(
        E2EEGuide.text("e2ee.away.ask.device", workspace), E2EEGuide.text("e2ee.away.ask.deviceOpens", workspace),
        symbol: "laptopcomputer", id: "e2ee-lost-device", action: actions.useDevice
      )
      choice(
        E2EEGuide.text("e2ee.away.ask.none"),
        E2EEGuide.text(model.helpStep == .help ? "e2ee.away.ask.whoCanHelp" : "e2ee.away.ask.noneHelp"),
        symbol: "lifepreserver", id: "e2ee-lost-none", action: model.showHelp
      )
    }
    .modifier(Well())
  }

  private struct Well: ViewModifier {
    func body(content: Content) -> some View {
      content.background(
        Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous)
      )
    }
  }

  private func choice(
    _ title: String, _ detail: String? = nil, symbol: String, busy: Bool = false, id: String,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      HStack(spacing: 12) {
        Image(systemName: symbol).font(.title3).frame(width: 28).foregroundStyle(.secondary).accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          Text(title).font(.body.weight(.medium)).foregroundStyle(Color(uiColor: .lodyInk))
          if let detail { Text(detail).font(.subheadline).foregroundStyle(Color(uiColor: .lodySecondary)) }
        }
        .multilineTextAlignment(.leading)
        Spacer(minLength: 0)
        ZStack {
          if busy {
            ProgressView()
          } else {
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
          }
        }
        .frame(width: 20)
        .accessibilityHidden(true)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 12)
      .frame(minHeight: 52)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(model.opening != nil)
    .accessibilityIdentifier(id)
  }

  // MARK: Password

  @ViewBuilder
  private var password: some View {
    heading(E2EEGuide.text("e2ee.restore.password.title", workspace), E2EEGuide.text("e2ee.away.typed.text"))
    VStack(alignment: .leading, spacing: 8) {
      SecureField(RecoveryAuthMethod.password.title, text: $model.password)
        .textContentType(.password)
        .submitLabel(.go)
        .e2eeField()
        .disabled(model.opening != nil)
        .onSubmit(submitPassword)
        .accessibilityIdentifier("e2ee-lost-password-field")
      errorText
    }
  }

  private func submitPassword() {
    Task { await model.submitPassword() }
  }

  // MARK: What came back

  @ViewBuilder
  private var restored: some View {
    switch model.standing {
    case .opened, nil: heading(openedTitle)
    case .waiting:
      heading(E2EEGuide.text("e2ee.away.waiting.title", workspace), E2EEGuide.text("e2ee.away.waiting.text", workspace))
    case .notIncluded:
      heading(E2EEGuide.text("e2ee.away.notIn.title", workspace), E2EEGuide.text("e2ee.away.notIn.text", workspace))
    case .failed:
      heading(E2EEGuide.text("e2ee.away.failed.title", workspace), E2EEGuide.text("e2ee.away.failed.text", workspace))
    }
    // The title already says how this workspace did, unless it is one of several that opened.
    let own = model.outcomes.filter { $0.workspaceId == model.workspaceId && model.standing == .opened }
    let rows = own + model.outcomes.filter { $0.workspaceId != model.workspaceId }
    if !rows.isEmpty {
      VStack(spacing: 0) { ForEach(rows, id: \.workspaceId, content: row) }.modifier(Well())
    }
  }

  private var openedTitle: String {
    let opened = model.outcomes.filter { $0.outcome == .restored }.count
    guard opened < model.outcomes.count else { return E2EEGuide.text("e2ee.away.in.title") }
    return E2EEGuide.text("e2ee.away.in.summary", opened, model.outcomes.count)
  }

  private func row(_ item: E2EELostAccessModel.Outcome) -> some View {
    let done = item.outcome == .restored
    let detail: String? = switch item.outcome {
    case .restored: nil
    case .awaitingKeys: E2EEGuide.text("e2ee.away.in.waiting")
    case .notBackedUp: E2EEGuide.text("e2ee.away.in.notIncluded")
    case .failed: E2EEGuide.text("e2ee.lostAll.result.failed")
    }
    return HStack(spacing: 12) {
      Image(systemName: done ? "checkmark.circle.fill" : "circle.dashed")
        .font(.title3)
        .foregroundStyle(done ? Color(uiColor: .systemGreen) : Color(uiColor: .tertiaryLabel))
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(item.name).font(.body.weight(.medium))
        if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
      }
      Spacer(minLength: 0)
      if item.outcome == .notBackedUp || item.outcome == .failed {
        Button(E2EEGuide.text("e2ee.away.in.tryAnother")) { actions.open(item.workspaceId) }
          .font(.subheadline.weight(.medium))
          .frame(minHeight: 44)
          .accessibilityIdentifier("e2ee-lost-other-\(item.workspaceId)")
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 8)
    .frame(minHeight: 52)
  }

  @ViewBuilder
  private var restoredButtons: some View {
    switch model.standing {
    case .opened, nil:
      openButton(workspace, model.workspaceId)
      plain("e2ee.away.in.removeLost", id: "e2ee-lost-remove-device", action: actions.removeLostDevice)
    case .waiting:
      primary(
        String(localized: model.isChecking ? "e2ee.gate.refreshing" : "e2ee.gate.refreshButton", bundle: .lody),
        busy: model.isChecking, id: "e2ee-lost-check", action: model.checkAgain
      )
      // Checking only waits for another device. Another backup may hold the key.
      plain("e2ee.away.in.tryAnother", id: "e2ee-lost-try-another", action: model.tryAgain)
    case .notIncluded:
      if let other = model.outcomes.first(where: { $0.outcome == .restored }) {
        openButton(other.name, other.workspaceId)
        plain("e2ee.away.ask.whoCanHelp", id: "e2ee-lost-help", action: model.showHelp)
      } else {
        primary(E2EEGuide.text("e2ee.away.ask.whoCanHelp"), id: "e2ee-lost-help", action: model.showHelp)
      }
    case .failed:
      primary(String(localized: "common.retry", bundle: .lody), id: "e2ee-lost-again", action: model.tryAgain)
    }
  }

  private func openButton(_ name: String, _ id: String) -> some View {
    primary(E2EEGuide.text("e2ee.invite.join.openWorkspace", name), id: "e2ee-lost-open") { actions.open(id) }
  }

  // MARK: People

  @ViewBuilder
  private var help: some View {
    if let me = model.me {
      if me.isOwner {
        heading(E2EEGuide.text("e2ee.away.owner.title"), E2EEGuide.text("e2ee.away.owner.text", workspace))
      } else {
        heading(E2EEGuide.text("e2ee.away.invite.title"))
        VStack(alignment: .leading, spacing: 4) {
          let owner = names(.owner).first ?? E2EEGuide.text("e2ee.away.invite.ownerOf")
          Text(E2EEGuide.text("e2ee.away.invite.ask", owner)).font(.headline)
          // Only an owner can remove an admin, which a new invitation needs first.
          let admins = me.isAdmin ? [] : names(.admin)
          if !admins.isEmpty {
            Text(E2EEGuide.text("e2ee.away.invite.admins", ListFormatter.localizedString(byJoining: admins)))
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }
        }
        E2EEStepsView(steps: [
          .init(title: E2EEGuide.text("e2ee.away.invite.request", workspace)),
          .init(title: E2EEGuide.text("e2ee.away.invite.openLink")),
        ])
        VStack(alignment: .leading, spacing: 4) {
          Text(E2EEGuide.text("e2ee.away.invite.changes")).font(.headline)
          Text(E2EEGuide.text(me.isAdmin ? "e2ee.away.invite.textAdmin" : "e2ee.away.invite.text", workspace))
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
      }
      Text(message(for: me))
        .font(.subheadline)
        .textSelection(.enabled)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(Well())
    } else {
      heading(E2EEGuide.text("e2ee.away.unknownRole.title"), E2EEGuide.text("e2ee.away.unknownRole.text", workspace))
    }
  }

  private func names(_ role: WorkspaceRole) -> [String] {
    model.others.filter { $0.resolvedRole == role }.map { $0.name.isEmpty ? $0.email : $0.name }
  }

  private func message(for me: WorkspaceTeamMember) -> String {
    if me.isOwner { return E2EEGuide.text("e2ee.away.owner.message", workspace) }
    return E2EEGuide.text("e2ee.away.invite.message", workspace, me.name.isEmpty ? me.email : me.name)
  }

  // MARK: Parts

  private func heading(_ title: String, _ body: String? = nil) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title)
        .font(.title2.weight(.bold))
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("e2ee-lost-title")
      if let body { Text(body).foregroundStyle(.secondary) }
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder
  private var errorText: some View {
    if let error = model.error {
      Text(error)
        .font(.subheadline)
        .foregroundStyle(Color(uiColor: .systemRed))
        .transition(.opacity)
        .accessibilityIdentifier("e2ee-lost-error")
    }
  }

  private func primary(_ title: String, busy: Bool = false, id: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      E2EEBusyLabel(title: title, busy: busy)
        .fontWeight(.semibold)
        .lineLimit(1)
        .truncationMode(.middle)
        .frame(maxWidth: .infinity, minHeight: 44)
    }
    .buttonStyle(LodyFloatingProminentButtonStyle())
    .disabled(busy)
    .animation(.smooth(duration: 0.3), value: busy)
    .accessibilityIdentifier(id)
  }

  private func copyButton(_ text: String) -> some View {
    Button {
      UIPasteboard.general.string = text
      copied = true
    } label: {
      E2EECopyLabel(title: String(localized: "e2ee.invite.join.copyMessage", bundle: .lody), copied: copied)
        .fontWeight(.semibold)
        .frame(maxWidth: .infinity, minHeight: 44)
    }
    .buttonStyle(LodyFloatingProminentButtonStyle())
    .accessibilityIdentifier("e2ee-lost-copy")
  }

  private func plain(_ key: String, _ argument: String? = nil, id: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(argument.map { E2EEGuide.text(key, $0) } ?? E2EEGuide.text(key))
        .fontWeight(.medium)
        .frame(maxWidth: .infinity, minHeight: 44)
    }
    .buttonStyle(.borderless)
    .accessibilityIdentifier(id)
  }
}
