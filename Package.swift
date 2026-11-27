// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PhoneStudio",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "StudioCore", targets: ["StudioCore"]),
        .executable(name: "studio", targets: ["studio"]),
    ],
    targets: [
        .target(name: "StudioCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "studio", dependencies: ["StudioCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
