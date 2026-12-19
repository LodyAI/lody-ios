import LodyCore
import SwiftUI
import UIKit

@MainActor
final class E2EESecuritySettingsModel: ObservableObject {
  @Published var summary: RuntimeContract.E2eeManageListResult?
  @Published var machineSharingPolicies: [RuntimeContract.E2eeMachineSharingPolicySummary] = []
  @Published var machineNames: [String: String] = [:]
  @Published var isLoading = false
  @Published var isMutating = false
  @Published var statusBanner: String?
  @Published var errorMessage: String?

  private let userId: String
  private let workspaceId: String
  private let sharing = MachineSharingService.live
  private let previewMode: Bool

  init(workspaceId: String, previewMode: Bool = false) {
    self.userId = AuthSession.shared.snapshot.account?.user.id ?? ""
    self.workspaceId = workspaceId
    self.previewMode = previewMode
    if previewMode {
      self.summary = Self.previewFixture(workspaceId: workspaceId)
    } else {
      let catalogWorkspace = CatalogSession.published.settings.workspace
      if catalogWorkspace.workspaceId == workspaceId {
        self.machineNames = catalogWorkspace.catalog.machineNames
      }
    }
  }

  static func previewFixture(workspaceId: String) -> RuntimeContract.E2eeManageListResult {
    RuntimeContract.E2eeManageListResult(
      workspaceId: workspaceId,
      genesisHash: String(repeating: "a1b2c3d4", count: 8),
      epoch: 3,
      ownDeviceId: String(repeating: "11", count: 32),
      safetyNumber: "48291 03745 91824 65012 37489 10293",
      devices: [
        RuntimeContract.E2eeDeviceSummary(
          deviceId: String(repeating: "11", count: 32),
          accountId: "user-owner",
          label: "iPhone 16 Pro (This Device)",
          kind: .mobile,
          isCurrent: true,
          revoked: false,
          safetyNumber: "48291 03745 91824 65012 37489 10293"
        ),
        RuntimeContract.E2eeDeviceSummary(
          deviceId: String(repeating: "22", count: 32),
          accountId: "user-owner",
          label: "MacBook-Pro · macOS 26.1",
          kind: .desktop,
          isCurrent: false,
          revoked: false,
          safetyNumber: "90412 55381 22910 88471 10294 77621",
          labelFromNote: true,
          approvedAt: 1_765_396_020_000
        ),
      ],
      members: [
        RuntimeContract.E2eeMemberSummary(
          accountId: "user-owner",
          name: "Alice Owner",
          email: "alice@lody.ai",
          role: .owner,
          deviceCount: 2,
          revoked: false
        ),
      ]
    )
  }

