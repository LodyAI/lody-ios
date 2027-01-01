import LodyCore
import SwiftUI
import UIKit

@MainActor
struct E2EEApprovalService {
  var listPending: @MainActor (String) async throws -> RuntimeContract.E2eeInviteListPendingResult
  var createInvite: @MainActor (RuntimeContract.E2eeInviteCreateParams) async throws -> RuntimeContract.E2eeInviteCreateResult
  var decide: @MainActor (RuntimeContract.E2eeInviteDecideParams) async throws -> RuntimeContract.E2eeInviteDecideResult
  /// Has the server read the payment state again, which the next list then carries.
  var refreshSeat: @MainActor (String) async throws -> Void = { _ in }

  static var live: E2EEApprovalService {
    E2EEApprovalService(
      listPending: { workspaceId in
        let runtime = try DataRuntime.requireCurrent()
        return try await runtime.perform(
          RuntimeContract.Calls.E2eeInviteListPending.self,
          .init(workspaceId: workspaceId)
        )
      },
      createInvite: { params in
        let runtime = try DataRuntime.requireCurrent()
        return try await runtime.perform(RuntimeContract.Calls.E2eeInviteCreate.self, params)
      },
      decide: { params in
        let runtime = try DataRuntime.requireCurrent()
        return try await runtime.perform(RuntimeContract.Calls.E2eeInviteDecide.self, params)
      },
      refreshSeat: { workspaceId in
        _ = try await ConvexCloud.call(
          "action", path: "billing:refreshWorkspaceSeatInvitePreview", args: ["workspaceId": workspaceId]
        )
      }
    )
  }
}

@MainActor
final class E2EEApprovalViewModel: ObservableObject {
  @Published var requests: [RuntimeContract.E2eePendingJoinRequest] = []
  @Published var seatPreview: RuntimeContract.E2eeSeatBillingPreview? { didSet { paymentCheckedAt = Date() } }
  /// Shown from the first read on, so checking again moves nothing.
  private(set) var paymentCheckedAt = Date()
  @Published var loading = true
  /// Until the first answer nobody knows whether the requests or the invitation form comes first.
  @Published private(set) var loaded = false
  @Published var loadFailed = false
  @Published var busy = false
  @Published var emailInput = ""
  @Published var generatedInviteURL: String?
  @Published var generatedIsEmail = false
  @Published var unverifiedPromptRequest: RuntimeContract.E2eePendingJoinRequest?
  @Published var safetyNumberInput = ""
  @Published var safetyNumberError: String?
  @Published var statusBanner: String?
  @Published var errorMessage: String?
  /// Count people let in and codes that did not match, so the page gives feedback once for each.
  @Published private(set) var approvals = 0
  /// Counts new links, so the page scrolls to each.
  @Published private(set) var linksMade = 0
  @Published private(set) var refusedCodes = 0
  /// Requests whose new link exists already, so trying the refusal again makes no second one.
  private var replacedRequests: Set<String> = []

  let workspaceId: String
  /// Only the preview names its workspace itself.
  var previewWorkspaceName: String?
  var workspaceName: String { previewWorkspaceName ?? E2EEGuide.workspace(workspaceId) }
  private let service: E2EEApprovalService

  init(workspaceId: String, service: E2EEApprovalService) {
    self.workspaceId = workspaceId
    self.service = service
  }

  static func normalizedSafetyNumber(_ raw: String) -> String {
    raw.split(whereSeparator: \.isWhitespace).joined()
  }

  private static let zeroDecimalCurrencies: Set<String> = [
    "BIF", "CLP", "DJF", "GNF", "JPY", "KMF", "KRW", "MGA",
    "PYG", "RWF", "UGX", "VND", "VUV", "XAF", "XOF", "XPF",
  ]

