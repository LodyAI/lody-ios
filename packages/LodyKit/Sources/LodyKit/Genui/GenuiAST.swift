import Foundation

// The confined JavaScript AST a surface compiles to. It covers the expression and
// statement subset the Generative UI contract allows (see Lody
// `specs/generative-ui.md`): literals, templates, arithmetic, conditionals, arrows,
// calls, member access, object/array literals, JSX, and the statement forms an
// arrow block body can use. There are no classes, modules, async or globals.

enum GenuiDiagnosticPhase: String, Sendable {
  case directives
  case jsx
  case state
  case eval
  case catalog
}

struct GenuiDiagnostic: Equatable, Sendable {
  let phase: GenuiDiagnosticPhase
  let message: String
  let offset: Int?

  init(_ phase: GenuiDiagnosticPhase, _ message: String, offset: Int? = nil) {
    self.phase = phase
    self.message = message
    self.offset = offset
  }
}

/// Every failure the source extractor, JSX parser, expression parser, state
/// declaration reader and evaluator raise. A surface reports diagnostics; it never
/// throws through the model's output.
struct GenuiError: Error, Equatable {
  let phase: GenuiDiagnosticPhase
  let message: String
  let offset: Int?

  init(_ phase: GenuiDiagnosticPhase, _ message: String, offset: Int? = nil) {
    self.phase = phase
    self.message = message
    self.offset = offset
  }

  var diagnostic: GenuiDiagnostic {
    GenuiDiagnostic(phase, message, offset: offset)
  }

  static func diagnostic(_ error: Error, phase: GenuiDiagnosticPhase) -> GenuiDiagnostic {
    if let error = error as? GenuiError { return error.diagnostic }
    return GenuiDiagnostic(phase, "\(error)")
  }
}

// MARK: - Patterns

indirect enum GenuiPattern {
  case identifier(String)
  case array([GenuiPattern?])
  case object([(key: String, pattern: GenuiPattern)])
  case rest(GenuiPattern)
  case assignment(GenuiPattern, GenuiExpr)
}

// MARK: - Expressions

enum GenuiTemplatePart {
  case text(String)
  case expression(GenuiExpr)
}

enum GenuiObjectEntry {
  case property(key: String, value: GenuiExpr)
  case computed(key: GenuiExpr, value: GenuiExpr)
  case spread(GenuiExpr)
}

enum GenuiCallArgument {
  case value(GenuiExpr)
  case spread(GenuiExpr)
}

enum GenuiMemberKey {
  case name(String)
  case computed(GenuiExpr)
}

indirect enum GenuiFunctionBody {
  case expression(GenuiExpr)
  case block([GenuiStmt])
}

struct GenuiJsxAttribute {
  let name: String
  let value: GenuiJsxAttributeValue
}

enum GenuiJsxAttributeValue {
  case literal(GenuiValue)
  case expression(GenuiExpr)
}

/// Ordered props: `...expr` spreads sit between attributes in source order.
enum GenuiJsxProp {
  case attribute(GenuiJsxAttribute)
  case spread(GenuiExpr)
}

struct GenuiJsxElement {
  let tag: String
  let props: [GenuiJsxProp]
  let children: [GenuiJsxChild]
}

/// Children keep their order so a fragment evaluates text and elements in source order.
enum GenuiJsxChild {
  case text(String)
  case expression(GenuiExpr)
  case element(GenuiJsxElement)
  case fragment(GenuiJsxFragment)
}

struct GenuiJsxFragment {
  let children: [GenuiJsxChild]
}

indirect enum GenuiExpr {
  case literal(GenuiValue)
  case identifier(String)
  case template([GenuiTemplatePart])
  case array([GenuiExpr?])
  case object([GenuiObjectEntry])
  case unary(operator: String, GenuiExpr)
  case binary(operator: String, GenuiExpr, GenuiExpr)
  case logical(operator: String, GenuiExpr, GenuiExpr)
  case conditional(test: GenuiExpr, consequent: GenuiExpr, alternate: GenuiExpr)
  case member(object: GenuiExpr, key: GenuiMemberKey, optional: Bool)
  case call(callee: GenuiExpr, arguments: [GenuiCallArgument], optional: Bool)
  case arrow(parameters: [GenuiPattern], body: GenuiFunctionBody)
  case function(name: String?, parameters: [GenuiPattern], body: GenuiFunctionBody)
  case assignment(target: String, operator: String, value: GenuiExpr)
  case update(target: String, operator: String, prefix: Bool)
  case sequence([GenuiExpr])
  case spread(GenuiExpr)
  case jsxElement(GenuiJsxElement)
  case jsxFragment(GenuiJsxFragment)
}

// MARK: - Statements

indirect enum GenuiStmt {
  case expression(GenuiExpr)
  case variable(kind: String, declarations: [GenuiVariableDeclarator])
  case ifStatement(test: GenuiExpr, consequent: GenuiStmt, alternate: GenuiStmt?)
  case block([GenuiStmt])
  case returnStatement(GenuiExpr?)
  case forStatement(initializer: GenuiStmt?, test: GenuiExpr?, update: GenuiExpr?, body: GenuiStmt)
  case forOfStatement(left: GenuiForOfLeft, right: GenuiExpr, body: GenuiStmt)
  case whileStatement(test: GenuiExpr, body: GenuiStmt)
  case doWhileStatement(body: GenuiStmt, test: GenuiExpr)
  case breakStatement
  case continueStatement
  case throwStatement(GenuiExpr)
  case empty
}

struct GenuiVariableDeclarator {
  let pattern: GenuiPattern
  let initializer: GenuiExpr?
}

enum GenuiForOfLeft {
  case declaration(kind: String, pattern: GenuiPattern)
  case pattern(GenuiPattern)
}

// MARK: - State declarations

struct GenuiStateDeclaration {
  /// The binding name expressions read (`value`).
  let name: String
  /// The setter name expressions call (`setValue`).
  let setter: String
  /// Parsed initializer expression.
  let initializer: GenuiExpr
}