  func load() {
    if previewMode { return }
    guard !isLoading else { return }
    isLoading = true
    errorMessage = nil
    Task { @MainActor in
      defer { isLoading = false }
      do {
        let runtime = try DataRuntime.requireCurrent()
        summary = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eeManageList.self,
          RuntimeContract.E2eeManageListParams(workspaceId: workspaceId)
        )
        machineSharingPolicies = (try? await sharing.list(userId, workspaceId)) ?? []
        var names: [String: String] = [:]
        let catalogWorkspace = CatalogSession.published.settings.workspace
        if catalogWorkspace.workspaceId == workspaceId {
          names = catalogWorkspace.catalog.machineNames
        }
        let missingIds = machineSharingPolicies
          .map(\.machineId)
          .filter { id in (names[id]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
        if !missingIds.isEmpty, !userId.isEmpty, !workspaceId.isEmpty {
          let cached = await SettingsSnapshotStore<MachinesSnapshot>(
            kind: "machines-v2",
            userId: userId,
            workspaceId: workspaceId
          ).read()
          if let cached {
            for machine in cached.machines {
              let existing = names[machine.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
              let trimmed = machine.name.trimmingCharacters(in: .whitespacesAndNewlines)
              if existing.isEmpty, !trimmed.isEmpty {
                names[machine.id] = trimmed
              }
            }
          }
        }
        machineNames = names
      } catch {
        errorMessage = error.localizedDescription
      }
    }
  }

  func revokeDeviceAndRotate(deviceId: String) {
    guard !isMutating else { return }
    isMutating = true
    errorMessage = nil
    statusBanner = nil
    Task { @MainActor in
      defer { isMutating = false }
      if previewMode {
        if var current = summary {
          current.epoch += 1
          current.devices = current.devices.map { dev in
            if dev.deviceId != deviceId { return dev }
            var copy = dev
            copy.revoked = true
            return copy
          }
          summary = current
        }
        statusBanner = String(localized: "e2ee.security.revokedAndRotatedBanner", bundle: .lody)
        return
      }
      do {
        let runtime = try DataRuntime.requireCurrent()
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eeManageAction.self,
          RuntimeContract.E2eeManageActionParams(
            workspaceId: workspaceId,
            action: .revokeDevice,
            targetId: deviceId
          ),
          timeout: RuntimeContract.Calls.E2eeManageAction.timeout
        )
        if result.ok {
          statusBanner = String(localized: "e2ee.security.revokedAndRotatedBanner", bundle: .lody)
          load()
        }
      } catch {
        errorMessage = Self.rotationMessage(error)
      }
    }
  }

  func removeMemberAndRotate(membershipId: String) {
    guard !isMutating else { return }
    isMutating = true
    errorMessage = nil
    statusBanner = nil
    Task { @MainActor in
      defer { isMutating = false }
      if previewMode {
        if var current = summary {
          current.epoch += 1
          current.members = current.members.map { member in
            if member.accountId != membershipId { return member }
            var copy = member
            copy.revoked = true
            return copy
          }
          summary = current
        }
        statusBanner = String(localized: "e2ee.security.memberRemovedAndRotatedBanner", bundle: .lody)
        return
      }
      do {
        let runtime = try DataRuntime.requireCurrent()
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eeManageAction.self,
          RuntimeContract.E2eeManageActionParams(
            workspaceId: workspaceId,
            action: .revokeMember,
            targetId: membershipId
          ),
          timeout: RuntimeContract.Calls.E2eeManageAction.timeout
        )
        if result.ok {
          statusBanner = String(localized: "e2ee.security.memberRemovedAndRotatedBanner", bundle: .lody)
          load()
        }
      } catch {
        errorMessage = Self.rotationMessage(error)
      }
    }
  }