  static func formatSeatAmount(_ minorUnits: Double?, currency: String?) -> String? {
    guard let minorUnits, minorUnits.isFinite, minorUnits >= 0 else { return nil }
    let code = (currency ?? "USD").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    let resolvedCode = code.isEmpty ? "USD" : code
    let amount = zeroDecimalCurrencies.contains(resolvedCode) ? minorUnits : minorUnits / 100.0
    let formatter = NumberFormatter()
    formatter.numberStyle = .currency
    formatter.currencyCode = resolvedCode
    return formatter.string(from: NSNumber(value: amount))
  }

  var seatBillingNotice: String? {
    guard let preview = seatPreview, preview.status == .billed else { return nil }
    guard let amount = Self.formatSeatAmount(preview.unitAmount, currency: preview.currency),
          let interval = preview.interval else {
      return String(localized: "e2ee.approval.seatBilling.genericNotice", bundle: .lody)
    }
    return E2EEGuide.text(
      "e2ee.approval.seatBilling.unitNotice",
      amount,
      E2EEGuide.text("e2ee.approval.seatBilling.interval.\(interval.rawValue)")
    )
  }

  /// The share for the rest of this period. It goes on a later bill; nothing is charged on approval.
  var seatDueNotice: String? {
    guard let preview = seatPreview, preview.status == .billed,
          let amount = Self.formatSeatAmount(preview.proratedAmount, currency: preview.currency) else { return nil }
    if let invoiceAt = preview.invoiceAt {
      let date = Date(timeIntervalSince1970: invoiceAt / 1000).formatted(date: .abbreviated, time: .omitted)
      return E2EEGuide.text("e2ee.approval.seatBilling.dueOn", amount, date)
    }
    return E2EEGuide.text(
      preview.interval == .year
        ? "e2ee.approval.seatBilling.dueMonthlyBill"
        : "e2ee.approval.seatBilling.dueRenewal",
      amount
    )
  }

  /// Why the server would refuse to add a paid seat right now.
  var paymentProblem: String? {
    guard let preview = seatPreview, preview.status == .billed, let action = preview.paymentAction else { return nil }
    switch action {
    case .methodRequired: return E2EEGuide.text("e2ee.approval.payment.noMethod")
    case .paymentRequired: return E2EEGuide.text("e2ee.approval.payment.unpaid")
    case .refresh: return E2EEGuide.text("e2ee.approval.payment.unknown")
    }
  }

  func checkPayment() async {
    guard !busy else { return }
    busy = true
    defer { busy = false }
    errorMessage = nil
    do {
      try await service.refreshSeat(workspaceId)
      let result = try await service.listPending(workspaceId)
      requests = result.requests
      seatPreview = result.seatPreview
    } catch {
      errorMessage = E2EEGuide.text("e2ee.approval.payment.checkFailed")
    }
  }

  func load() async {
    loading = true
    loadFailed = false
    errorMessage = nil
    do {
      let result = try await service.listPending(workspaceId)
      requests = result.requests
      seatPreview = result.seatPreview
    } catch {
      loadFailed = true
      errorMessage = String(localized: "e2ee.approval.loadFailed", bundle: .lody)
    }
    loading = false
    loaded = true
  }

  func createInvite() async {
    let email = emailInput.trimmingCharacters(in: .whitespacesAndNewlines)
    if await makeLink(email: email.isEmpty ? nil : email) { emailInput = "" }
  }

  /// Whoever sent a request that failed the check has to ask again, through the new link.
  func replaceWithNewLink(_ request: RuntimeContract.E2eePendingJoinRequest) async {
    if !replacedRequests.contains(request.requestId) {
      guard await makeLink(email: nil) else { return }
      replacedRequests.insert(request.requestId)
    }
    // The new link is the answer, so nothing is said about the refusal.
    if await performDecision(request, approve: false, confirmedSafetyNumber: nil) { statusBanner = nil }
  }

