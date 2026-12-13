# NET-01 / NET-02: fail-closed tunnel in Nameless

**Status:** strict tunnel built and verified connected; fail-closed self-test pending (run by the user from Nameless → Settings, Debug build). 13 December 2026, macOS 27.2.1 (26B131), Apple Silicon.

## What runs

- `app.nameless.NamelessBrowser.TunnelExtension` System Extension inside `Nameless.app` (`/Applications`), subclassing `TunnelProviderKit.WireGuardTunnelProvider` (GotaTun 0.11.0 via the Rust bridge).
- VPN configuration written by `TunnelManager` and read back before every connect. Stored values (from `/Library/Preferences/com.apple.networkextension.plist`):
  `IncludeAllNetworks = true`, `ExcludeLocalNetworks = false`, `ExcludeAPNs = false`, `ExcludeCellularServices = false`, `ExcludeDeviceCommunication = false`, `EnforceRoutes = false`.
- On-demand is **off** (D-018): the key is not yet stored inside the extension, so a system-initiated restart would start without a configuration and leave the Mac offline.
- The Network Guardian uses real evidence for all six NET-02 checks.

## Results

| Check | Result |
|---|---|
| Extension activation (new bundle ID) | Needed user approval once; then `[activated enabled]` |
| VPN configuration approval | Needed user approval once |
| Connect | Connected; handshake before routes (spec §8.4) |
| Exit (IPv4) | Mullvad (`ch-zrh-wg-001`) |
| Request bound to `en0` (Wi-Fi) | **Exits through Mullvad** — macOS routes it into the tunnel |
| Network Guardian | **Gate opened** ("Tunnel verified") after the probe fix below |

## Findings

1. **With `includeAllNetworks`, sockets bound to the physical interface are pulled into the tunnel, not dropped.** `curl --interface en0 https://am.i.mullvad.net/connected` answered "You are connected to Mullvad". The spec's NET-02 (f) oracle ("a connection bound to the physical interface must fail") does not hold on macOS 27.2.1; the first probe treated "it connected" as a leak, reported a false positive and kept the gate closed on a correctly enforced tunnel. The probe now judges **exit identity** (`PhysicalInterfaceExitProbe`): a Mullvad exit = pass; any other exit = leak; a routing refusal = pass; no answer, a timeout or an unreadable answer (e.g. a captive portal) = unknown, which keeps the gate closed. Since D-022 the probe also requires an unbound control request to come out at a Mullvad exit before any bound probe's silence is judged.
2. **Startup race:** the Guardian's first check ran before the app loaded its VPN configuration and saw "not configured" until the next 60-second check. Fixed by re-verifying as soon as the configuration loads.
3. **Discarded verifications waited a minute:** an invalidation during collection discarded the evidence correctly but nothing re-ran until the periodic check. The Guardian now re-collects immediately, at most three times; a tunnel that never settles keeps the gate closed (`endlessInvalidationsKeepTheGateClosed`).
4. **`app.nameless.Nameless` is registered by another developer**; the app is `app.nameless.NamelessBrowser` and derives the extension ID from it.
5. Restarting the Nameless app does not interrupt the tunnel: the extension keeps running with its in-memory configuration.

## NET-07 key custody (13 December 2026, extension 0.1.1)

| Check | Result |
|---|---|
| Extension upgrade 0.1.0 → 0.1.1 | Activated without a new approval; old version waits to uninstall at reboot |
| Keychain item | `svce = app.nameless.tunnel.wireguard-configuration`, `acct = active` in **/Library/Keychains/System.keychain**; absent from the login keychain |
| Auto-reconnect | `OnDemandEnabled = true` on Nameless's VPN after the extension confirmed the stored configuration |
| Exit after reconnect | IPv4 and IPv6 via Mullvad `ch-zrh-wg-001`; Nameless shows "Tunnel verified" |
| Plain-text key on disk | **0 copies** outside the downloaded .conf: `/Library/Preferences` (incl. the VPN configuration plist), `/Library/Keychains`, `/Library/Logs`, `/Library/Application Support`, `~/Library/{Preferences,Logs,Caches,Application Support,Keychains,Saved Application State}`, both app bundles, the repo, `/private/var/log`; 0 mentions in the unified log for the last 2 hours (`scripts/scan-for-key.sh` method, key never printed) |
| App container | Not readable from Terminal ("Operation not permitted", macOS app-container protection); the app's stored summary is covered by `TunnelManagerCustodyTests` (no key in any `nameless.*` default) |

Not verified: that another same-user process cannot read the System keychain item (reading it would raise an admin prompt; not attempted), and a full scan of all of `~/Library` (stopped; too slow).

