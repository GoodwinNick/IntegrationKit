# IntegrationKit

A Swift Package that wraps four third-party SDKs behind one small public surface:
**Firebase** (Core + Analytics + Crashlytics + Remote Config), **Amplitude**, **Adapty** (premium/paywalls)
and **AppsFlyer** (attribution, deep links) — plus native **StoreKit 2** (receipt, restore,
prices), no third-party wrapper. The package owns the wiring and the premium arbitration
between Adapty and Apple's own receipt; the app supplies keys, event names, placements
and its product ids — no StoreKit code of its own.

Only four protocols and a handful of models are public — everything else (Adapty,
AppsFlyer, and the concrete services behind them) is an internal implementation
detail. The full walkthrough — every `configure` parameter, paywall flow, deep
links, troubleshooting — lives in [`docs/Integration.md`](docs/Integration.md).
This file is the short version.

## Requirements

- iOS 15.6+ or macOS 14+ (see [macOS](docs/Integration.md#macos) for what differs)
- **Xcode 26.0+** — not this package's own floor, but a hard one all the same.
  Adapty 4.1.3's manifest declares `swift-tools-version: 6.2` and uses package
  traits, so SwiftPM older than 6.1 cannot parse it and resolution fails before
  anything is compiled. This package's manifest stays at
  `swift-tools-version: 5.9`; the requirement arrives through the dependency
  graph, and there is nothing here to lower it with.

Staying on an older Xcode means staying on IntegrationKit 0.2.2, which pins
Adapty 2.10.x.

**Since 0.8.0: add `-ObjC` to the app target's Other Linker Flags.** The package
links the full `FirebaseAnalytics` product, and Firebase's own guide says
Analytics requires that flag (a maintainer says SPM generally manages without
it; the two statements are not reconciled, and a missing flag crashed 12.19.0
and 12.19.1 at launch). A linker flag is the app's to set.

## Installation

```swift
.package(url: "https://github.com/GoodwinNick/IntegrationKit", from: "0.6.1")
```

In Xcode: File → Add Package Dependencies → the same URL, product `IntegrationKit`.

## Quick start

```swift
import IntegrationKit

// Call before IntegrationKit.configure(...).
FirebaseIntegration.configure(isDebug: isDebug)

let kit = IntegrationKit.configure(
	deviceId: deviceId,
	amplitudeKey: amplitudeApiKey,
	adaptyKey: adaptyApiKey,
	placements: ["main", "onboarding"],
	sessionsCounter: sessionsCounter,
	productIds: ["year.sub", "week.sub"],
	isDebug: isDebug,
	isTestsRunning: isTestsRunning,
	levels: ["premium"],
	firstOpenEvent: "first_open",
	appsFlyerDevKey: appsFlyerDevKey,
	appsFlyerAppId: appsFlyerAppId,
	remoteConfigDefaults: ["paywallReview": NSNumber(value: false)],
	// The AppDelegate's own dictionary, passed straight through. A cold launch that came from a
	// link carries it in here, and AppsFlyer holds the first session until that link resolves
	// only if it is given it.
	launchOptions: launchOptions
)

kit.analytics.logEvent("app_open")
kit.crashes.recordNonFatal("launch", someError)
// Answers the default above until the Firebase fetch lands — never blocks.
if kit.remoteConfig.bool("paywallReview") { showReviewPaywall() }

// Premium is announced, not polled: the notification fires only when the flag
// actually changes, and `kit.premium.isPremium` is the new value.
NotificationCenter.default.addObserver(
	forName: .premiumDidChange,
	object: nil,
	queue: .main
) { _ in
	render(isPremium: kit.premium.isPremium)
}
```

`.premiumDidChange` is the only way to observe premium. The value moves without
the app asking — Adapty pushes a new profile, an interrupted purchase is
delivered by the payment queue at launch — so a screen that reads `isPremium`
once and never subscribes goes stale.

Since 0.10.0, `kit.premium.activeSubscriptionIds { ids in … }` says *through which
subscription* there is access — for a screen that picks a cohort (a weekly user and
a yearly one are not offered the same upsell). It asks Adapty only, within the short
screen deadline, and answers a set of store product ids, `[]` (answered, nothing
active) or `nil` (unknown — never read it as "none"). Read-only: it never changes
`isPremium`. The new member has no default implementation, so an app's own
`PremiumServicing` fake has to answer it. In a test run, `-activeSubscription <id>`
(repeatable, together with `-premium`) sets which subscriptions the fake Adapty
reports active; see [`docs/Integration.md`](docs/Integration.md#active-subscriptions).

Since 0.11.0, an app that sells more than one access level passes a map
`productLevels: ["cg.lifetime": "lifetime", "rp.month": "remote_play"]` to
`configure` and reads `kit.premium.hasAccess(level: "remote_play")`. Each level
gets its own verdict through the same arbiter: buying a product opens only the
level the map ties it to — through Adapty and through the StoreKit fallback
alike — and a change to any level posts the same `.premiumDidChange`.
`isPremium` stays "any access at all". Without a map nothing changes:
`hasAccess` answers `isPremium`, and the new member has a default, so an app's
own fake keeps compiling. In a test run, `-grantLevel <id>` (repeatable) sets
which levels the fake Adapty grants; see
[`docs/Integration.md`](docs/Integration.md#access-per-level).

Since 0.11.0, the user id can live in a synchronized Keychain, so it survives a
reinstall and is the same across our apps. Before `configure`:

```swift
let deviceId = IntegrationKit.persistentUserId(existing: storedId)   // storedId: the app's own, or nil
storedId = deviceId                                                  // the answer can differ — keep only it
```

It needs the Keychain Sharing capability with
`$(AppIdentifierPrefix)com.joekopp.shared` as the **first** group. **An
existing user's id changes** on the first launch of that version, unless this
app is the one that seeds the shared id, and a changed id is a new Adapty
profile. `IntegrationKit.sharedUserId()` reads the shared id on its own. See
[`docs/Integration.md`](docs/Integration.md#user-id) before shipping it.

**Store the returned `IntegrationKit` for the lifetime of the app** — on the
`AppDelegate`, not in a local that ends with the function: pulling one member
out of it (`let premium = IntegrationKit.configure(...).premium`) drops the
struct, and the paywall retries, AppsFlyer attribution, the deep-link forwards
and the diagnostics go with it, silently. See
[`docs/Integration.md`](docs/Integration.md#6-call-firebaseintegrationconfigureisdebug-then-integrationkitconfigure)
for what each of those costs.

`isDebug` and `isTestsRunning` are the package's only two switches, and the app
computes both: `isDebug` is its own `#if DEBUG`, `isTestsRunning` is
`ProcessInfo.processInfo.arguments.contains("-uitest")` or
`ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil`.
Neither has a default — the package does not guess the build type or the kind
of launch. `isDebug` decides Crashlytics collection (on exactly when it is
`false`, so a debug build can still be made to report a live crash) and
AppsFlyer's console logging. `isTestsRunning` leaves Amplitude, Adapty and
AppsFlyer down for the whole run, so a test run cannot poison the analytics or
spend the attribution budget it is measured by, and Firebase Analytics gets
nothing and has its collection switched off; Firebase crash collection is not
touched by it, because a run meant to catch crashes must not lose them. StoreKit
is replaced by the test mode's fake store, so a test run never meets a payment
sheet. They are separate keys on purpose: one silences, the other reports.
Since 0.9.1 a test run also marks the device, and the next live launch wipes the
premium state, legacy flag, level verdicts and prices that run wrote before anything reads them,
so a test purchase never shows up as premium in a normal launch.

An empty key switches its SDK off for the whole run rather than half-starting
it — `adaptyKey: ""` leaves the Adapty layer inert and records why,
`amplitudeKey: ""` sends no events, `appsFlyerDevKey: ""` creates no AppsFlyer
at all. No `#if` needed for a build flavour without one of them; for a test run
pass `isTestsRunning: true` instead, which reaches the same three states with
the real reason recorded rather than a fake key.

Every such cause lands in `kit.configurationIssues` — a plain `[String]`, one
line per cause, readable in a **release** build. It is the answer to "the SDK is
silent and I cannot tell whether it is off on purpose":

```swift
kit.configurationIssues.forEach { print("[IntegrationKit] \($0)") }
```

`kit.premium`, `kit.analytics`, `kit.crashes`, `kit.remoteConfig` are the only
surfaces the app talks to afterwards — `PremiumServicing`, `AnalyticsTracking`,
`CrashReporting`, `RemoteConfigServicing`. `kit.remoteConfig` reads Firebase
Remote Config by the app's own keys — `bool`, `string`, `int`, `double`, each
answering the default registered in `remoteConfigDefaults` until the fetch
lands. The package names no key of its own, and a key with no default reads as
the type's zero, which no caller can tell apart from a fetched value: register
a default for every key you read.
Besides `logEvent`, `kit.analytics` carries `setUserId(_:)` (re-point analytics
at another id after a login), `setUserProperties(_:)` (Amplitude and Firebase user
properties), `deviceId` (Amplitude's own id, `nil` until the layer is up) and, since
0.9.0, `flush()` — it asks Amplitude to send what it has queued now instead of at its
next batch, for an event you cannot leave behind a short session (the first open);
a request, not a guarantee — nothing comes back, an app suspended or killed first can
still lose the batch — and it does nothing for Firebase. Since
0.8.0 every event, property and user id sent through `kit.analytics` goes to
Firebase Analytics too, under the same names — what Firebase would drop (a reserved
or invalid name, a value past its limits) is not sent and is named in the DEBUG log,
and an app's own `Analytics.logEvent` calls should move to `kit.analytics.logEvent`.
A successful purchase is logged to Firebase with `Analytics.logTransaction`. Deep links go
through `kit.handleContinue(...)` / `kit.handleOpen(...)`, and the ATT answer
through `kit.updateTrackingAuthorization(_:)` — **which is not optional any
more.** Since AppsFlyer 7.0 the SDK no longer waits for ATT on its own, so the
package holds the first attribution session until that call arrives or
`attTimeout` runs out. An app that shows the prompt and never reports the
outcome sends its install with no IDFA, and the install reads as organic no
matter which campaign paid for it. Four more forwards reach the SDKs
directly, and beside them sits the one call that no longer reaches anything:

```swift
// A user property, and the choice is which dashboard needs it. Both destinations
// take the same pair; picking one is not an optimisation, it is where the value
// is readable afterwards.
kit.setUserProperty(value: "returning_user", key: "cohort")   // both
kit.setProfileValue(value: "returning_user", key: "cohort")   // Adapty only
kit.analytics.setUserProperties(["logoCountGenerated": 2])    // Amplitude and Firebase

// `lastUsedDay`, `launchSession`, `deep_link_value` and `purchasePlace` the
// package writes into the Adapty profile itself — do not write those from the
// app, it only doubles the traffic.

// The Adapty profile's own id, for describing the same user on your backend.
// `nil` means Adapty has not answered yet — never "this user has no id". Ask
// again later in the same run; storing the nil turns a slow start into a
// permanent absence.
let adaptyId = await kit.adaptyProfileId()

// Links Firebase's id for this install to the Adapty profile, so a purchase in
// one dashboard can be found in the other. Since 0.8.0 the package reads
// `Analytics.appInstanceID()` itself and writes it, so this call is no longer
// needed — keep it only to hand over an id of your own. Safe to call before the
// layer has finished starting — an early write waits for activation.
if let appInstanceId = Analytics.appInstanceID() {
	kit.setFirebaseAppInstanceId(appInstanceId)
}

// Deprecated and does nothing since 0.3.0: Adapty 4.x deleted onboarding
// reporting. Delete the call and log onboarding steps through analytics.
kit.logOnboardingOpen(step: 1)
```

See
[`docs/Integration.md`](docs/Integration.md) for the full `AppDelegate`, the
meaning of every `configure` parameter and the paywall-to-purchase flow.

## What stays in your app

- SDK keys (Amplitude, Adapty, AppsFlyer dev key) — obtained from each
  dashboard; obfuscated keys are decoded with `ObfuscatedSecret.reveal` before
  being passed in.
- `deviceId` — one stable id shared across Amplitude, Adapty and AppsFlyer;
  `IntegrationKit.persistentUserId(existing:)` gives one that survives a
  reinstall, and the app stores its answer.
- Event names and analytics properties — the package takes plain `String`, it
  does not define an event enum.
- Remote Config keys and their defaults — passed as `remoteConfigDefaults`, read
  back by the same key. The package defines none.
- `GoogleService-Info.plist`, the Crashlytics dSYM Run Script, ATT usage string,
  the `-ObjC` linker flag, Associated Domains and Keychain Sharing — everything
  Xcode-project-side.
- The product ids to look for among current entitlements — passed to
  `configure`, never hardcoded in the package. StoreKit itself is the
  package's job: on native StoreKit 2, receipt validation, restore, the
  fallback purchase and the prices shown on the paywall all live inside it,
  with no shared secret and no server round trip to configure.
- `isDebug` and `isTestsRunning` — the app's own `#if DEBUG` and its own reading
  of `-uitest` / `XCTestConfigurationFilePath`. The package never derives either.
- Showing the ATT prompt and reporting its answer through
  `kit.updateTrackingAuthorization(_:)`. The package never shows the prompt —
  where it belongs is the app's decision — but the first attribution session
  waits for the answer, so an app that never reports one attributes its installs
  to nobody.
- Calling `FirebaseIntegration.configure(isDebug:)` and
  `IntegrationKit.configure(...)` at app launch, passing `launchOptions`
  through, and forwarding
  `application(_:continue:restorationHandler:)`,
  `application(_:open:options:)` and
  `application(_:open:sourceApplication:annotation:)` through
  `kit.handleContinue` / `kit.handleOpen`. Both `open url` methods, not just the
  `options:` one — the system still calls the older variant, and an app that
  forwards only the new one drops those opens silently.

## Package layout

```
Sources/IntegrationKit/
├── Firebase/     Core + Analytics + Crashlytics + Remote Config, FirebaseIntegration,
│                 FirebaseAnalyticsMirror (internal), CrashReporting, RemoteConfigServicing
├── Amplitude/    analytics facade, IDFA plugin, AnalyticsTracking
├── Adapty/       activation, paywalls, purchases (internal)
├── AppsFlyer/    ATT, deep links, attribution (internal)
├── StoreKit/     receipt, restore, purchase, prices via native StoreKit 2 (internal)
├── Premium/      Adapty/Apple arbitration behind PremiumServicing
├── Identity/     the user id over a synchronized Keychain
└── Support/      composition-root helpers (obfuscated secrets, timeouts, debug log)
```

`IntegrationKit.swift` at the top of `Sources/IntegrationKit/` is the
composition root — the one place that builds and wires all of the above.

## Building and checks

The package does not build on its own (`swift build` targets the macOS host and
fails on the iOS-only dependencies). `BuildHost/` is a minimal iOS app on
xcodegen that links the package and proves the public API is enough:

```bash
cd BuildHost && xcb app-sim
```

`Checks/` has nineteen self-checks. Eighteen compile the real source files with
`swiftc` against stub SDK modules — no Xcode, no XCTest, no network, no real
SDK linked; `integration-kit-check.sh` is the one of those eighteen that also
*runs* the composition root, the way an app does (twice: a normal launch and a
test run). The nineteenth, `buildhost-check.sh`, runs the `BuildHost` build
above, because the other eighteen never link a real SDK:

```bash
for s in Checks/*.sh; do "./$s"; done
```

Every assert comes from a row of an approved risk table and names the exact
value that row names. Tests are written before the code that satisfies them, so
a red assert is a specification not yet met — each names its row. See
[`docs/Integration.md`](docs/Integration.md#building-and-checks) for what each
script pins down.

## License

MIT (c) 2026 Yevhenii Petrenko — [LICENSE](LICENSE).
