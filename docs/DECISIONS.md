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

## D-007 Prompts resolve to deny until prompt UI exists
`PermissionPolicy` can return "prompt". Until the native prompt (with origin, 500 ms activation delay) is built, the WebKit glue treats "prompt" as deny. This is stricter than the spec, not weaker.

## D-008 Downloads refused until confirmation UI exists
`DownloadProtection` logic exists, but the WebKit glue cancels every download until the confirmation sheet and save panel are built (PD-02). Stricter than the spec.

## D-009 Not registered for http/https URL types yet
Registering as a browser may change ITP defaults (Q1) and enables external URL intake (APP-04). The intake validator and queue are built and tested, but `CFBundleURLTypes` is not declared until Q1 has run.

## D-010 No custom captive-portal path, no pf, no content-filter kill switch
Spec §3.6, §8.7, NET-08. Restated so nobody adds one "temporarily".
