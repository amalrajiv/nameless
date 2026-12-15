# Decision log

Each entry is short: the decision, why, and what would reverse it. Decisions marked **provisional** must be revisited when the named evidence exists.

## D-001 Follow the spec's baseline architecture unchanged
Swift + SwiftUI shell, `WKWebView`, mandatory Mullvad-compatible WireGuard packet tunnel in a Network Extension System Extension with `includeAllNetworks = true`. Public APIs only. Spec "At a glance" and §17.

## D-002 Minimum macOS 27.0 — **provisional**
The installed SDK (Xcode 27.0, macOS SDK 27.0) declares `securityRestrictionMode` at macOS 26.4, and `globalPrivacyControlEnabled`, `alternateRequest`, `overrideReferrer` and the geolocation permission delegate at macOS 27.0 (answers Q24 for this SDK). The only test Mac runs macOS 27.2.1. Targeting 27.0 avoids writing fallback paths whose behaviour nobody has tested.
Reverse if: you need to support macOS 26.4–26.x and the Q8/Q4/Q7 experiments are repeated there.

## D-003 Swift package for modules, XcodeGen for the app
Security logic lives in a SwiftPM package (`Package.swift`) with one target per spec boundary, so `swift test` runs fast without an app host. The app and (later) the System Extension are Xcode targets generated from `App/project.yml` by XcodeGen, because System Extension embedding and signing need an Xcode project. The generated `.xcodeproj` is not committed.

## D-004 Swift Testing for unit tests
`import Testing` with Swift 6.4. No third-party test dependencies.

## D-005 No third-party dependencies yet
Nothing is pinned because nothing is used. GotaTun (or WireGuardKit) arrives with the Q14 spike and must be pinned to a revision with its licence recorded (APP-07).

## D-006 Fail closed in the absence of a tunnel
There is no tunnel implementation yet, so the production Guardian is wired to `UnavailableTunnelStatusSource`, which always reports `unconfigured`. The app therefore never creates a `WKWebView` or `WKWebsiteDataStore`. No mock "protected" state exists outside test targets (spec §17.2 rule 3).

## D-007 Permission prompts (updated 13 Dec 2026)
Was: prompts resolved to deny because no prompt UI existed. Now a native sheet names the top-level origin, keeps its buttons disabled for 500 ms after showing and after any focus change, allows one prompt at a time, and treats Esc or closing as "Don't Allow". Answers last only for the capsule. Not yet shown live: it needs an https page, which needs the tunnel.

## D-008 Downloads are confirmed one at a time (updated 14 Dec 2026)
Was: every download refused, because no confirmation UI existed. Now a sheet names the file and the site, and the user picks where it goes in the save panel. Nothing is written before that. The file arrives in a private staging folder, must carry macOS's quarantine mark, loses its where-from address, and is checked against its claimed type before it is moved. Software, and files that are not what they claim, need a second decision. Nameless never opens a file. A download that no click started is refused, and one still running is cancelled when the gate closes. If the site hangs up while the question is open, the file is fetched again after the yes, once, and must be the same offer. Checked live with one file ([DOWNLOADS](experiments/DOWNLOADS.md)).

## D-009 Not registered for http/https URL types yet
Registering as a browser may change ITP defaults (Q1) and enables external URL intake (APP-04). The intake validator and queue are built and tested, but `CFBundleURLTypes` is not declared until Q1 has run. A first attempt (15 Dec 2026) got no answer: a macOS dialog about the throwaway test apps came up while the user was away, and until someone answers it those apps cannot use the network. Links sent to Nameless directly already work (D-040).

## D-010 No custom captive-portal path, no pf, no content-filter kill switch
Spec §3.6, §8.7, NET-08. Restated so nobody adds one "temporarily".

## D-011 Offline test harness (DEBUG only)
`App/Harness` builds `NamelessHarness`: the real browser shell with a fake tunnel, serving bundled test pages through `nameless-harness:`. It exists because the product must never load content without a verified tunnel, yet the browser UI and WebKit policy need exercising. Safeguards: `NavigationScope.offlineHarness` refuses http(s)/ws(s) in every frame; a dead per-store SOCKS5 proxy (127.0.0.1:9, no failover); pages reference nothing external; an orange banner and a "Fake tunnel (test)" badge; `scripts/check-no-test-doubles.sh` fails if the Nameless app links the fake. It cannot drop `network.client` because WebKit then refuses to start (docs/experiments/Q8.md finding 1). Known gap: proxy-bypass paths (dns-prefetch, WebAuthn related origins) are not covered by the dead proxy.

## D-012 HTTPS-only applies to web schemes only
`preferredHTTPSNavigationPolicy = .errorOnFailure` is set per navigation for `http`/`https` and `.keepAsRequested` otherwise, because WebKit turns other schemes into `about:blank` under `.errorOnFailure` (Q8 finding 2). Production only lets web schemes, `about:blank`/`about:srcdoc` and in-page `blob:`/`data:` subframes load, so TLS-01 is unchanged.

