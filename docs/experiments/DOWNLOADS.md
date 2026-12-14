# Downloads on a real site (PD-02, PD-03), 14 December 2026

macOS 27.2.1, Debug build, Nameless-only mode. File: the PDF that Wikipedia makes of an article (403 kB, sent as an attachment).

## The question

The sheet showed the cleaned name, the site, the type and the size. Nothing had been written when it appeared. The save panel opens on the Downloads folder.

## Two faults that lost the file

The first two times the user pressed Save, chose Downloads, and got no file and no message.

1. **Our TCP stack cut every quiet connection after 30 s.** While the question is up WebKit reads nothing, so the connection is quiet. smoltcp counts its timeout from the last packet received, also when nothing is owed. A paused video or an idle connection could be cut the same way. Now a quiet peer is asked every 10 s whether it is still there (TCP keep-alive), and only silence for 30 s ends the connection. Test: `quiet_connections_stay_open`, which fails without the fix.
2. **WebKit gives up after 60 s** when the question is still up, and the user's later yes was dropped without a word. Nothing may be written before the yes, so the file is now fetched again after it, once. The second answer must come from the same host with the same name and type, or nothing is saved. Form posts and files made by the page cannot be fetched again; the user is told to click the link again. Test: `aLateYesStillSavesTheFile`.

A download that fails after the user said yes now opens the downloads list and says why.

## The saved file

Saved by the user with the fixed build, with the question left open on purpose for over a minute. WebKit gave up at 62 s, the user said yes 13 s later, and the file was fetched again and saved 2 s after that.

| Check | Result |
|---|---|
| File | complete: 403,344 bytes as announced, 5-page PDF |
| `com.apple.quarantine` | present: `0083;<time>;Nameless;` with no event identifier |
| `com.apple.metadata:kMDItemWhereFroms`, Spotlight's "where from" | absent |
| macOS's quarantine database (`QuarantineEventsV2`) | no new entry (1869 rows before and after) and none from Nameless |
| The address or file name elsewhere (`scripts/disk-trace-audit.sh`) | no hits: 116 changed files under `~/Library`, the per-user cache and temp folders, and the unified log |
| Downloads list in Nameless | "Saved. macOS checks it the first time you open it." |

The quarantine mark names Nameless and the time, so the file shows which browser saved it and when, but not from where.

## Not covered

- Nameless's own container: macOS does not let other programs read it, so it was not searched. The offline tests check that the holding folder is empty afterwards.
- A file that can run software, EICAR, the AMTSO drive-by page, and a tunnel drop during a real download (tested offline only).
- A link clicked on a page: this address was opened as if typed. Offline tests cover clicks.
- Opening the file, and whether macOS lists it under Recents (the save panel may).
