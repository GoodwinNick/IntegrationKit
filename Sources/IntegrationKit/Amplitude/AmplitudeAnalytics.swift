//
//  AmplitudeAnalytics.swift
//  IntegrationKit
//

import AmplitudeSwift
import AppTrackingTransparency
import Foundation

final class AmplitudeAnalytics: AnalyticsTracking {

	private static let tag = "AmplitudeAnalytics"
	private static let firstOpenTrackedKey = "IntegrationKit.amplitude.firstOpenTracked"

	private var amplitude: Amplitude?
	/// What `configure` was to start, while statistics are off.
	private var postponedStart: (() -> Void)?
	/// AN-04 row 1. The SDK looks like it would dedupe this for us — `Timeline.add(plugin:)` skips a
	/// plugin whose `name` is already registered — but `name` is only a default implementation on
	/// the `Plugin` protocol extension (`Types.swift:133-137`), and `EnrichmentPlugin` conforms
	/// without declaring it. The witness is therefore fixed to `nil` at the conformance, and a
	/// `name` on our subclass would never be the one `Timeline` reads. One flag on our side is what
	/// actually works on this pin.
	private var didAddIDFAPlugin = false

	/// The last id given, for a start that waits for statistics to be turned on.
	private var currentUserId: String?

	/// The app's own `#if DEBUG`, the same value the composition root hands every other SDK. Taken
	/// at build time rather than at `configure`, because it cannot change for the life of the
	/// object — and taken from the app, because a package's own `#if DEBUG` answers about the
	/// package's build, not the app's. Defaults only so the checks' own call sites stay short.
	private let isDebug: Bool
	/// Where every event, property and user id goes next, in the same call (FA-02, FA-03). The seam is
	/// here and not in the callers because this class is the only thing the app's analytics calls reach
	/// — the facade, `AdaptyService` and `AppsFlyerService` all write through it — so one hand-over
	/// here covers every one of them, and an app that writes `Analytics.logEvent` beside it gets no
	/// duplicate. Defaults only so the checks' own call sites stay short; the composition root passes
	/// the one mirror it shares with the services that report purchases.
	private let firebase: FirebaseAnalyticsMirror

	init(isDebug: Bool = false, firebase: FirebaseAnalyticsMirror = FirebaseAnalyticsMirror()) {
		self.isDebug = isDebug
		self.firebase = firebase
	}