  private func makeLink(email: String?) async -> Bool {
    guard !busy else { return false }
    busy = true
    defer { busy = false }
    errorMessage = nil
    do {
      let created = try await service.createInvite(
        .init(workspaceId: workspaceId, email: email, role: .member)
      )
      generatedInviteURL = created.inviteUrl
      generatedIsEmail = email != nil
      statusBanner = nil
      linksMade += 1
      return true
    } catch {
      errorMessage = String(localized: "e2ee.approval.inviteFailed", bundle: .lody)
      return false
    }
  }

  func approveVerified(_ request: RuntimeContract.E2eePendingJoinRequest) async {
    // Defense-in-depth UI gate: never allow approving tampered requests.
    guard request.macStatus == .verified else { return }
    _ = await performDecision(request, approve: true, confirmedSafetyNumber: nil)
  }

  func beginUnverifiedApproval(_ request: RuntimeContract.E2eePendingJoinRequest) {
    guard request.macStatus == .unverified else { return }
    safetyNumberInput = ""
    safetyNumberError = nil
    unverifiedPromptRequest = request
  }

  /// What was typed stays until the next request opens, so the field does not empty while the sheet closes.
  func dismissUnverifiedApproval() {
    unverifiedPromptRequest = nil
  }

  func confirmUnverifiedApproval() async {
    guard let request = unverifiedPromptRequest, request.macStatus == .unverified else { return }
    let trimmed = safetyNumberInput.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      safetyNumberError = String(localized: "e2ee.approval.safetyNumberMismatch", bundle: .lody)
      return
    }
    guard Self.normalizedSafetyNumber(trimmed) == Self.normalizedSafetyNumber(request.safetyNumber) else {
      refusedCodes += 1
      safetyNumberError = String(localized: "e2ee.approval.safetyNumberMismatch", bundle: .lody)
      return
    }
    safetyNumberError = nil
    let succeeded = await performDecision(request, approve: true, confirmedSafetyNumber: trimmed)
    if succeeded {
      dismissUnverifiedApproval()
    } else {
      safetyNumberError = errorMessage ?? String(localized: "e2ee.approval.decideFailed", bundle: .lody)
    }
  }

  func reject(_ request: RuntimeContract.E2eePendingJoinRequest) async {
    _ = await performDecision(request, approve: false, confirmedSafetyNumber: nil)
  }

  @discardableResult
  private func performDecision(
    _ request: RuntimeContract.E2eePendingJoinRequest,
    approve: Bool,
    confirmedSafetyNumber: String?
  ) async -> Bool {
    guard !busy else { return false }
    if approve && request.macStatus == .tampered {
      errorMessage = String(localized: "e2ee.approval.tamperedBlocked", bundle: .lody)
      return false
    }
    if approve, let paymentProblem {
      errorMessage = paymentProblem
      return false
    }
    busy = true
    defer { busy = false }
    errorMessage = nil
    do {
      _ = try await service.decide(
        .init(
          workspaceId: workspaceId,
          requestId: request.requestId,
          approve: approve,
          confirmedSafetyNumber: confirmedSafetyNumber
        )
      )
      requests.removeAll { $0.requestId == request.requestId }
      statusBanner = approve
        ? String(localized: "e2ee.approval.approvedToast", bundle: .lody)
        : String(localized: "e2ee.approval.rejectedToast", bundle: .lody)
      if approve { approvals += 1 }
      if approve, let refreshed = try? await service.listPending(workspaceId) {
        requests = refreshed.requests.filter { $0.requestId != request.requestId }
        seatPreview = refreshed.seatPreview
      }
      return true
    } catch {
      errorMessage = String(localized: "e2ee.approval.decideFailed", bundle: .lody)
      // The payment state may have changed since the page opened; the page then says so.
      if approve, let refreshed = try? await service.listPending(workspaceId) { seatPreview = refreshed.seatPreview }
      return false
    }
  }
}

private struct E2EEApprovalContentView: View {
  @ObservedObject var model: E2EEApprovalViewModel
  let onShareURL: (String) -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var inviteOpened = false
  @State private var copiedURL: String?

