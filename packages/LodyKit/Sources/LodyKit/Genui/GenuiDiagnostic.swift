import Foundation

/// One problem a surface reports, as `@lody/genui` describes it (`GenuiDiagnostic`).
/// A surface reports diagnostics; it never throws through the model's output.
enum GenuiDiagnosticPhase: String, Sendable, Decodable {
  case directives
  case jsx
  case state
  case eval
  case catalog
}

struct GenuiDiagnostic: Equatable, Sendable, Decodable {
  let phase: GenuiDiagnosticPhase
  let message: String
  let offset: Int?

  init(_ phase: GenuiDiagnosticPhase, _ message: String, offset: Int? = nil) {
    self.phase = phase
    self.message = message
    self.offset = offset
  }
}
