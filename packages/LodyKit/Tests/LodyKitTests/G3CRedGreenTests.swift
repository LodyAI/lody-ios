import Foundation
import LodyCore
import UIKit
import XCTest
@testable import LodyKit

@MainActor
final class G3CRedGreenTests: XCTestCase {
  private func makeTempDirectory() -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    addTeardownBlock {
      if FileManager.default.fileExists(atPath: dir.path) {
        try? FileManager.default.removeItem(at: dir)
      }
    }
    return dir
  }

  private func allLabels(in root: UIView) -> [UILabel] {
    var result: [UILabel] = []
    if let label = root as? UILabel {
      result.append(label)
    }
    for subview in root.subviews {
      result.append(contentsOf: allLabels(in: subview))
    }
    return result
  }

  private func allCollectionView(in root: UIView) -> UICollectionView? {
    if let collection = root as? UICollectionView { return collection }
    for subview in root.subviews {
      if let found = allCollectionView(in: subview) { return found }
    }
    return nil
  }

  // MARK: - Gap 1: Recovery Vault Restore & Manage in Rust Mode

  func testRustModeAllowsRecoveryVaultRestoreAndManagement() async throws {
    XCTAssertTrue(DataRuntimeBackendKind.rust.canManageRecoveryVault)
    XCTAssertTrue(E2EERecoveryPreview(.locked).makeModel(backend: .rust).canManageVault)
    XCTAssertTrue(E2EERecoveryPreview(.existing).makeModel(backend: .rust).canManageVault)

    let dir = makeTempDirectory()
    let wsId = "ws-rust-recovery-\(UUID().uuidString)"
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe(wsId, mode: .e2ee, genesis: String(repeating: "a", count: 64))
    let client = RuntimeClientProbe()
    client.runtimeReplies[RuntimeContract.Calls.E2eeRecovery.method] = #"{"ok":true,"workspaceId":"\#(wsId)"}"#
    let runtime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("local.sqlite")),
      preferredBackend: .rust,
      rustClientFactory: { _ in client },
      modePins: pins
    )
    defer { runtime.stop() }
    runtime.start(workspace: wsId, owner: "owner", userId: "user-1")

    let operations: [RuntimeContract.E2eeRecoveryParamsOperation] = [
      .vaultSetup,
      .vaultSetPassword,
      .vaultAddPasskey,
      .vaultRestore,
      .restore,
      .vaultReplace,
      .vaultContinueReplacement,
      .vaultAbandonReplacement,
      .vaultSaveFile,
    ]
    for op in operations {
      let result = try await runtime.performE2EE(
        RuntimeContract.Calls.E2eeRecovery.self,
        RuntimeContract.E2eeRecoveryParams(operation: op, workspaceId: wsId, password: "correct horse battery staple", method: .password)
      )
      XCTAssertTrue(result.ok, "Expected \(op) to forward cleanly in Rust mode")
    }
    let recoveryCalls = client.runtimeCalls.filter { $0.method == RuntimeContract.Calls.E2eeRecovery.method }
    XCTAssertEqual(recoveryCalls.count, operations.count)
  }

  // MARK: - Gap 1b: Recovery File Saving in Rust Mode & Locked Gate Navigation

  func testPerformRecoverySavesReturnedRecoveryFileB64AndActionModelRetriesCancelledSaveWithoutReCallingVaultSetup() async throws {
    let dir = makeTempDirectory()
    let wsId = "ws-rust-file-\(UUID().uuidString)"
    let pins = WorkspaceModePins(file: dir.appendingPathComponent("pins.json"))
    try pins.observe(wsId, mode: .e2ee, genesis: String(repeating: "b", count: 64))
    let client = RuntimeClientProbe()
    let fileBytes = Data("rust-recovery-file-cbor".utf8)
    let fileB64 = fileBytes.base64EncodedString()
    client.runtimeReplies[RuntimeContract.Calls.E2eeRecovery.method] =
      #"{"ok":true,"workspaceId":"\#(wsId)","vaultId":"v1","recoveryFileB64":"\#(fileB64)","fileName":"lody-recovery.lodyrecovery"}"#
    let runtime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("local.sqlite")),
      preferredBackend: .rust,
      rustClientFactory: { _ in client },
      modePins: pins
    )
    defer { runtime.stop() }
    runtime.start(workspace: wsId, owner: "owner", userId: "user-1")

    var savedParams: [RuntimeContract.E2eeSaveFileParams] = []
    var shouldCancel = true
    let firstAttempt = try await runtime.performRecovery(
      RuntimeContract.E2eeRecoveryParams(operation: .vaultSetup, workspaceId: wsId, method: .file),
      saveRecoveryFile: { params in
        savedParams.append(params)
        return shouldCancel ? .init(ok: false, errorCode: "e2ee_recovery_file_cancelled") : .init(ok: true)
      }
    )
    XCTAssertFalse(firstAttempt.ok)
    XCTAssertEqual(firstAttempt.errorCode, "e2ee_recovery_file_cancelled")
    XCTAssertEqual(firstAttempt.recoveryFileB64, fileB64)
    XCTAssertEqual(savedParams.first?.dataBase64, fileB64)
    XCTAssertEqual(savedParams.first?.fileName, "lody-recovery.lodyrecovery")

    shouldCancel = false
    let secondAttempt = try await runtime.performRecovery(
      RuntimeContract.E2eeRecoveryParams(operation: .vaultSaveFile, workspaceId: wsId, password: "correct horse battery staple", method: .password),
      saveRecoveryFile: { params in
        savedParams.append(params)
        return .init(ok: true)
      }
    )
    XCTAssertTrue(secondAttempt.ok)
    XCTAssertEqual(savedParams.count, 2)

    // Action model caches the unsaved recoveryFileB64 after cancel so retrying Submit only re-runs saveFile.
    var performCount = 0
    var saveAttempt = 0
    var finishedNotices: [E2EERecoveryModel.Notice?] = []
    let plan = RuntimeContract.E2eeRecoveryVaultPlan(
      hasVault: false, replacing: false, hasPassword: false, hasFile: false,
      passkeyCount: 0, passkeySupported: false, workspaces: []
    )
    var draft = E2EERecoveryDraft(action: .backUp, plan: plan, deviceName: "iPhone")
    draft.newMethod = .file
    let action = E2EERecoveryActionModel(
      draft: draft,
      workspaceId: wsId,
      perform: { _ in
        performCount += 1
        return RuntimeContract.E2eeRecoveryResult(
          ok: false, workspaceId: wsId, recoveryFileB64: fileB64, fileName: "lody-recovery.lodyrecovery",
          errorCode: "e2ee_recovery_file_cancelled"
        )
      },
      saveFile: { params in
        saveAttempt += 1
        XCTAssertEqual(params.dataBase64, fileB64)
        return .init(ok: true)
      },
      finished: { finishedNotices.append($0) }
    )
    await action.submit()
    XCTAssertEqual(performCount, 1)
    XCTAssertEqual(saveAttempt, 0)
    await action.submit()
    XCTAssertEqual(performCount, 1, "Retrying a cancelled save must not re-invoke vaultSetup")
    XCTAssertEqual(saveAttempt, 1)
    XCTAssertEqual(finishedNotices.compactMap { $0 }.count, 1)
  }

  func testLockedGateOffersRecoveryRestoreInRustMode() async throws {
    let dir = makeTempDirectory()
    let wsId = "ws-locked-rust"
    let client = RuntimeClientProbe()
    let runtime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("local.sqlite")),
      preferredBackend: .rust,
      rustClientFactory: { _ in client }
    )
    let previous = DataRuntime.current
    DataRuntime.current = runtime
    defer {
      DataRuntime.current = previous
      runtime.stop()
    }

    let gate = E2EEGateStateView(state: E2EEWorkspaceState(workspaceId: wsId, kind: .locked))
    var openedRecovery = false
    gate.onImportRecovery = { openedRecovery = true }
    let config = E2EEGateStateView.configuration(for: E2EEWorkspaceState(workspaceId: wsId, kind: .locked), handlers: gate)
    config.secondaryButtonAction?()
    XCTAssertTrue(openedRecovery)

    let model = E2EERecoveryModel.live(workspaceId: wsId)
    XCTAssertTrue(model.canManageVault)
    XCTAssertFalse(model.canOpenWorkspace)
  }

  // MARK: - Gap 2: E2EE Onboarding Guide Explains Desktop Personal-Device Pairing & CLI Offer

  func testEncryptedHomeOnboardingExplainsDesktopPersonalDevicePairingAndCliOffer() {
    let encryptedPairing = HomeMachinePairing(service: nil, encrypted: true)
    let view = HomeOnboardingView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), pairing: encryptedPairing)
    view.setNeedsLayout()
    view.layoutIfNeeded()

    let combined = allLabels(in: view).compactMap(\.text).joined(separator: "\n")
    let desktopHint = String(localized: "home.onboarding.desktopHint", bundle: .lody)
    let desktopEncryptedHint = String(localized: "home.onboarding.desktopEncryptedHint", bundle: .lody)
    let commandEncryptedHint = String(localized: "home.onboarding.commandEncryptedHint", bundle: .lody)
    XCTAssertNotEqual(desktopEncryptedHint, desktopHint)
    XCTAssertFalse(combined.contains(desktopHint))
    XCTAssertTrue(combined.contains(desktopEncryptedHint))
    XCTAssertTrue(combined.contains(commandEncryptedHint))
    XCTAssertTrue(
      combined.contains("--e2ee-offer"),
      "Encrypted onboarding must explain CLI --e2ee-offer pairing: \(combined)"
    )

    if let enPath = Bundle.lody.path(forResource: "en", ofType: "lproj"),
       let enBundle = Bundle(path: enPath) {
      let enDesktop = enBundle.localizedString(forKey: "home.onboarding.desktopEncryptedHint", value: nil, table: nil)
      let enCommand = enBundle.localizedString(forKey: "home.onboarding.commandEncryptedHint", value: nil, table: nil)
      XCTAssertFalse(enDesktop.localizedCaseInsensitiveContains("connect automatically"))
      XCTAssertTrue(enDesktop.localizedCaseInsensitiveContains("personal device"))
      XCTAssertTrue(enDesktop.localizedCaseInsensitiveContains("qr") || enDesktop.localizedCaseInsensitiveContains("pairing code"))
      XCTAssertTrue(enCommand.contains("--e2ee-offer"))
    }

    let plaintextPairing = HomeMachinePairing(service: nil, encrypted: false)
    let plaintextView = HomeOnboardingView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), pairing: plaintextPairing)
    plaintextView.setNeedsLayout()
    plaintextView.layoutIfNeeded()
    let plaintextText = allLabels(in: plaintextView).compactMap(\.text).joined(separator: "\n")
    XCTAssertFalse(plaintextText.contains("--e2ee-offer"))
    XCTAssertTrue(plaintextText.contains(desktopHint))
  }

  // MARK: - Gap 3: NativeDebugController Rust Hygiene

  func testNativeDebugShowsActiveBackendKindAndHidesWebViewFaultInjectionInRustMode() {
    let rustSection = NativeDebugController.runtimeSection(
      status: ["backend": "rust", "state": "live", "generation": 2, "reason": "rust_ready"],
      fallbackKind: .rust
    )
    XCTAssertEqual(rustSection.rows.map(\.id), ["runtime-state"])
    XCTAssertEqual(rustSection.rows.first?.title, "Rust · live")
    XCTAssertTrue(rustSection.footer.isEmpty)

    let webviewSection = NativeDebugController.runtimeSection(
      status: ["backend": "webview", "state": "live", "generation": 1],
      fallbackKind: .webview
    )
    XCTAssertEqual(webviewSection.rows.map(\.id), ["runtime-state", "runtime-hang", "runtime-restart"])
    XCTAssertEqual(webviewSection.rows.first?.title, "WebView · live")
    XCTAssertFalse(webviewSection.footer.isEmpty)

    let unavailableRust = NativeDebugController.runtimeSection(status: nil, fallbackKind: .rust)
    XCTAssertEqual(unavailableRust.rows.map(\.id), ["runtime-state"])
    XCTAssertEqual(unavailableRust.rows.first?.subtitle, "Rust")

    let dir = makeTempDirectory()
    let client = RuntimeClientProbe()
    let runtime = DataRuntime(
      localStore: LocalStore(url: dir.appendingPathComponent("local.sqlite")),
      preferredBackend: .rust,
      rustClientFactory: { _ in client }
    )
    let previous = DataRuntime.current
    DataRuntime.current = runtime
    defer {
      DataRuntime.current = previous
      runtime.stop()
    }

    let debug = NativeDebugController()
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
    window.rootViewController = debug
    window.makeKeyAndVisible()
    debug.view.layoutIfNeeded()

    guard let collection = allCollectionView(in: debug.view) else {
      return XCTFail("Expected UICollectionView in NativeDebugController")
    }
    collection.layoutIfNeeded()

    // Scroll to bottom so the runtime section cells are materialized.
    let lastSection = max(0, collection.numberOfSections - 1)
    let lastItem = max(0, collection.numberOfItems(inSection: lastSection) - 1)
    collection.scrollToItem(at: IndexPath(item: lastItem, section: lastSection), at: .bottom, animated: false)
    collection.layoutIfNeeded()

    let cells = collection.visibleCells.compactMap { $0 as? UICollectionViewListCell }
    let ids = cells.compactMap(\.accessibilityIdentifier)
    XCTAssertTrue(ids.contains("runtime-state"), "Missing runtime-state row; visible ids: \(ids)")
    XCTAssertFalse(ids.contains("runtime-hang"), "WebView hang button must be hidden in Rust mode")
    XCTAssertFalse(ids.contains("runtime-restart"), "WebView restart button must be hidden in Rust mode")

    if let stateCell = cells.first(where: { $0.accessibilityIdentifier == "runtime-state" }),
       let content = stateCell.contentConfiguration as? UIListContentConfiguration {
      let combined = [content.text, content.secondaryText].compactMap { $0 }.joined(separator: " ")
      XCTAssertTrue(combined.contains("Rust"), "Expected runtime-state row to show Rust backendKind, got: \(combined)")
    } else {
      XCTFail("Expected runtime-state cell with UIListContentConfiguration")
    }
  }

  // MARK: - Gap 4: Dead FlockDecoder Removal

  func testDeadFlockDecoderIsRemoved() {
    XCTAssertNil(NSClassFromString("_TtC7LodyKit12FlockDecoder"), "Dead FlockDecoder class should be removed")
    XCTAssertNil(Bundle.main.url(forResource: "FlockDecoder", withExtension: "html"), "Dead FlockDecoder.html should be removed")
  }
}
