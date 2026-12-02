import AppKit

// Mean RGB difference (0...1) between two screenshots inside one normalized rect, so a surface that should
// return to its earlier rendering can be compared with that baseline, independent of screen scale.
guard CommandLine.arguments.count == 7,
      let first = (try? Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))).flatMap(NSBitmapImageRep.init(data:)),
      let second = (try? Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))).flatMap(NSBitmapImageRep.init(data:)),
      first.pixelsWide == second.pixelsWide, first.pixelsHigh == second.pixelsHigh,
      let x = Double(CommandLine.arguments[3]), let y = Double(CommandLine.arguments[4]),
      let width = Double(CommandLine.arguments[5]), let height = Double(CommandLine.arguments[6]) else {
  fatalError("Expected two same-size images and a normalized x/y/width/height rect")
}
let columns = Int(Double(first.pixelsWide) * x)..<min(first.pixelsWide, Int(Double(first.pixelsWide) * (x + width)))
let rows = Int(Double(first.pixelsHigh) * y)..<min(first.pixelsHigh, Int(Double(first.pixelsHigh) * (y + height)))
var total = 0.0, count = 0
for row in rows {
  for column in columns {
    guard let a = first.colorAt(x: column, y: row)?.usingColorSpace(.deviceRGB),
          let b = second.colorAt(x: column, y: row)?.usingColorSpace(.deviceRGB) else { continue }
    total += (abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent)) / 3
    count += 1
  }
}
precondition(count > 0, "The rect covers no pixels")
print(total / Double(count))
