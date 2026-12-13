# Prerequisites and blockers

Checked on the development Mac on 2 December 2026; updated 9 December 2026.

## What this Mac has

| Item | Found | Notes |
|---|---|---|
| macOS | 27.2.1 (26B131), Apple Silicon (arm64) | Matches the spec's target range |
| Xcode | 27.0 (27A266a), macOS SDK 27.0, Swift 6.4 | Spec §8.3: Xcode 27 is reported to fix the System Extension entitlement re-signing problem |
| Code-signing identities | Two "Apple Development" certificates for the same person; one is **revoked** | No "Developer ID Application" certificate |
| Provisioning profiles | None in `~/Library/Developer/Xcode/UserData/Provisioning Profiles` | |
| XcodeGen | Installed (Homebrew) | Used to generate the Xcode project |
| Rust | 1.100.1 stable via Homebrew `rustup` (keg-only: `/opt/homebrew/opt/rustup/bin`) | Builds the GotaTun bridge (`scripts/build-engine.sh`) |

## Hard blockers (cannot be worked around in code)

| # | Blocker | Needed for | Who resolves it |
|---|---|---|---|
| B1 | **Resolved 9 Dec 2026:** paid membership active; both Apple Development certificates belong to the team; signing configured via git-ignored `App/Local.xcconfig`. Was: paid membership not confirmed. An "Apple Development" certificate exists, but that can also come from a free Personal Team, which cannot use Network Extensions (spec §1 conclusion 3, §8.3). | Everything in NET-01…NET-10; the whole VPN | You: confirm the team type in Xcode → Settings → Accounts, or join the program |
| B2 | **Development half resolved 9 Dec 2026:** this Mac is registered and the TunnelLab App IDs have `packet-tunnel-provider` and System Extension install, via Xcode automatic provisioning. Developer ID (`-systemextension`) values still pending. Was: Network Extension capability `packet-tunnel-provider` (development) and `packet-tunnel-provider-systemextension` (Developer ID) on the App ID, plus `com.apple.developer.system-extension.install` on the app | NamelessTunnelExtension | You, in the developer portal, after B1 |
| B3 | Developer ID Application certificate and notarisation credentials | Distributing a System Extension outside your own registered Mac (APP-01, Q15) | You, after B1. For personal use, an Apple Development build on your own registered Mac is enough (spec §8.3, DTS forum 820254) |
| B4 | A WireGuard endpoint you control, for the packet-tunnel spike before using Mullvad | Q4, Q14, NET-01 fault tests | You: a small VPS running WireGuard, or a second Mac |
| B5 | **Resolved 13 Dec 2026:** Mullvad account; configuration generated and imported in the lab. Was: a Mullvad account and a generated WireGuard configuration | NET-07/NET-10 import flow | You |
| B6 | Approval prompts: System Extension approval in System Settings → General → Login Items & Extensions, and VPN configuration approval | First run of the extension | You, at the Mac (Claude cannot approve these) |
| B7 | Revoked Apple Development certificate (SHA-1 `C235EF49…`, expires 27 Sep 2027) in the keychain | Avoiding signing with the wrong identity | You: remove the revoked one in Keychain Access |

Note: two Developer ID certificates exist in the keychain without private keys, so they cannot sign. Only needed for distribution (B3).

Note: Little Snitch's network extension is active on this Mac. It also sees traffic, so leak captures must record whether it was running.

## Soft prerequisites

- A clean macOS 27 install (VM or spare volume) for Q15 activation testing. A VM also answers Q16.
- `tcpdump` with `pktap` (built in) and admin rights for physical-interface capture.
- A second network (phone hotspot) for path-change tests (NET-05).
- Optional: written answer from Mullvad about third-party use of its account/device API (Q6).

## What can proceed without B1

- App shell, capsule model, navigation/HTTPS/permission/download policy logic, logging rules — done in this increment.
- WebKit-only experiments: Q1, Q2, Q7, Q8 (and Q19–Q26) need only a locally signed app and an **isolated** network setup. Because the product must never browse without the tunnel, these run only from a separate, clearly labelled DEBUG experiment harness (see EXPERIMENTS.md), never from the shipping app path.
- GotaTun library build and C-ABI wrapper (Q14, first half).