  /// People who wait come first; the form then opens on request, and stays while it holds something.
  private var showsInviteForm: Bool {
    model.requests.isEmpty || inviteOpened || model.generatedInviteURL != nil || !model.emailInput.isEmpty
  }

  /// Everything that adds or removes a block. Typed text is not part of it, so typing never animates.
  private struct Blocks: Equatable {
    var banner: String?
    var error: String?
    var inviteURL: String?
    var inviteForm: Bool
    var loading: Bool
    var loadFailed: Bool
    var busy: Bool
    var requests: [String]
  }

  private var blocks: Blocks {
    Blocks(
      banner: model.statusBanner,
      error: model.errorMessage,
      inviteURL: model.generatedInviteURL,
      inviteForm: showsInviteForm,
      loading: model.loading,
      loadFailed: model.loadFailed,
      busy: model.busy,
      requests: model.requests.map(\.requestId)
    )
  }

  var body: some View {
    ScrollViewReader { proxy in
      page
        .onChange(of: model.linksMade) { _ in show("invite", .bottom, proxy) }
        .onChange(of: inviteOpened) { _ in show("invite", .bottom, proxy) }
        .onChange(of: model.errorMessage) { if $0 != nil { show("top", .top, proxy) } }
    }
  }

  private func show(_ id: String, _ anchor: UnitPoint, _ proxy: ScrollViewProxy) {
    withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { proxy.scrollTo(id, anchor: anchor) }
  }

