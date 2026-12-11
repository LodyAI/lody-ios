import LodyCore
import SwiftUI
import UIKit

@MainActor
struct E2EEInviteJoinService {
  var join: @MainActor (RuntimeContract.E2eeInviteJoinParams) async throws -> RuntimeContract.E2eeInviteJoinResult

  static var live: E2EEInviteJoinService {
    E2EEInviteJoinService(
      join: { params in
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        return try await runtime.perform(RuntimeContract.Calls.E2eeInviteJoin.self, params)
      }
    )
  }
}

@MainActor
final class E2EEInviteJoinViewModel: ObservableObject {
  enum Phase: Equatable {
    case form
    case submitting
    case waiting(requestId: String, workspaceId: String, safetyNumber: String?)
  }

  @Published var inviteLinkInput: String = ""
  @Published var phase: Phase = .form
  @Published var errorMessage: String?

  private let pendingInvite: E2EEPendingInvite?
  private let service: E2EEInviteJoinService

  init(pendingInvite: E2EEPendingInvite?, service: E2EEInviteJoinService) {
    self.pendingInvite = pendingInvite
    self.service = service
  }

  var hasPrefilledInvite: Bool { pendingInvite != nil }

  var prefilledInviteId: String { pendingInvite?.inviteId ?? "" }

  var hasSecret: Bool { pendingInvite?.secret != nil }

  func submit() async {
    guard phase == .form else { return }
    errorMessage = nil
    let params: RuntimeContract.E2eeInviteJoinParams
    if let pending = pendingInvite {
      params = RuntimeContract.E2eeInviteJoinParams(
        workspaceId: pending.workspace,
        inviteToken: pending.inviteId,
        memberOffer: pending.offerJson,
        shareSecret: pending.secret,
        deviceLabel: UIDevice.current.name
      )
    } else {
      let trimmed = inviteLinkInput.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        errorMessage = String(localized: "e2ee.invite.join.emptyLink", bundle: .lody)
        return
      }
      if let parsed = AppLink.parse(trimmed),
         case .e2eeInvite(let workspace, let inviteId, let offerJson, let secret) = parsed {
        params = RuntimeContract.E2eeInviteJoinParams(
          workspaceId: workspace,
          inviteToken: inviteId,
          memberOffer: offerJson,
          shareSecret: secret,
          deviceLabel: UIDevice.current.name
        )
      } else {
        params = RuntimeContract.E2eeInviteJoinParams(
          inviteToken: trimmed,
          deviceLabel: UIDevice.current.name
        )
      }
      // Clear raw pasted input immediately so any `#s=` secret never lingers in UI state.
      inviteLinkInput = ""
    }
    phase = .submitting
    do {
      let result = try await service.join(params)
      phase = .waiting(
        requestId: result.requestId,
        workspaceId: result.workspaceId,
        safetyNumber: result.safetyNumber
      )
    } catch {
      phase = .form
      errorMessage = String(localized: "e2ee.invite.join.failed", bundle: .lody)
    }
  }
}

private struct E2EEInviteJoinContentView: View {
  @ObservedObject var model: E2EEInviteJoinViewModel

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 20) {
        switch model.phase {
        case .form, .submitting:
          VStack(alignment: .leading, spacing: 8) {
            Label(
              String(localized: "e2ee.invite.join.heading", bundle: .lody),
              systemImage: "lock.shield"
            )
            .font(.headline)
            Text(String(localized: "e2ee.invite.join.body", bundle: .lody))
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }

          if model.hasPrefilledInvite {
            VStack(alignment: .leading, spacing: 6) {
              Text(String(localized: "e2ee.invite.join.readyLabel", bundle: .lody))
                .font(.subheadline.weight(.medium))
              Text(
                model.hasSecret
                  ? String(localized: "e2ee.invite.join.secretAttached", bundle: .lody)
                  : String(localized: "e2ee.invite.join.noSecret", bundle: .lody)
              )
              .font(.footnote)
              .foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
          } else {
            VStack(alignment: .leading, spacing: 8) {
              Text(String(localized: "e2ee.invite.join.pasteLabel", bundle: .lody))
                .font(.subheadline.weight(.medium))
              TextField(
                String(localized: "e2ee.invite.join.pastePlaceholder", bundle: .lody),
                text: $model.inviteLinkInput
              )
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
              .padding(12)
              .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
              .accessibilityIdentifier("e2ee.invite.join.input")
            }
          }

          if let errorMessage = model.errorMessage {
            Text(errorMessage)
              .font(.footnote)
              .foregroundStyle(Color(uiColor: .systemRed))
          }

          Button {
            Task { await model.submit() }
          } label: {
            HStack {
              if model.phase == .submitting {
                ProgressView().padding(.trailing, 4)
              }
              Text(String(localized: "e2ee.invite.join.submit", bundle: .lody))
                .fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
          }
          .buttonStyle(LodyProminentButtonStyle())
          .disabled(model.phase == .submitting)
          .accessibilityIdentifier("e2ee.invite.join.submit")

        case .waiting(_, _, let safetyNumber):
          VStack(alignment: .leading, spacing: 14) {
            Label(
              String(localized: "e2ee.invite.join.waitingTitle", bundle: .lody),
              systemImage: "hourglass"
            )
            .font(.headline)
            Text(String(localized: "e2ee.invite.join.waitingBody", bundle: .lody))
              .font(.subheadline)
              .foregroundStyle(.secondary)

            if let safetyNumber, !safetyNumber.isEmpty {
              VStack(alignment: .leading, spacing: 6) {
                Text(String(localized: "e2ee.safetyNumber.title", bundle: .lody))
                  .font(.caption.weight(.semibold))
                  .foregroundStyle(.secondary)
                Text(safetyNumber)
                  .font(.system(.body, design: .monospaced))
                  .textSelection(.enabled)
                  .accessibilityIdentifier("e2ee.invite.join.safetyNumber")
              }
              .padding(14)
              .frame(maxWidth: .infinity, alignment: .leading)
              .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
            }
          }
        }
      }
      .padding(20)
    }
    .background(Color(uiColor: .lodyGround))
  }
}

@MainActor
final class E2EEInviteJoinController: UIViewController {
  private let model: E2EEInviteJoinViewModel

  init(
    pendingInvite: E2EEPendingInvite? = E2EESessionStore.shared.consumePendingInvite(),
    service: E2EEInviteJoinService = .live
  ) {
    self.model = E2EEInviteJoinViewModel(pendingInvite: pendingInvite, service: service)
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "e2ee.invite.join.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyGround
    let host = UIHostingController(rootView: E2EEInviteJoinContentView(model: model))
    addChild(host)
    host.view.translatesAutoresizingMaskIntoConstraints = false
    host.view.backgroundColor = .clear
    view.addSubview(host.view)
    NSLayoutConstraint.activate([
      host.view.topAnchor.constraint(equalTo: view.topAnchor),
      host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    host.didMove(toParent: self)
  }
}