## D-013 Address bar shows only ASCII hosts
Non-ASCII hosts are shown in punycode; hosts that are not printable ASCII after decoding are shown percent-encoded; userinfo is never shown. Stricter than UI-01's mixed-script rule, until a confusables check exists. A fuzz test found and fixed a percent-encoded bidi override (U+202E) that reached the display.

## D-014 New windows open in the same tab
No `window.open` or `target=_blank` window is ever created (PD-05). A user-clicked `target=_blank` link loads in the current tab through the normal policy. Script-opened windows get `null`.

## D-015 WireGuard engine: GotaTun state machine, Swift owns I/O
GotaTun (spec §8.10 first choice) is used through its `gotatun-noise` crate only: a Rust C-ABI bridge (`Engine/nameless-wg-ffi`) exposes encrypt/decrypt/timers, and the Swift extension owns the UDP socket (`NWConnection`) and `NEPacketFlow`. This keeps GotaTun's own device, tun and socket code out of the extension and avoids the socket-binding issues of spec §8.4. Crypto backend `ring` (no CMake/NASM needed). Answers Q14 (docs/experiments/Q14.md).

## D-016 IPv6 interface prefix clamped to /120
macOS installs no IPv6 routes for a /128 tunnel address. The address is kept; its interface prefix is clamped to /120 and `::/0` plus a route to the tunnel address are added (as wireguard-apple does). Found in the first live test.

## D-017 Imported configurations are held in memory only (superseded by D-021)
Until the extension's own keychain storage is built and verified (NET-07), the configuration, including the private key, lives only in memory and is passed to the extension in the start options. Nothing is written to disk, UserDefaults or the VPN preferences. The import UI reads the user-chosen `.conf` file directly so the key never passes through the clipboard. Cost: re-import after each launch, and no on-demand reconnect.

## D-018 On-demand reconnect off until the key lives in the extension (superseded by D-021)
The spec's NET-01 approach includes on-demand connect. Until NET-07 stores the WireGuard key inside the extension, a system-initiated restart would start without a configuration, fail, and with `includeAllNetworks` leave the whole Mac offline. `ExpectedTunnelConfiguration.onDemandEnabled = false`; the read-back check enforces it. Reverse when NET-07 is done.

## D-019 Leak probe judges exit identity, not connection failure
On macOS 27.2.1 with `includeAllNetworks`, sockets bound to the physical interface are routed into the tunnel and succeed via Mullvad. NET-02 (f) is therefore implemented as `PhysicalInterfaceExitProbe`: an HTTPS request bound to each physical interface must either get no answer or come out at a Mullvad exit. See docs/experiments/NET-01.md. Pass condition superseded by D-022.

## D-020 Bundle ID app.nameless.NamelessBrowser
`app.nameless.Nameless` is registered to another team. The extension ID is always the app ID plus `.TunnelExtension`.

## D-021 The extension keeps the WireGuard configuration in its keychain (NET-07)
The first Connect after an import passes the configuration in the start options; the extension validates it and stores it in the keychain of its own root process (the file-based System keychain, `KeychainConfigurationVault`). A start without a configuration (later Connects, on-demand) uses the stored copy. Once the extension reports `hasStoredConfiguration`, the app drops its in-memory copy of the key and keeps only a key-free summary (`nameless.tunnel.stored-configuration-summary.v1` in UserDefaults: relay address, relay-key fingerprint, DNS servers). On-demand reconnect (`NEOnDemandRuleConnect`, any interface) is enabled only after that confirmation, and turned off before a user Disconnect. Forget deletes the app's summary and asks the extension to delete its copy (only possible while connected).
Limitations: root can read the System keychain item; the key is in the extension's memory while the tunnel runs; the app cannot verify the extension's keychain directly, so it relies on the extension's report.

## D-022 Leak-probe silence is unknown, not a pass
Hardening plan P0-5. The physical-interface probe used to count "no answer" as `blockedAsExpected`, so a captive portal, a dead link, a firewall drop or a bug in the probe all read as "nothing leaked". Now every round runs an unbound control first, and only a Mullvad answer from that control allows a bound probe's silence to be judged at all (a bound probe that answers from a non-Mullvad exit is a leak either way). A routing refusal (`ENETUNREACH`, `EHOSTUNREACH`, `ENETDOWN`) is the strong pass; a timeout, an empty response or an unreadable answer is `unknown`, which keeps the gate closed; every physical interface must be conclusive, not just one. The exit-identity oracle from D-019 is unchanged. Not covered: UDP 443 and UDP 53, because a UDP datagram carries no exit identity and this probe cannot separate captured from leaked (that needs flow observation, P0-2).
Reverse if: the fail-closed self-test shows the gate cannot open on a correctly enforced tunnel, which would mean bound probes are being dropped rather than captured, and the control plus a timeout would then be too strict.