	/// Brings the layer up. Deliberately absent from `AnalyticsTracking`: only the composition root
	/// calls it, and a second call would stand up a second Amplitude instance and re-enter the
	/// first-open gate.
	///
	/// `firstOpenEvent` is logged once per install, under the package's own gate. `isTestsRunning`
	/// is the app's own answer to "is this a test run" — the layer does not start at all when it is
	/// true, and the gate above is left unspent (AN-01 rows 3 and 8). It defaults only so the
	/// checks' own call sites stay short — the composition root always passes the app's answer, and
	/// the app always computes it.
	func configure(apiKey: String, deviceId: String, firstOpenEvent: String? = nil, isTestsRunning: Bool = false) {
		// The key itself never reaches the log — it is a credential, and "set"/"empty" is the only
		// thing about it any branch below actually reads.
		debugLog(tag: Self.tag, "configure: apiKey \(apiKey.isEmpty ? "empty" : "set"), deviceId \(deviceId), firstOpenEvent \(firstOpenEvent ?? "none"), isTestsRunning \(isTestsRunning)")
		// AN-01 rows 3 and 8: the second of the two ways this layer is legally off. Ahead of every
		// other line on purpose — the first-open gate below writes `UserDefaults`, and a test run
		// that spent it would take this device out of the install funnel for good. The reason is
		// its own: an app without analytics and a test run are different facts with one state.
		guard !isTestsRunning else {
			ConfigurationIssues.shared.record(
				"Amplitude is off for this run — the app reported a test run",
				tag: Self.tag
			)
			return
		}
		// AN-01 row 3: an empty key is a supported way to switch analytics off, but a silent one is
		// indistinguishable from a broken integration a week later, when the dashboard is empty and
		// nobody remembers which build this was.
		if apiKey.isEmpty {
			ConfigurationIssues.shared.record(
				"Amplitude got an empty API key — no events are sent for this run",
				tag: Self.tag
			)
		} else if StatisticsSwitch.isEnabled {
			let amplitude = Amplitude(configuration: Configuration(apiKey: apiKey))
			amplitude.add(plugin: AmplitudeStatisticsPlugin())
			self.amplitude = amplitude
		} else {
			// Not built at all: an instance asks its server for settings and logs a session by itself. What the
			// last launch has queued goes now, so that it cannot leave when the user turns statistics on.
			debugLog(tag: Self.tag, "statistics are off — Amplitude is not started, its queue is erased")
			Self.eraseQueue(of: Configuration(apiKey: apiKey))
			postponedStart = { [weak self] in
				self?.configure(apiKey: apiKey, deviceId: self?.currentUserId ?? deviceId, firstOpenEvent: firstOpenEvent)
			}
		}
		// User id goes in before the first event, so even the first event carries it. AN-01 row 12: the
		// start pair — id and `environment` — is written even when Amplitude is off, because Firebase
		// is a second destination with its own life (FA-03 row 7); every `amplitude?` below is a no-op
		// without a key, and the Firebase half is not.
		setUserId(deviceId)
		// AN-01 row 11: on every launch, and re-read on every launch. This used to live inside the
		// first-open gate, where it inherited that gate's lifetime: an app that names its first-open
		// event wrote it once per install, and a fresh App Store install has no receipt until the
		// first purchase — so that single write said "unknown" and the profile stayed "unknown" long
		// after the receipt arrived. The property describes the launch, not the install, so it goes
		// where the launch is.
		amplitude?.identify(userProperties: ["environment": environment])
		firebase.setUserProperties(["environment": environment])
		// Everything below is Amplitude's alone: the plugin and the first-open gate. With no key the
		// gate stays unspent, as before.
		guard amplitude != nil else { return }
		// AN-04 row 2: added unconditionally, because the plugin re-reads the ATT status on every
		// event anyway. An authorization that arrived before this call would otherwise be lost with
		// nothing to replay it — and the user only gives that answer once.
		addIDFAPluginOnce()
		trackFirstOpenOnce(event: firstOpenEvent)
	}

	/// Follows `StatisticsSwitch`. Off: nothing more is taken and what is queued is erased. On: a layer that
	/// was configured while off starts now, a running one takes events again.
	func statisticsDidChange() {
		let isEnabled = StatisticsSwitch.isEnabled
		firebase.statisticsDidChange()
		if isEnabled, let start = postponedStart {
			postponedStart = nil
			return start()
		}
		if isEnabled, let currentUserId {
			// Firebase has forgotten both with its data.
			firebase.setUserId(currentUserId)
			firebase.setUserProperties(["environment": environment])
		}
		guard let amplitude else { return }
		amplitude.configuration.optOut = !isEnabled
		// Both ways: an upload that failed after the switch went off may have put its events back.
		Self.eraseQueue(of: amplitude.configuration)
	}

	/// Erases the events and the profile updates that wait to be sent. The SDK's own reset takes
	/// everything it stores, and a new device id would make this install another user, so the rest is put back.
	private static func eraseQueue(of configuration: Configuration) {
		let events = configuration.storageProvider
		let kept = StorageKey.allCases.filter { $0 != .EVENTS }.map { key -> (key: StorageKey, value: Any?) in (key, events.read(key: key)) }
		events.reset()
		configuration.identifyStorageProvider.reset()
		for (key, value) in kept where value != nil { try? events.write(key: key, value: value) }
	}

	func setUserId(_ userId: String) {
		// AN-03 row 6: the id itself, not the fact of the call. A split profile (row 3) is diagnosed
		// by holding the id from the log next to the one the dashboard shows — a line without the
		// value has nothing to hold up.
		debugLog(tag: Self.tag, "UserId: \(userId)")
		currentUserId = userId
		amplitude?.setUserId(userId: userId)
		firebase.setUserId(userId)
	}

