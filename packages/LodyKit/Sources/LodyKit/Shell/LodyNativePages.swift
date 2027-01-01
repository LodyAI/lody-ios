import UIKit

@MainActor
enum LodyNativePages {
  private static let factories: [String: ([String: Any]) -> UIViewController] = [
    "home": { _ in HomeController() },
    "debug": { _ in NativeDebugController() },
    "pull-request": { params in
      let repository = params["repository"] as! String
      let number = params["number"] as! Int
      let scope = SettingsActor.live(params)
      let store = PullRequestStore(repository: repository, number: number, scope: scope,
        service: .live(workspaceId: scope.workspaceId, repository: repository, number: number))
      let page = PullRequestController(store: store)
      page.investigate = { [weak page] text in
        guard let page else { throw PullRequestStore.failure("unavailable") }
        try await LodyShell.shared.callback(from: page, name: "onInvestigate", value: text)
      }
      return page
    },
    "pull-request-native-preview": { params in PullRequestPreviewController(params: params) },
    "pull-requests-overview": { _ in PullRequestsOverviewController() },
    "files": { params in
      FilesController(params: .init(workspaceId: params["workspaceId"] as! String, sessionId: params["sessionId"] as! String,
        relativePath: params["path"] as! String, userId: params["userId"] as! String))
    },
    "files-fixture": { params in
      FilesFixtureController(params: .init(workspaceId: params["workspaceId"] as! String, sessionId: params["sessionId"] as! String,
        relativePath: params["path"] as! String, userId: params["userId"] as! String))
    },
    "file-content": { params in
      let sessionId = params["sessionId"] as! String
      return FileContentController(sessionId: sessionId, path: params["path"] as! String, line: params["line"] as? Int,
        preview: params["preview"] as? Bool ?? false, feedback: .live(sessionId: sessionId))
    },
    "file-content-fixture": { params in FileContentFixtureController(params: params) },
    "file-diff-fixture": { params in FileDiffFixtureController(params: params) },
    "file-diff": { params in
      let sessionId = params["sessionId"] as! String
      return FileDiffController(request: .init(sessionId: sessionId, entryId: params["entryId"] as? String, path: params["path"] as! String),
        feedback: .live(sessionId: sessionId))
    },
    "workspace-changes": { params in
      let sessionId = params["sessionId"] as! String
      return WorkspaceChangesController(sessionId: sessionId, feedback: .live(sessionId: sessionId))
    },
    "app-icon": { _ in AppIconController() },
    "about": { _ in AboutController() },
    "preferences": { _ in PreferencesController() },
    "ai-usage": { _ in AIUsageController() },
    "ai-usage-preview": { _ in AIUsagePreviewController() },
    "project-visibility": { _ in ProjectVisibilityController() },
    "project-visibility-preview": { _ in ProjectVisibilityPreviewController() },
    "git-integrations": { _ in GitIntegrationsController() },
    "github-settings": { _ in GitHubSettingsController() },
    "github-settings-preview": { _ in GitHubSettingsPreviewController() },
    "schedules": { _ in SchedulesController() },
    "prompt-shortcuts": { _ in PromptShortcutsController() },
    "prompt-shortcuts-preview": { _ in PromptShortcutsPreviewController() },
    "agent-roles": { _ in AgentRolesController() },
    "agent-roles-preview": { _ in AgentRolesPreviewController() },
    "settings": { _ in SettingsController() },
    "settings-baseline": { params in SettingsBaselineController(scenario: params["scenario"] as? String ?? "live") },
    "workspace-editor": { params in WorkspaceEditorController(params: params) },
    "workspace-members-preview": { _ in WorkspaceMembersPreview.make() },
    "machines": { _ in MachinesController() },
    "machines-preview": { _ in MachinesPreview.make(scenario: "live") },
    "machines-e2ee-preview": { _ in MachinesPreview.make(scenario: "e2ee") },
    "machines-member-preview": { _ in MachinesPreview.make(scenario: "member") },
    "machines-empty-preview": { _ in MachinesPreview.make(scenario: "empty") },
    "machines-many-preview": { _ in MachinesPreview.make(scenario: "many") },
    "e2ee-invite-join": { _ in E2EEInviteJoinController() },
    "e2ee-invite-join-preview": { params in
      E2EEInviteJoinPreview.make(scenario: params["scenario"] as? String ?? "accept")
    },
    "e2ee-approval": { params in
      E2EEApprovalController(workspaceId: params["workspaceId"] as? String ?? "")
    },
    "e2ee-approval-preview": { _ in E2EEApprovalPreview.make() },
    "session": { params in SessionController(params: params) },
    "session-permission": { params in
      let sessionId = params["sessionId"] as! String
      return PermissionController(sessionId: sessionId, source: .live(sessionId: sessionId))
    },
    "permission-sheet-preview": { params in PermissionSheetPreviewController(scenario: params["scenario"] as! String) },
    "permission-native-preview": { params in PermissionPreviewController(waiting: params["waiting"] as? Bool == true) },
    "session-preview": { params in SessionPreviewController(scenario: params["scenario"] as? String ?? "live") },
    "send-preview": { params in SendPreviewController(params: params) },
    "agent-error-preview": { _ in AgentErrorPreviewController() },
    "machine-settings": { params in RemoteSettingsController(kind: "machine", scope: .live(params)) },
    "agent-settings": { params in AgentProvidersController(scope: .live(params)) },
    "settings-preview": { _ in SettingsPreviewController() },
    "agent-providers-preview": { _ in AgentProvidersPreview.make() },
    "agent-presets-preview": { _ in AgentProvidersAdvancedPreview.make(pi: false) },
    "agent-auth-methods-preview": { _ in AgentProvidersAuthPreview.make() },
    "agent-pi-preview": { _ in AgentProvidersAdvancedPreview.make(pi: true) },
    "machine-settings-preview": { _ in RemoteSettingsPreviews.machine() },
    "remote-setting-editor-preview": { params in RemoteSettingsPreviews.editor(params) },
    "diagnostics": { _ in DiagnosticsController() },
    "diagnostics-preview": { _ in DiagnosticsPreviewController() },
    "picker": { params in LodyNativePages.picker(params) },
    "directory-preview": { _ in DirectoryPreviewController() },
    "project": { params in ProjectController(projectId: params["projectId"] as? String ?? "") },
    "project-preview": { params in
      ProjectPreviewController(projectId: params["projectId"] as? String ?? "preview-lody", connected: params["offline"] == nil)
    },
    "activity": { params in
      ActivityController(workspaceId: params["workspaceId"] as? String ?? "", userId: params["userId"] as? String ?? "")
    },
    "activity-preview": { params in ActivityPreviewController(scenario: params["scenario"] as? String ?? "live") },
    "session-share": { params in
      SessionShareController(workspaceId: params["workspaceId"] as? String ?? "", sessionId: params["sessionId"] as? String ?? "")
    },
    "session-share-preview": { _ in SessionSharePreviewController() },
    "agent-error": { params in AgentErrorController(params: params) },
    "edit-message": { params in
      EditMessageController(sessionId: params["sessionId"] as! String, entryId: params["entryId"] as! String)
    },
    "edit-message-preview": { params in EditMessagePreviewController(scenario: params["scenario"] as? String ?? "retry") },
    "message-details": { params in
      let entryId = params["entryId"] as! String
      let entries = try! JSONDecoder().decode([ChatEntry].self, from: Data((params["entriesJSON"] as! String).utf8))
      return MessageDetailsController(entryId: entryId, entry: entries.first { $0.id == entryId })
    },
    "session-item-detail": { params in
      ItemDetailController(sessionId: params["sessionId"] as! String, entryId: params["entryId"] as! String,
                           itemIds: params["itemIds"] as! [String], generation: params["generation"] as! Int)
    },
    "item-detail-preview": { params in ItemDetailPreviewController(scenario: params["scenario"] as! String) },
    "message-share": { params in MessageShareController(contentJSON: params["contentJSON"] as? String ?? "") },
    "chat-share-image": { _ in ChatShareImagePreviewFixture.makeController() },
    "notification-settings": { _ in NotificationSettingsController() },
    "notification-preview": { _ in NotificationPreviewController() },
    "onboarding": { _ in OnboardingController() },
    "onboarding-preview": { _ in OnboardingPreviewController() },
    "first-run-workspace-preview": { _ in FirstRunWorkspaceController.preview() },
    "home-machine-pairing-preview": { params in HomeMachinePairingPreview.make(scenario: params["scenario"] as? String ?? "live") },
    "mention-picker": { params in MentionPickerController.page(params) },
    "create-session": { params in CreateSessionHostController(params: decode(CreateSessionHostParams.self, params) ?? CreateSessionHostParams()) },
    "create-session-preview": { params in CreateSessionPreviewController(scenario: params["scenario"] as? String ?? "create-parity") },
    "file-diff-preview": { _ in FileDiffPreviewController() },
    "workspace-changes-preview": { _ in WorkspaceChangesPreviewController() },
    "file-content-preview": { _ in FileContentPreviewController() },
    "today-preview": { params in TodayPreviewController.make(scenario: params["scenario"] as? String ?? "live") },
    "today-rich-preview": { _ in TodayPreviewController.make(scenario: "rich") },
    "today-move-preview": { _ in TodayPreviewController.make(scenario: "move") },
    "today-e2ee-preview": { _ in TodayPreviewController.make(scenario: "e2ee") },
    "e2ee-create-workspace": { _ in CreateWorkspaceController(initialKind: .encrypted, allowEncrypted: true) },
    "e2ee-create-workspace-preview": { _ in CreateWorkspaceController(initialKind: .encrypted, allowEncrypted: true, previewMode: true) },
    "workspace-create": { _ in CreateWorkspaceController() },
    "workspace-create-preview": { params in
      let scenario = params["scenario"] as? String ?? "standard"
      if scenario == "limit" {
        return CreateWorkspaceController(
          initialKind: .standard,
          previewMode: true,
          previewAvailability: WorkspaceCreationAvailability(canCreateFree: false, current: 2, limit: 2, hasPendingWorkspace: false)
        )
      }
      if scenario == "encrypted" {
        return CreateWorkspaceController(initialKind: .encrypted, allowEncrypted: true, previewMode: true)
      }
      if scenario == "encrypted-existing" {
        return CreateWorkspaceController(initialKind: .encrypted, allowEncrypted: true, previewMode: true, previewBackup: .existing)
      }
      return CreateWorkspaceController(initialKind: .standard, previewMode: true)
    },
    "e2ee-pairing": { params in
      let mode: E2EEPairingModel.Mode = (params["mode"] as? String) == "approver" ? .approver : .requester
      return E2EEPairingController(
        initialMode: mode,
        workspaceId: params["workspaceId"] as? String,
        initialCode: params["code"] as? String
      )
    },
    "e2ee-pairing-preview": { params in
      let mode: E2EEPairingModel.Mode = (params["mode"] as? String) == "approver" ? .approver : .requester
      return E2EEPairingController(initialMode: mode, previewMode: true)
    },
    "e2ee-pairing-type-preview": { _ in
      E2EEPairingController(scansToJoin: true, typesCode: true, previewMode: true)
    },
    "e2ee-pairing-review-preview": { params in
      let page = E2EEPairingController(initialMode: .approver, previewMode: true)
      if params["partly"] as? Bool == true {
        page.model.performPairApprove = { _ in .init(ok: true, status: "approved", unapprovedWorkspaceIds: ["studio"]) }
      }
      page.model.approverCodeInput = "7H4K9M2PQ8R5S3T6V1W4X9Y2Z5A8"
      page.model.startApproverWithCode()
      return page
    },
    "e2ee-pairing-scan-preview": { _ in E2EEPairingController(scansToJoin: true, previewMode: true) },
    "e2ee-pairing-revoked-preview": { _ in E2EEPairingController(previewMode: true, previewRevoked: true) },
    "e2ee-machine-offer": { params in
      E2EEMachineOfferController(workspaceId: params["workspaceId"] as? String ?? "")
    },
    "e2ee-machine-offer-preview": { _ in
      E2EEMachineOfferController(workspaceId: "ws-e2ee-preview", previewMode: true)
    },
    "e2ee-security-settings": { params in
      E2EESecuritySettingsController(workspaceId: params["workspaceId"] as? String ?? "")
    },
    "e2ee-security-settings-preview": { _ in
      E2EESecuritySettingsController(workspaceId: "ws-e2ee-preview", previewMode: true)
    },
    "e2ee-recovery": { params in
      E2EERecoveryController(workspaceId: params["workspaceId"] as? String)
    },
    "e2ee-lost-access-preview": { params in
      E2EELostAccessPreview.make(scenario: params["scenario"] as? String ?? "alone")
    },
    "e2ee-recovery-preview": { _ in E2EERecoveryController(preview: .existing) },
    "e2ee-recovery-rust-preview": { _ in E2EERecoveryController(preview: .existing, previewBackend: .rust) },
    "e2ee-recovery-empty-preview": { _ in E2EERecoveryController(preview: .empty) },
    "e2ee-recovery-replacing-preview": { _ in E2EERecoveryController(preview: .replacing) },
    "e2ee-recovery-locked-preview": { _ in E2EERecoveryController(preview: .locked) },
    "e2ee-gate-preview": { params in
      E2EEGatePreviewController(scenario: params["scenario"] as? String ?? "locked")
    },
  ]

  private static func picker(_ params: [String: Any]) -> UIViewController {
    let options = (params["options"] as? [[String: Any]] ?? []).map {
      (id: $0["id"] as? String ?? "", title: $0["title"] as? String ?? "", subtitle: $0["subtitle"] as? String ?? "")
    }
    let owner = WeakController()
    let picker = CreateChoiceController(
      title: params["title"] as? String ?? String(localized: "picker.title", bundle: .lody), header: params["header"] as? String ?? "",
      placeholder: params["placeholder"] as? String ?? String(localized: "picker.empty", bundle: .lody), options: options,
      selected: params["selectedId"] as? String, onPick: { id in LodyShell.shared.finish(from: owner.value, value: id) }
    )
    owner.value = picker
    return picker
  }

  private static func decode<Value: Decodable>(_ type: Value.Type, _ params: [String: Any]) -> Value? {
    guard let data = try? JSONSerialization.data(withJSONObject: params) else { return nil }
    return try? JSONDecoder().decode(type, from: data)
  }

  static func make(_ id: String, params: String?) -> UIViewController? {
    let object = params.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any]
    return factories[id]?(object ?? [:])
  }
}

private final class WeakController {
  weak var value: UIViewController?
}
