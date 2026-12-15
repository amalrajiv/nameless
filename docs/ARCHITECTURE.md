# Nameless architecture

Normative source: *Nameless — Security Architecture, Product Requirements & Claude Build Handoff*, v2.0 (2 December 2026), referred to below as "the spec". Section numbers refer to it. Where this file and the spec disagree, the spec wins and this file is a bug.

## Two modes

Nameless runs in one of two modes, chosen in Settings and fixed until it reopens (`ProtectionMode`):

- **Only Nameless** (default, [D-024](DECISIONS.md)). WireGuard and a TCP/IP stack run inside the app (`Sources/AppTunnel`). WebKit's data stores are confined to a private SOCKS5 proxy on 127.0.0.1, which has no way out except that tunnel. **macOS enforces nothing here**: this mode departs from the spec, by the owner's decision.
- **This whole Mac.** The system VPN that the spec describes.

The gate, capsules, content rules and tabs are the same in both. The rest of this page describes whole-Mac mode unless it says otherwise.

```mermaid
flowchart LR
  subgraph App[Nameless.app]
    Proxy[Private SOCKS5 proxy<br/>127.0.0.1, password, no fallback]
    Stack[DNS client and TCP/IP stack<br/>smoltcp]
    WG[WireGuard<br/>GotaTun]
    Proxy --> Stack --> WG
  end
  Net[WebKit Networking process] -- every connection, by host name --> Proxy
  Guardian[Network Guardian checks] --> Proxy
  WG -- one UDP socket --> Relay[Mullvad relay]
  Others[Other apps, macOS services] -- normal connection --> Internet
  Relay --> Internet
```

## The one idea to keep in mind (whole-Mac mode)

Web traffic never passes through Nameless.app. WebKit's Networking process opens the sockets, the kernel routes them into the tunnel, and the packet-tunnel System Extension carries them to Mullvad (spec §8.2). So:

- **Enforcement** lives in the OS: a `NEPacketTunnelProvider` System Extension configured with `includeAllNetworks = true` (NET-01, NET-04).
- **The Network Guardian** inside the app is a *verifier and navigation gate*. It refuses to create WebKit objects and stops loads. It cannot stop a packet (spec §8.1).

## Control flow and data flow

```mermaid
flowchart LR
  subgraph App["Nameless.app (sandboxed, hardened)"]
    Shell[BrowserShell<br/>SwiftUI] --> Core[BrowserCore<br/>WebView factory + policy]
    Core --> Iso[SessionIsolation<br/>capsules]
    Guardian[NetworkGuardian<br/>verify + gate] -- GatePass --> Core
    Guardian -- GatePass --> Iso
    TC[TunnelController<br/>NETunnelProviderManager] --> Guardian
    Perm[PermissionPolicy] --> Core
    DL[DownloadProtection] --> Core
  end
  subgraph WK["WebKit (Apple processes)"]
    WC[WebContent<br/>assume compromised] --> Net[Networking process]
  end
  Core -. delegates .-> WC
  Net -- packets --> Kernel[macOS kernel<br/>includeAllNetworks]
  Kernel --> Ext[NamelessTunnelExtension<br/>System Extension, WireGuard]
  TC -. authenticated provider messages .-> Ext
  Ext -- WireGuard UDP --> Relay[Mullvad relay]
```

Solid arrows from WebKit to the relay are the **data path**. Dotted arrows are **control**. The Guardian sits only on the control side.

## Modules

Each module maps to a boundary from spec §17.3. Modules talk through protocols so the Guardian and shell can be tested with fakes; production code injects real implementations.

