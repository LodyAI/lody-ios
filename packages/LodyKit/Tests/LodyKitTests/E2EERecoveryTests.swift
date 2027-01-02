import LodyCore
import XCTest
@testable import LodyKit

@MainActor
final class E2EERecoveryTests: XCTestCase {
  private typealias Draft = E2EERecoveryDraft
  private typealias Params = RuntimeContract.E2eeRecoveryParams
  private typealias Result = RuntimeContract.E2eeRecoveryResult

  private final class Observed {
    var notices: [E2EERecoveryModel.Notice?] = []
    var opened = false
    var closed = false
    var results: [Result] = []
    var plan: RuntimeContract.E2eeRecoveryVaultPlan?
  }

  private func plan(
    hasVault: Bool = true, hasPassword: Bool = true, hasFile: Bool = false, passkeys: Int = 0,
    passkeyUnconfirmed: Bool = false, passkeySupported: Bool = true, replacing: Bool = false
  ) -> RuntimeContract.E2eeRecoveryVaultPlan {
    .init(
      hasVault: hasVault, replacing: replacing, hasPassword: hasPassword, hasFile: hasFile, passkeyCount: passkeys,
      passkeyUnconfirmed: passkeyUnconfirmed, passkeySupported: passkeySupported,
      workspaces: [
        .init(workspaceId: "this", name: "This", covered: true, backedUp: false),
        .init(workspaceId: "a", name: "A", covered: false, backedUp: true),
        .init(workspaceId: "b", name: "B", covered: false, backedUp: false),
      ]
    )
  }

  private func draft(_ action: Draft.Action, _ plan: RuntimeContract.E2eeRecoveryVaultPlan?) -> Draft {
    Draft(action: action, plan: plan, deviceName: "iPhone")
  }

  func testRustVaultCanManageAndRestoreInAllScenarios() async throws {
    for scenario in [E2EERecoveryPreview.Scenario.existing, .empty, .locked, .replacing] {
      let model = E2EERecoveryPreview(scenario).makeModel(backend: .rust)
      await model.load()
      XCTAssertNotNil(model.plan)
      XCTAssertTrue(model.canManageVault)
      XCTAssertEqual(model.canChangeMethods, scenario == .existing)
      XCTAssertTrue(E2EERecoveryPreview(scenario).makeModel(backend: .webview).canManageVault)
    }
  }

  func testAnUntestedWorkspaceIsUnconfirmedOnceABackupExists() {
    let existing = plan(), none = plan(hasVault: false, hasPassword: false)
    XCTAssertEqual(existing.workspaces.map { E2EEBackupStatus($0, in: existing) }, [.unconfirmed, .backedUp, .unconfirmed])
    XCTAssertEqual(E2EEBackupStatus(none.workspaces[0], in: none), .notBackedUp)
    XCTAssertEqual(E2EEBackupStatus(nil, in: existing), .unconfirmed)
    var lost = existing.workspaces[2]
    lost.backupMissing = true
    XCTAssertEqual(E2EEBackupStatus(lost, in: existing), .notBackedUp)
  }

  func testHomeOffersOnlyKnownMissingRecoveryInTheActiveEncryptedWorkspace() async {
    let team = AuthWorkspace(id: "team", name: "Team", slug: nil, image: nil, contentMode: .e2ee)
    var state = SessionListState(userId: "alice", workspaceId: team.id, workspaces: [team])
    let source = SessionSource(changes: [], read: { state }, write: { _, _, _ in })
    var backup = E2EERecoveryPreview(.empty)
    let home = HomeRecovery(source: source, preview: { _ in backup })
    func read() async {
      let loaded = expectation(description: "read active recovery plan")
      home.changed = { loaded.fulfill() }
      home.update(state, visible: true)
      await fulfillment(of: [loaded], timeout: 5)
      home.changed = nil
    }

    await read()
    XCTAssertTrue(home.needed)
    HomeRecovery.created(userId: "alice", workspaceId: team.id, outcome: .skipped)
    XCTAssertTrue(home.needed)
    state.catalog.machineIds = ["office"]
    await read()
    XCTAssertTrue(home.needed)
    HomeRecovery.created(userId: "bob", workspaceId: team.id, outcome: .backedUp)
    HomeRecovery.created(userId: "alice", workspaceId: "other", outcome: .backedUp)
    XCTAssertTrue(home.needed)
    HomeRecovery.created(userId: "alice", workspaceId: team.id, outcome: .backedUp)
    XCTAssertFalse(home.needed)

    backup = E2EERecoveryPreview(.existing)
    state.userId = "bob"
    await read()
    XCTAssertFalse(home.needed, "Untested does not mean missing")
    backup = E2EERecoveryPreview(.replacing)
    home.invalidate()
    await read()
    XCTAssertTrue(home.needed)
    state.workspaces = []
    home.update(state, visible: false)
    XCTAssertFalse(home.needed)
  }