  func rotateEpochManually() {
    guard !isMutating else { return }
    isMutating = true
    errorMessage = nil
    statusBanner = nil
    Task { @MainActor in
      defer { isMutating = false }
      if previewMode {
        if var current = summary {
          current.epoch += 1
          summary = current
        }
        statusBanner = String(localized: "e2ee.security.rotatedBanner", bundle: .lody)
        return
      }
      do {
        let runtime = try DataRuntime.requireCurrent()
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eeManageAction.self,
          RuntimeContract.E2eeManageActionParams(
            workspaceId: workspaceId,
            action: .rotateEpoch
          ),
          timeout: RuntimeContract.Calls.E2eeManageAction.timeout
        )
        if result.ok {
          statusBanner = result.status == "rotation_not_required"
            ? String(localized: "e2ee.security.rotationNotRequiredBanner", bundle: .lody)
            : String(localized: "e2ee.security.rotatedBanner", bundle: .lody)
          load()
        }
      } catch {
        errorMessage = Self.rotationMessage(error)
      }
    }
  }

  /// Runtime failures carry a code, which is not copy.
  static func rotationMessage(_ error: Error) -> String {
    let message = error.localizedDescription
    return message.hasPrefix("e2ee_") || message == "timeout"
      ? String(localized: "e2ee.security.rotationFailed", bundle: .lody)
      : message
  }

  func deleteWorkspace(onDeleted: @escaping @MainActor () -> Void) {
    guard !isMutating else { return }
    isMutating = true
    errorMessage = nil
    statusBanner = nil
    Task { @MainActor in
      defer { isMutating = false }
      if previewMode {
        onDeleted()
        return
      }
      do {
        if case .activeSubscription = await WorkspaceBilling.deleteBillingGuard(workspaceId: workspaceId) {
          errorMessage = String(localized: "workspace.delete.blockedMessage", bundle: .lody)
          return
        }
        try await AuthSession.shared.deleteWorkspace(id: workspaceId, encrypted: true)
        onDeleted()
      } catch {
        let desc = error.localizedDescription
        if desc.contains("workspace_deletion_in_progress") {
          errorMessage = String(localized: "e2ee.security.deleteInProgressError", bundle: .lody)
        } else {
          errorMessage = desc
        }
      }
    }
  }

  func updateMachineSharing(_ previous: MachineSharingService.Policy, sharedWithTeam: Bool) {
    guard !previewMode, !isLoading, !isMutating else { return }
    isMutating = true
    errorMessage = nil
    statusBanner = nil
    Task { @MainActor in
      defer { isMutating = false }
      do {
        try await sharing.change(user: userId, workspace: workspaceId, previous: previous, share: sharedWithTeam)
        statusBanner = String(localized: "e2ee.security.machineSharingUpdatedBanner", bundle: .lody)
        load()
      } catch {
        errorMessage = String(localized: "e2ee.security.machineSharingUpdateFailed", bundle: .lody)
      }
    }
  }

  /// Matches the runtime's `revoke_member` policy (ledger tag 8 `removeMemberAndPublishEpoch`):
  /// only an active workspace owner may remove other non-owner members and rotate the epoch.
  static func canRemoveMember(
    actor: RuntimeContract.E2eeMemberSummary?,
    target: RuntimeContract.E2eeMemberSummary
  ) -> Bool {
    guard let actor, !actor.revoked else { return false }
    guard !target.revoked, target.role != .owner, target.accountId != actor.accountId else { return false }
    return actor.role == .owner
  }

  static func machineDisplayName(for machineId: String, in machineNames: [String: String]) -> String {
    if let name = machineNames[machineId]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !name.isEmpty {
      return name
    }
    let trimmed = machineId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count > 12 else { return trimmed }
    return "\(trimmed.prefix(8))…"
  }

  static func roleDisplayLabel(_ role: RuntimeContract.E2eeMemberSummaryRole) -> String {
    switch role {
    case .owner: return String(localized: "e2ee.role.owner", bundle: .lody)
    case .admin: return String(localized: "e2ee.role.admin", bundle: .lody)
    case .member: return String(localized: "e2ee.role.member", bundle: .lody)
    case .guest: return String(localized: "e2ee.role.guest", bundle: .lody)
    }
  }
}

private struct E2EESecuritySettingsView: View {
  @ObservedObject var model: E2EESecuritySettingsModel
  /// Whether this phone can open the workspace. Until then it can only join or recover.
  let canOpen: () -> Bool
  let onJoin: () -> Void
  let onOpenRecovery: () -> Void
  let onOpenMachineOffer: () -> Void
  let onOpenPairing: () -> Void
  let onWorkspaceDeleted: @MainActor @Sendable () -> Void
  @State private var isOpen = true
  @State private var pendingRevokeDevice: RuntimeContract.E2eeDeviceSummary?
  @State private var pendingRemoveMember: RuntimeContract.E2eeMemberSummary?
  @State private var showingDeleteWorkspaceConfirm = false

