# Threat model (working copy)

Full analysis: spec §6 and §6A. This file is the **living** version: every new data flow, helper process, API, permission, dependency or network endpoint must be added here with an invariant and a test before it merges (spec §17.2 rule 11).

Method: STRIDE on flows that cross a trust boundary; LINDDUN GO from three observers (wire, visited site, VPN provider); attack trees for G1 real IP/identity, G2 code execution, G3 recovering activity after the session (spec §6.1).

## Trust boundaries (spec §6.2)

| # | Element | Trust | In this repo |
|---|---|---|---|
| 1 | Remote sites and third-party resources | Untrusted | — |
| 2 | WebKit WebContent process | **Assume compromised** | All delegate input goes through `BrowserCore` policy |
| 3 | WebKit Networking process | Semi-trusted (Apple) | Not created until the gate opens |
| 4 | WebKit GPU process | Semi-trusted (Apple) | Largely unused under Lockdown |
| 5 | Nameless UI process | Trusted, holds policy | `App/`, `Sources/` |
| 6 | Packet-tunnel System Extension | Trusted, privileged | Not built (blocked, see PREREQUISITES B1) |
| 7 | Tor (optional) | Trusted code, untrusted network | Not built |
| 8 | macOS kernel and daemons | Trusted, outside control | — |
| 9 | Local network, Wi-Fi, ISP | Hostile | — |
| 10 | VPN provider and exit | Trusted by necessity | — |
| 11 | Other local processes; physical access | Out of scope for prevention | — |
| 12 | Build and supply chain | Must be verified | No dependencies yet |

## Flows that exist in the current build

| ID | Flow | Boundary | Threat (STRIDE) | Invariant | Test |
|---|---|---|---|---|---|
| F1 | User types in the address bar → `URLIntake` | 5 internal | Tampering (spoofed scheme), Info disclosure (search suggestions) | Only `http`/`https` with a host is accepted; nothing is sent on keystrokes; the URL is queued, not loaded, while the gate is closed | `URLIntakeTests`, APP-03 idle capture (manual) |
| F2 | External "open URL" from another app → `URLIntake` | 11 → 5 | Spoofing, confused deputy, pre-tunnel load | Same as F1; `file:`, `javascript:`, `data:`, custom schemes rejected; queued until the gate opens | `URLIntakeTests` (logic). Not reachable yet: app does not register URL types (D-009) |
| F3 | Guardian state → UI | 5 internal | Spoofing of security state | UI shows `Protected` only from a `GatePolicy` decision over real evidence; production evidence source reports `unconfigured` | `GatePolicyTests`, `NetworkGuardianTests` |
| F4 | Guardian → `GateLatch` → capsule/web-view creation | 5 internal | Elevation (creating WebKit before the gate) | No `WKWebsiteDataStore`/`WKWebView` without a current `GatePass`; passes die when the latch closes | `GateLatchTests`, `CapsuleTests` |
| F5 | System sleep / path change → Guardian | 8 → 5 | DoS / fail-open on roam | Any such event closes the gate immediately and requires full re-verification | `NetworkGuardianTests.invalidateClosesGate` |

## Flows designed but not yet live (code exists, gated)

| ID | Flow | Invariant | Test |
|---|---|---|---|
| F6 | WebContent → navigation delegate | Main-frame `data:`/`javascript:`/`file:` blocked; private/loopback hosts blocked in all frames; `.onion` refused outside Tor mode; every decision re-checks the latch | `NavigationPolicyTests`, `HostClassifierTests` |
| F7 | WebContent → permission delegates | Default deny; cross-origin frames denied; prompt treated as deny until the prompt UI exists | `PermissionPolicyTests` |
| F8 | WebContent → download delegates | Every download refused until PD-02 UI exists; filename sanitising and type sniffing ready | `FilenameSanitizerTests`, `FileTypePolicyTests`, `DownloadLifecycleTests` |
| F9 | Networking process → TLS challenge | Failed `SecTrust` evaluation cancels; deprecated TLS refused; no `.useCredential` for a failed trust | `TrustDecisionTests` + code review |
| F10 | App → logs | Event codes only; no URL, host, title, filename or IP at any privacy level | `scripts/lint-logging.sh`; Q26 manual |

## Development-only components

| ID | Component | Risk | Invariant | Check |
|---|---|---|---|---|
| F11 | `NamelessHarness` (DEBUG) with a fake tunnel | Fake "protected" state or test doubles reaching the product | Nameless never links `GuardianTestSupport`; harness shows a banner and a "Fake tunnel (test)" badge; harness refuses web schemes and uses a dead proxy | `scripts/check-no-test-doubles.sh`, `NavigationScopeTests` |
| F12 | `TunnelLab` spike | System-wide routing changes | Claims only 198.51.100.0/24; never sets `includeAllNetworks` | Code review; docs/experiments/Q15.md |

## What Nameless cannot protect against (spec §6.19, ships in the app)

Anonymity or untraceability; a compromised macOS; global or both-ends observers; the VPN provider's metadata view; Tor Browser-grade unlinkability; WebKit zero-days; site isolation; files after the user opens them; screen capture or an unlocked machine; Apple's documented tunnel exclusions; identifiers the user supplies.
