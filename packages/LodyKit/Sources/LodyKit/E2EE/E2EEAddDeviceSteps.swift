extension E2EEGuide {
  /// What to do on the new device before this one can scan its code.
  static func addDeviceSteps(workspace: String) -> [Step] {
    [
      Step(title: text("e2ee.pairing.add.open"), detail: text("e2ee.pairing.add.download")),
      Step(
        title: email.map { text("e2ee.pairing.add.signIn", $0, workspace) } ?? text("e2ee.open.step.computer", workspace)
      ),
      Step(title: text("e2ee.pairing.add.scan")),
    ]
  }
}
