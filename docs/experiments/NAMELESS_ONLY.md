# Nameless-only mode: what was measured (14 December 2026)

macOS 27.2.1, Debug build, relay `ch-zrh-wg-001`. Design: [NAMELESS_ONLY_TUNNEL.md](../design/NAMELESS_ONLY_TUNNEL.md); decisions D-024 and D-027.

**Result: in everything measured, Nameless used only its own tunnel, and other apps used the normal connection.** macOS does not enforce this ([S3](S3.md)), so these are measurements, not a guarantee.

## Offline, against a simulated relay (`Tests/AppTunnelTests`)

A WireGuard relay, DNS server and web server inside the test process; their names and addresses answer nowhere else.

| Check | Result |
|---|---|
| Page parts, and an 8 MB download and 2 MB upload compared byte for byte | through the tunnel, intact (8 MB in 0.18 s) |
| 60 requests at once | all finish, no connection left over |
| Names | asked only at the in-tunnel resolver |
| Tunnel stopped | every request refused, for an invented site and for a real public one |
| Proxy refuses the login | the request fails; no direct fallback |
| `192.168.1.1`, the resolver itself, single-label and `.local` names, a public name that resolves to `192.168.1.1` (DNS rebinding) | refused at once. (`127.0.0.1` was listed here too. Wrong: it never reached the proxy, and nothing was listening. See D-033) |
| Wrong or missing password, UDP or BIND requests, random bytes | refused |
| Proxy reachable from this Mac's other addresses | no, only 127.0.0.1 |

**DNS hints (the gap S1 left open), `scripts/webkit-dns-check.sh`:** a page with `dns-prefetch`, `preconnect`, `prefetch`, a link, an image, `fetch` and a WebSocket. Lookups WebKit made at this Mac's own resolver: **0 with the proxy, 6 without it** (the control).

## Live

| Check | Result |
|---|---|
| Exit check at the same moment | Nameless: verified Mullvad exit. Another app (`curl`): not Mullvad |
| Mullvad's own check page, opened in Nameless | Using Mullvad VPN, no DNS leaks, no WebRTC leaks |
| Five sites for 45 s (Mullvad, Wikipedia, BBC News, GitHub, cloudflare-quic.com), `scripts/nameless-only-watch.py` | 204 samples of every socket of Nameless and its 10 processes: loopback and the relay only. 0 lookups at this Mac's resolver |
| QUIC | not used: Cloudflare's test page reports HTTP/2 |
| macOS's certificate service (`trustd`) during that session | no connection or lookup seen in its log |
| Wi-Fi off and on, 3 times, `scripts/nameless-only-wifi.py` | gate closed after 0.2 s each time, reopened after 8.0, 9.7 and 13.9 s; nothing outside the tunnel |
| Relaunch | reconnects by itself from the keychain |
| Disconnect | pages blocked, 0 connections from Nameless in 12 s, other apps unaffected |

## Found and fixed on the way

- **The page did not follow the selected tab (UI-01, older than this mode).** Selecting a tab changed the address bar but left the first tab's page on screen, so one site's page appeared under another site's address. `WebViewHost` kept the first web view it was given. It now swaps the page with the tab; checked live.
- **Quiet connections were cut after 30 s** (a paused video, a waiting download). Fixed with TCP keep-alive: [DOWNLOADS](DOWNLOADS.md).
- **This Mac's own addresses never go to the proxy.** macOS connects to them directly. The page rules keep pages away from them, not the tunnel ([D-033](../DECISIONS.md)).
- **Keychain.** The data-protection keychain refused Nameless (-34018) until the app had a `keychain-access-groups` entitlement.
- **Proxy read-back.** macOS always reads `ProxyConfiguration.excludedDomains` back as empty, even after it is set. The gate therefore checks one proxy, no fallback and no domain limits, and cannot check for exceptions. Nameless never sets any.

## Not covered

- **Very short connections:** sockets were sampled about five times a second. A packet capture (`sudo tcpdump`) would settle it.
- **`trustd` over time:** one session without a fetch does not mean it never fetches. When it does, it uses the normal connection and can name a certificate or its issuer.
- **Long sleeps** (the tunnel came back after three short ones, but a page could stay blank, since fixed: [NET-05](NET-05.md)); other networks; more than 3 cycles.
- **Switching modes** with the button in Settings. The whole-Mac mode itself was not rerun after this change.
- **Downloads:** a WebKit test shows they use the tunnel; one file saved from a real site ([DOWNLOADS](DOWNLOADS.md)).
- **Service workers, push:** unavailable today.
- **A compromised WebKit process** could open its own connection. In whole-Mac mode that would still go through the tunnel; here it would not.
