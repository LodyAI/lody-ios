import LodyCore
import UIKit

/// A local project's display name: the rule desktop, Web and the CLI store it by.
enum ProjectDisplayName {
  static let limit = 100

  /// One line without surrounding space, or nil when nothing is left of it.
  static func normalize(_ value: String) -> String? {
    // `CharacterSet.controlCharacters` also holds the joiners inside emoji, so match by category.
    let words = value.unicodeScalars.split { $0.properties.isWhitespace || $0.properties.generalCategory == .control }
    let name = words.map { String($0) }.joined(separator: " ")
    return name.isEmpty ? nil : name
  }

  /// The name a project has until it is given another. A POSIX path may hold a backslash.
  static func folder(_ rootPath: String) -> String? {
    let posix = rootPath.hasPrefix("/")
    return rootPath.split { $0 == "/" || (!posix && $0 == "\\") }.last.map(String.init)
  }

  /// What Save stores for the typed text (an emptied field returns to the folder name), or nil
  /// when there is nothing to save.
  static func change(_ typed: String, from current: String, rootPath: String) -> String? {
    guard let name = normalize(typed) ?? folder(rootPath), name != current, name.utf16.count <= limit else { return nil }
    return name
  }

  /// The system's rename alert, as Notes and Photos use it: the name is selected for replacement,
  /// the placeholder is the folder name an emptied field returns to.
  @MainActor
  static func edit(
    current: String, typed: String? = nil, rootPath: String, from controller: UIViewController,
    save: @escaping @MainActor (String) -> Void
  ) {
    let alert = UIAlertController(
      title: ProjectVisibilitySections.text("renameTitle"), message: nil, preferredStyle: .alert
    )
    let confirm = UIAlertAction(title: String(localized: "common.save", bundle: .lody), style: .default) { [weak alert] _ in
      guard let name = change(alert?.textFields?.first?.text ?? "", from: current, rootPath: rootPath) else { return }
      save(name)
    }
    alert.addTextField { field in
      field.text = typed ?? current
      field.placeholder = folder(rootPath)
      field.clearButtonMode = .whileEditing
      field.autocapitalizationType = .words
      field.returnKeyType = .done
      field.enablesReturnKeyAutomatically = false
      field.accessibilityIdentifier = "project-rename-input"
      field.addAction(UIAction { [weak field, weak confirm] _ in
        guard let field else { return }
        // Text an input method is still composing is left alone until it is committed.
        if field.markedTextRange == nil, var text = field.text, text.utf16.count > limit {
          while text.utf16.count > limit { text.removeLast() }
          field.text = text
        }
        confirm?.isEnabled = change(field.text ?? "", from: current, rootPath: rootPath) != nil
      }, for: .editingChanged)
    }
    confirm.isEnabled = change(typed ?? current, from: current, rootPath: rootPath) != nil
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    alert.addAction(confirm)
    alert.preferredAction = confirm
    controller.present(alert, animated: true) { [weak alert] in
      guard let field = alert?.textFields?.first else { return }
      field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: field.endOfDocument)
    }
  }
}
