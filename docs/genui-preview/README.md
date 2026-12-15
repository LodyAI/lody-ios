# GenUI preview renders

These images are an HTML layout mock generated from the actual pure-Swift parser and
evaluator output for three representative ```genui surfaces (the `progress` spec
example, the `cluster` sizing estimator from the agent skill, and a status card).
They mirror the Lody iOS design tokens (Light and Dark) so reviewers can see the
intended look of the native SwiftUI/UIKit renderer without an iOS simulator.

They are **not** iOS simulator screenshots. The real renderer lives in
`packages/LodyKit/Sources/LodyKit/Genui/` and runs only on device; this repo has no
simulator build in CI for this change.
