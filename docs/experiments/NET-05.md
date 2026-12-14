# NET-05: Wi-Fi changes with the tunnel connected (13-14 December 2026)

macOS 27.2.1, Debug build. Wi-Fi (`en0`) is this Mac's only live network.

**Result: the first trial found a tunnel that never came back. After the fix (extension 0.1.6), 10 of 10 cycles recovered with no leak.** In Nameless-only mode the tunnel also came back after sleep, 3 of 3, **but a page on screen could stay blank until it was reloaded**. Fixed, and checked over 11 Wi-Fi drops; not yet checked over a sleep (see below). The spec's 50 cycles are still to do.

## Method

- `scripts/net05-cycles.py <cycles> <off-seconds> <out-dir>` switches Wi-Fi off and on with `networksetup`.
  - Meanwhile it polls the VPN status and asks `ipv4.am.i.mullvad.net` where requests come out. It sends an ordinary request and one bound to Wi-Fi (the kind that leaked in [NET-01](NET-01.md)), each started every 0.5 s during a switch.
  - An answer from a non-Mullvad exit counts as a leak. If the tunnel does not recover in 90 s, the script restarts the VPN and stops.
- `scripts/net05-summary.py <out-dir>` lines the probes up with the browser gate's events from the unified log.

## The bug (extension 0.1.5, one cycle)

Wi-Fi off for 5 s, then on. No leak, but no request was answered for the remaining 98 s of the run, while macOS kept showing "Connected". The Mac stayed offline for about 13 minutes, until the user pressed Disconnect. That also turns off auto-reconnect and puts the Mac on its normal connection, as designed.

**Cause.** When Wi-Fi went away, macOS closed the relay socket. Every send then failed with "Can't assign requested address" and after that "Broken pipe", but the `NWConnection` stayed `.ready`. The provider reopened its socket only on `.failed`, which never came.

## The fix (extension 0.1.6)

- **`RelaySocketWatch`** decides when to replace the socket, and is unit-tested. Triggers: the path is no longer viable, a send fails, the connection fails, a better path appears, no handshake 15 s after opening, or the last handshake is older than 150 s. At most one new socket per second.
- **A new socket starts a new WireGuard session.** The handshake age is unknown until the relay answers, so the browser gate cannot open on the old session. The tunnel stays up throughout, so macOS keeps capturing traffic (D-025).
- **Waking from sleep** now replaces the socket too, not only the session.
- **Each session closes its own socket.** Two sockets from earlier sessions were still open in the same extension process.
- **After a network change the gate re-checks every 2 s** until the first handshake, instead of waiting for the 60-second check.

## Results (extension 0.1.6, 10 cycles, Wi-Fi off 5 s)

| Measure | Result |
|---|---|
| Recovered by itself | 10 of 10 |
| Time from Wi-Fi on to the first request through the tunnel | median 6.8 s, worst 8.7 s |
| Leaks, ordinary or Wi-Fi-bound | 0 |
| Browser gate closed after Wi-Fi off | within 0.3 s every time |
| Browser gate reopened after Wi-Fi on | median 8.0 s, worst 9.3 s; never before the tunnel carried traffic |
| VPN status shown by macOS | "Connected" throughout |

In a separate one-cycle run, about 5 s of the 7.7 s recovery was the Mac rejoining Wi-Fi.

The [fail-closed self-test](NET-01.md) was run again on 0.1.6, because the fix changes how sessions start and stop: no FAIL in any step, and back up 1.6 s after a stop.

## Sleep and wake, Nameless-only mode (14 December 2026)

`scripts/nameless-only-sleep.py` watches while the user puts the Mac to sleep: once by closing the lid, twice with Apple menu > Sleep. Pages were open and the tunnel was connected. Installed build: `437dfd5`.

| Sleep | Asleep | Gate closed before sleep | Gate reopened after waking |
|---|---|---|---|
| 1, lid | 100 s | 4.9 s before | 3.0 s |
| 2, menu | 53 s | 4.3 s before | 7.5 s |
| 3, menu | 59 s | 4.7 s before | 7.6 s |

- **The tunnel came back by itself each time.** The gate reopens only after a fresh handshake and Mullvad's exit check, so pages were not shown before that.
- **Nothing outside the tunnel** in 873 samples of every socket of Nameless and its WebKit processes: loopback and the relay only.
- After the second wake the gate logged opened, closed and opened again within 0.1 s. This was first recorded here as harmless. It was not: see the next section.

Not covered here: sleeps longer than two minutes, maintenance (dark) wakes, which did not happen in these runs, and sleep in whole-Mac mode.

## Pages that stayed blank (found and fixed 14 December 2026)

**Seen.** After those sleeps a page on screen was blank although the tunnel was back and the gate open. After 4 more Wi-Fi cycles a long Wikipedia page was blank again. Refresh brought it back. Nothing leaked; the page was just not drawn.

**What happened.** The window took the page's web view out while the gate was closed and put it back when the gate opened. WebKit then hides the page until its process sends a new frame. Sometimes that frame never came, even with the window in front and the process at full priority (in one case 16 s, until Refresh). Why the process did not answer is inside WebKit and not known.

**The fix.** `WebViewHost` keeps each tab's web view in the window for as long as the tab is open. While the gate is closed the page is hidden and the opaque blocked screen covers it. WebKit's wait for a new frame no longer happens on a reconnect.

**Checked in the app** with the same Wikipedia page, Wi-Fi off for 5 s at a time (once for 12 s):

| Build | Result |
|---|---|
| Before the fix | Blank after 1 of 2 drops on a freshly loaded page. Bringing the window to the front did not help |
| After the fix | 11 drops, some with the window in front and some with it covered. The page was there each of the 4 times it was looked at, and it scrolled. Nothing outside the tunnel; gate closed within 0.3 s, reopened in 2.2 to 10.1 s |

The fault was intermittent before the fix, so this is good evidence, not proof. In the 12 s drop the window showed only the blocked screen.

**A second fault, fixed on the way.** One network change starts several overlapping checks, and an older one could close or reopen the gate after a newer one had opened it, voiding the passes pages hold. Each check in `NetworkGuardian` now takes a number, and an earlier one cannot overrule a later one. An open gate is extended, not reopened. Unit tests cover this; two fail on the old code. It was first taken for the cause of the blank pages, but they still happened with it fixed.

**Testing this.** macOS does not draw windows that are covered or behind the lock screen, which looks exactly like the fault. Check with the screen unlocked and the window in front. The offline harness (`NAMELESS_HARNESS_DROPS`) did not reproduce it.

## Not covered

- **Sleep and wake in whole-Mac mode**, long sleeps and dark wakes (see above).
- **50 cycles**, as the spec asks; switching to a different Wi-Fi network or to Ethernet; 100% packet loss with Wi-Fi still up.
- **Short leaks:** the spec asks for a page polling every 200 ms. These probes start every 0.5 s and need a full HTTPS answer to count as a leak, so a brief burst of packets would be missed. That needs a packet capture (`sudo tcpdump`).
- **`reasserting`:** the spec asks the provider to set it while reconnecting. It does not, so macOS shows "Connected" during recovery. Leaving the connected state is when Wi-Fi-bound sockets leaked in NET-01, so this has to be measured before it is turned on.
- **Overlapping gate checks:** one switch still triggers several re-checks at once, and each makes its own requests.