## Fail-closed self-test (13 December 2026, Debug build, P0-5 probe)

Run from Nameless → Settings… (⌘,) → **Run**. Steps: connected; simulated outage; user Disconnect; back on the tunnel. If reconnecting fails twice it removes the VPN configuration, which restores the normal connection.

**Run 1 (extension 0.1.2):** the failure step did not observe the outage. On-demand restarted the tunnel before the exit check ran, which then answered from Mullvad. The self-test counted that as a pass; it now reports it as UNKNOWN.

**Fix (extension 0.1.3):** in Debug builds a simulated failure also makes the extension refuse every start for `ProviderRequest.simulatedOutageSeconds` (30 s), as if the relay were unreachable, so on-demand cannot hide the outage (`SimulatedOutageClock`, `SimulatedOutageClockTests`). The checks run straight away, and the self-test reports whether the tunnel stayed down throughout.

**Runs 2 and 3 (extension 0.1.3), identical results:**

| Step | Result |
|---|---|
| 1. Connected | PASS exit is Mullvad; PASS nothing left over the physical interface directly |
| 2. Simulated outage (VPN status "disconnecting" before and after the checks) | PASS the ordinary (unbound) exit check had no route; **FAIL a request bound to the physical interface reached the internet outside Mullvad** |
| 3. User Disconnect | Normal internet; the physical interface reaches the internet directly. Expected: macOS stops enforcing when the user disconnects on purpose |
| 4. Back on the tunnel | PASS on both checks; reconnected on attempt 1 each time |

**Run 4 (extension 0.1.4, after the fix in D-025), 13 December 2026:**

| Step | Result |
|---|---|
| 1. Connected | PASS exit is Mullvad; PASS nothing left over the physical interface directly |
| 2. Relay unreachable (provider restarts; every datagram to the relay dropped for 30 s) | Tunnel came back up with no handshake. PASS no route to the internet. Physical-interface probe: no leak (the bound request got no answer; the round is "inconclusive" because the control cannot pass while nothing gets through). Recovered by itself once the relay was reachable |
| 3. Provider down (provider refuses to start for 30 s) | PASS no route for ordinary traffic; **FAIL a request bound to Wi-Fi exited outside Mullvad**. Same as runs 2 and 3 |
| 4. User Disconnect | Normal internet, as expected |
| 5. Back on the tunnel | PASS on both checks |

So the leak is closed whenever the provider is running, including when the relay is unreachable, which is the common real outage (relay down, network change, wake, captive portal). It remains while the provider process is not running: a crash until on-demand restarts it (expected to be about a second, not measured), or a start that fails for good (no stored configuration, unreadable keychain item, invalid configuration).

**Run 5 (extension 0.1.5, after D-026), 13 December 2026: no FAIL in any step.**

| Step | Result |
|---|---|
| 1. Connected | PASS on both checks |
| 2. Relay unreachable | Up with no handshake; PASS no route; no leak; recovered by itself |
| 3. Start failure (every start for 30 s takes the fatal-start path) | Back up **1.3 s** after stopping, in the blocking state, which reported its reason. PASS no route; physical-interface probe: no leak |
| 4. User Disconnect | Normal internet, as expected |
| 5. Back on the tunnel | PASS on both checks; the browser shows "Tunnel verified" |

What remains open: the moment between a provider stopping and macOS restarting it. Here it was about 1.3 s, measured as the time from the stop to "connected" again. A real crash was not tested (the extension runs as root; killing it needs `sudo`). During that gap, interface-bound sockets can still get out.

**Finding: fail-open for interface-bound sockets while the provider cannot start.** With `includeAllNetworks` and the tunnel down, macOS drops ordinary traffic but lets a socket bound to the physical interface (`requiredInterface` = Wi-Fi) reach the internet directly. While connected, the same socket is pulled into the tunnel (finding 1). Nameless's own pages are not affected in this state: WebKit's sockets are not interface-bound and the Network Guardian keeps the gate closed while the tunnel is down. Other apps on this Mac, and any system service that binds to an interface, can leak during an outage. So NET-01's "whole Mac fails closed" does not hold for that traffic. **Fixed for a running provider by D-025 (run 4) and for failed starts by D-026 (run 5). Open only for the gap while the provider process restarts (about 1.3 s measured).**

## Not yet done

- The 50-iteration physical-interface packet captures (needs `sudo tcpdump`), provider `kill -9`, reboot/boot-window and extension-replacement tests (spec §10.6).
- Certificate pinning for the Mullvad check endpoint.
