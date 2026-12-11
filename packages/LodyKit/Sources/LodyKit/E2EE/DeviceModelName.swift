import Foundation

/// The hardware model this phone reports in its device note and pairing requests
/// (`iPhone17,1` → `iPhone 16 Pro`). A code that is not listed is passed on as it is: the
/// runtime reduces an unlisted `iPhoneN,M` to its family, so no wrong model is ever claimed.
/// Source of the names: https://github.com/devicekit/DeviceKit/blob/master/Source/Device.generated.swift
enum DeviceModelName {
  static let iPhones: [String: String] = [
    "iPhone13,1": "iPhone 12 mini",
    "iPhone13,2": "iPhone 12",
    "iPhone13,3": "iPhone 12 Pro",
    "iPhone13,4": "iPhone 12 Pro Max",
    "iPhone14,4": "iPhone 13 mini",
    "iPhone14,5": "iPhone 13",
    "iPhone14,2": "iPhone 13 Pro",
    "iPhone14,3": "iPhone 13 Pro Max",
    "iPhone14,6": "iPhone SE (3rd generation)",
    "iPhone14,7": "iPhone 14",
    "iPhone14,8": "iPhone 14 Plus",
    "iPhone15,2": "iPhone 14 Pro",
    "iPhone15,3": "iPhone 14 Pro Max",
    "iPhone15,4": "iPhone 15",
    "iPhone15,5": "iPhone 15 Plus",
    "iPhone16,1": "iPhone 15 Pro",
    "iPhone16,2": "iPhone 15 Pro Max",
    "iPhone17,3": "iPhone 16",
    "iPhone17,4": "iPhone 16 Plus",
    "iPhone17,1": "iPhone 16 Pro",
    "iPhone17,2": "iPhone 16 Pro Max",
    "iPhone17,5": "iPhone 16e",
    "iPhone18,3": "iPhone 17",
    "iPhone18,1": "iPhone 17 Pro",
    "iPhone18,2": "iPhone 17 Pro Max",
    "iPhone18,4": "iPhone Air",
    "iPhone18,5": "iPhone 17e",
  ]

  static func marketingName(identifier: String) -> String {
    iPhones[identifier] ?? identifier
  }

  /// `hw.machine`; the Simulator reports the model it imitates in its environment.
  static var current: String {
    if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !simulated.isEmpty {
      return marketingName(identifier: simulated)
    }
    var system = utsname()
    uname(&system)
    let machine = withUnsafeBytes(of: &system.machine) { buffer in
      String(decoding: buffer.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
    return marketingName(identifier: machine.isEmpty ? "iPhone" : machine)
  }
}
