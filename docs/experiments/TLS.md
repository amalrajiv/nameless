# TLS-01 / TLS-03 on live sites (13 December 2026)

`Tests/BrowserCoreTests/LiveTLSTests.swift`, run with `NAMELESS_LIVE_TLS=1`. Each address is loaded through the real `BrowserTabController`: navigation policy, HTTPS-only re-asserted per navigation, `TrustDecision` for every challenge, and failure classification. It uses the production WebKit configuration (Lockdown). The gate is opened by a fake tunnel; the traffic went through the Mullvad tunnel. macOS 27.2.1.

**Result: pass.** Every broken-TLS site hard-failed with nothing committed, and every working site loaded. An `http://` address without working HTTPS ended on the "does not offer HTTPS" page after one fix.

| Address (badssl.com) | Result |
|---|---|
| `expired`, `wrong.host`, `self-signed`, `untrusted-root` | insecure connection, nothing committed |
| `tls-v1-0` (port 1010), `tls-v1-1` (1011) | insecure connection (deprecated TLS refused) |
| `rc4`, `rc4-md5`, `3des`, `null` | insecure connection |
| `dh480`, `dh512`, `dh1024` | insecure connection |
| `http://http.badssl.com/` (its HTTPS redirects back to HTTP) | never loaded in the clear. **Before the fix:** generic error (WebKit 304). **After:** "does not offer HTTPS" |
| Controls: `badssl.com`, `sha256`, `tls-v1-2` (1012), `http://example.com/` | loaded; the `http://` address was upgraded to `https://` |

Measured, not asserted (macOS's trust policy, which `TrustDecision` defers to):

| Address | Result |
|---|---|
| `revoked` | refused (it is also expired, so this does not prove that revocation is checked) |
| `sha1-intermediate` | refused |
| `no-sct` | refused |
| `incomplete-chain` | **loads**. The server omits an intermediate certificate; macOS fetches it from the address in the certificate (AIA) and the chain then validates. Safari behaves the same. This is a server misconfiguration, not a forged certificate. The fetch itself is an extra request made by `trustd`, which the whole-Mac tunnel carries. |

## Fix

**HTTPS-only error message.** WebKit asks the navigation policy again for its own HTTPS-upgraded copy of an `http://` address. `BrowserTabController` treated that as a new HTTPS request and forgot that the user typed `http://`. When the upgrade then failed, the user saw a generic error. `requestedHTTP(after:wasHTTP:next:)` now keeps the flag when the next URL is the same address with only the scheme upgraded; `RequestedHTTPTests` covers it.

## Not covered

- Revocation on a certificate that is otherwise valid.
- Certificate pinning: there is none for web pages, by design.
- Subresources and downloads with bad TLS: not tested. (Downloads were refused when this ran; they are allowed since D-008 changed.)
- HSTS behaviour.
- Client-certificate requests: `TrustDecision` rejects them, but this was not tested live.