## D-023 Built-in content rules, required on every tab
`ContentShield` compiles three `WKContentRuleList`s at startup: insecure-subresource upgrade (TLS-02), third-party cookie blocking (ISO-04) and local-network blocking (CS-03). No tab is created until all three are ready; a compile failure blocks browsing with a message instead of opening tabs without them. The local-network rules match only `http`, `https`, `ws` and `wss` URLs: applied to every scheme they also blocked the app's own non-network pages (the harness scheme), and navigation policy already handles other schemes. IPv4 patterns are full dotted quads, so public names like `10.example.com` still load.
Limits: rules match the URL, not the resolved address, so a public name that resolves to a private address (DNS rebinding) is not caught here; the tunnel's packet drop of local destinations is the backstop. The new `cleartextHTTPConnections` status field is optional so an app and extension from adjacent versions still decode each other's reports.

## D-024 Nameless-only mode: the tunnel is inside the app (default since 14 December 2026)
**Decided by the owner**, who wants other browsers on the normal connection and accepted the weaker protection after S3 failed. This departs from spec v2.0 (NET-01, NET-04, section 8.2), which requires a system tunnel enforced by macOS. Whole-Mac mode stays available in Settings, unchanged, and is still the stronger choice.
**How it works.** WireGuard (GotaTun) and a userspace TCP/IP stack (smoltcp 0.14.0, 0BSD) run in the app. WebKit's data stores and Nameless's own checks reach them through a SOCKS5 proxy on a random port of 127.0.0.1, with a user name and password made at launch and fallback turned off. Names are resolved inside the tunnel, and private addresses are refused after resolution. With no tunnel, the proxy refuses everything.
**What is lost.** macOS does not stop a request that ignores the proxy. The content filter meant to do that cannot recognise WebKit's connections ([S3](experiments/S3.md)), so this is option D of [the design](design/NAMELESS_ONLY_TUNNEL.md), which that document rejected. macOS's own services (certificate checks by `trustd`) use the normal connection. A compromised WebKit process could connect directly.
**What stands in for it.** The gate opens only when a data store reads back the proxy with no fallback, the handshake is fresh, Mullvad's exit check passes through the proxy, and a request sent with a refused password gets no answer while the same request with the right one does. If a store cannot be confined, no web view is created. Evidence: [S1](experiments/S1.md), [NAMELESS_ONLY](experiments/NAMELESS_ONLY.md).
**Not a separate process.** The design proposed a helper. The tunnel runs in the app process instead: web content runs in WebKit's own processes either way, and a helper would add an IPC surface. Revisit if the app process starts handling untrusted data.
Reverse if: a macOS update makes WebKit bypass the proxy in any of the checks above, or a way to have macOS enforce it appears.

## D-025 The tunnel comes up before the relay answers
Spec §8.4 says not to call `setTunnelNetworkSettings` "until the provider can forward packets". We used to read that as "until the WireGuard handshake completes", so a relay that did not answer within 10 s failed the start, on-demand retried, and the tunnel stayed down. The fail-closed self-test showed that in that state macOS drops ordinary traffic but lets sockets bound to Wi-Fi out directly ([NET-01](experiments/NET-01.md)). Now the provider hands over the routes as soon as it can forward: engine built and relay socket ready. Until the handshake completes, packets stay inside the tunnel (queued or dropped by the engine), and the handshake is retried for as long as the tunnel is up. Only a relay socket that never becomes usable (no network path at all) fails the start.
Consequences: macOS shows "Connected" before the relay has answered, which spec §8.1 already says proves nothing. The Network Guardian keeps the browser gate closed until a handshake is reported, and re-checks every 2 s for up to 30 s after a status change or wake, so the gate does not wait for the 60-second check (`refreshUntilHandshake`). Verified live with a simulated relay outage (self-test run 4): no leak, and it recovered by itself.
Not covered here: a start that cannot succeed at all (see D-026), and a provider that is not running.
Reverse if: macOS or DTS guidance shows that a tunnel which is up but not yet forwarding causes failures on macOS (the known reports are iOS push delivery, spec §8.4).

## D-026 A start that cannot succeed brings the tunnel up blocking everything
When the extension cannot run WireGuard at all (no stored configuration, unreadable keychain item, invalid configuration, keys refused by the engine), it used to fail the start. With no tunnel, macOS drops ordinary traffic but lets sockets bound to Wi-Fi out (NET-01). Now it brings the tunnel up anyway with `blockingNetworkSettings()`: `0.0.0.0/0`, `::/0` and DNS for every domain, on documentation-range addresses (192.0.2.x, a unique-local IPv6 placeholder). It drops every packet and reports `blockingReason` in its status. Settings shows "BLOCKING all traffic: <reason>. Disconnect to get your normal connection back." The browser gate stays closed (no handshake).
The user sees nothing new: a failing start already meant no internet for ordinary traffic. Only the interface-bound leak goes away. Getting out of the blocking state takes a Disconnect (then Connect with a configuration). The blocking tunnel does not retry by itself.
Verified live (self-test run 5): back up 1.3 s after the provider stopped, blocking reported, no leak. Still open: the gap while the provider process itself restarts after a crash (about that 1.3 s; a real crash was not tested).