  private var page: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 20) {
        if let statusBanner = model.statusBanner {
          Text(statusBanner)
            .font(.footnote.weight(.medium))
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
            .accessibilityIdentifier("e2ee.approval.statusBanner")
            .id(statusBanner)
            .modifier(E2EEStateTransition())
        }

        if let errorMessage = model.errorMessage {
          Text(errorMessage)
            .font(.footnote)
            .foregroundStyle(Color(uiColor: .systemRed))
            .accessibilityIdentifier("e2ee.approval.errorBanner")
            .transition(.e2eeSwap)
        }

        // Once the last request is answered, the invitation moves up into a place that is already clear.
        if !model.loaded || !model.requests.isEmpty { pendingSection.transition(.e2eeSwap) }
        if model.loaded { inviteSection.id("invite") }
        if model.loaded, model.requests.isEmpty { pendingSection.transition(.e2eeSwap) }
      }
      .padding(16)
      .id("top")
      // New blocks push the others down, so Reduce Motion changes them at once.
      .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: blocks)
    }
    .onChange(of: model.approvals) { _ in
      UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
    .onChange(of: model.refusedCodes) { _ in
      UINotificationFeedbackGenerator().notificationOccurred(.error)
    }
    .refreshable {
      await model.load()
    }
    .background(Color(uiColor: .lodyGroupedBackground))
    .sheet(item: Binding(
      get: { model.unverifiedPromptRequest.map(UnverifiedPromptItem.init) },
      set: { if $0 == nil { model.dismissUnverifiedApproval() } }
    )) { item in
      unverifiedConfirmationSheet(item.request)
    }
  }

  private var inviteSection: some View {
    VStack(alignment: .leading, spacing: 12) {
      // Both titles share one place, so they change without a fade.
      if showsInviteForm {
        inviteTitle.transition(.identity)
        inviteForm.modifier(E2EEStateTransition())
      } else {
        Button {
          inviteOpened = true
        } label: {
          HStack {
            inviteTitle
            Spacer()
            Image(systemName: "plus").fontWeight(.semibold).accessibilityHidden(true)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .transition(.identity)
        .accessibilityIdentifier("e2ee.approval.openInvite")
      }
    }
    .padding(16)
    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    // The link fades in while the card grows, so it must not show over the section below.
    .clipShape(RoundedRectangle(cornerRadius: 14))
  }

  private var inviteTitle: some View {
    Text(E2EEGuide.text("e2ee.approval.createSection", model.workspaceName))
      .font(.headline)
      .multilineTextAlignment(.leading)
  }

  private var inviteForm: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text(E2EEGuide.text("e2ee.approval.createHint", model.workspaceName))
        .font(.footnote)
        .foregroundStyle(.secondary)

      TextField(
        String(localized: "e2ee.approval.emailPlaceholder", bundle: .lody),
        text: $model.emailInput
      )
      .keyboardType(.emailAddress)
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .e2eeField()
      .accessibilityIdentifier("e2ee.approval.emailInput")

      Button {
        Task { await model.createInvite() }
      } label: {
        Text(String(localized: "e2ee.approval.createButton", bundle: .lody))
          .fontWeight(.semibold)
          .frame(maxWidth: .infinity, minHeight: 44)
      }
      .buttonStyle(LodyProminentButtonStyle())
      .disabled(model.busy)
      .accessibilityIdentifier("e2ee.approval.createLink")

      if let url = model.generatedInviteURL {
        VStack(alignment: .leading, spacing: 8) {
          Text(
            model.generatedIsEmail
              ? String(localized: "e2ee.approval.emailLinkReady", bundle: .lody)
              : String(localized: "e2ee.approval.secretLinkReady", bundle: .lody)
          )
          .font(.footnote.weight(.medium))
          .foregroundStyle(.secondary)
          HStack(spacing: 12) {
            Button {
              UIPasteboard.general.string = url
              copiedURL = url
            } label: {
              E2EECopyLabel(
                title: String(localized: "workspace.members.copyLink", bundle: .lody), copied: copiedURL == url
              )
              .frame(minHeight: 44)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("e2ee.approval.copyLink")

            Button {
              onShareURL(url)
            } label: {
              Label(String(localized: "session.action.share", bundle: .lody), systemImage: "square.and.arrow.up")
                .frame(minHeight: 44)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("e2ee.approval.shareLink")
          }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .modifier(E2EEStateTransition())
      }
    }
  }

  private var pendingSection: some View {
    VStack(alignment: .leading, spacing: 12) {
      // With nobody waiting, the line below says it all.
      if !model.loaded || model.loadFailed || !model.requests.isEmpty {
        Text(String(localized: "e2ee.approval.pendingSection", bundle: .lody))
          .font(.headline)
          .padding(.horizontal, 16)
      }

      if model.loading {
        ProgressView()
          .frame(maxWidth: .infinity, alignment: .center)
          .padding(.vertical, 24)
          .transition(.e2eeSwap)
      } else if model.loadFailed {
        VStack(alignment: .leading, spacing: 10) {
          Text(String(localized: "e2ee.approval.loadFailed", bundle: .lody))
            .font(.subheadline)
            .foregroundStyle(.secondary)
          Button {
            Task { await model.load() }
          } label: {
            Label(String(localized: "common.retry", bundle: .lody), systemImage: "arrow.clockwise")
              .frame(minHeight: 44)
          }
          .buttonStyle(.bordered)
          .disabled(model.busy)
          .accessibilityIdentifier("e2ee.approval.retryLoad")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
      } else if model.requests.isEmpty {
        Text(String(localized: "e2ee.approval.empty", bundle: .lody))
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 16)
          .padding(.vertical, 8)
          .modifier(E2EEStateTransition())
      } else {
        if model.requests.contains(where: { $0.macStatus != .tampered }) { sharedFacts }
        ForEach(model.requests, id: \.requestId) { request in
          // Gone before the next card moves up into its place.
          requestCard(request).transition(.e2eeSwap)
        }
      }
    }
  }

  private func requestCard(_ request: RuntimeContract.E2eePendingJoinRequest) -> some View {
    VStack(alignment: .leading, spacing: 16) {
      if request.macStatus == .tampered {
        warning(request)
      } else {
        requester(request)
        verification(request)
      }
      if request.macStatus == .verified {
        DisclosureGroup {
          VStack(alignment: .leading, spacing: 10) {
            compareSteps(request.safetyNumber)
          }
        } label: {
          Text(String(localized: "e2ee.approval.compareCode", bundle: .lody))
            .foregroundStyle(Color(uiColor: .label))
            .frame(minHeight: 44)
            .accessibilityIdentifier("e2ee.approval.compareCode.\(request.requestId)")
        }
      }
      answers(request)
    }
    .padding(16)
    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
  }

  /// Nobody confirmed who sent this, so the name appears only inside the warning.
  private func warning(_ request: RuntimeContract.E2eePendingJoinRequest) -> some View {
    row("exclamationmark.shield.fill", tint: .systemRed) {
      Text(String(localized: "e2ee.approval.badge.tampered", bundle: .lody)).font(.headline)
      Text(E2EEGuide.text("e2ee.approval.tamperedWarning", name(request), request.memberEmail ?? request.accountId))
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("e2ee.approval.tamperedBanner.\(request.requestId)")
    }
  }

  private func name(_ request: RuntimeContract.E2eePendingJoinRequest) -> String {
    request.memberName ?? request.memberEmail ?? request.accountId
  }

  private func requester(_ request: RuntimeContract.E2eePendingJoinRequest) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(name(request)).font(.headline)
      if let email = request.memberEmail, !email.isEmpty, email != name(request) {
        Text(email).font(.subheadline).foregroundStyle(.secondary)
      }
    }
    .accessibilityElement(children: .combine)
  }

  private func verification(_ request: RuntimeContract.E2eePendingJoinRequest) -> some View {
    Group {
      if request.macStatus == .verified {
        row("link") {
          Text(String(localized: "e2ee.approval.badge.verified", bundle: .lody))
          Text(String(localized: "e2ee.approval.identityUnverified", bundle: .lody)).foregroundStyle(.secondary)
        }
      } else {
        row("exclamationmark.circle", tint: .systemOrange) {
          Text(String(localized: "e2ee.approval.badge.unverified", bundle: .lody))
        }
      }
    }
    .font(.subheadline)
  }

  /// True of everyone who waits, so it is said once.
  private var sharedFacts: some View {
    VStack(alignment: .leading, spacing: 12) {
      row("eye") { Text(String(localized: "e2ee.approval.scope", bundle: .lody)) }
      if let billingNotice = model.seatBillingNotice {
        row("creditcard") {
          Text(billingNotice)
          if let due = model.seatDueNotice { Text(due).foregroundStyle(.secondary) }
        }
        .accessibilityIdentifier("e2ee.approval.seatBillingNotice")
      }
      if let problem = model.paymentProblem {
        row("exclamationmark.circle", tint: .systemOrange) {
          Text(problem)
          Text(E2EEGuide.text(
            "e2ee.invite.join.lastChecked", model.paymentCheckedAt.formatted(date: .omitted, time: .shortened)
          ))
          .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("e2ee.approval.paymentProblem")
      }
    }
    .font(.subheadline)
    .padding(.horizontal, 16)
    .padding(.bottom, 4)
  }

  /// An icon beside text; every row's text starts on the same line.
  private func row(
    _ symbol: String,
    tint: UIColor = .secondaryLabel,
    @ViewBuilder text: () -> some View
  ) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Image(systemName: symbol)
        .foregroundStyle(Color(uiColor: tint))
        .frame(width: 22)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4, content: text)
    }
    .accessibilityElement(children: .combine)
  }

  private func answers(_ request: RuntimeContract.E2eePendingJoinRequest) -> some View {
    HStack(spacing: 12) {
      switch request.macStatus {
      case .verified where model.paymentProblem != nil, .unverified where model.paymentProblem != nil:
        primary("e2ee.approval.payment.check", id: "checkPayment", request) { await model.checkPayment() }
      case .verified:
        primary("e2ee.approval.approve", id: "approve", request) { await model.approveVerified(request) }
      case .unverified:
        primary("e2ee.approval.compareCode", id: "approve", request) { model.beginUnverifiedApproval(request) }
      case .tampered:
        // A request that failed the check never offers Allow.
        primary("e2ee.approval.createButton", id: "newLink", request) { await model.replaceWithNewLink(request) }
      }

      Button {
        Task { await model.reject(request) }
      } label: {
        Text(String(localized: "e2ee.approval.reject", bundle: .lody))
          .multilineTextAlignment(.center)
          .padding(.vertical, 8)
          .frame(minWidth: 80, maxHeight: .infinity)
      }
      .buttonStyle(LodySecondaryButtonStyle())
      .disabled(model.busy)
      .accessibilityIdentifier("e2ee.approval.reject.\(request.requestId)")
    }
    // Both take the taller height when a long translation wraps.
    .fixedSize(horizontal: false, vertical: true)
  }

  private func primary(
    _ title: String,
    id: String,
    _ request: RuntimeContract.E2eePendingJoinRequest,
    action: @escaping @MainActor () async -> Void
  ) -> some View {
    Button {
      Task { await action() }
    } label: {
      Text(E2EEGuide.text(title))
        .fontWeight(.semibold)
        .multilineTextAlignment(.center)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .buttonStyle(LodyProminentButtonStyle())
    .disabled(model.busy)
    .accessibilityIdentifier("e2ee.approval.\(id).\(request.requestId)")
  }

  @ViewBuilder
  private func compareSteps(_ code: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(String(localized: "e2ee.approval.callTitle", bundle: .lody)).font(.headline)
      Text(String(localized: "e2ee.approval.unverifiedConfirmBody", bundle: .lody))
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
    E2EESafetyCodeView(code: code)
    VStack(alignment: .leading, spacing: 4) {
      Text(String(localized: "e2ee.approval.codeMatches", bundle: .lody)).font(.headline)
      Text(String(localized: "e2ee.approval.otherCode", bundle: .lody))
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
  }

  private func unverifiedConfirmationSheet(_ request: RuntimeContract.E2eePendingJoinRequest) -> some View {
    NavigationStack {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          compareSteps(request.safetyNumber)
          TextField(
            String(localized: "e2ee.approval.safetyNumberPlaceholder", bundle: .lody),
            text: $model.safetyNumberInput
          )
          .font(.system(.body, design: .monospaced))
          .keyboardType(.numberPad)
          .onChange(of: model.safetyNumberInput) { _ in model.safetyNumberError = nil }
          .e2eeField()
          .accessibilityIdentifier("e2ee.approval.confirmSafetyInput")
          // The line keeps its height without an error, so Approve does not move under the finger.
          Text(model.safetyNumberError ?? String(localized: "e2ee.approval.safetyNumberMismatch", bundle: .lody))
            .font(.footnote)
            .foregroundStyle(Color(uiColor: .systemRed))
            .opacity(model.safetyNumberError == nil ? 0 : 1)
            .animation(.smooth(duration: 0.3), value: model.safetyNumberError == nil)
            .accessibilityHidden(model.safetyNumberError == nil)
            .accessibilityIdentifier("e2ee.approval.safetyNumberError")
          Button {
            Task { await model.confirmUnverifiedApproval() }
          } label: {
            Text(String(localized: "e2ee.approval.approve", bundle: .lody))
              .fontWeight(.semibold)
              .frame(maxWidth: .infinity, minHeight: 44)
          }
          .buttonStyle(LodyProminentButtonStyle())
          .disabled(model.busy || model.safetyNumberInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          .accessibilityIdentifier("e2ee.approval.confirmApprove")
          Button(role: .destructive) {
            model.dismissUnverifiedApproval()
            Task { await model.reject(request) }
          } label: {
            Text(String(localized: "e2ee.approval.reject", bundle: .lody))
              .frame(maxWidth: .infinity, minHeight: 44)
          }
          .disabled(model.busy)
          .accessibilityIdentifier("e2ee.approval.confirmReject")
        }
        .padding(20)
      }
      .scrollDismissesKeyboard(.interactively)
      .navigationTitle(String(localized: "e2ee.approval.compareCode", bundle: .lody))
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button(String(localized: "common.cancel", bundle: .lody)) {
            model.dismissUnverifiedApproval()
          }
        }
      }
    }
  }
}