  var body: some View {
    Form {
      if let banner = model.statusBanner {
        Section {
          Label(banner, systemImage: "checkmark.shield.fill")
            .foregroundColor(.green)
            .font(.footnote)
            .accessibilityIdentifier("e2ee-security-status-banner")
        }
      }

      if isOpen, let error = model.errorMessage {
        Section {
          Text(error)
            .foregroundColor(.red)
            .font(.footnote)
        }
      }

      devicesSection
      if isOpen, let summary = model.summary { keySection(summary) }
      recoverySection

      if let summary = model.summary {
        let ownAccountId = summary.devices.first(where: { $0.isCurrent })?.accountId
        let currentMember = ownAccountId.flatMap { id in summary.members.first(where: { $0.accountId == id }) }

        Section {
          ForEach(summary.members, id: \.accountId) { member in
            let canRemoveMember = E2EESecuritySettingsModel.canRemoveMember(actor: currentMember, target: member)
            HStack {
              VStack(alignment: .leading, spacing: 2) {
                Text(member.name ?? member.email ?? member.accountId)
                  .font(.body)
                Text(E2EESecuritySettingsModel.roleDisplayLabel(member.role))
                  .font(.caption)
                  .foregroundColor(.secondary)
              }
              Spacer()
              if member.revoked {
                Text(String(localized: "e2ee.security.revokedTag", bundle: .lody))
                  .font(.caption)
                  .foregroundColor(.red)
              } else if canRemoveMember {
                Button(role: .destructive) {
                  pendingRemoveMember = member
                } label: {
                  Text(String(localized: "e2ee.security.removeMemberButton", bundle: .lody))
                    .font(.footnote.weight(.semibold))
                }
                .disabled(model.isMutating)
                .accessibilityIdentifier("e2ee-security-remove-member-\(member.accountId.prefix(8))")
              } else {
                Text("\(member.deviceCount)")
                  .font(.caption)
                  .foregroundColor(.secondary)
              }
            }
            .frame(minHeight: 44)
          }
        } header: {
          Text(String(localized: "e2ee.security.membersHeader", bundle: .lody))
        } footer: {
          Text(String(localized: "e2ee.security.membersFooter", bundle: .lody))
        }
      }

      if !model.machineSharingPolicies.isEmpty {
        Section(header: Text(String(localized: "e2ee.security.machineSharingHeader", bundle: .lody))) {
          ForEach(model.machineSharingPolicies, id: \.machineId) { policy in
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Text(E2EESecuritySettingsModel.machineDisplayName(for: policy.machineId, in: model.machineNames))
                  .font(.body)
                Spacer()
                if policy.removed {
                  Text(String(localized: "e2ee.security.revokedTag", bundle: .lody))
                    .font(.caption)
                    .foregroundColor(.red)
                } else if policy.isOwner {
                  Toggle(
                    "",
                    isOn: Binding(
                      get: { policy.sharedWithTeam },
                      set: { next in
                        model.updateMachineSharing(policy, sharedWithTeam: next)
                      }
                    )
                  )
                  .labelsHidden()
                  .disabled(model.isLoading || model.isMutating)
                } else {
                  Text(
                    policy.sharedWithTeam
                      ? String(localized: "e2ee.security.machineSharedTag", bundle: .lody)
                      : String(localized: "e2ee.security.machinePrivateTag", bundle: .lody)
                  )
                  .font(.caption)
                  .foregroundColor(.secondary)
                }
              }
              if policy.needsReSign {
                Text(String(localized: "e2ee.security.machineSharingNeedsReSign", bundle: .lody))
                  .font(.caption2)
                  .foregroundColor(.orange)
              }
            }
            .frame(minHeight: 44)
          }
        }
      }

