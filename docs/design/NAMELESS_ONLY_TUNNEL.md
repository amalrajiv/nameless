# Design: tunnel only Nameless, not the whole Mac

Status: **Built 14 December 2026, without the content filter** (option D below), by the owner's decision after S3 failed. See D-024 and D-027 for what was built and what is lost, and [NAMELESS_ONLY](../experiments/NAMELESS_ONLY.md) for the measurements. The rest of this document is the original proposal, kept as written: the content filter (4.3), the helper process (4.1) and the removal of the packet-tunnel extension (4.6) did not happen.
Date: 13 December 2026.

## 1. Why

Today Nameless installs a packet-tunnel System Extension with `includeAllNetworks = true`, so every app on the Mac goes through Mullvad, and the Mac has no internet while the tunnel is down. The owner wants only Nameless's traffic to use Mullvad.

The fail-closed self-test also showed that the whole-Mac design is not as complete as NET-01 claims. While the provider cannot start, macOS drops ordinary traffic but lets a socket bound to the physical interface reach the internet directly ([NET-01](../experiments/NET-01.md)). Nameless's own pages are not exposed to this, because WebKit does not bind to an interface and the gate is closed. But the "whole Mac fails closed" property it pays for is not fully delivered.

## 2. Goals and non-goals

Goals:
- **G1:** every network request Nameless makes, for any page, leaves the Mac only inside the WireGuard tunnel to Mullvad.
- **G2:** if the tunnel is down, broken or misconfigured, Nameless reaches nothing (fail closed). This is **enforced by the OS**, not only by Nameless's own code.
- **G3:** all other apps use the normal connection and are unaffected when Nameless or its tunnel stops.
- **G4:** keep what already works: the GotaTun engine, the config parser, key custody, content rules, the Network Guardian gate and session capsules.

Non-goals:
- Protecting other apps' traffic (by design they are no longer tunnelled).
- Hiding from the local network that the Mac talks to a Mullvad relay.

## 3. Options considered

| Option | Verdict |
|---|---|
| **A. Apple per-app VPN** (`NETunnelProviderManager.forPerAppVPN()`, `NEAppRule`) | Not usable: per-app VPN app rules on macOS come from an MDM-installed configuration profile, not from the app itself. To confirm in spike S0 before ruling it out finally. |
| **B. Keep the system tunnel, but route only some traffic** (`includeAllNetworks = false`, included routes) | Not per-app: routes match destinations, not apps. Every app would share Nameless's routes, and turning off `includeAllNetworks` removes the fail-closed property. Rejected. |
| **C. WireGuard inside Nameless, local proxy for WebKit, content filter as OS backstop** | **Recommended.** Described below. |
| **D. Option C without the content filter** | Rejected: one WebKit bypass or Nameless bug leaks silently, with nothing in the OS to stop it (fails G2). |

## 4. Design (option C)

```
 Web page ──▶ WebKit Networking process
                 │  every connection goes to the proxy (proxyConfigurations, allowFailover = false)
                 ▼
          127.0.0.1:<random port>  SOCKS5 with per-launch credentials
          Nameless tunnel engine (in the app, Rust)
                 │  TCP/UDP terminated by a userspace TCP/IP stack
                 │  IP packets ⇄ GotaTun WireGuard
                 ▼
          one UDP socket ──▶ Mullvad relay ──▶ internet

 Content filter (System Extension, NEFilterDataProvider)
   for every flow attributed to Nameless:
     allow  → loopback to the proxy port, and the engine's UDP flow to the configured relay
     drop   → everything else (direct web connections, DNS, QUIC, WebRTC, anything new)
   all other apps' flows → allow, untouched
```

### 4.1 Tunnel engine (in the app)
- Reuse the GotaTun bridge (`Engine/nameless-wg-ffi`). Add a userspace TCP/IP stack so the engine can turn proxy connections into IP packets and back. Candidate: `smoltcp` (Rust, permissive licence), the same split as the open-source `onetun` project. Choosing the stack is spike S2.
- The engine owns exactly one outbound UDP socket, to the relay from the configuration. That flow is the only non-loopback flow the filter allows for Nameless.
- DNS: the proxy accepts host names (SOCKS5 domain addresses) and resolves them inside the tunnel by querying Mullvad's resolver (`100.64.0.23`). Nameless never uses the system resolver for web hosts. Whether WebKit hands host names rather than IP addresses to a SOCKS5 proxy is spike S1.
- Runs in a separate helper process (an XPC service bundled in the app), not in the UI process. A WebKit or UI crash then does not take the tunnel down, and the key is not in the process that renders untrusted UI.

### 4.2 Local proxy
- SOCKS5 on `127.0.0.1` only, on a random port, with a username and password generated each launch. This stops other apps on the Mac using Nameless as a free tunnel or probing it to fingerprint the user.
- Every capsule's `WKWebsiteDataStore` gets `proxyConfigurations = [socks]` with `allowFailover = false`, and no `excludedDomains` in production. The harness already shows that a dead SOCKS proxy makes page loads fail rather than go direct; S1 extends that to every request type.
- UDP: the proxy offers no UDP. QUIC/HTTP3 then has to fall back to TCP; WebRTC must be disabled or forced through TCP (S1 checks each).