	var deviceId: String? {
		let id = amplitude?.getDeviceId()
		// AN-03 row 6: `nil` is an `error`, not because reading failed — it is a legal answer twice
		// over (row 1) — but because it is the read that leaves Adapty without the link and never
		// retries (row 2). In a log that only said "device id was read", that moment is invisible.
		debugLog(tag: Self.tag, level: id == nil ? .error : .info, "DeviceId: \(id ?? "nil")")
		return id
	}

	func logEvent(_ event: String, properties: [String: Any]? = nil) {
		debugLog(tag: Self.tag, "LOG EVENT \(event).   Properties: \(String(describing: properties ?? [:]))")
		amplitude?.track(eventType: event, eventProperties: properties)
		// Amplitude got the original; Firebase gets a sanitised copy (FA-02 row 2, AN-02 row 6).
		firebase.logEvent(event, properties: properties)
	}

	func setUserProperties(_ properties: [String: Any]) {
		// AN-03 row 6, in the shape settled 2026-09-10: one line per pair, not one dump of the whole
		// dictionary. A dictionary printed whole is unreadable past two keys, and a single pair is
		// what someone searches the console for when a property never showed up in the dashboard.
		for (key, value) in properties {
			debugLog(tag: Self.tag, "UserProperty: \(key) | value: \(value)")
		}
		amplitude?.identify(userProperties: properties)
		firebase.setUserProperties(properties)
	}

	/// AN-05. Goes straight to the SDK, which queues it behind the events already handed over, so a
	/// `flush()` right after `logEvent` pushes that event too. Nothing is mirrored to Firebase — it has
	/// no equivalent, and the package does not drive its own cycle. The line is written before the
	/// branch (row 11), so "Amplitude is off" reads differently from "went to the SDK" in a DEBUG log.
	func flush() {
		debugLog(tag: Self.tag, "flush: \(amplitude == nil ? "Amplitude is off — nothing to send" : "asked Amplitude to send what it has queued")")
		amplitude?.flush()
	}

	/// The status itself is not read here: the plugin asks `ATTrackingManager` on every event, so a
	/// permission revoked later stops the IDFA on its own (AN-04 row 3). What this call does is make
	/// sure the plugin is in the chain at all.
	func updateTrackingAuthorization(_ status: ATTrackingManager.AuthorizationStatus) {
		addIDFAPluginOnce()
	}

	private func addIDFAPluginOnce() {
		guard let amplitude, !didAddIDFAPlugin else { return }
		didAddIDFAPlugin = true
		amplitude.add(plugin: AmplitudeIDFAPlugin())
	}

	/// Which install this is, as the dashboard has to be able to slice it.
	///
	/// AN-01 row 4: no receipt is "we cannot tell", not "production" — a fresh TestFlight install
	/// has no receipt until the first purchase or restore, and calling that cohort production mixes
	/// testers into the numbers the business reads.
	///
	/// AN-01 row 11: a debug build says so and stops there. Its receipt is whatever the last
	/// build-and-run left in the container, and knowing that is worth far less than being able to
	/// take developer traffic out of every number at once. The name stays `environment` — the app
	/// this package was extracted from already has dashboards on it, and renaming it is the app
	/// owner's call, not the package's.
	private var environment: String {
		guard !isDebug else { return "debug" }
		switch Bundle.main.appStoreReceiptURL?.lastPathComponent {
			case "sandboxReceipt": return "sandbox"
			case .some: return "production"
			case .none: return "unknown"
		}
	}

	private func trackFirstOpenOnce(event: String?) {
		guard !UserDefaults.standard.bool(forKey: Self.firstOpenTrackedKey) else { return }
		// AN-01 row 2: nothing to send is nothing to close. A build that ships before the app names
		// its first-open event would otherwise burn the gate for every install it touched, and the
		// version that finally names the event would never send it for that cohort.
		guard let event else { return }
		logEvent(event)
		// AN-01 row 1: the gate closes after the event is handed over, not before. The window is
		// small but it sits at the busiest moment in the app's life, and there is no second chance —
		// `track` itself only queues the event, so this is the earliest honest place to close it.
		UserDefaults.standard.set(true, forKey: Self.firstOpenTrackedKey)
	}
}