| Module | Location | Owns | Status |
|---|---|---|---|
| `BrowserShell` | `App/Nameless/` | Windows (D-044), sidebar, floating address bar, strip, start page, blocked-state UI (D-035) | Shell built; browsing stays gated |
| `BrowserCore` | `Sources/BrowserCore` | `WKWebViewConfiguration` factory, navigation policy, URL intake, host classification, trust decisions | Policy logic built and unit-tested |
| `SessionIsolation` | `Sources/SessionIsolation` | Capsule lifecycle, per-capsule `WKWebsiteDataStore.nonPersistent()`, registry, wipe | Built and unit-tested |
| `NetworkGuardian` | `Sources/NetworkGuardian` | Guardian state machine, evidence evaluation, `GateLatch`/`GatePass` | Built and unit-tested; no real evidence sources yet |
| `TunnelController` | `Sources/TunnelController` | Expected secure tunnel configuration and read-back comparison | Comparison logic only; `NETunnelProviderManager` wiring blocked (see PREREQUISITES) |
| `NamelessTunnelExtension` | not created | `NEPacketTunnelProvider`, WireGuard engine, DNS/IPv6, key custody | **Blocked** on a paid Apple Developer team |
| `WireGuardEngine` | not created | Adapter around GotaTun (preferred) or WireGuardKit | Blocked on Q14 spike |
| `ContentShield` | not created | Filter ingestion, `WKContentRuleList` compilation | Phase 4 |
| `PermissionPolicy` | `Sources/PermissionPolicy` | Default-deny decisions, session-only grant table, prompt rate limit | Built and unit-tested; prompt UI not built, so every prompt resolves to deny |
| `ContentShield` (lists) | `Sources/ContentShield/TrackerShield.swift`, `Engine/nameless-wg-ffi/src/filters.rs` | Ad and tracker lists: fetch, convert, compile, swap | Built; live with EasyList and EasyPrivacy |
| `DownloadProtection` | `Sources/DownloadProtection` | Download state machine, filename sanitising, type sniffing | Built and unit-tested; used by `BrowserCore/Downloads.swift` |
| `SecurityDashboard` | not created | Truthful display of verified controls | Phase 5 |
| `Diagnostics` | `Sources/Diagnostics` | Redacted, event-code-only logging | Built |
| `TorController` | not created | Optional Tor subsystem | Phase 6, after the core passes |

Dependency direction (no cycles):

```
Diagnostics  ←  NetworkGuardian  ←  SessionIsolation  ←  BrowserCore  ←  BrowserShell (app)
                 TunnelController ↗          PermissionPolicy ↗   DownloadProtection ↗
```

## How the gate is enforced in code

1. `NetworkGuardian` (an actor) collects evidence and runs the pure `GatePolicy.evaluate`. Only if every check in NET-02 (a)–(f) passes and is fresh does it open the `GateLatch` and bump its generation.
2. `GateLatch.currentPass()` returns a `GatePass` only while open. `GatePass` has no public initialiser, so no other module can mint one.
3. `Capsule.activate(with:)` needs a valid `GatePass` before it creates a `WKWebsiteDataStore`. `WebViewFactory.makeWebView` needs one before it creates a `WKWebView`.
4. Any later failure, path change, sleep, or stale evidence closes the latch and invalidates every outstanding pass (generation mismatch). The registry then suspends every capsule, and each navigation decision re-checks the latch and cancels if it is closed.

In the current build there is no tunnel, so the Guardian reports `unconfigured`, the latch never opens, and **no WebKit object is ever created**. That is the intended fail-closed behaviour, not a bug.

## State machines (spec §17.4)

- Guardian: `unconfigured → disconnected → connecting → verifying → protected`; any failure → `blocked`, or `reconnecting` while the OS tunnel stays configured. See `Sources/NetworkGuardian/GuardianState.swift`.
- Capsule: `created → waitingForNetworkVerification → active → suspended → destroyed`. See `Sources/SessionIsolation/CapsuleLifecycle.swift`.
- Download: `proposed → awaitingUserDecision → downloading → quarantined → exported`, plus `refused`/`cancelled`. See `Sources/DownloadProtection/DownloadLifecycle.swift`.

## Building

```bash
swift test                      # all module unit tests
scripts/build-app.sh            # generates the Xcode project with XcodeGen and builds the app (ad-hoc signed)
scripts/check-entitlements.sh build/Build/Products/Debug/Nameless.app
scripts/lint-logging.sh         # fails if code logs outside Diagnostics
scripts/check-no-test-doubles.sh # fails if the Nameless app links the fake tunnel
# DEBUG offline harness (real shell, fake tunnel, bundled test pages):
xcodebuild -project App/Nameless.xcodeproj -scheme NamelessHarness -derivedDataPath build -allowProvisioningUpdates build
open build/Build/Products/Debug/NamelessHarness.app
```
