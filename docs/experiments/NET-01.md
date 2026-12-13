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

## Fail-closed self-test (pending)

Nameless → Settings… (⌘,) → choose the `.conf` → **Run** (Debug build). It checks, in order: connected (exit must be Mullvad, nothing leaves directly); simulated extension failure (nothing may reach the internet at all); user Disconnect (same); reconnect. If reconnecting fails twice it removes the VPN configuration, which restores the normal connection.

## Not yet done

- The 50-iteration physical-interface packet captures (needs `sudo tcpdump`), provider `kill -9`, reboot/boot-window and extension-replacement tests (spec §10.6).
- Key storage in the extension (NET-07), which on-demand reconnect depends on.
- Certificate pinning for the Mullvad check endpoint.