      if let summary = model.summary,
         let ownAccountId = summary.devices.first(where: { $0.isCurrent })?.accountId,
         let currentMember = summary.members.first(where: { $0.accountId == ownAccountId }),
         currentMember.role == .owner,
         !currentMember.revoked {
        Section(header: Text(String(localized: "e2ee.security.dangerZoneHeader", bundle: .lody))) {
          Button(role: .destructive) {
            showingDeleteWorkspaceConfirm = true
          } label: {
            Label(
              String(localized: "e2ee.security.deleteWorkspaceButton", bundle: .lody),
              systemImage: "trash"
            )
            .frame(minHeight: 44)
          }
          .disabled(model.isMutating)
          .accessibilityIdentifier("e2ee-security-delete-workspace-button")
        }
      }
    }
    .onAppear { isOpen = canOpen() }
    .onReceive(NotificationCenter.default.publisher(for: .lodyE2EESessionStoreDidChange).receive(on: RunLoop.main)) { _ in
      let opened = canOpen()
      guard opened != isOpen else { return }
      isOpen = opened
      if opened { model.load() }
    }
    .alert(
      String(localized: "e2ee.security.revokeDeviceTitle", bundle: .lody),
      isPresented: Binding(
        get: { pendingRevokeDevice != nil },
        set: { if !$0 { pendingRevokeDevice = nil } }
      ),
      presenting: pendingRevokeDevice
    ) { device in
      Button(String(localized: "common.cancel", bundle: .lody), role: .cancel) {}
      Button(String(localized: "e2ee.security.revokeButton", bundle: .lody), role: .destructive) {
        model.revokeDeviceAndRotate(deviceId: device.deviceId)
      }
    } message: { device in
      Text(
        String.localizedStringWithFormat(
          String(localized: "e2ee.security.revokeDeviceMessage", bundle: .lody),
          E2EEDeviceNames.revokeName(for: device)
        )
      )
    }
    .alert(
      String(localized: "e2ee.security.deleteWorkspaceTitle", bundle: .lody),
      isPresented: $showingDeleteWorkspaceConfirm
    ) {
      Button(String(localized: "common.cancel", bundle: .lody), role: .cancel) {}
      Button(String(localized: "e2ee.security.deleteWorkspaceConfirm", bundle: .lody), role: .destructive) {
        model.deleteWorkspace(onDeleted: onWorkspaceDeleted)
      }
    } message: {
      Text(String(localized: "e2ee.security.deleteWorkspaceMessage", bundle: .lody))
    }
    .alert(
      String(localized: "e2ee.security.removeMemberTitle", bundle: .lody),
      isPresented: Binding(
        get: { pendingRemoveMember != nil },
        set: { if !$0 { pendingRemoveMember = nil } }
      ),
      presenting: pendingRemoveMember
    ) { member in
      Button(String(localized: "common.cancel", bundle: .lody), role: .cancel) {
        pendingRemoveMember = nil
      }
      Button(String(localized: "e2ee.security.removeMemberButton", bundle: .lody), role: .destructive) {
        pendingRemoveMember = nil
        model.removeMemberAndRotate(membershipId: member.accountId)
      }
    } message: { member in
      Text(
        String.localizedStringWithFormat(
          String(localized: "e2ee.security.removeMemberMessage", bundle: .lody),
          member.name ?? member.email ?? member.accountId
        )
      )
    }
  }

  private var devicesSection: some View {
    Section(header: Text(String(localized: "e2ee.security.devicesHeader", bundle: .lody))) {
      if isOpen {
        if let summary = model.summary {
          ForEach(summary.devices, id: \.deviceId) { device in deviceRow(device, in: summary) }
        } else if model.isLoading {
          ProgressView().frame(maxWidth: .infinity, minHeight: 44)
        }
        pageButton(
          String(localized: "e2ee.security.addDeviceButton", bundle: .lody), symbol: "plus.circle",
          id: "e2ee-security-add-device-button", action: onOpenPairing
        )
        pageButton(
          String(localized: "e2ee.machineOffer.title", bundle: .lody), symbol: "desktopcomputer.and.arrow.down",
          id: "e2ee-security-machine-offer-button", action: onOpenMachineOffer
        )
      } else {
        Label(String(localized: "e2ee.recovery.cannotOpenWorkspace", bundle: .lody), systemImage: "lock.fill")
          .frame(minHeight: 44)
        pageButton(
          String(localized: "e2ee.gate.locked.pairButton", bundle: .lody), symbol: "qrcode.viewfinder",
          id: "e2ee-security-join-button", action: onJoin
        )
      }
    }
  }

  private func deviceRow(_ device: RuntimeContract.E2eeDeviceSummary, in summary: RuntimeContract.E2eeManageListResult) -> some View {
    let ownAccountId = summary.devices.first(where: { $0.isCurrent })?.accountId
    let isOwnDevice = ownAccountId == nil || device.accountId == ownAccountId
    return HStack {
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(device.label)
            .font(.body)
          if device.labelFromNote == true {
            Text(String(localized: "e2ee.security.deviceNoteMarker", bundle: .lody))
              .font(.caption2)
              .foregroundColor(.secondary)
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(Capsule().strokeBorder(Color.secondary.opacity(0.5), lineWidth: 0.5))
              .accessibilityHint(String(localized: "e2ee.security.deviceNoteHint", bundle: .lody))
          }
        }
        Text(E2EEDeviceNames.caption(for: device))
          .font(.caption)
          .foregroundColor(.secondary)
        Text(device.safetyNumber)
          .font(.system(.caption2, design: .monospaced))
          .foregroundColor(.secondary)
      }
      Spacer()
      if device.revoked {
        Text(String(localized: "e2ee.security.revokedTag", bundle: .lody))
          .font(.caption)
          .foregroundColor(.red)
      } else if !device.isCurrent && isOwnDevice {
        Button(role: .destructive) {
          pendingRevokeDevice = device
        } label: {
          Text(String(localized: "e2ee.security.revokeButton", bundle: .lody))
            .font(.footnote.weight(.semibold))
            .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.borderless)
        .disabled(model.isMutating)
        .accessibilityIdentifier("e2ee-security-revoke-\(device.deviceId.prefix(8))")
      }
    }
    .frame(minHeight: 44)
  }

  private func keySection(_ summary: RuntimeContract.E2eeManageListResult) -> some View {
    Section {
      VStack(alignment: .leading, spacing: 4) {
        Text(String(localized: "e2ee.security.deviceCodeLabel", bundle: .lody))
          .font(.caption)
          .foregroundColor(.secondary)
        Text(summary.safetyNumber)
          .font(.system(.callout, design: .monospaced))
          .textSelection(.enabled)
          .accessibilityIdentifier("e2ee-security-safety-number")
      }
      if let delivery = summary.deliverySummary {
        HStack {
          Text(String(localized: "e2ee.security.keyDeliveryLabel", bundle: .lody))
          Spacer()
          Text(
            String.localizedStringWithFormat(
              String(localized: "e2ee.security.keyDeliverySummary", bundle: .lody),
              delivery.installed,
              delivery.pending,
              delivery.needsRepair
            )
          )
          .font(.caption)
          .foregroundColor(delivery.needsRepair > 0 ? .orange : .secondary)
          .accessibilityIdentifier("e2ee-security-delivery-summary")
        }
      }
      Button(action: model.rotateEpochManually) {
        HStack {
          Label(
            String(localized: "e2ee.security.rotateButton", bundle: .lody),
            systemImage: "arrow.triangle.2.circlepath"
          )
          Spacer()
          if model.isMutating { ProgressView() }
        }
        .frame(minHeight: 44)
      }
      .disabled(model.isMutating)
      .accessibilityIdentifier("e2ee-security-rotate-button")
      DisclosureGroup {
        supportRow(String(localized: "e2ee.security.epochLabel", bundle: .lody), "\(summary.epoch)", id: "e2ee-security-epoch-value")
        supportRow(String(localized: "e2ee.create.genesisLabel", bundle: .lody), summary.genesisHash, id: "e2ee-security-genesis-value")
      } label: {
        Text(String(localized: "e2ee.security.supportDetails", bundle: .lody))
          .frame(minHeight: 44)
          .accessibilityIdentifier("e2ee-security-support-details")
      }
    } header: {
      Text(String(localized: "e2ee.security.keyHeader", bundle: .lody))
    } footer: {
      Text(String(localized: "e2ee.security.keyFooter", bundle: .lody))
    }
  }

  private var recoverySection: some View {
    Section {
      pageButton(
        String(localized: "e2ee.recovery.title", bundle: .lody), symbol: "key.fill",
        id: "e2ee-security-recovery-button", action: onOpenRecovery
      )
    } header: {
      Text(String(localized: "e2ee.security.recoveryHeader", bundle: .lody))
    } footer: {
      Text(String(localized: "e2ee.recovery.workspaceFooter", bundle: .lody))
    }
  }

  private func supportRow(_ title: String, _ value: String, id: String) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title).font(.caption).foregroundColor(.secondary)
      Text(value).font(.system(.footnote, design: .monospaced)).textSelection(.enabled).accessibilityIdentifier(id)
    }
  }

  private func pageButton(_ title: String, symbol: String, id: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Label(title, systemImage: symbol)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }
    .accessibilityIdentifier(id)
  }
}

