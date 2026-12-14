# Nameless

A security-first, always-private macOS browser built with SwiftUI and WebKit. Pages load only through a Mullvad WireGuard tunnel: until the tunnel is verified, Nameless creates no web view at all.

**Status: pre-alpha, for development and testing.** It browses, searches, uploads and downloads, and blocks ads and trackers, but it has had no independent review. Downloads and uploads have each been checked live with only one file.

The tunnel has two modes, chosen in Settings:

- **Only Nameless** (default): the tunnel runs inside the app, and other apps use the normal connection. Nameless enforces this itself. macOS does not stop a request that gets around it, and macOS's own certificate checks are not covered ([D-024](docs/DECISIONS.md)).
- **This whole Mac**: a system VPN extension carries all traffic, and macOS enforces it. This is the stronger mode.

Nameless does not claim anonymity, untraceability or protection from a compromised Mac. See [docs/THREAT_MODEL.md](docs/THREAT_MODEL.md).

## Build and test

Requires macOS 27, Xcode 27, [XcodeGen](https://github.com/yonaskolb/XcodeGen) and Rust (`rustup`, stable).

```bash
scripts/build-engine.sh                                      # build the GotaTun WireGuard bridge (Rust) first
swift test                                                   # unit tests for every module
scripts/build-app.sh                                         # generate the Xcode project and build (ad-hoc signed)
scripts/check-entitlements.sh build/Build/Products/Debug/Nameless.app
scripts/lint-logging.sh
```

## Docs

- [Architecture](docs/ARCHITECTURE.md): modules, data and control flow, how the gate is enforced
- [Security requirements](docs/SECURITY_REQUIREMENTS.md): status and traceability for every P0/P1 requirement
- [Threat model](docs/THREAT_MODEL.md)
- [Decisions](docs/DECISIONS.md)
- [Prerequisites and blockers](docs/PREREQUISITES.md)
- [Phase 0 experiments](docs/EXPERIMENTS.md)
