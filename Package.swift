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
        .library(name: "ContentShield", targets: ["ContentShield"]),
        .library(name: "WireGuardConfig", targets: ["WireGuardConfig"]),
        .library(name: "WireGuardEngine", targets: ["WireGuardEngine"]),
        .library(name: "TunnelProviderKit", targets: ["TunnelProviderKit"]),
        .library(name: "AppTunnel", targets: ["AppTunnel"]),
        // TEST DOUBLES. Only test targets and the DEBUG offline harness may link this;
        // scripts/check-no-test-doubles.sh fails if the Nameless app does.
        .library(name: "GuardianTestSupport", targets: ["GuardianTestSupport"]),
    ],
    targets: [
        .target(name: "Diagnostics", swiftSettings: strictSettings),
        .target(name: "NetworkGuardian", dependencies: ["Diagnostics"], swiftSettings: strictSettings),
        .target(name: "TunnelController", dependencies: ["NetworkGuardian", "WireGuardConfig", "Diagnostics"], swiftSettings: strictSettings),
        .target(name: "SessionIsolation", dependencies: ["NetworkGuardian", "Diagnostics"], swiftSettings: strictSettings),
        .target(name: "PermissionPolicy", swiftSettings: strictSettings),
        .target(name: "DownloadProtection", swiftSettings: strictSettings),
        // Built-in WebKit content rules (TLS-02, ISO-04, CS-03), and ad and tracker lists (CS-01, CS-02).
        .target(name: "ContentShield", dependencies: ["NamelessWGFFI"], swiftSettings: strictSettings),
        // Parses and vets imported WireGuard configs (NET-07, NET-10). Shared by app and extension.
        .target(name: "WireGuardConfig", swiftSettings: strictSettings),
        // GotaTun 0.11.0 WireGuard state machine via the Rust C-ABI bridge in Engine/nameless-wg-ffi.
        // Build it first with scripts/build-engine.sh.
        .binaryTarget(name: "NamelessWGFFI", path: "Engine/build/NamelessWGFFI.xcframework"),
        .target(name: "WireGuardEngine", dependencies: ["NamelessWGFFI", "WireGuardConfig"], swiftSettings: strictSettings),
        // The packet-tunnel provider shared by the product extension (and later the lab).
        .target(name: "TunnelProviderKit", dependencies: ["WireGuardConfig", "WireGuardEngine"], swiftSettings: strictSettings),
        // Nameless-only mode (D-024): WireGuard, a TCP/IP stack and a private SOCKS5 proxy in the app.
        .target(name: "AppTunnel", dependencies: ["WireGuardConfig", "WireGuardEngine", "NetworkGuardian", "TunnelController"], swiftSettings: strictSettings),
        .target(
            name: "BrowserCore",
            dependencies: ["NetworkGuardian", "SessionIsolation", "PermissionPolicy", "DownloadProtection", "Diagnostics", "ContentShield"],
            // The Public Suffix List (UI-01), from publicsuffix.org, MPL-2.0.
            resources: [.copy("Resources/public_suffix_list.dat")],
            swiftSettings: strictSettings
        ),

        // Fakes for tests and the offline harness only (spec §17.2 rule 3).
        .target(name: "GuardianTestSupport", dependencies: ["NetworkGuardian"], path: "Tests/GuardianTestSupport"),

        .testTarget(name: "NetworkGuardianTests", dependencies: ["NetworkGuardian", "GuardianTestSupport"]),
        .testTarget(name: "TunnelControllerTests", dependencies: ["TunnelController"]),
        .testTarget(name: "SessionIsolationTests", dependencies: ["SessionIsolation", "NetworkGuardian", "GuardianTestSupport"]),
        .testTarget(name: "PermissionPolicyTests", dependencies: ["PermissionPolicy"]),
        .testTarget(name: "DownloadProtectionTests", dependencies: ["DownloadProtection"]),
        .testTarget(name: "WireGuardConfigTests", dependencies: ["WireGuardConfig"]),
        .testTarget(name: "ContentShieldTests", dependencies: ["ContentShield"]),
        .testTarget(name: "WireGuardEngineTests", dependencies: ["WireGuardEngine", "WireGuardConfig"]),
        .testTarget(name: "TunnelProviderKitTests", dependencies: ["TunnelProviderKit", "WireGuardConfig"]),
        .testTarget(name: "AppTunnelTests", dependencies: ["AppTunnel", "WireGuardEngine", "WireGuardConfig", "NetworkGuardian", "BrowserCore", "ContentShield", "SessionIsolation", "GuardianTestSupport"]),
        .testTarget(name: "BrowserCoreTests", dependencies: ["BrowserCore", "NetworkGuardian", "SessionIsolation", "GuardianTestSupport"]),
    ]
)
