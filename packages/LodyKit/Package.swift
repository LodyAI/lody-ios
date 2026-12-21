// swift-tools-version: 6.0
import Foundation
import PackageDescription

private let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
private let hasRustMobileUniffi =
  FileManager.default.fileExists(
    atPath: packageDir.appendingPathComponent("Vendor/lody_mobile_uniffiFFI.xcframework").path
  )
  && FileManager.default.fileExists(
    atPath: packageDir.appendingPathComponent("Vendor/LodyMobileUniffi/lody_mobile_uniffi.swift").path
  )

private let rustTargets: [Target] =
  hasRustMobileUniffi
  ? [
    .binaryTarget(
      name: "lody_mobile_uniffiFFI",
      path: "Vendor/lody_mobile_uniffiFFI.xcframework"
    ),
    .target(
      name: "LodyMobileUniffi",
      dependencies: ["lody_mobile_uniffiFFI"],
      path: "Vendor/LodyMobileUniffi",
      sources: ["lody_mobile_uniffi.swift"]
    ),
  ]
  : []

private let rustDependencies: [Target.Dependency] =
  hasRustMobileUniffi ? ["LodyMobileUniffi"] : []

let package = Package(
  name: "LodyKit",
  defaultLocalization: "en",
  platforms: [.iOS("16.4")],
  products: [.library(name: "LodyKit", targets: ["LodyKit"])],
  dependencies: [
    .package(url: "https://github.com/convex/convex-swift.git", exact: "0.9.0"),
    .package(url: "https://github.com/google/GoogleSignIn-iOS.git", exact: "9.0.0"),
    .package(path: "../lody-core"),
    .package(path: "../chat-kit"),
    .package(path: "../lexical-swift"),
    // Platform-owned appearance code and resources.
    .package(path: "../LodyAppearance"),
    .package(path: "../../node_modules/@rien7/anchored-overlay-kit"),
    .package(url: "https://github.com/Lakr233/MarkdownView.git", exact: "4.9.4"),
    .package(url: "https://github.com/lukilabs/beautiful-mermaid-swift.git", exact: "1.0.4"),
    .package(url: "https://github.com/apple/swift-collections.git", exact: "1.7.1"),
    .package(url: "https://github.com/Lakr233/Litext.git", exact: "3.8.3"),
    .package(url: "https://github.com/OneSignal/OneSignal-XCFramework.git", exact: "5.5.1"),
    .package(url: "https://github.com/onevcat/Kingfisher.git", exact: "8.17.1"),
  ],
  targets: [
    .testTarget(name: "LodyKitTests", dependencies: ["LodyKit"]),
    .binaryTarget(name: "LodyDataChannel", path: "Vendor/LodyDataChannel.xcframework"),
    .target(
      name: "LodyKit",
      dependencies: [
        .product(name: "ConvexMobile", package: "convex-swift"),
        .product(name: "GoogleSignIn", package: "GoogleSignIn-iOS"),
        .product(name: "LodyCore", package: "lody-core"),
        .product(name: "LodyRuntime", package: "lody-core"),
        .product(name: "ChatKit", package: "chat-kit"),
        .product(name: "LodyDesignSystem", package: "LodyAppearance"),
        .product(name: "Lexical", package: "lexical-swift"),
        .product(name: "LexicalListPlugin", package: "lexical-swift"),
        .product(name: "LexicalLinkPlugin", package: "lexical-swift"),
        .product(name: "LexicalMarkdown", package: "lexical-swift"),
        .product(name: "EditorHistoryPlugin", package: "lexical-swift"),
        .product(name: "LexicalHTML", package: "lexical-swift"),
        .product(name: "AnchoredOverlayKit", package: "anchored-overlay-kit"),
        .product(name: "MarkdownView", package: "MarkdownView"),
        .product(name: "MarkdownParser", package: "MarkdownView"),
        .product(name: "BeautifulMermaid", package: "beautiful-mermaid-swift"),
        .product(name: "OrderedCollections", package: "swift-collections"),
        .product(name: "Litext", package: "Litext"),
        .product(name: "OneSignalFramework", package: "OneSignal-XCFramework"),
        .product(name: "Kingfisher", package: "Kingfisher"),
        "LodyDataChannel",
      ] + rustDependencies,
      exclude: ["Notifications/AGENTS.md", "SimulatorStream/README.md"],
      resources: [.process("Chat/Shaders"), .process("Resources")],
      linkerSettings: [.linkedLibrary("sqlite3"), .linkedLibrary("c++")]
    ),
  ] + rustTargets
)
