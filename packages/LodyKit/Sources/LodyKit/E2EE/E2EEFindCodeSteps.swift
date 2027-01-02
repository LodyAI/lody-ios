extension E2EEGuide {
  /// Where a computer that opens the workspace shows the code this phone scans.
  static func findCodeSteps(workspace: String) -> [Step] {
    [
      Step(title: text("e2ee.open.step.computer", workspace), detail: email.map { text("e2ee.open.step.signIn", $0) }),
      Step(title: text("e2ee.open.step.settings")),
      Step(title: text("e2ee.open.step.addPhone"), detail: text("e2ee.open.step.scan")),
    ]
  }
}