### 4.3 Content filter (the OS backstop)
- A second System Extension, `NEFilterDataProvider`, installed and enabled by Nameless (the user approves it once, as with the VPN today).
- Decides from the flow's source application (`sourceAppAuditToken` / signing identifier). WebKit's Networking process works on Nameless's behalf, so S3 must prove that macOS attributes those flows to Nameless. **If it does not, this design does not meet G2 and is not built.**
- Policy: for Nameless, allow only loopback to the proxy port and the engine's UDP flow to the configured relay; drop everything else. Other apps: allow.
- The filter keeps the allowed relay address in its own storage, updated by an authenticated message when the configuration changes.
- The Network Guardian reads back the filter configuration (enabled, our extension, our policy version), the same way it reads back the VPN configuration today.

### 4.4 Network Guardian changes
The gate opens only when all of these pass:
1. **Filter:** enabled, ours, and the policy read back matches.
2. **Engine:** running, last handshake within 180 s (NET-02 (c)).
3. **Exit:** the Mullvad exit check made *through the proxy* reports a Mullvad exit, over IPv4 and IPv6.
4. **Bypass probe:** a direct connection attempted from Nameless (not through the proxy) must be **dropped by the filter**. The engine's control request through the proxy must succeed in the same round, so a dead network cannot pass as "dropped" (same rule as D-022).

Any change in filter state, engine state or network path invalidates the gate immediately, as today.

### 4.5 Key custody
The WireGuard configuration moves from the extension's System-keychain item to the data-protection keychain, readable only by the tunnel helper (keychain access group). The key lives in the helper's memory while it runs. This is weaker than today against a same-user attacker, since root no longer stands between them and the key. The threat model needs updating to match.

### 4.6 What goes away
- The packet-tunnel System Extension, `includeAllNetworks`, on-demand rules and the "the Mac has no internet while the tunnel is down" behaviour.
- The physical-interface probe in its current form. Its job is replaced by the bypass probe (4.4, step 4).

## 5. Safety assessment

| Concern | Whole-Mac (today) | Nameless-only (proposed) |
|---|---|---|
| Nameless traffic when the tunnel is down | Dropped by macOS (unbound sockets); gate closed | Proxy refuses; the filter drops any direct flow; gate closed |
| A WebKit path that ignores the proxy (WebRTC, QUIC, prefetch, new features) | Still captured by the OS tunnel | **Dropped by the filter**, if S3's attribution holds. Without the filter it would leak. |
| A bug in Nameless's engine or proxy | OS still enforces | The filter still enforces; the engine is a larger new attack surface |
| System services acting for Nameless (certificate revocation checks by `trustd`, system DNS) | Tunnelled | **Not attributed to Nameless, so not filtered or tunnelled.** They can reveal the sites visited (as an OCSP or DNS lookup) from the real IP. Residual risk; size it in S4. |
| Other apps during a tunnel outage | Mostly blocked; interface-bound sockets leak (found 13 Dec) | Not tunnelled at all, by design |
| Key exposure | Root-owned System keychain item | User keychain, helper process memory |

**Verdict:** with the content filter and spikes S1–S4 passing, Nameless-only routing is safe enough for its purpose: Nameless's own traffic stays fail-closed with an OS backstop. It is **weaker than today** in two ways: system services acting for Nameless are outside the tunnel, and key custody moves from root to the user. Without the filter it is not safe, and we should not ship it.

## 6. Spikes before any decision (each is a go/no-go)

| Spike | Question | Pass condition |
|---|---|---|
| **S0** | Can an app create a per-app VPN for itself on macOS without MDM? | If yes, re-evaluate option A. It would keep the tunnel in the OS. |
| **S1** (**passed for everything measured**, 13 Dec 2026, [S1](../experiments/S1.md)) | Does WebKit send *everything* through `proxyConfigurations` with failover off? | A test page fires every request type (navigation, img, script, fetch, XHR, WebSocket, EventSource, beacon, prefetch/preconnect, service worker, favicon, download, WebRTC, HTTP/3). A packet capture on the physical interface shows **zero** direct flows from Nameless; host names reach the proxy (remote DNS). |
| **S2** | Userspace stack + GotaTun performance and stability | Page-load times within 1.5× of the system tunnel; no failures under 50 parallel connections; clean shutdown |
| **S3** (**failed**, 13 Dec 2026, [S3](../experiments/S3.md): a WebKit HTTP/3 flow was not attributed to the app and escaped the filter, 2 of 2 runs) | Does the content filter see WebKit Networking flows as Nameless's, and can it drop them? | With the proxy deliberately bypassed (test build), the filter drops 100% of Nameless's direct flows, and no other app's flows are affected |
| **S4** | How much do system services leak for Nameless? | Capture while browsing through the proxy: list every non-tunnel flow caused by Nameless browsing (OCSP, CRL, DNS, push, telemetry), with mitigations |

If S1 or S3 fails, stay with the whole-Mac tunnel and fix its interface-bound leak instead.

## 7. Migration plan (only after the spikes pass)
1. Amend spec v2.0 (NET-01, NET-04, §8.2, threat model) and record the final decision.
2. Build the helper, proxy and filter behind a build setting. Keep the packet-tunnel extension buildable until step 4.
3. Port the self-test: kill the helper, block the relay, bypass the proxy. Each must leave Nameless with zero direct flows (packet capture) and the gate closed.
4. Remove the packet-tunnel extension and its VPN configuration on upgrade, so the Mac is not left without internet.

## 8. Open questions for the owner
- Is losing tunnel coverage for system services acting for Nameless (section 5) acceptable?
- Is moving key custody from root to the user keychain acceptable?
- Should the whole-Mac tunnel remain as an optional "strict mode", or be removed?