  func testSetupWithNoUsableMethodNeedsExplicitReplacementAndKeepsRefusalsInPlace() async throws {
    let unavailable = plan(hasPassword: false, passkeys: 1, passkeySupported: false)
    let recovery = E2EERecoveryModel(workspaceId: "this", canOpen: { true }) { request in
      if request.operation == .vaultPlan { return Result(ok: true, vaultPlan: unavailable) }
      XCTAssertEqual(request.operation, .vaultReplace)
      XCTAssertEqual(request.compromised, false)
      return Result(ok: false, errorCode: "e2ee_recovery_conflict")
    }
    let setup = E2EERecoverySetupModel(workspaceName: "This", recovery: recovery)
    setup.onFinish = { _ in XCTFail("A refused replacement never protects the workspace") }
    await setup.load()
    XCTAssertTrue(setup.hasNoMethod)
    XCTAssertEqual(setup.action?.draft.action, .backUp)
    setup.openReplacement()
    let action = try XCTUnwrap(setup.action)
    XCTAssertEqual(action.draft.action, .replace)
    action.draft.newMethod = .password
    action.draft.newPassword = "new passphrase"
    action.draft.confirmPassword = action.draft.newPassword
    await action.submit()
    await setup.load()
    XCTAssertTrue(setup.action === action)
    XCTAssertEqual(action.error, E2EERecoveryMessage.text(code: "e2ee_recovery_conflict"))
    XCTAssertTrue(action.canSubmit)
  }

  func testSetupResumesInsteadOfStartingOverAndChecksThisWorkspaceAfterwards() async throws {
    var current = plan(replacing: true)
    let recovery = E2EERecoveryModel(workspaceId: "this", canOpen: { true }) { request in
      if request.operation == .vaultPlan { return Result(ok: true, vaultPlan: current) }
      XCTAssertEqual(request.operation, .vaultContinueReplacement)
      current.replacing = false
      current.workspaces[0].backupMissing = true
      return Result(ok: true, backedUpWorkspaceIds: ["a"])
    }
    let setup = E2EERecoverySetupModel(workspaceName: "This", recovery: recovery)
    var result: E2EERecoverySetupModel.Outcome?
    setup.onFinish = { result = $0 }
    await setup.load()
    XCTAssertNil(setup.action)
    XCTAssertEqual(setup.replacement, .continueReplacement)
    setup.openReplacement()
    let resume = try XCTUnwrap(setup.action)
    XCTAssertTrue(resume.draft.opensBackup)
    resume.draft.openMethod = .password
    resume.draft.openPassword = "replacement password"
    await resume.submit()
    await setup.load()
    XCTAssertNil(result)
    XCTAssertEqual(setup.action?.draft.action, .backUp)
    current.workspaces[0].backupMissing = nil
    current.workspaces[0].backedUp = true
    await setup.load()
    XCTAssertEqual(result, .backedUp)
  }

  func testAReplacementNamesTheWorkspacesThatStopIt() async throws {
    let refused = Result(ok: false, errorCode: "e2ee_recovery_workspace_missing", missingWorkspaceNames: ["Research"])
    var replace = draft(.replace, plan())
    replace.newMethod = .password
    replace.newPassword = "twelve chars"
    replace.confirmPassword = "twelve chars"
    let action = E2EERecoveryActionModel(draft: replace, workspaceId: "this", perform: { _ in refused }, finished: { _ in })
    await action.submit()
    XCTAssertTrue(try XCTUnwrap(action.error).contains("Research"))
  }