## D-027 In Nameless-only mode the configuration is in the user's keychain
The app runs the tunnel, so it must be able to read the WireGuard key. The configuration is a generic-password item in the data-protection keychain, limited to Nameless's own access group (`keychain-access-groups`), readable only while the Mac is unlocked, and never synced or moved to another Mac. Unlike whole-Mac mode (D-021), the key is also in the app's memory while the tunnel runs, and root no longer stands between it and the user's account. The extension's copy cannot be read by the app, so the configuration is chosen again once when switching modes. Forget deletes the item.
The same key cannot serve both modes at once, so Nameless-only mode shows a button to turn the whole-Mac VPN off, and switching modes turns it off first.

## D-028 Only the user's own click on a link may ask to open another app
WebKit reports a link clicked by a script as `.linkActivated`, exactly like a real click, so a page could bring up the question about opening another app by itself (PD-05; found 14 Dec 2026). Nothing opened without the user's yes. Nameless now also requires `WKNavigationAction.buttonNumber` to be non-zero. Measured on macOS 27.2: 1 for a mouse click, the Return key and an accessibility press; 0 for every scripted click, including a replayed real event and a script that runs inside the handler of a real click elsewhere on the page.
Consequence: a site whose own button opens an app through a script (some meeting sites) is refused, with a message saying so. Links that name the app's address directly work.
The number comes from the page's process, so a compromised one could forge it; the question is the protection then. If a macOS update changes the number, `ClickTests` fails.

## D-029 Words in the address bar are searched, with DuckDuckGo unless changed
The user chose DuckDuckGo; Brave Search, Startpage, Mojeek and "off" are in Settings. Nothing is sent while typing, only on Return, and through the tunnel like any page (APP-03: still no suggestions). Text that looks like an address but is refused (a local address, a user name or password in it, another scheme) is never sent to the search engine, because it can describe the user's network or hold a password. A single word such as "weather" is searched; starting with `?` always searches. The choice of engine is saved on this Mac. Searches are not.