/// Settings › Encryption & Devices, the one Settings entry for an encrypted workspace: devices and
/// adding one, this device's safety code and replacing the workspace key, then recovery.
@MainActor
final class E2EESecuritySettingsController: UIViewController {
  private let workspaceId: String
  private let previewMode: Bool
  private let model: E2EESecuritySettingsModel
  private var hostingController: UIHostingController<E2EESecuritySettingsView>?

  init(workspaceId: String, previewMode: Bool = false) {
    self.workspaceId = workspaceId
    self.previewMode = previewMode
    self.model = E2EESecuritySettingsModel(workspaceId: workspaceId, previewMode: previewMode)
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "e2ee.security.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemGroupedBackground
    let wsId = workspaceId
    let isPreview = previewMode
    let hosting = UIHostingController(
      rootView: E2EESecuritySettingsView(
        model: model,
        canOpen: { isPreview || E2EESessionStore.shared.isUnlocked(wsId) },
        onJoin: { E2EEPairingController.presentScanner(workspaceId: wsId) },
        onOpenRecovery: { [weak self] in
          guard let self else { return }
          LodyShell.shared.pushNative(
            E2EERecoveryController(workspaceId: wsId, preview: isPreview ? .existing : nil),
            title: String(localized: "e2ee.recovery.title", bundle: .lody),
            from: self
          )
        },
        onOpenMachineOffer: { [weak self] in
          guard let self else { return }
          LodyShell.shared.pushNative(
            E2EEMachineOfferController(workspaceId: wsId, previewMode: isPreview),
            title: String(localized: "e2ee.machineOffer.title", bundle: .lody),
            from: self
          )
        },
        onOpenPairing: { [weak self] in
          guard let self else { return }
          LodyShell.shared.pushNative(
            E2EEPairingController(initialMode: .approver, workspaceId: wsId, previewMode: isPreview),
            title: String(localized: "e2ee.security.addDeviceButton", bundle: .lody),
            from: self
          )
        },
        onWorkspaceDeleted: { [weak self] in
          guard let self else { return }
          LodyShell.shared.close(from: self)
        }
      )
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
    model.load()
  }
}

/// How a device is named on Settings pages. Names come only from the encrypted workspace's own
/// notes or from this phone; a note's name is marked, and the short ID always stays visible.
enum E2EEDeviceNames {
  /// The first 8 digits of the ledger device ID, as on web and desktop.
  static func shortId(_ device: RuntimeContract.E2eeDeviceSummary) -> String {
    String(device.deviceId.prefix(8))
  }

  static func caption(for device: RuntimeContract.E2eeDeviceSummary) -> String {
    guard let approvedAt = device.approvedAt else {
      return String.localizedStringWithFormat(
        String(localized: "e2ee.security.deviceIdCaption", bundle: .lody), shortId(device))
    }
    let date = Date(timeIntervalSince1970: TimeInterval(approvedAt) / 1000)
      .formatted(date: .abbreviated, time: .shortened)
    return String.localizedStringWithFormat(
      String(localized: "e2ee.security.deviceApprovedCaption", bundle: .lody), shortId(device), date)
  }

  /// The name the revoke confirmation shows: the note marker and the ID travel with it.
  static func revokeName(for device: RuntimeContract.E2eeDeviceSummary) -> String {
    if device.labelFromNote == true {
      return String.localizedStringWithFormat(
        String(localized: "e2ee.security.revokeDeviceNamedNote", bundle: .lody),
        device.label, shortId(device),
        String(localized: "e2ee.security.deviceNoteMarker", bundle: .lody))
    }
    return String.localizedStringWithFormat(
      String(localized: "e2ee.security.revokeDeviceNamed", bundle: .lody), device.label, shortId(device))
  }
}
