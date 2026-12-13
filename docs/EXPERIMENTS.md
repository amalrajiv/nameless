# Phase 0 experiments

The Phase 0 exit gate (spec §17.5) requires recorded evidence or an explicit blocker for Q1–Q8 and Q14–Q16. Each entry below gives the setup, the exact steps, the pass/fail oracle and where to record the result. **Status values:** `not run`, `blocked`, `run — result recorded`.

Ground rules for every experiment:

- Experiments that load web content run from a **separate DEBUG-only experiment target** (to be added as `App/Experiments/`), never from the shipping app path, and only on an isolated test network or against local test servers. The product app never loads content without the tunnel gate.
- Record macOS build (`sw_vers`), Xcode build, and the exact app build (git SHA) with every result.
- Store raw evidence (captures, logs, manifests) outside the repo; commit only the summary under `docs/experiments/Qn.md`.

| Q | Question | Status | Blocked by |
|---|---|---|---|
| Q1 | ITP active in a WKWebView app with/without http(s) URL types? | not run | Experiment target (next increment) |
| Q2 | Safari fingerprint noise / link tracking protection in WKWebView? | not run | Experiment target |
| Q3 | Does WebRTC honour the per-store proxy? | not run | Experiment target + local SOCKS5 + STUN server |
| Q4 | `includeAllNetworks` during provider crash, replacement, boot? | **blocked** | B1, B2, B4 |
| Q5 | Passkey entitlement for an individual developer? | **blocked** | B1; Apple request form (Account Holder of an organisation) |
| Q6 | Does Mullvad permit third-party account/device API clients? | not run | Needs a written question to Mullvad (you) |
| Q7 | What does a non-persistent WKWebView write to disk? | **run 13 Dec 2026**: no page data on disk (normal quit and `kill -9`); see [ISO-02](experiments/ISO-02.md) | Nameless |
| Q8 | Can a third-party app set Lockdown / `securityRestrictionMode`, and what does it disable? | **answered: yes** ([result](experiments/Q8.md)) | — |
| Q14 | GotaTun library usable from Swift (handshake time, rebinding)? | **answered: yes** ([result](experiments/Q14.md)); live Mullvad tunnel over IPv4 and IPv6 | — |
| Q15 | System Extension activation on clean macOS 27? | dev Mac: pass ([result](experiments/Q15.md)); clean install not run | Clean-install half: B3 |
| Q16 | Do packet-tunnel extensions run in macOS VMs? | **blocked** | B1, B2 |

---

## Q1 — ITP in a third-party WKWebView

**Setup.** Two local HTTPS hosts with trusted test certificates (e.g. `site-a.test`, `tracker-b.test` via `mkcert` and `/etc/hosts`). `site-a` embeds an iframe from `tracker-b`; the iframe sets `document.cookie` and `localStorage` on load and reads them on a second load.
**Steps.** Build the experiment target twice: (1) without `CFBundleURLTypes`; (2) with `http`/`https` URL types. In each, load `site-a` twice in the same non-persistent store, then once in a fresh store.
**Oracle.** Record whether the third-party cookie and `localStorage` value are readable on the second load. Server logs show whether the `Cookie` header reached `tracker-b`.
**Decides.** Whether ISO-04's `block-cookies` rule is a backstop or the only defence. Either way, ISO-04 ships.

## Q2 — Safari's advanced protections in WKWebView

**Steps.** Local page computing canvas, `AudioContext` (relaxed mode only) and `screen.width`/`innerWidth`; reload ×5 and across two stores. Navigate to a URL with `?gclid=…&fbclid=…` and log the server-received URL.
**Oracle.** Canvas/audio hashes differ across reloads → engine noise present. Parameters stripped server-side → link tracking protection active.
**Decides.** CS-07 and CS-08 scope.

## Q3 — WebRTC and the per-store proxy

**Setup.** Local SOCKS5 proxy (e.g. `microsocks`), local STUN server (`coturn`), capture on the physical interface: `sudo tcpdump -i pktap,en0 -k NP udp port 3478`.
**Steps.** Store with `proxyConfigurations = [socks5]`, page creates `RTCPeerConnection` with the STUN server. Run in `.maximizeCompatibility` and `.lockdown`.
**Oracle.** Any STUN packet not via the proxy = WebRTC ignores the proxy. Under Lockdown, `RTCPeerConnection` should be undefined.
**Decides.** Whether WebRTC can ever be allowed (CS-05).

