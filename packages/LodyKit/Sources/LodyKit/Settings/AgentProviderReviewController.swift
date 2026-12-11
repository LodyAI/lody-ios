import Foundation
import UIKit

struct AgentProviderReview: Codable, Equatable, Sendable {
  struct Variable: Codable, Equatable, Sendable {
    var name: String
    var value: String?
  }

  var id: String
  var name: String
  var revision: Int
  var cliType: String
  var agentType: String
  var command: String?
  var runtime: [String] = []
  var endpoint: String?
  var gateway: String?
  var env: [Variable] = []
  var prompt: String?
}

/// One question about an Agent that the shared workspace document held before its machine stored
/// Agents itself: what it would run, then Keep or Remove. It does not run until the owner keeps it.
@MainActor
final class AgentProviderReviewController: LodyFormController {
  private let machine: AgentProviderMachine
  private let item: AgentProviderItem
  private let scope: SettingsActor
  private let scopeKey: String
  private let service: AgentProviderService
  private var review: AgentProviderReview?
  private var busy = false
  private var failed = false
  /// Called with the snapshot of a decision the machine accepted.
  var decided: ((AgentProviderSnapshot) -> Void)?
  private let status = LodyFormGroup.caption(color: .systemRed, size: 13.5)
  private lazy var keepButton = LodyFormButton.make(id: "provider-review-keep", title: AgentProviderSections.text("reviewKeep")) { [weak self] in
    self?.decide("keep")
  }
  private lazy var removeButton = LodyFormButton.make(id: "provider-review-remove", title: AgentProviderSections.text("reviewRemove"), destructive: true) { [weak self] in
    self?.decide("remove")
  }

  init(machine: AgentProviderMachine, item: AgentProviderItem, scope: SettingsActor, service: @escaping AgentProviderService) {
    self.machine = machine
    self.item = item
    self.scope = scope
    scopeKey = scope.key
    self.service = service
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  static func title(_ item: AgentProviderItem) -> String {
    String.localizedStringWithFormat(AgentProviderSections.text("reviewTitle"), item.name)
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    render()
    load()
  }

  private func load() {
    let request = AgentProviderRequest(workspaceId: scope.workspaceId, action: "reviewRead", machineId: machine.id, id: item.id)
    Task { [weak self, service] in
      do {
        let next = try await service(request)
        guard let self, self.scope.key == self.scopeKey else { return }
        self.review = next.review
        self.failed = next.review == nil
      } catch {
        guard let self, self.scope.key == self.scopeKey else { return }
        self.failed = true
        self.status.text = AgentProviderSections.writeMessage(error)
      }
      self?.render()
    }
  }

  private func decide(_ decision: String) {
    guard let review, !busy, scope.key == scopeKey else { return }
    busy = true
    status.text = nil
    render()
    let request = AgentProviderRequest(workspaceId: scope.workspaceId, action: "review", machineId: machine.id, id: item.id,
                                       revision: review.revision, decision: decision)
    Task { [weak self, service] in
      do {
        let next = try await service(request)
        guard let self, self.scope.key == self.scopeKey else { return }
        self.busy = false
        self.decided?(next)
        self.closeForm()
      } catch {
        guard let self, self.scope.key == self.scopeKey else { return }
        self.busy = false
        self.status.text = AgentProviderSections.writeMessage(error)
        self.render()
      }
    }
  }

  private func facts(_ review: AgentProviderReview) -> [(String, String)] {
    let text = AgentProviderSections.text
    var rows: [(String, String)] = [(text("reviewType"), RemoteSettingsSections.agentName(review.agentType))]
    if let command = review.command { rows.append((text("reviewCommand"), command)) }
    if !review.runtime.isEmpty { rows.append((text("reviewRuntime"), review.runtime.joined(separator: "\n"))) }
    if let endpoint = review.endpoint { rows.append((text("reviewEndpoint"), endpoint)) }
    if let gateway = review.gateway { rows.append((text("reviewGateway"), gateway)) }
    if !review.env.isEmpty {
      let lines = review.env.map { variable -> String in
        guard let value = variable.value else { return String.localizedStringWithFormat(text("reviewHidden"), variable.name) }
        return "\(variable.name)=\(value)"
      }
      rows.append((text("reviewEnv"), lines.joined(separator: "\n")))
    }
    if let prompt = review.prompt, !prompt.isEmpty { rows.append((text("reviewPrompt"), prompt)) }
    return rows
  }

  private func render() {
    guard isViewLoaded else { return }
    stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
    let intro = LodyFormGroup.caption()
    intro.text = String.localizedStringWithFormat(AgentProviderSections.text("reviewDescription"), machine.name)
    stack.addArrangedSubview(LodyFormGroup.inset(intro))
    if let review {
      for (term, value) in facts(review) {
        let label = LodyFormGroup.caption()
        label.text = value
        label.textColor = .label
        stack.addArrangedSubview(LodyFormGroup(header: term, LodyFormGroup.inset(label)))
      }
      if review.env.contains(where: { $0.value == nil }) {
        let warning = LodyFormGroup.caption(color: .systemOrange)
        warning.text = AgentProviderSections.text("reviewReplaceKeys")
        stack.addArrangedSubview(LodyFormGroup.inset(warning))
      }
    } else if !failed {
      let spinner = UIActivityIndicatorView(style: .medium)
      spinner.startAnimating()
      stack.addArrangedSubview(spinner)
    }
    stack.addArrangedSubview(LodyFormGroup.inset(status))
    let enabled = review != nil && !busy && machine.canManage
    keepButton.isEnabled = enabled
    removeButton.isEnabled = enabled
    stack.addArrangedSubview(LodyFormGroup(removeButton, keepButton))
  }
}