## D-030 Uploads, message boxes, find and zoom
- **Uploads.** WebKit asks only after a user gesture. The panel names the site (and the page around it, if the button is in another site's frame), says when a whole folder is asked for, and warns that photos can contain where they were taken. The page learns names and contents, not paths. Nameless does not strip photo metadata (spec: P3). The panel's folder memory is cleared afterwards.
- **Message boxes** (`alert`, `confirm`, `prompt`). The site is named above its words. Text is shortened and loses hidden and direction-changing characters. From the second box on, the user can stop them for that site in that tab; reloading does not bring them back. A frame from another site gets "cancel" at once, as in other browsers. When the tunnel closes, the answer is "cancel". WebKit has no public hook for "leave this page?" warnings, so those do not appear.
- **Find** uses WebKit's own search. What is typed is not shown to the page, but a page could notice that its selection changed.
- **Zoom** is per tab and not saved. A page can tell that it is zoomed.

Lockdown mode also removes `FileReader` (checked 15 Dec 2026: present in the other modes). Sites that use it for previews or drag-and-drop uploads say the browser is not supported; a plain "Choose File" button works. Switching strict mode off for the site brings it back (D-037; the earlier failure came from a Lockdown default).

## D-031 Bookmarks are the only thing Nameless saves about sites
The user chose: one encrypted file (AES-256-GCM) in Nameless's container, with the key in the data-protection keychain, readable only while this Mac is unlocked, never synced. The file grows in 4 KB steps, so its size does not show how many bookmarks there are. Nothing is written before the first bookmark. A file that cannot be read (locked keychain, missing key, damage) is never overwritten: adding is refused until the user tries again or starts over. Bookmarks do not survive a move to another Mac, because the key does not. New Session does not delete them. Lists always show the address under the title, since a title can claim to be any site.
An empty tab shows the bookmarks, drawn by Nameless; no page is loaded.
Reopen Closed Tab keeps the last 10 addresses in memory, until New Session or quit. The tab itself is gone: it reopens without cookies or sign-ins.

## D-032 Save as PDF instead of Print
Opening macOS's print panel makes the app look for printers on the local network (`_ipp._tcp`, `_ipps._tcp`, seen 15 Dec 2026). That is traffic outside the tunnel, and macOS then asks to give the app lasting access to the local network, which Nameless exists to keep pages away from. It also started macOS's print service, and macOS keeps a list of print jobs. So Nameless has no print panel and no print entitlement. Save as PDF makes printed pages without any of that; the user prints from Preview.

## D-033 Nothing but the page rules protects this Mac from a page
macOS does not send requests for this Mac's own addresses to a proxy, whatever the proxy configuration says (measured 15 Dec 2026, URLSession and WebKit): 127.0.0.0/8, `localhost`, `::1`, `0.0.0.0`, `::`, 169.254.0.0/16, and this Mac's own IPv4 and IPv6 addresses, public ones included. Other devices on the same network do go to the proxy, which refuses them. The earlier test for this passed only because nothing was listening on the port it tried.
So CS-03 rests on the content rules and the navigation policy there. `ThisMacTests` has a page try 15 spellings of this Mac's address, with up to 9 kinds of request each, directly and through a public site's redirect: nothing arrives with the rules, and 139 requests arrive without them.
The gap was this Mac's own public IPv6 address, which looks like any other. Every address written as IPv6 numbers is now refused. Sites use names. Not covered: a Mac that has a public IPv4 address of its own (rare behind a home router), and a compromised WebKit process, which rules do not bind.

## D-034 Ad and tracker blocking with EasyList and EasyPrivacy
The user chose these two lists and adblock-rust 0.13.7 (MPL-2.0, 46 more pinned packages, conversion only). uBlock's own lists are left out: many of their rules need features WebKit does not have.
- **Licences.** The lists are GPL-3.0 or CC BY-SA 3.0. They are fetched while Nameless runs and never shipped. Settings names the authors and licences.
- **Fetching.** Once a day, only while the tunnel is verified, through it, over HTTPS. No cookies, no cache, no ETag, and a plain User-Agent, so one Nameless looks like another. Redirects only within the same host. The list's website sees the VPN's address and the time.
- **Trust.** The lists are not signed. A list can only block, hide, or take back its own rules; it cannot redirect or rewrite, or touch Nameless's own rules, which are separate lists. Not the right title, far too short, or half the rules gone: thrown away. The rules in use stay until new ones have compiled.
- **Conversion** is in Rust. Two faults of adblock-rust's converter are corrected: a rule for `ads.co` also blocked `ads.com`, and a separator inside a pattern never matched. A panic is caught, which is why the engine now unwinds instead of aborting; a panic elsewhere still ends the process.
- **Left out.** Hiding rules for every site (tens of thousands of selectors on each page, and WebKit has no exceptions for them), so an empty space can remain where an ad was. Also scripts, redirects and CNAME uncloaking, which WebKit does not offer.
- **The switch** turns blocking off for one site and everything below it, until New Session or quit. Nameless's own rules stay on.
- WebKit does not say what it blocked, so no number is shown.

Measured 15 Dec 2026: 120,727 of about 138,000 filters in use, 2.4 s to compile once per update, nothing at launch, 46 MB on disk. Eight real sites load with none of 15 large ad and tracking companies contacted (`LiveListTests`).

## D-035 Floating glass, and a bar that folds away
The user chose the design (mockup 10C, 15 Dec 2026) over nine others, and over reusing Veil's code, which is GPL-3.0 and built around history and profiles. The page fills the window; the sidebar, address bar and tools float over it on dark glass.
- **No page may change how the address reads.** 84% of each panel is its own colour, so text keeps at least 6:1 over a pure white page. With Reduce Transparency or Increase Contrast the panels are solid.
- **Nothing the user reads is covered.** Pages are laid out beside the sidebar and start below the bar (`obscuredContentInsets`). Once the user has scrolled down 40 points and as far as the bar is tall, it folds into the sidebar; 40 points up, reaching the top, or Open Location brings it back, without waiting for the page, which can be too busy to answer (GitHub). The page gets or gives up the room and scrolls by as much in the same frame: it is told beforehand and scrolls when its size changes, so the text does not move. After a key the bar waits until the page has stopped, because moving it cuts the glide short. Notices and the find bar do not fold away with it.
- **UI-01 holds in every state.** Site and VPN status are in the bar, in the sidebar, or, with the sidebar tucked away, in a strip that has its own space.
- **A page cannot move the bar.** Only wheel, key and mouse events that AppKit delivers do. How far the page is scrolled comes from the page's process; a false answer can only fold or unfold the bar while the user scrolls. A page gets no pointer events from over the panels (checked in the offline harness).
- **Switching tabs does not move the bar**, or the tab list would shift under the pointer.
- **Hiding names** turns the names of other tabs and all bookmarks into three equal blanks, in the window and the menus. It is for eyes on the screen: pointing at a row shows its name, and so do VoiceOver and Edit Bookmarks. The on/off choice is stored; nothing else about the window is new on disk.
- Site tiles are letters. Fetching icons would tell a site that it is bookmarked.
- WebKit leaves the space behind the panels grey; `PageWebView` paints the page's own background colour there.

Measured 15 Dec 2026 in the installed app (`NAMELESS_DEBUG_WHEEL`, `DebugInput`): 90 folds on Wikipedia, GitHub, BBC and Apple, every frame recorded, and the text moved by itself in none; folding sometimes costs one frame of 35 to 70 ms. GitHub keeps its scroll position when it swaps pages, so a folder can open with its top out of view; Chromium does the same.

- **Found 15 Dec 2026:** with the sidebar out, the title bar is 66 points tall (the empty toolbar that lines the window's buttons up with the sidebar's first row). Text and icons of ours inside that area below the first row, such as the address once the bar had folded, stopped the first row's buttons taking clicks: Hide Sidebar and Hide did nothing. Measured with clicks sent through the window's normal path; a plain block in the same place did not do it. The sidebar's content now starts below the title bar, measured from the window.

## D-036 A hidden sidebar slides out on hover
The user asked for this, as in Arc and Dia. With the sidebar hidden, pointing at the window's left edge or at the sidebar button brings it out over the page, which does not move; it goes when the pointer leaves it. Its button keeps it open. Whether it is hidden is stored, nothing else.
Unlike Arc and Dia, a thin strip stays at the top, and shows the site and the VPN's state whenever the bar is folded away (UI-01). While the bar is out it says them, so the strip does not repeat them; nor does the sidebar sliding out: without it, a page could draw its own address bar and nothing on screen would contradict it.
A page still sees the pointer at the edge, where it is over the page, and not over the sidebar.

## D-037 Strict mode can be switched off per site; WebRTC never comes back
Measured 15 Dec 2026 (macOS 27.2.1), feature by feature, in each restriction mode:
- **Lockdown removes** WebAssembly, WebGL and WebGPU, WebRTC, WebTransport, service workers, `FileReader`, IndexedDB, the Cache API, WebCodecs, Web Audio, notifications, speech, gamepads, MathML and AVIF images. Web fonts, workers, `fetch` and WebAuthn stay.
- **`.maximizeCompatibility` brings all of them back**, with JavaScript still interpreted only (a test loop ran about 5 times slower than with JIT).
- The mode can change on any main-frame navigation in the same web view, both ways, but **only if the configuration's default is not Lockdown**: with a Lockdown default WebKit silently ignores every weaker mode, also on reload. That was the cause of the D-030 note. The default is now `.maximizeCompatibility` (never unrestricted, never JIT), and every navigation still sets Lockdown unless the user relaxed the site.

**The leak this guards against.** With a site relaxed and the store confined to the private proxy, a page's `RTCPeerConnection` sent STUN over UDP from this Mac's own address straight to the STUN server, past the proxy (seen with `lsof`, to a documentation address). In Nameless-only mode that would hand any site the user's real IP. WebTransport failed instead of going around the proxy. So a document-start script in every frame removes `RTCPeerConnection` and the other `RTC*` interfaces and `WebTransport`, in every mode. 14 ways to get a fresh copy were tried (new, blank, written, sandboxed, `srcdoc`, `data:`, `blob:` and cross-site frames, a worker, a rewritten document): with the script none had WebRTC and no packet left; without it all 14 did and 11 sockets opened. `RelaxedSiteTests` repeats this. Video calls in the browser do not work in any mode.

**The switch** is in the site panel (shield), beside ad and tracker blocking: off for the site and everything below it, until New Session or quit, never saved (ISO-03). The address shows "Relaxed" meanwhile.

**Safari's name.** A web view names itself without Safari's "Version/… Safari/…" ending, which makes it rarer than Safari and makes some sites refuse it (WhatsApp: "works with Safari 15+"). `applicationNameForUserAgent` adds exactly what Safari on this Mac sends (`Version/27.2 Safari/605.1.15`), with the system's version. `customUserAgent` is still not used (CS-08).

**Popular sites, 15 Dec 2026, through the VPN** (no sign-in): Outlook and Excalidraw are blank in strict mode and work relaxed. WhatsApp Web shows its sign-in code once relaxed. Discord, YouTube, Photopea, Notion, Spotify, SoundCloud and Figma's site load in both. Apple Maps (beta) says the browser is not supported in both modes. Google's pages first show a consent page from the Swiss exit.

## D-038 Whose site it is, from the Public Suffix List
UI-01 asks for the registrable domain to be plain in the address bar. Nameless works it out with the Public Suffix List (publicsuffix.org, MPL-2.0), downloaded with the user's agreement on 15 Dec 2026: version 2026-12-13_18-26-49_UTC, 352,550 bytes, 10,600 rules, SHA-256 `be3c5efd9195a1085de3e1520363d0bce8908752a69790d561fd90a7833f78c6`. It is bundled in BrowserCore and updated with Nameless, never fetched while browsing. macOS has a copy only in a private compiled form.
- The private section counts: on `someone.github.io` the owner is `someone.github.io`, so a page there cannot borrow GitHub's name.
- Everywhere a site is named (bar, sidebar card, strip, error page) the part before the owner's is dimmed and the name is shortened from the left. In `paypal.com.secure-login.example` only `secure-login.example` stands out.
- Questions name the owner first: "secure-login.example (paypal.com.secure-login.example) wants to use your camera". Downloads too.
- Names not on the list are treated as ending in their last label, as browsers do. IP addresses and bare suffixes are shown whole.
- Loading the list takes about 50 ms once, started in the background at launch.

## D-039 First-run setup and Settings
The user chose from drawings (setup A, Settings C, 15 Dec 2026).
- **Setup** shows when the in-app tunnel has no configuration, in three screens: what Nameless is; how to get the Mullvad file, with a file button and a drop area; then the six NET-02 checks as they run, read from the Guardian's state (`VPNCheck`), so a tick means that check passed. Start Browsing stays off until the gate opens. A failed check says so instead of spinning.
- What the VPN covers is not asked in setup: Only Nameless is the default and Settings changes it. The whole-Mac mode keeps its steps on the blocked screen, because it needs a system extension approved in System Settings.
- There is no link to mullvad.net: it would open in the default browser, outside the VPN. The step names the site.
- **Settings** has tabs along the top (VPN, Protection, Privacy, About) in the dark look. Protection lists the sites changed for this session, each with a way back, and explains strict mode. Privacy lists what Nameless keeps on the Mac and what it never keeps. About names the main components and their licences, and the lists that are fetched rather than included.

## D-040 Links from other apps wait for the user
Any program on the Mac can make a browser open an address (spec §3, risk 4). So a link from another app becomes a card in the window, with the owner's part of the address set apart (D-038) and the whole address readable, and nothing loads until the user presses Open. Ignore drops it. Only plain web addresses become cards (`URLIntake.parseExternal`): `file:`, `javascript:`, custom schemes, user names in addresses and local-network hosts are refused with a notice. The same address twice is one card, and at most 16 wait. Cards are in memory only and go with New Session or quit.
If the VPN is not verified when the user presses Open, the address waits in the existing queue and opens once it is (APP-04). Links that arrive before the window exists, as when another app starts Nameless, are held by the app delegate until it does.
Checked 15 Dec 2026 with `open -a Nameless <url>` while running and while not running: cards appear, nothing loads before Open, and a `file:` link is refused. Registering for http and https, so Nameless can be the default browser, still waits for Q1 (D-009).

## D-041 Locking and wiping when the user is away
ISO-05, with its defaults.
- **Lock.** When the screen locks, the display sleeps, the screen saver starts or the Mac sleeps, and something is open, an opaque cover goes over the whole window. The pages stay in the window (taking them out left them blank before) but are hidden from accessibility too, so nothing can read them; sound and video pause; questions from pages are dismissed as No; the menus show "Tab 1" instead of titles. Unlock asks macOS for Touch ID or the Mac's password (`LAContext`, `.deviceOwnerAuthentication`); Nameless never sees either. "Wipe and Start Over" needs nothing. A lock without a wipe leaves the pages in memory, as the spec says.
- **Wipe when away.** Away is no keyboard, mouse or trackpad use anywhere on the Mac (`CGEventSource.secondsSinceLastEventType`), so working in another app does not count. 15 minutes by default; 5, 30, 60 or never in Settings. Not while sound or video plays in any tab. Once per absence. It is the New Session wipe, then a note says why. Bookmarks stay.
- **Panic.** ⌥⇧⌘⌫, or Wipe Everything and Hide in the File menu: the same wipe, without a question, then Nameless hides. Only while Nameless is the active app; a shortcut that works from any app was left out.
- **Fixed 15 Dec 2026:** a quick lock and unlock did not lock Nameless. macOS holds other programs' signals back from an app that is not in front until it comes forward, and a short lock does not sleep the display. The screen-locked and screen-saver signals are now asked for with immediate delivery; both locked Nameless while another app was in front.
- Checked 15 Dec 2026 in the installed app: with the user away, a page was wiped by itself within 20 seconds; a lock forced in the debug build covered the page, left only the lock text readable through accessibility, showed "Tab 1" in the menu, and Wipe and Start Over wiped and hid Nameless. Not checked: unlocking (it needs the user), and the real lock and sleep events.

## D-042 Link clean-up, Global Privacy Control, JavaScript per site
CS-07 and part of CS-06.
- **Link clean-up.** Before a top-level request is sent, known tracking tags are removed (`LinkCleaner`): every `utm_*`, ad-click IDs (`fbclid`, `gclid`, `gbraid`, `wbraid`, `dclid`, `msclkid`, `twclid`, `ttclid`, `li_fat_id`, `igshid`, `yclid` and a few more) and mail-platform IDs (Mailchimp, Marketo, HubSpot and others), gathered from Firefox's and Brave's lists. Only tags known to do nothing for the page: removing anything with meaning would break pages. macOS 27's `alternateRequest` changes the request itself, so there is no extra load or redirect. Links from other apps are cleaned before their card shows them. As the spec says, redirects and subresources are not rewritten: a server that re-adds a tag gets it.
- **Global Privacy Control** (`globalPrivacyControlEnabled`): `Sec-GPC: 1` on every request and `navigator.globalPrivacyControl` true. It adds a fingerprint bit stock Safari does not share; the spec accepts that. No Do Not Track header.
- **JavaScript off per site,** for the session, from the site panel; Settings lists such sites with a way back. With it off, neither the page's scripts nor `javascript:` links run.
- **Not built:** blocking other companies' scripts and frames per site. It needs the site names in a compiled rule list, which WebKit keeps on disk, against ISO-02.
- Checked 15 Dec 2026 through the VPN: httpbin.org received `?keep=1` from `?keep=1&utm_source=…&fbclid=…&gclid=…`, with `Sec-Gpc: 1`, no DNT and Safari's name.

## D-043 Full screen, only from the user's click, with the site named
Until now element full screen was off: a full-screen page hides Nameless's own address and VPN state and can draw fake ones (spec §2.6 allows "off or gesture-gated"). The user chose gesture-gated.
- **Only the user's click.** Measured 15 Dec 2026, in Lockdown and relaxed: a page's request on load, later, from a scripted `click()` and from a dispatched click event were all refused; a real click entered. Lockdown does not block full screen.
- **The real site is named as it starts.** A separate window above the full-screen page, which the page cannot cover, shows the site with its owner's part set apart (D-038) and "Press Esc to exit", for 4 seconds. macOS handles Esc, so a page cannot keep it.
- **It ends** when Nameless locks (D-041) and when the VPN drops (suspending a tab closes media presentations).
- Left, as in other browsers: once the banner fades, a page can draw what it likes.
- Checked 15 Dec 2026 on w3schools.com's video: the click entered full screen, the banner named www.w3schools.com, Esc left.
- Seen while testing, strict mode only: WebM video (Wikimedia Commons) reports no compatible source, and opening an `.mp4` file as the page itself fails to load. MP4 inside a page plays. Relaxing the site is the way round.

## D-044 More than one window
`BrowserApp` holds what all windows share: the Network Guardian and capsule registry, content rules and blocking lists, bookmarks, downloads, this session's site switches, search and hiding settings, locking, the idle wipe, and links from other apps. Each window has its own `BrowserModel` with its tabs, address bar, find bar and sidebar state; it passes shared questions through to the app, so views ask their window.
- Every tab in every window still has its own capsule and store (ISO-01); a second window shares nothing with the first except what `BrowserApp` holds, none of it page data.
- **Closing a window destroys its tabs' capsules at once.** Measured 15 Dec 2026: with a page in each of two windows, closing one took the WebKit page processes from 4 to 2 within 2 seconds.
- **New Session and the panic and idle wipes clear every window**; each starts again with one empty tab. Locking covers every window.
- Menus act on the window in front (`FocusedValues.browserWindow`). File → New Window is ⌘N; New Session stays ⇧⌘N.
- A link from another app shows its card only in the window the user was last in, and opens there. If no window is open, one opens for it.
- A window's model does nothing until the window starts, because SwiftUI may create a view's state more than once.

## D-045 Links opened elsewhere, the right-click menu, and where a link leads
Before this, WebKit's own right-click menu was shown as it came, and every request for a new window was refused, so "Open Link in New Window" did nothing and `target=_blank` links replaced the page.
- **New tabs, never page-controlled windows.** After the user's own click, a `target=_blank` link, a `window.open` from a button, ⌘-click and middle-click open a new Nameless tab beside the current one (⌘-click and middle-click behind it, ⇧⌘-click in front). The page gets `null` from `window.open`: no handle on the new tab, which loads through the normal policy in its own capsule. A script alone opens nothing (WebKit asks only on a user gesture, as `javaScriptCanOpenWindowsAutomatically` is false). `mailto:` and other apps' links keep the usual question in the same tab.
- **The menu.** Added: Open Link in New Tab and in New Window, Open Image in New Tab, Search with the user's engine. Replaced: Download Linked File and Download Image, which WebKit runs outside the download checks (PD-02 to PD-04); Nameless's own versions go through them and ask before saving. Removed, because they leave Nameless or the VPN: Search with Google (macOS hands the words to the default browser), Look Up and Translate (may ask Apple's servers), Share. WebKit's item names were recorded from its real menus on 15 Dec 2026.
- **Where a link leads.** Pointing at a link shows its address in the bottom-left corner, the owner's part set apart (D-038). Read from the page in Nameless's own script world, at most ten times a second.
- **Tabs and history.** The sidebar's tab menu adds Reload, Duplicate Tab, Open in New Window and Copy Address. Right-clicking Back or Forward lists that tab's earlier or later pages, kept by WebKit in memory with the tab.
- Tests run offline in a real web view: clicks, ⌘-clicks, new-tab links, scripts that try, and the menu code given WebKit's item names. Opening a real menu in a test process ends the test run, so menus are not opened there. WebKit cannot download from the offline test address, so the save question for menu downloads rests on the shared download code and its tests.
- Not yet checked in the app by eye (15 Dec 2026): the edited menu, the link address label, a real middle click, and the back and forward lists.