  func testGivingUpAReplacementTellsWhichWorkspacesLostTheirBackup() async throws {
    for lost in [true, false] {
      let observed = Observed()
      observed.plan = plan(replacing: true)
      let model = E2EERecoveryModel(workspaceId: "this", canOpen: { true }, perform: { params in
        if params.operation == .vaultAbandonReplacement {
          observed.plan?.replacing = false
          observed.plan?.workspaces[1].backedUp = !lost
          observed.plan?.workspaces[1].backupMissing = lost
        }
        return Result(ok: true, vaultPlan: observed.plan)
      })
      await model.load()
      await model.abandonReplacement()
      let notice = try XCTUnwrap(model.notice)
      XCTAssertEqual(notice.style, lost ? .warning : .success)
      if lost {
        XCTAssertEqual(notice.text, String(format: String(localized: "e2ee.recovery.replaceAbandonedLost", bundle: .lody), "A"))
      } else {
        XCTAssertEqual(notice.text, String(localized: "e2ee.recovery.replaceAbandoned", bundle: .lody))
      }
    }
  }

  func testGivingUpAReplacementDoesNotNameAWorkspaceThatNeverHadABackup() async throws {
    let observed = Observed()
    observed.plan = plan(replacing: true)
    let model = E2EERecoveryModel(workspaceId: "this", canOpen: { true }, perform: { params in
      if params.operation == .vaultAbandonReplacement {
        observed.plan?.replacing = false
        for index in [1, 2] {
          observed.plan?.workspaces[index].backedUp = false
          observed.plan?.workspaces[index].backupMissing = true
        }
      }
      return Result(ok: true, vaultPlan: observed.plan)
    })
    await model.load()
    await model.abandonReplacement()
    let notice = try XCTUnwrap(model.notice)
    XCTAssertEqual(notice.style, .warning)
    XCTAssertEqual(notice.text, String(format: String(localized: "e2ee.recovery.replaceAbandonedLost", bundle: .lody), "A"))
  }

  func testTheFirstBackupCreatesAndLaterOnesOpen() {
    var first = draft(.backUp, plan(hasVault: false, hasPassword: false))
    XCTAssertFalse(first.opensBackup)
    XCTAssertEqual(first.newMethods, [.passkey, .password, .file])
    first.newMethod = .file
    XCTAssertTrue(first.canSubmit)
    XCTAssertEqual(first.request(workspaceId: "this"), Params(operation: .vaultSetup, workspaceId: "this", method: .file))

    var later = draft(.backUp, plan())
    XCTAssertEqual(later.openMethods, [.password])
    XCTAssertNil(later.settingUp)
    XCTAssertFalse(later.canSubmit)
    later.openPassword = "existing password"
    XCTAssertEqual(
      later.request(workspaceId: "this"),
      Params(operation: .vaultSetup, workspaceId: "this", password: "existing password", method: .password)
    )
  }

  func testAddingAMethodAsksSeparatelyForTheWayToOpen() {
    var passkey = draft(.addPasskey, plan())
    XCTAssertEqual(passkey.openMethod, .password)
    XCTAssertFalse(passkey.canSubmit, "Adding a passkey must ask how to open the backup")
    passkey.openPassword = "existing password"
    XCTAssertEqual(
      passkey.request(workspaceId: nil),
      Params(operation: .vaultAddPasskey, password: "existing password", method: .password, passkeyLabel: "iPhone")
    )

    var password = draft(.setPassword, plan(hasPassword: false, hasFile: true))
    password.openFile = .init(name: "backup", data: Data([1, 2]))
    password.newPassword = "elevenchars"
    password.confirmPassword = "elevenchars"
    XCTAssertFalse(password.canSubmit, "The backup refuses fewer than 12 characters")
    password.newPassword = "twelve chars"
    XCTAssertTrue(password.passwordMismatch)
    XCTAssertFalse(password.canSubmit)
    password.confirmPassword = "twelve chars"
    XCTAssertTrue(password.canSubmit)
    XCTAssertEqual(
      password.request(workspaceId: nil),
      Params(operation: .vaultSetPassword, fileBase64: "AQI=", newPassword: "twelve chars", method: .file)
    )
  }

