# Nameless

A security-first, always-private macOS browser built with SwiftUI and WebKit, behind a mandatory, OS-enforced Mullvad-compatible WireGuard tunnel.

**Status: Phase 0, pre-alpha. It does not browse.** No tunnel exists yet, so the Network Guardian keeps the gate closed, and the app never creates a web view or website data store. That is the intended fail-closed behaviour.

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