private struct UnverifiedPromptItem: Identifiable {
  let request: RuntimeContract.E2eePendingJoinRequest
  var id: String { request.requestId }
}

@MainActor
final class E2EEApprovalController: UIViewController {
  fileprivate let model: E2EEApprovalViewModel

  init(workspaceId: String, service: E2EEApprovalService = .live) {
    self.model = E2EEApprovalViewModel(workspaceId: workspaceId, service: service)
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "e2ee.approval.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyGroupedBackground
    let host = UIHostingController(
      rootView: E2EEApprovalContentView(model: model) { [weak self] url in
        self?.presentShare(url)
      }
    )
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
    Task { await model.load() }
  }

  private func presentShare(_ url: String) {
    let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
    sheet.popoverPresentationController?.sourceView = view
    present(sheet, animated: true)
  }
}

@MainActor
enum E2EEApprovalPreview {
  static func make() -> UIViewController {
    let seat = RuntimeContract.E2eeSeatBillingPreview(
      status: .billed, interval: .month, unitAmount: 2000, proratedAmount: 973,
      invoiceAt: 1_800_000_000_000, currency: "usd"
    )
    let initial: [RuntimeContract.E2eePendingJoinRequest] = [
      .init(
        requestId: "req-verified",
        accountId: "acc-alice",
        memberName: "Alice Chen",
        memberEmail: "alice@example.test",
        macStatus: .verified,
        safetyNumber: "10293 48576 11223 44556 77889 90011",
        createdAt: 1_700_000_000_000,
        expiresAt: 1_700_600_000_000
      ),
      .init(
        requestId: "req-tampered",
        accountId: "acc-mallory",
        memberName: "Mallory Relay",
        memberEmail: "mallory@example.test",
        macStatus: .tampered,
        safetyNumber: "99999 88888 77777 66666 55555 44444",
        createdAt: 1_700_000_100_000,
        expiresAt: 1_700_600_100_000
      ),
      .init(
        requestId: "req-unverified",
        accountId: "acc-carol",
        memberName: "Carol Lin",
        memberEmail: "carol@example.test",
        macStatus: .unverified,
        safetyNumber: "55443 32211 00998 87766 55443 32211",
        createdAt: 1_700_000_200_000,
        expiresAt: 1_700_600_200_000
      ),
    ]
    let service = E2EEApprovalService(
      listPending: { _ in .init(requests: initial, seatPreview: seat) },
      createInvite: { params in
        let isEmail = !(params.email ?? "").isEmpty
        let secret = isEmail ? "email" : "AbCdEfGhIjKlMnOpQrStUv"
        let url = isEmail
          ? "https://lody.ai/join/tok_preview_email"
          : "https://lody.ai/join/tok_preview_link#s=\(secret)"
        return .init(
          invitationId: "tok_preview",
          inviteUrl: url,
          shareSecret: secret,
          expiresAt: 1_700_600_000_000
        )
      },
      decide: { params in
        if params.approve && params.requestId == "req-tampered" {
          throw DataRuntime.failure("e2ee_join_request_tampered", "Tampered request blocked")
        }
        return .init(ok: true, status: params.approve ? "approved" : "rejected")
      }
    )
    let page = E2EEApprovalController(workspaceId: "ws-e2ee-preview", service: service)
    page.model.previewWorkspaceName = "Acme"
    return page
  }
}
