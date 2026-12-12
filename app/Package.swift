// swift-tools-version:5.9
// G95NC Switcher, native macOS app. Build: `swift build`; test: `swift test`; app bundle: scripts/bundle.sh
import PackageDescription

let package = Package(
    name: "G95NCSwitcher",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "g9", targets: ["g9"]),
        .executable(name: "G95NCSwitcher", targets: ["G95NCSwitcher"]),
        .library(name: "G9Core", targets: ["G9Core"]),
    ],
    targets: [
        // Monitor logic, profiles, config, the switch state machine. Foundation only, so it's testable anywhere.
        .target(name: "G9Core"),
        // A simulated monitor (and screens, windows, clock) that misbehaves like the real one.
        .target(name: "G9Mock", dependencies: ["G9Core"]),
        // The real Mac: BetterDisplay CLI, native IOAVService DDC, CoreGraphics screens, windows, parking.
        .target(name: "G9Mac", dependencies: ["G9Core", "G9Mock"],
                linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("AppKit"), .linkedFramework("CoreAudio"), .linkedFramework("CoreMediaIO"),
                                 .linkedFramework("ApplicationServices")]),
        .executableTarget(name: "g9", dependencies: ["G9Core", "G9Mac", "G9Mock"]),
        .executableTarget(name: "G95NCSwitcher", dependencies: ["G9Core", "G9Mac"]),
        .testTarget(name: "G9CoreTests", dependencies: ["G9Core", "G9Mock", "G9Mac"]),
    ]
)
