# ISO-02 / Q7: what does a Nameless session leave on disk? (13 December 2026)

macOS 27.2.1, Debug build, extension 0.1.5, tunnel verified. Three sessions, each opening real pages through the tunnel whose URLs carry a unique marker (`nlss` + 10 hex characters):
- `https://httpbin.org/cookies/set?nlss_<marker>=1` (server sets a cookie named after the marker);
- `https://httpbin.org/cache/3600?nlss=<marker>` (cacheable response containing the marker);
- `https://en.wikipedia.org/wiki/Special:Search?search=<marker>`;
- `https://github.com/<marker>`;
- `https://www.bbc.com/news` (cookies, storage, media).

Sessions: 5 tabs then normal quit; 3 tabs then normal quit (after the fix below); 4 tabs for 90 s then `kill -9`.

**Result: no page data on disk.** The marker and the visited hosts were found nowhere that Nameless or its WebKit processes write, during or after a session, after a normal quit or a `kill -9`. Two smaller traces were found; one is fixed and one is documented below.

## Method

- **Inside the app's sandbox container**, which macOS lets only Nameless read: Settings → *Disk-trace audit* (DEBUG builds, `App/Nameless/DiskTraceAudit.swift`).
  - It walks the container and reports every file containing the marker (as UTF-8 or UTF-16), files changed recently and folder sizes.
  - It also reports the stored preference keys (names only), what AppKit's saved state describes, and whether a previous run left saved state that launch removed.
- **Everywhere else this user can read:** `scripts/disk-trace-audit.sh`.
  - It covers Nameless's and its WebKit processes' per-user cache and temp folders, and every file under `~/Library` changed since the session started. It skips the protected containers and the assistant's own app data, which records the commands it runs.
  - It also searches the unified log for the marker and the hosts.
- **Opening the pages:** `NAMELESS_DEBUG_OPEN` (DEBUG only) queues addresses through the normal address checks, because the audit cannot type into the app.

## Results

| Where | During a session | After normal quit | After `kill -9` |
|---|---|---|---|
| App container: files with the marker | 0 | 0 | 0 |
| App container: files | 5 (24 KB): app preferences, extension share-menu preferences, the 3 compiled content-rule lists | same, plus saved state while running (see below) | same; saved state left by the crash, removed at the next launch |
| WebKit folders under `/var/folders` for Nameless | Metal shader caches only (GPU process, 20–168 KB); Networking and WebContent folders empty | same | same |
| `~/Library`, files changed since the start | none belonging to Nameless or WebKit | none | none |
| Unified log: marker or visited hosts in clear text | — | 0 lines | 0 lines |

Host names did match under `~/Library` in one place: the cookie and storage files of **another browser on this Mac (Dia)**, from its own use. They are unrelated to Nameless and were not opened.

## Findings

1. **Saved application state (residual, documented).** While Nameless runs, AppKit keeps `tmp/app.nameless.NamelessBrowser.savedState/` in the container.
   - **What's in it:** `windows.plist` describes a single app-level record (`NSIsGlobal`: Dock menu, appearance, system version), with no windows and no titles. `data.data` is encrypted, so the marker search cannot see inside it.
   - **Fix tried:** the AppDelegate's "don't save" methods had names AppKit never calls when secure restorable state is on. The real `application(_:shouldSaveSecureApplicationState:)` and `…shouldRestoreSecureApplicationState:` are now implemented. Neither that nor storing `ApplePersistenceIgnoreState` (reverted) stopped the record.
   - **Lifetime:** Nameless deletes it at quit and at launch. Three relaunches after normal quits found nothing left; after `kill -9` it remained until the next launch.
2. **Open-panel memory (fixed).** Choosing the WireGuard `.conf` file made AppKit store `NSOSPLastRootDirectory` (a bookmark to the folder the file came from) and the panel size in Nameless's preferences. Nameless now clears these keys at launch and quit (`AppDelegate.clearOpenPanelMemory`); confirmed gone.
3. **Preferences that remain by design:** the Settings window frame, and `nameless.tunnel.stored-configuration-summary.v1` (relay address, relay-key fingerprint, DNS; no key, D-021).
4. **macOS records that the app was used, not what it browsed:** app-usage prediction (`DuetExpertCenter`, `ContextStoreAgent`) and Spaces preferences changed during sessions. None contained the marker or the hosts.

## Not covered

- Root-only locations (`/private/var/db`, `/Library/Logs`, the extension's root defaults), per-write tracing (`eslogger` needs `sudo`), and stores macOS protects from this shell (Biome, Knowledge). The resolver's in-memory cache, swap and hibernation files.
- A WebContent-only crash, and pages that use IndexedDB or a service worker on purpose (the sites used may or may not have).
- Anything inside encrypted files (`data.data`).