## Q4 — `includeAllNetworks` under fault (blocked)

Run spec §10.6 matrix rows "Provider crash", "Extension upgrade" and "Startup race" against the hello-world packet tunnel with a self-hosted WireGuard relay. Pass: zero non-tunnel packets other than WireGuard UDP to the relay, DHCP and ARP/ND, over 50 iterations each. Capture: `sudo tcpdump -i pktap,<physical> -k NP -w q4.pcap`.

## Q5 — Passkey entitlement (blocked)

Submit Apple's request form for `com.apple.developer.web-browser.public-key-credential` once B1 is resolved; meanwhile test a WebAuthn demo without it in the experiment target and record the error.

## Q6 — Mullvad API permission

Email Mullvad support asking whether a third-party client may call `auth/v1/token` and `accounts/v1/devices`. Until answered, onboarding is "import a Mullvad-generated WireGuard config" only (NET-10).

## Q7 — Disk residue of a non-persistent store

**Steps.**
1. Quit everything; snapshot: `find ~/Library -newer /tmp/q7-start -type f 2>/dev/null > before.txt` after `touch /tmp/q7-start` (and a full hash manifest of `~/Library/Containers/<bundle-id>`, `~/Library/Caches`, `~/Library/WebKit`, `~/Library/HTTPStorages`, `~/Library/Saved Application State`).
2. `sudo eslogger create write rename unlink > q7-events.jsonl` filtered to the experiment app and `com.apple.WebKit.*` processes.
3. Load a local page whose URL, title and body contain a unique token (e.g. `q7tok-<uuid>`), set a cookie, `localStorage`, IndexedDB, and a cached image.
4. Quit normally. Repeat with `kill -9` and with a forced WebContent crash.
5. `grep -rl q7tok-<uuid> ~/Library /private/var/folders 2>/dev/null`; `log show --last 10m | grep q7tok`.
**Oracle.** Zero token hits. Any hit is a finding for ISO-02 with its path.

## Q8 — Lockdown / restriction mode in a third-party app

**Steps.** Probe page reports: `typeof RTCPeerConnection`, WebGL context creation, `typeof WebTransport`, `navigator.serviceWorker`, a WebAssembly instantiate, and a JIT-sensitive micro-benchmark. Load with `securityRestrictionMode` = `.none`, `.maximizeCompatibility`, `.lockdown`. During each, `ps aux | grep com.apple.WebKit.WebContent` to record the process variant.
**Oracle.** Under `.lockdown`: no WebRTC, WebGL, WebTransport or service workers. Under `.maximizeCompatibility`: interpreter-only timing. A separate WebContent process per mode.
**Decides.** ISO-03 default and whether an entitlement is needed.

## Q14 — GotaTun from Swift

**Steps.** `git clone https://github.com/mullvad/gotatun` at a pinned tag; `cargo build --lib --no-default-features --target aarch64-apple-darwin`; write a minimal C header for create/handshake-time/rebind; link into a Swift test executable; record licence (MPL-2.0), build time, binary size, and whether handshake age is observable.
**Decides.** Engine choice (spec §8.10).

## Q15 / Q16 — Activation on clean macOS 27, and in a VM

**Spike:** `App/TunnelLab` + `App/TunnelLabExtension` (throwaway). Hello-world provider that claims only 198.51.100.0/24 and drops it; `includeAllNetworks` off so it cannot cut off the Mac. Build with `xcodebuild -scheme TunnelLab -allowProvisioningUpdates`, copy to `/Applications`, click Activate, approve in System Settings, then Install configuration → Connect → Send test packet → Ask provider (expect `packetsDropped >= 1`).

Hello-world `NEPacketTunnelProvider` System Extension, activated with `OSSystemExtensionRequest.activationRequest` from `/Applications`. Record each approval prompt and `systemextensionsctl list` output. Repeat in a `tart`/UTM macOS 27 guest.
