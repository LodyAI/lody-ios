import UIKit
import UniformTypeIdentifiers

// Supply a real temporary file through the system pasteboard. The simulator
// provides no stable AX identifiers for rows inside the out-of-process picker.
let file = FileManager.default.temporaryDirectory.appendingPathComponent(CommandLine.arguments[1])
try Data(CommandLine.arguments[2].utf8).write(to: file)
defer { try? FileManager.default.removeItem(at: file) }
let provider = NSItemProvider()
provider.suggestedName = file.lastPathComponent
provider.registerFileRepresentation(forTypeIdentifier: UTType.data.identifier, fileOptions: [], visibility: .all) { complete in
  complete(file, false, nil)
  return nil
}
UIPasteboard.general.setItemProviders([provider], localOnly: true, expirationDate: Date().addingTimeInterval(60))
print("READY")
fflush(stdout)
RunLoop.main.run(until: Date().addingTimeInterval(60))
