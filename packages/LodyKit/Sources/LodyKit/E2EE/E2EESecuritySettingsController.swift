import LodyCore
import SwiftUI
import UIKit

@MainActor
final class E2EESecuritySettingsModel: ObservableObject {
  @Published var summary: RuntimeContract.E2eeManageListResult?
  @Published var ledgerHistory: RuntimeContract.E2eeLedgerHistoryResult?
  @Published var machineSharingPolicies: [RuntimeContract.E2eeMachineSharingPolicySummary] = []
  @Published var machineNames: [String: String] = [:]
  @Published var isLoading = false
  @Published var isMutating = false
  @Published var isLoadingFullHistory = false
  @Published var fullHistoryError: String?
  @Published var auditState: E2EELedgerAuditState = .idle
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
      self.ledgerHistory = Self.previewHistoryFixture(workspaceId: workspaceId)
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

  static func previewHistoryFixture(workspaceId: String) -> RuntimeContract.E2eeLedgerHistoryResult {
    let genesisHash = String(repeating: "a1b2c3d4", count: 8)
    let headHash = String(repeating: "f5e6d7c8", count: 8)
    return RuntimeContract.E2eeLedgerHistoryResult(
      workspaceId: workspaceId,
      genesisHash: genesisHash,
      headHash: headHash,
      totalLength: 15,
      records: [
        RuntimeContract.E2eeLedgerHistoryRecord(
          index: 0,
          hash: genesisHash,
          operationType: "genesis",
          actorLabel: "Alice Owner",
          deviceId: String(repeating: "11", count: 32),
          fields: [
            RuntimeContract.E2eeLedgerHistoryRecordField(key: "signer", value: String(repeating: "11", count: 32)),
          ]
        ),
        RuntimeContract.E2eeLedgerHistoryRecord(
          index: 13,
          hash: String(repeating: "d4c3b2a1", count: 8),
          operationType: "checkpoint",
          actorLabel: "Alice Owner",
          parentPosition: 12,
          fields: [
            RuntimeContract.E2eeLedgerHistoryRecordField(key: "parentPosition", value: "12"),
          ]
        ),
        RuntimeContract.E2eeLedgerHistoryRecord(
          index: 14,
          hash: headHash,
          operationType: "admitDevice",
          actorLabel: "Alice Owner",
          deviceId: String(repeating: "22", count: 32),
          deviceLabel: "MacBook-Pro · macOS 26.1",
          deviceLabelFromNote: true,
          deviceKind: "personal",
          approvedAt: 1_765_396_020_000,
          fields: [
            RuntimeContract.E2eeLedgerHistoryRecordField(key: "deviceId", value: String(repeating: "22", count: 32)),
          ]
        ),
      ],
      auditedFullHistory: false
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
        if let localHistory = try? await runtime.performE2EE(
          RuntimeContract.Calls.E2eeLedgerHistory.self,
          RuntimeContract.E2eeLedgerHistoryParams(workspaceId: workspaceId, mode: .local)
        ) {
          let previous = ledgerHistory
          let headChanged = previous.map {
            $0.totalLength != localHistory.totalLength
              || $0.headHash.lowercased() != localHistory.headHash.lowercased()
          } ?? false
          if headChanged {
            auditState = .idle
            fullHistoryError = nil
          }
          if let previous, previous.auditedFullHistory == true {
            switch E2EELedgerHistory.mergeAudited(current: localHistory, audited: previous) {
            case .merged(let next), .advanced(let next):
              ledgerHistory = next
            case .conflict:
              ledgerHistory = localHistory
            }
          } else {
            ledgerHistory = localHistory
          }
        }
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

  func loadFullHistory() {
    guard !isLoadingFullHistory else { return }
    isLoadingFullHistory = true
    fullHistoryError = nil
    Task { @MainActor in
      defer { isLoadingFullHistory = false }
      if previewMode {
        if let current = ledgerHistory {
          var filled = current
          filled.records = (0..<current.totalLength).map { idx in
            current.records.first(where: { $0.index == idx })
              ?? RuntimeContract.E2eeLedgerHistoryRecord(
                index: idx,
                hash: String(format: "%064x", idx + 1),
                operationType: "publishEpoch",
                actorLabel: "Alice Owner",
                epoch: idx,
                fields: [
                  RuntimeContract.E2eeLedgerHistoryRecordField(key: "epoch", value: "\(idx)"),
                ]
              )
          }
          filled.auditedFullHistory = true
          ledgerHistory = filled
          auditState = .verified(total: filled.totalLength)
        }
        return
      }
      do {
        let runtime = try DataRuntime.requireCurrent()
        let audited = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eeLedgerHistory.self,
          RuntimeContract.E2eeLedgerHistoryParams(workspaceId: workspaceId, mode: .audit),
          timeout: RuntimeContract.Calls.E2eeLedgerHistory.timeout
        )
        if let current = ledgerHistory {
          let merged = E2EELedgerHistory.mergeAudited(current: current, audited: audited)
          switch merged {
          case .merged(let next), .advanced(let next):
            ledgerHistory = next
            auditState = E2EELedgerHistory.auditStateAfterMerge(result: merged, audited: audited)
          case .conflict:
            fullHistoryError = String(localized: "e2ee.history.auditMismatch", bundle: .lody)
            auditState = .mismatch(code: "e2ee_audit_state_conflict")
          }
        } else {
          ledgerHistory = audited
          auditState = .verified(total: audited.totalLength)
        }
      } catch {
        fullHistoryError = String(localized: "e2ee.history.loadFullFailed", bundle: .lody)
      }
    }
  }

  func verifyEveryRecord() {
    guard auditState != .running else { return }
    auditState = .running
    fullHistoryError = nil
    Task { @MainActor in
      if previewMode {
        loadFullHistory()
        return
      }
      do {
        let runtime = try DataRuntime.requireCurrent()
        let audited = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eeLedgerHistory.self,
          RuntimeContract.E2eeLedgerHistoryParams(workspaceId: workspaceId, mode: .audit),
          timeout: RuntimeContract.Calls.E2eeLedgerHistory.timeout
        )
        if let current = ledgerHistory {
          let merged = E2EELedgerHistory.mergeAudited(current: current, audited: audited)
          switch merged {
          case .merged(let next), .advanced(let next):
            ledgerHistory = next
            auditState = E2EELedgerHistory.auditStateAfterMerge(result: merged, audited: audited)
          case .conflict:
            fullHistoryError = String(localized: "e2ee.history.auditMismatch", bundle: .lody)
            auditState = .mismatch(code: "e2ee_audit_state_conflict")
          }
        } else {
          ledgerHistory = audited
          auditState = .verified(total: audited.totalLength)
        }
      } catch {
        auditState = E2EELedgerHistory.classifyAuditFailure(error)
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
      if isOpen, let history = model.ledgerHistory { historySection(history) }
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

  private func historySection(_ history: RuntimeContract.E2eeLedgerHistoryResult) -> some View {
    let rows = E2EELedgerHistory.rows(for: history)
    let countText = E2EELedgerHistory.toggleCountText(for: history)
    return Section(header: Text(String(localized: "e2ee.history.header", bundle: .lody))) {
      DisclosureGroup {
        ForEach(rows) { row in
          switch row {
          case .omitted(let fromIndex, let toIndex):
            omittedHistoryRow(fromIndex: fromIndex, toIndex: toIndex)
          case .record(let record):
            historyRecordRow(record)
          }
        }
        if let loadError = model.fullHistoryError {
          Text(loadError)
            .font(.footnote)
            .foregroundColor(.red)
            .accessibilityIdentifier("e2ee-history-load-error")
        }
      } label: {
        Text(
          String.localizedStringWithFormat(
            String(localized: "e2ee.history.toggle", bundle: .lody),
            countText
          )
        )
        .frame(minHeight: 44)
        .accessibilityIdentifier("e2ee-history-toggle")
      }

      Button(action: model.verifyEveryRecord) {
        HStack {
          Label(
            String(localized: "e2ee.history.verifyAllButton", bundle: .lody),
            systemImage: "checkmark.shield"
          )
          Spacer()
          if model.auditState == .running { ProgressView() }
        }
        .frame(minHeight: 44)
      }
      .disabled(model.auditState == .running || model.isLoadingFullHistory)
      .accessibilityIdentifier("e2ee-history-verify-all")

      switch model.auditState {
      case .idle, .running:
        EmptyView()
      case .verified(let total):
        Text(
          String.localizedStringWithFormat(
            String(localized: "e2ee.history.auditVerified", bundle: .lody),
            total
          )
        )
        .font(.footnote)
        .foregroundColor(.green)
        .accessibilityIdentifier("e2ee-history-audit-verified")
      case .networkFailed:
        Text(String(localized: "e2ee.history.auditNetworkFailed", bundle: .lody))
          .font(.footnote)
          .foregroundColor(.orange)
          .accessibilityIdentifier("e2ee-history-audit-network-failed")
      case .mismatch(let code):
        VStack(alignment: .leading, spacing: 4) {
          Text(String(localized: "e2ee.history.auditMismatch", bundle: .lody))
            .font(.footnote)
            .foregroundColor(.red)
          Text(code)
            .font(.system(.caption2, design: .monospaced))
            .foregroundColor(.secondary)
            .textSelection(.enabled)
        }
        .accessibilityIdentifier("e2ee-history-audit-mismatch")
      case .failed(let code):
        VStack(alignment: .leading, spacing: 4) {
          Text(String(localized: "e2ee.history.auditFailed", bundle: .lody))
            .font(.footnote)
            .foregroundColor(.red)
          Text(code)
            .font(.system(.caption2, design: .monospaced))
            .foregroundColor(.secondary)
            .textSelection(.enabled)
        }
        .accessibilityIdentifier("e2ee-history-audit-failed")
      }
    }
  }

  private func omittedHistoryRow(fromIndex: Int, toIndex: Int) -> some View {
    let range = E2EELedgerHistory.omittedRangeLabel(fromIndex: fromIndex, toIndex: toIndex)
    let count = toIndex - fromIndex + 1
    return VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(range)
          .font(.footnote.monospacedDigit())
          .foregroundColor(.secondary)
        Text(E2EELedgerHistory.omittedText(count: count))
          .font(.footnote)
          .foregroundColor(.secondary)
      }
      Button(action: model.loadFullHistory) {
        HStack(spacing: 6) {
          if model.isLoadingFullHistory {
            ProgressView().controlSize(.small)
            Text(String(localized: "e2ee.history.loadingFull", bundle: .lody))
              .font(.footnote.weight(.medium))
          } else {
            Text(String(localized: "e2ee.history.loadFullButton", bundle: .lody))
              .font(.footnote.weight(.medium))
          }
        }
        .frame(minHeight: 32)
      }
      .buttonStyle(.borderless)
      .disabled(model.isLoadingFullHistory || model.auditState == .running)
      .accessibilityIdentifier("e2ee-history-load-full")
    }
    .padding(.vertical, 4)
    .accessibilityIdentifier("e2ee-history-omitted-\(range)")
  }

  private func historyRecordRow(_ record: RuntimeContract.E2eeLedgerHistoryRecord) -> some View {
    DisclosureGroup {
      VStack(alignment: .leading, spacing: 6) {
        supportRow(
          String(localized: "e2ee.history.operationLabel", bundle: .lody),
          E2EELedgerHistory.operationDisplayName(record.operationType),
          id: "e2ee-history-op-\(record.index)"
        )
        if let label = record.deviceLabel, !label.isEmpty {
          supportRow(
            String(localized: "e2ee.history.deviceNoteLabel", bundle: .lody),
            label,
            id: "e2ee-history-note-\(record.index)"
          )
        }
        supportRow(
          String(localized: "e2ee.history.hashLabel", bundle: .lody),
          record.hash,
          id: "e2ee-history-hash-\(record.index)"
        )
        ForEach(record.fields, id: \.key) { field in
          supportRow(
            E2EELedgerHistory.fieldDisplayName(field.key),
            E2EELedgerHistory.fieldDisplayValue(for: field),
            id: "e2ee-history-field-\(record.index)-\(field.key)"
          )
        }
        if let rawHex = record.rawHex, !rawHex.isEmpty {
          DisclosureGroup(String(localized: "e2ee.history.rawRecord", bundle: .lody)) {
            Text(rawHex)
              .font(.system(.caption2, design: .monospaced))
              .foregroundColor(.secondary)
              .textSelection(.enabled)
          }
        }
      }
      .padding(.vertical, 4)
    } label: {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text("\(record.index + 1)")
          .font(.footnote.monospacedDigit())
          .foregroundColor(.secondary)
          .frame(minWidth: 24, alignment: .leading)
        VStack(alignment: .leading, spacing: 2) {
          Text(E2EELedgerHistory.eventSummary(for: record))
            .font(.subheadline)
            .lineLimit(2)
          if let approvedAt = record.approvedAt {
            Text(E2EELedgerHistory.formattedApprovedAt(approvedAt))
              .font(.caption)
              .foregroundColor(.secondary)
          }
        }
      }
      .frame(minHeight: 40)
    }
    .accessibilityIdentifier("e2ee-history-record-\(record.index + 1)")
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