  func testSettingUpAPasskeyTellsHowManyTimesItIsConfirmed() {
    // Creating a passkey backup: create the passkey, then prove it opens the backup.
    var first = draft(.backUp, plan(hasVault: false, hasPassword: false))
    XCTAssertEqual(first.passkeyConfirmations, 2)
    first.newMethod = .password
    XCTAssertNil(first.passkeyConfirmations)

    var replace = draft(.replace, plan())
    replace.newMethod = .passkey
    XCTAssertEqual(replace.passkeyConfirmations, 2)

    // Adding a passkey opens the backup first; a passkey used for that is one more sheet.
    var add = draft(.addPasskey, plan(passkeys: 1))
    XCTAssertEqual(add.openMethod, .passkey)
    XCTAssertEqual(add.passkeyConfirmations, 3)
    add.openMethod = .password
    XCTAssertEqual(add.passkeyConfirmations, 2)

    XCTAssertNil(draft(.backUp, plan(passkeys: 1)).passkeyConfirmations, "Opening an existing backup sets nothing up")
  }

  func testOnlyWaysThisDeviceCanUseAreOffered() {
    XCTAssertEqual(draft(.backUp, plan(hasFile: true, passkeyUnconfirmed: true)).openMethods, [.passkey, .password, .file])
    XCTAssertEqual(draft(.backUp, plan(hasPassword: false, passkeys: 1, passkeySupported: false)).openMethods, [])
    XCTAssertFalse(draft(.backUp, plan(hasPassword: false, passkeys: 1, passkeySupported: false)).canSubmit)
    // The plan describes the current backup; its replacement may open another way.
    XCTAssertEqual(draft(.continueReplacement, plan(replacing: true)).openMethods, [.passkey, .password, .file])
  }

  func testRestoringStillReadsAFileSavedAtCreation() throws {
    var restore = draft(.restore, plan(hasVault: false, hasPassword: false))
    XCTAssertEqual(restore.openMethods, [.file])
    let bundle = try JSONSerialization.data(withJSONObject: ["v": 2, "kind": "lody-e2ee-recovery-bundle"])
    restore.openFile = .init(name: "lody-recovery-team.lodykey.json", data: bundle)
    XCTAssertTrue(restore.fileNeedsPassword)
    XCTAssertFalse(restore.canSubmit)
    restore.openPassword = "secret"
    XCTAssertEqual(
      restore.request(workspaceId: "this"),
      Params(operation: .vaultRestore, workspaceId: "this", fileBase64: bundle.base64EncodedString(), password: "secret", method: .file)
    )
    restore.openFile = .init(name: "lody-recovery.lody-recovery", data: Data([0x84, 0x01]))
    XCTAssertFalse(restore.fileNeedsPassword)
    XCTAssertTrue(restore.canSubmit)
  }

  func testAFailedActionStaysOpenAndReadsTheBackupAgain() async {
    let observed = Observed()
    var first = draft(.backUp, plan(hasVault: false, hasPassword: false))
    first.newMethod = .file
    observed.results = [
      Result(ok: false, errorCode: "e2ee_recovery_file_cancelled"), Result(ok: false, errorCode: "e2ee_recovery_file_unreadable"),
      Result(ok: true),
    ]
    let action = E2EERecoveryActionModel(
      draft: first, workspaceId: "this", perform: { _ in observed.results.removeFirst() }, finished: { observed.notices.append($0) }
    )
    action.close = { observed.closed = true }
    await action.submit()
    XCTAssertNil(action.error, "Closing the save sheet needs no explanation")
    await action.submit()
    XCTAssertEqual(action.error, E2EERecoveryMessage.text(code: "e2ee_recovery_file_unreadable"))
    XCTAssertFalse(observed.closed)
    XCTAssertEqual(observed.notices, [nil, nil])

    await action.submit()
    XCTAssertNil(action.error)
    XCTAssertTrue(observed.closed)
    XCTAssertEqual(observed.notices.compactMap { $0 }, [E2EERecoveryModel.Notice(text: Draft.Action.backUp.success)])
  }

