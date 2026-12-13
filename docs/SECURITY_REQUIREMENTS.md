# Security requirement register and traceability

Requirement IDs and wording are defined in the spec, §7 (authoritative; §16 maps the companion report's colliding IDs). This file tracks **status only**.

**No requirement is "Done."** Spec §17.7 requires an implementation, an automated test, a negative test, an edge-case test, platform coverage, recorded limitations and matching UI copy, plus acceptance tests on physical hardware for network claims. Nothing has met that bar yet.

Status values:

- **Not started**
- **Blocked**: cannot start; see docs/PREREQUISITES.md.
- **Logic built**: the decision logic exists with unit tests, but it is not yet exercised end-to-end against live WebKit or a tunnel.
- **Partial**: some acceptance behaviour is verified; the rest is listed.

## P0 (before any real browsing)

| ID | Requirement | Status | Source | Tests | Missing before "Done" |
|---|---|---|---|---|---|
| NET-01 | Fail-closed tunnel (`includeAllNetworks`) | **Partial: interface-bound leak fixed for relay outages (D-025) and failed starts (D-026); open only while the provider restarts (~1.3 s)** | `Sources/TunnelProviderKit`, `App/NamelessTunnelExtension`, `Sources/TunnelController/TunnelManager.swift` | `NetworkSettingsTests`, `TunnelConfigurationPolicyTests`; live: stored flags confirmed, bound-socket request captured by the tunnel; fail-closed self-test with a held outage, 13 Dec 2026: unbound traffic dropped, socket bound to Wi-Fi reached the internet outside Mullvad (2 of 2 runs); after D-025/D-026 no leak with the relay unreachable or a failed start (self-test run 5, [NET-01](experiments/NET-01.md)) | Real provider crash (`kill -9`, needs sudo) and its restart gap; 50-iteration captures |
| NET-02 | Tunnel verification gate | **Partial: live, gate opens on real evidence** | `Sources/NetworkGuardian/*`, `ManagedTunnelStatusSource`, `MullvadExitVerifier`, `PhysicalInterfaceExitProbe` | `GatePolicyTests`, `NetworkGuardianTests` (incl. re-collection), `ProbeClassificationTests`; live: "Tunnel verified", including on the P0-5 build with extension 0.1.2 (13 Dec 2026) | Certificate pinning for the check endpoint; 500 ms suspension measurement; relay-blocked test; UDP 443/53 leak probes (P0-5) |
| NET-03 | DNS and IPv6 confinement | **Partial: live in lab** | `TunnelNetworkPlan`, lab provider, `TunnelDataPlane` (drops IPv6 without a tunnel address) | `TunnelPolicyTests`, `TunnelDataPlaneTests`; live: resolver 100.64.0.23, IPv6 exits via Mullvad ([Q14](experiments/Q14.md)) | Product extension with `includeAllNetworks`; physical-interface capture for ports 53/853/5353 |
| NET-04 | Exclusion flags | **Partial: written and read back** | `TunnelManager.installSecureConfiguration`, `ExpectedTunnelConfiguration` | `TunnelConfigurationPolicyTests`; live: stored flags all false/`IncludeAllNetworks` true | Hostile-DHCP lab |
| NET-05 | Sleep/wake/path change | Logic built (gate side) | `NetworkGuardian.invalidate`, `App/Nameless/BrowserModel.swift` (sleep, wake, `NWPathMonitor`) | `invalidateClosesGateImmediatelyAndKillsPasses`, `refreshRacingAnInvalidationIsDiscarded` | Provider rebind/`reasserting`; 50-cycle captures |
| NET-06 | Provider crash/upgrade/boot | Blocked (B1) | — | — | Q4 |
| NET-07 | Key custody | **Partial: live** | `KeychainConfigurationVault`, `StartConfigurationResolver`, `TunnelManager.adopt/forgetConfiguration` (D-021) | `ConfigurationCustodyTests`, `TunnelManagerCustodyTests`, `WireGuardKeyTests`; live: item in System keychain, 0 plain-text copies on disk ([NET-01](experiments/NET-01.md)) | Same-user process cannot read the item (admin-prompt test); key rotation (needs Mullvad API, Q6) |
| NET-10 | VPN controls and relay/config selection | Partial (lab) | `Sources/WireGuardConfig`, lab import/connect UI, provider status message | `WireGuardConfigParserTests`, `TunnelPolicyTests` | Product UI, multiple configs, relay switching, disconnect-stays-closed test |
| TLS-01 | HTTPS-only top-level | **Verified live** | `WebViewFactory` (`preferredHTTPSNavigationPolicy = .errorOnFailure`, re-asserted per navigation in `BrowserTabController`, `requestedHTTP(after:…)`) | `WebViewFactoryTests.hardenedConfiguration`, `RequestedHTTPTests`; live ([TLS](experiments/TLS.md)): `http://example.com` upgraded, an HTTP-only site never loads in the clear and shows "does not offer HTTPS" | In-memory exceptions (none by design so far); sslstrip-style active attacker test |
| TLS-02 | Subresource/WebSocket upgrade | **Partial: built, verified live for images** | `Sources/ContentShield/BuiltInRules.swift` (`upgradeInsecure`: `http`/`ws` make-https, `.onion` exempt), `TunnelDataPlane` cleartext-HTTP counter | `BuiltInRulesTests` (rule shape, WebKit compile); live (`NAMELESS_LIVE_RULES=1`, `LiveRuleTests`, 13 Dec 2026): a cleartext image goes out over http without rules and https with them; from an http-only host it fails to load instead of falling back to http | `ws://` live check; reading the cleartext counter during a browsing session |
| TLS-03 | Certificate hard-fail, no legacy TLS | **Verified live** | `Sources/BrowserCore/TrustDecision.swift`, `BrowserTabController` | `TrustDecisionTests`; live badssl suite ([TLS](experiments/TLS.md)): expired, wrong host, self-signed, untrusted root, TLS 1.0/1.1, RC4, 3DES, NULL and weak DH all hard-fail with nothing committed; `incomplete-chain` loads (macOS fetches the missing intermediate) | Download delegate path; revocation on an otherwise valid certificate |
| ISO-01 | One non-persistent store per capsule | Logic built | `Sources/SessionIsolation/*` | `CapsuleTests`, `WebViewFactoryTests` | Storage-partitioning test pages; HSTS/TLS-resumption scope (Q19) |
| ISO-02 | No persistence on disk | **Partial: no page data found on disk** | `App/Nameless/AppDelegate.swift` (no saved state, open-panel memory cleared), `NamelessApp.swift`, `WebViewFactory` (non-persistent stores) | Disk-trace audit 13 Dec 2026 ([ISO-02](experiments/ISO-02.md)): marker URLs on 5 real sites, normal quit and `kill -9`; 0 hits in the container, WebKit folders, `~/Library` and the unified log. Residual: an app-level saved-state record while running (no window data), removed at quit and at launch | Root-only locations and `eslogger` write tracing (needs `sudo`); WebContent-only crash; IndexedDB and service-worker pages |
| ISO-03 | Lockdown by default | **Partial: verified in harness** ([Q8](experiments/Q8.md)) | `WebViewFactory`, `BrowserTabController` | `WebViewFactoryTests.hardenedConfiguration` (read-back only) | Q8 probe page proves features are actually removed |
| ISO-04 | Third-party cookie block | **Partial: built; WebKit already blocks the tested case** | `BuiltInRules.thirdPartyCookies` (`block-cookies`, load-type third-party) | `BuiltInRulesTests` (rule shape, WebKit compile); live (`LiveRuleTests`): a cross-site frame's cookie is not stored and first-party cookies still work, but WebKit's own default also blocked it with rules off, so the rule's added effect is not shown | A case where WebKit's default lets a third-party cookie through; Q1 |
| CS-03 | Loopback/private-network block | **Partial: URL host, subresources, packets** | `HostClassifier`, `NavigationPolicy`, `URLIntake`, `BuiltInRules.localNetwork` (http/https/ws/wss only), `TunnelDataPlane` (drops local destinations) | `HostClassifierTests`, `NavigationPolicyTests`, `BuiltInRulesTests` (incl. public look-alikes such as `10.example.com`); harness: 15 request types reach a listener on 127.0.0.1 with rules off, 0 with rules on | Provider DNS-answer filter; DNS-rebinding test (rules match URLs, not resolved addresses) |
| CS-05 | WebRTC off by default | **Partial: `RTCPeerConnection` absent under Lockdown, verified in harness** | `WebViewFactory` | — | Q3/Q8 probe; STUN canary |
| PD-01 | Default-deny permissions | Logic + prompt UI built (origin named, 500 ms delay, focus reset) | `Sources/PermissionPolicy/*`, `BrowserTabController` | `PermissionPolicyTests` | Native prompt UI with 500 ms activation delay; permission.site run. The prompt cannot be shown live yet: it needs an https page, which needs the tunnel. Location request verified denied without prompt in the harness |
| PD-02 | Download confirmation | Logic built (refuse-all) | `Sources/DownloadProtection/DownloadLifecycle.swift`, `BrowserTabController` | `DownloadLifecycleTests` | Confirmation UI + save panel; currently all downloads refused (D-008) |
| PD-03 | Quarantine, no where-from | Not started | — | — | Q23 |
| PD-04 | Dangerous types and filenames | Logic built | `FilenameSanitizer.swift`, `FileTypePolicy.swift` | `FilenameSanitizerTests`, `FileTypePolicyTests` | Wiring into the download flow; full spoofed-name corpus |
| PD-05 | External schemes and popups | **Partial: verified in harness** (confirmation sheet names the app, delayed buttons, no launch without click, script-triggered launch refused, window.open returns null, target=_blank stays in tab) | `NavigationPolicy`, `BrowserTabController` (`createWebViewWith` refuses windows) | `NavigationPolicyTests` | Live test on real sites |
| APP-01 | Sandbox, hardened runtime, entitlement allow-list | Partial | `App/project.yml`, `config/entitlements-allowlist.txt`, `scripts/check-entitlements.sh` | Script passes on the Debug build (4 entitlements, hardened runtime on) | Developer ID signing, notarisation, CI job, `--release` check (Debug has `get-task-allow`) |
| APP-02 | Authenticated IPC; hostile WebContent | Partial | No script-message handlers registered; delegates only allow/deny | — | Provider messaging with code-signing requirement; message fuzzing |
| APP-03 | No ancillary traffic | Partial | No suggestions/favicons/previews; Safe Browsing off; probes only when tunnel connected | `noProbeTrafficUnlessTunnelReportsConnected`; manual: `lsof` showed no sockets while running | Idle capture with process attribution |
| APP-04 | External URL handling | Logic built | `Sources/BrowserCore/URLIntake.swift` | `URLIntakeTests` | URL types not registered yet (D-009); login-item launch test |
| APP-05–08 | Updates, patch gate, dependencies, logging | APP-08 partial | `Sources/Diagnostics/SecurityLog.swift`, `scripts/lint-logging.sh` | Lint passes; live `log stream` shows event codes only | Sparkle, patch gate, SBOM, Q26 |

## P1

| ID | Status | Notes |
|---|---|---|
| NET-08 | Logic built (by construction) | No code path loads content without the gate; help text not written |
| ISO-05 | Partial | New Session (⇧⌘N) destroys every capsule; idle wipe, lock and panic shortcut not built |
| CS-01, CS-02 | Not started | Phase 4 |
| CS-04 | Partial | Lockdown removes WebTransport (Q8 to confirm); prefetch and WebAuthn not handled |
| CS-06 | Not started | |
| UI-01 | Partial | Committed origin only, punycode for non-ASCII, percent-encoded for undecodable hosts, userinfo hidden, IPv6 bracketed, lock / warning icon, IDN badge; fuzz corpus in `OriginDisplayFuzzTests`. Missing: registrable-domain emphasis (needs the Public Suffix List) |
| APP-05, APP-06, APP-07 | Not started | No dependencies yet, so APP-07 has nothing to pin |
| APP-08 | Partial | See P0 table |
