// swift-tools-version: 6.2
// Nameless security modules. One target per boundary in spec §17.3.
// The app shell and (later) the System Extension are Xcode targets in App/project.yml.

import PackageDescription

let strictSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
]

let package = Package(
    name: "NamelessKit",
    platforms: [.macOS("27.0")], // Provisional: docs/DECISIONS.md D-002
    products: [
        .library(name: "Diagnostics", targets: ["Diagnostics"]),
        .library(name: "NetworkGuardian", targets: ["NetworkGuardian"]),
        .library(name: "TunnelController", targets: ["TunnelController"]),
        .library(name: "SessionIsolation", targets: ["SessionIsolation"]),
        .library(name: "PermissionPolicy", targets: ["PermissionPolicy"]),
        .library(name: "DownloadProtection", targets: ["DownloadProtection"]),
        .library(name: "BrowserCore", targets: ["BrowserCore"]),
        // TEST DOUBLES. Only test targets and the DEBUG offline harness may link this;
        // scripts/check-no-test-doubles.sh fails if the Nameless app does.
        .library(name: "GuardianTestSupport", targets: ["GuardianTestSupport"]),
    ],
    targets: [
        .target(name: "Diagnostics", swiftSettings: strictSettings),
        .target(name: "NetworkGuardian", dependencies: ["Diagnostics"], swiftSettings: strictSettings),
        .target(name: "TunnelController", dependencies: ["NetworkGuardian"], swiftSettings: strictSettings),
        .target(name: "SessionIsolation", dependencies: ["NetworkGuardian", "Diagnostics"], swiftSettings: strictSettings),
        .target(name: "PermissionPolicy", swiftSettings: strictSettings),
        .target(name: "DownloadProtection", swiftSettings: strictSettings),
        .target(
            name: "BrowserCore",
            dependencies: ["NetworkGuardian", "SessionIsolation", "PermissionPolicy", "DownloadProtection", "Diagnostics"],
            swiftSettings: strictSettings
        ),

        // Fakes for tests and the offline harness only (spec §17.2 rule 3).
        .target(name: "GuardianTestSupport", dependencies: ["NetworkGuardian"], path: "Tests/GuardianTestSupport"),

        .testTarget(name: "NetworkGuardianTests", dependencies: ["NetworkGuardian", "GuardianTestSupport"]),
        .testTarget(name: "TunnelControllerTests", dependencies: ["TunnelController"]),
        .testTarget(name: "SessionIsolationTests", dependencies: ["SessionIsolation", "NetworkGuardian", "GuardianTestSupport"]),
        .testTarget(name: "PermissionPolicyTests", dependencies: ["PermissionPolicy"]),
        .testTarget(name: "DownloadProtectionTests", dependencies: ["DownloadProtection"]),
        .testTarget(name: "BrowserCoreTests", dependencies: ["BrowserCore", "NetworkGuardian", "SessionIsolation", "GuardianTestSupport"]),
    ]
)