  func testABackupThatFailsAfterItsFileIsSavedReturnsToThePage() async {
    let observed = Observed()
    var first = draft(.backUp, plan(hasVault: false, hasPassword: false))
    first.newMethod = .file
    let action = E2EERecoveryActionModel(
      draft: first, workspaceId: "this", perform: { _ in Result(ok: false, errorCode: "e2ee_recovery_pending") },
      finished: { observed.notices.append($0) }
    )
    action.close = { observed.closed = true }
    await action.submit()
    XCTAssertTrue(observed.closed, "The same request cannot open the backup that now exists")
    XCTAssertEqual(observed.notices.count, 1)
    XCTAssertEqual(observed.notices.first??.style, .error)
  }

  func testThePageOffersRestoreOnlyWhileTheWorkspaceIsClosed() async {
    let observed = Observed()
    let shown = plan()
    let model = E2EERecoveryModel(workspaceId: "this", canOpen: { observed.opened }, perform: { _ in Result(ok: true, vaultPlan: shown) })
    await model.load()
    XCTAssertFalse(model.canOpenWorkspace)
    XCTAssertFalse(model.canChangeMethods)
    observed.opened = true
    await model.refreshAccess()
    XCTAssertTrue(model.canOpenWorkspace)
    XCTAssertTrue(model.canChangeMethods)
    XCTAssertEqual(model.status, .unconfirmed)
    XCTAssertEqual(model.otherWorkspaces.map(\.status), [.backedUp, .unconfirmed])
  }

  func testAnUnknownPasskeyIsNotReportedAsMissing() async {
    let shown = plan(passkeyUnconfirmed: true)
    let model = E2EERecoveryModel(workspaceId: "this", canOpen: { true }, perform: { _ in Result(ok: true, vaultPlan: shown) })
    await model.load()
    XCTAssertNil(model.isSet(.passkey))
    XCTAssertEqual(model.isSet(.password), true)
    XCTAssertEqual(model.isSet(.file), false)
  }

  func testPendingSaveFileAllowsResaveWithoutDraftCanSubmitAndBlocksClose() async {
    let observed = Observed()
    var performCount = 0
    var savedFiles: [RuntimeContract.E2eeSaveFileParams] = []
    var saveFileDraft = draft(.saveFile, plan())
    saveFileDraft.openPassword = "existing password"
    let action = E2EERecoveryActionModel(
      draft: saveFileDraft,
      workspaceId: "this",
      perform: { _ in
        performCount += 1
        return Result(
          ok: false,
          recoveryFileB64: "AQI=",
          fileName: "backup.lodyrecovery",
          errorCode: "e2ee_recovery_file_cancelled"
        )
      },
      saveFile: { params in
        savedFiles.append(params)
        return .init(ok: true)
      },
      finished: { observed.notices.append($0) }
    )
    action.close = { observed.closed = true }

    await action.submit()
    XCTAssertEqual(performCount, 1)
    XCTAssertTrue(action.hasPendingSaveFile)
    XCTAssertFalse(observed.closed)

    // Even if the user clears the form password so draft.canSubmit is false, re-saving remains enabled.
    action.draft.openPassword = ""
    XCTAssertFalse(action.draft.canSubmit)
    XCTAssertTrue(action.canSubmit)

    let controller = E2EERecoveryActionController(model: action, previewMode: true)
    controller.loadViewIfNeeded()
    action.close = { observed.closed = true }
    XCTAssertFalse(controller.lodyPageShouldDismiss())

    await action.submit()
    XCTAssertEqual(performCount, 1, "Re-saving must reuse the pending file instead of re-running perform")
    XCTAssertEqual(savedFiles.count, 1)
    XCTAssertEqual(savedFiles.first?.fileName, "backup.lodyrecovery")
    XCTAssertEqual(savedFiles.first?.dataBase64, "AQI=")
    XCTAssertFalse(action.hasPendingSaveFile)
    XCTAssertTrue(observed.closed)
    XCTAssertTrue(controller.lodyPageShouldDismiss())
  }

  func testLoadErrorKeepsPlanMutationsDisabledWhileAllowingStandaloneFileRestore() async {
    let model = E2EERecoveryModel(
      workspaceId: "this",
      canOpen: { false },
      perform: { _ in Result(ok: false, errorCode: "e2ee_network_unavailable") }
    )
    await model.load()
    XCTAssertNotNil(model.loadError)
    XCTAssertFalse(model.canChangeMethods)

    let restoreAction = model.makeAction(.restore)
    XCTAssertTrue(restoreAction.draft.openMethods.contains(.file))
  }
}
