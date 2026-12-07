//
//  PremiumService.swift
//  IntegrationKit
//
//  Single source of truth for premium access. Adapty decides, Apple's receipt is the
//  reserve, the cache covers the offline launch. Nothing else writes the premium flag.
//

import Adapty
import Foundation

final class PremiumService: PremiumServicing {
	/// Log tag of every line this layer prints.
	private static let tag = "PremiumService"

	private let store: PremiumStateStoring
	private let adapty: AdaptyPremiumProviding?
	private let apple: AppleSubscribing?
	/// Access level ids as named in the Adapty dashboard — the app decides, not the library.
	private let levels: Set<String>
	/// The subscription ids to look for in the Apple receipt, and the fallback list `products`
	/// prices directly when Adapty's own listing for the placement comes back empty.
	private let productIds: Set<String>
	/// PM-10: store product id → access level. Empty is the 0.10.0 mode — one verdict, nothing per
	/// level computed, written or posted, and `hasAccess` answers `isPremium`.
	private let productLevels: [String: String]
	/// PM-07: what the store answered last session, for a launch where it hasn't answered yet.
	private let priceCache: PriceCache
	// Guards the cached state AND its flag mirror together — see `apply`.
	// Holding it across the mirror write is safe: the store's setter posts `.premiumDidChange`
	// on `DispatchQueue.main.async`, so no observer ever runs inside this critical section.
	// Recursive anyway, so that a future synchronous notification cannot turn into a self-deadlock.
	private let lock = NSRecursiveLock()
	/// PM-01 row 4: `start()` has already run. The composition root calls it, so an app that also
	/// calls it itself would otherwise install a second push observer and repeat the seed/refresh.
	private var didStart = false
	/// PM-04 row 7: a purchase is in flight. Lifted when it settles, whichever way it ends.
	private var isPurchasing = false
	/// PM-06 row 2: which answer is fresher. Every question takes a number on its way out and the
	/// profile push takes one on arrival — that is the moment its answer was made — and an answer
	/// numbered lower than the one already applied is dropped. The lock buys atomicity per apply and
	/// nothing beyond it, so without this the last writer won: a `refresh()` that started before a
	/// push and finished after it put the push's answer back.
	///
	/// The user left that race alone on 2026-09-08 and cancelled his own decision on 2026-09-11,
	/// once the rule "Adapty never revokes" made it silent — the two answers then differ only by
	/// their expiry, so `isPremium` never flips and nobody is notified of the rollback.
	private var generation = 0
	private var appliedGeneration = 0
	/// PM-02 rows 7-10: Adapty has not yet answered for real in this process, so the verdict still
	/// rests on what the last launch left behind. Closed by a verified answer and never reopened —
	/// from then on the profile push keeps the verdict fresh, so there is nothing left to re-ask.
	///
	/// In memory on purpose, not in `PremiumState`: stored, it would carry one launch's knowledge
	/// into a process that has asked nobody, and every new field in that struct costs a one-time
	/// migration write (the PM-02 note on `Equatable`).
	private var isQuestionOpen: Bool
	/// How long a source gets when nobody is waiting for the answer. Five seconds is a number from
	/// practice, not a guarantee Adapty documents — an app on a worse network passes its own
	/// instead of patching the package.
	private let sourceTimeout: TimeInterval
	/// PM-02: the same deadline for the call sites where a person is looking at the screen — the
	/// splash at cold start, and the paywall a purchase or a restore was just started from.
	///
	/// Being impatient there costs nothing, and that is a condition rather than a coincidence:
	/// after a purchase the verdict is held by the local-purchase mark, so Adapty's answer would
	/// be ignored anyway, and at start an Adapty that did not make it leaves the question open —
	/// the next foreground asks again, patiently. Never longer than `sourceTimeout`, or the two
	/// names would be lying.
	private let waitingTimeout: TimeInterval

	init(
		store: PremiumStateStoring = UserDefaultsPremiumStore(),
		adapty: AdaptyPremiumProviding? = nil,
		apple: AppleSubscribing? = nil,
		levels: Set<String> = ["premium"],
		sourceTimeout: TimeInterval = 5,
		waitingTimeout: TimeInterval = 2,
		productIds: Set<String> = [],
		productLevels: [String: String] = [:],
		priceCache: PriceCache = PriceCache()
	) {
		self.store = store
		self.adapty = adapty
		self.apple = apple
		self.levels = levels
		self.sourceTimeout = sourceTimeout
		self.waitingTimeout = min(waitingTimeout, sourceTimeout)
		self.productIds = productIds
		self.productLevels = productLevels
		self.priceCache = priceCache
		// PM-02 row 9: an app built without Adapty has nobody to wait for. Its question is closed
		// before it is ever asked, so returning to the foreground costs it nothing.
		isQuestionOpen = adapty != nil
		Self.recordMapIssues(productLevels: productLevels, levels: levels, productIds: productIds)
	}

	/// PM-10 rows 7-9: the map is checked once, at construction — one line per mistake, naming what to
	/// fix. A map level missing from `levels` is ignored without filtering: verdicts are computed only
	/// for `levels`, so a purchase marked with it marks nothing.
	private static func recordMapIssues(productLevels: [String: String], levels: Set<String>, productIds: Set<String>) {
		guard !productLevels.isEmpty else { return }
		for (product, level) in productLevels.sorted(by: { $0.key < $1.key }) {
			if !levels.contains(level) {
				ConfigurationIssues.shared.record("productLevels maps \(product) to level \"\(level)\", which is not in levels — the entry is ignored", tag: tag)
			}
			if !productIds.contains(product) {
				ConfigurationIssues.shared.record("productLevels names \(product), which is not in productIds — a paywall Adapty did not load has no price for it", tag: tag)
			}
		}
		for product in productIds.subtracting(productLevels.keys).sorted() {
			ConfigurationIssues.shared.record("product \(product) has no level in productLevels — buying it marks no level; only Adapty or the receipt can open one", tag: tag)
		}
	}

	/// Convenience read for call sites that just need the current answer.
	var isPremium: Bool {
		store.cached?.isPremium ?? false
	}

	/// PM-10: the level's own verdict with a map, `isPremium` without one.
	func hasAccess(level: String) -> Bool {
		guard levels.contains(level) else {
			ConfigurationIssues.shared.record("hasAccess(level:) was asked about \"\(level)\", which is not in levels — answered false", tag: Self.tag)
			return false
		}
		guard !productLevels.isEmpty else { return isPremium }
		return store.levels[level]?.isPremium ?? false
	}

	/// PM-01: seeds the cache on the first launch after the update, then publishes what we know.
	///
	/// PM-01 row 4: idempotent. A second call returns without touching anything — one push
	/// observer, one seed, one first refresh, no matter how many times the app asks.
	func start() {
		lock.lock()
		guard !didStart else {
			lock.unlock()
			return
		}
		didStart = true
		if store.cached == nil {
			let wasPremium = store.premium
			store.cached = PremiumState(
				isPremium: wasPremium,
				source: wasPremium ? .legacy : .none,
				isVerified: false
			)
		}
		let seeded = store.cached
		lock.unlock()
		debugLog(tag: Self.tag, "start: seeded cache isPremium \(seeded?.isPremium ?? false), source \(seeded?.source.rawValue ?? "none") — asking sources now")
		apply(adapty: nil, apple: nil, generation: nextGeneration())

		adapty?.premiumObserver = { [weak self] profile, isVerified in
			guard let self else { return }
			self.apply(
				adapty: PremiumAccess(profile: profile, levels: self.levels, isVerified: isVerified),
				levelAccess: self.levelAccess(profile, isVerified: isVerified)
			)
		}
		// PM-02: the impatient deadline. The splash is waiting behind this one, and a source that
		// does not make it leaves the question open rather than unanswered for good.
		refresh(timeout: waitingTimeout)

		// PM-07: proactively warms the price cache right away, without waiting for a screen to
		// call `products(placement:)` — so the first paywall this session can read a fresher
		// answer than whatever `products(placement:)` itself would still be waiting on.
		let apple = self.apple
		let productIds = self.productIds
		let priceCache = self.priceCache
		Task {
			let fresh = await apple?.products(ids: productIds) ?? [:]
			guard !fresh.isEmpty else { return }
			_ = await priceCache.merge(fresh: fresh)
		}
	}

	/// PM-02: one barrier instead of two in-flight flags. Both sources are asked at once and the
	/// verdict is taken when both have answered — one resolve, one store write, one notification.
	/// A source that never answers costs its own deadline and nothing more: there is no flag left
	/// raised, so it cannot block any later `refresh()`.
	///
	/// An intermediate state no longer exists either: the receipt cannot land first, flash a
	/// value at the UI, and be overwritten by Adapty a moment later.
	func refresh() {
		refresh(timeout: sourceTimeout)
	}

	/// The same barrier with the deadline the call site chose — `start()` is the impatient one.
	private func refresh(timeout: TimeInterval) {
		Task { [weak self] in await self?.resolveBoth(timeout: timeout) }
	}

	/// PM-02 row 7: the app came back to the foreground. A barrier where nobody answered leaves the
	/// verdict resting on the last launch's memory and re-asks nobody — a cold start with no network
	/// would otherwise cost a whole session, either without the premium the user paid for elsewhere
	/// or with one that has since expired. So while the question is still open, coming back asks
	/// again; once Adapty has answered, the push keeps the verdict fresh and this does nothing.
	func refreshIfUnanswered() {
		lock.lock()
		let open = isQuestionOpen
		lock.unlock()
		guard open else { return }
		refresh()
	}

	/// The profile now belongs to another user id: the question is open again until Adapty answers
	/// about this one. Returns with the verdict and the levels already stored.
	func refreshForNewUser() async {
		reopenQuestion()
		await resolveBoth()
	}

	private func reopenQuestion() {
		lock.lock()
		isQuestionOpen = adapty != nil
		lock.unlock()
	}

	/// PM-08 row 5: the payment queue handed over a purchase. The same barrier as `refresh()`,
	/// marked as a local purchase — Apple's receipt can still be a version behind a transaction
	/// finished seconds ago, and a cached verified `inactive` must not swallow it either.
	func purchaseDelivered() {
		Task { [weak self] in await self?.resolveBoth(localPurchase: true) }
	}

	/// The barrier itself, awaitable. `refresh()` fires it and forgets; `restore`/`purchase` await
	/// it, which is what lets their completion run with the verdict already stored.
	///
	/// `localPurchase` marks that a purchase or a StoreKit restore has just gone through on this
	/// device. That is a receipt saying yes, newer than any check we could run — see `apply`.
	///
	/// `purchasedLevel` (PM-10) is the level the map ties the bought product to — the mark goes on that
	/// level alone. `nil` for a restore and a queued transaction: they carry no product, so the receipt
	/// and Adapty of this same barrier decide the levels.
	private func resolveBoth(localPurchase: Bool = false, purchasedLevel: String? = nil, timeout: TimeInterval? = nil) async {
		let deadline = timeout ?? sourceTimeout
		// The number is taken before the sources are asked, not after they answer: an answer is at
		// best as fresh as the question that fetched it, and anything arriving later while this one
		// was in flight knows more.
		let generation = nextGeneration()
		async let adaptyAnswer = askAdapty(timeout: deadline)
		async let appleAnswer = askApple(timeout: deadline)
		async let levelAnswers = askAppleByLevel(timeout: deadline)
		let (profile, receipt, levelReceipts) = await (adaptyAnswer, appleAnswer, levelAnswers)
		apply(
			adapty: profile.map { PremiumAccess(profile: $0, levels: levels) },
			apple: receipt,
			levelAccess: levelAccess(profile, isVerified: true),
			levelReceipts: levelReceipts,
			localPurchase: localPurchase,
			purchasedLevel: purchasedLevel,
			generation: generation
		)
	}

	/// `nil` means Adapty did not answer — an error, no source at all, or slower than the deadline.
	/// Never "no premium": that is a profile with no active level.
	private func askAdapty(timeout: TimeInterval) async -> AdaptyProfile? {
		guard let adapty else { return nil }
		return await withTimeout(timeout) { await adapty.profile() }.flatMap { $0 }
	}

	/// `nil` means the receipt could not be checked, in time or at all — never "no subscription".
	private func askApple(timeout: TimeInterval) async -> ReceiptAnswer? {
		guard let apple else { return nil }
		return await withTimeout(timeout) { await apple.checkReceipt() }.flatMap { $0 }
	}

	/// PM-10: the receipt once per level, about that level's products only. A level with no product in
	/// the map (handed out from the dashboard) is not asked about — only Adapty opens it. Empty without
	/// a map, or when the deadline won: every level then reads "not checked".
	private func askAppleByLevel(timeout: TimeInterval) async -> [String: ReceiptAnswer] {
		guard let apple, !productLevels.isEmpty else { return [:] }
		let productLevels = self.productLevels
		let levels = self.levels
		// ponytail: one deadline over the levels asked in turn — `currentEntitlements` is a local read,
		// so two or three levels never come near it. A TaskGroup if a level's question ever goes remote.
		return await withTimeout(timeout) {
			var answers: [String: ReceiptAnswer] = [:]
			for level in levels {
				let ids = Set(productLevels.filter { $0.value == level }.keys)
				guard !ids.isEmpty else { continue }
				answers[level] = await apple.checkReceipt(productIds: ids)
			}
			return answers
		} ?? [:]
	}

	/// PM-10: what Adapty says about each level on its own, with that level's own date. `nil` when
	/// Adapty did not answer, and always without a map — nothing per level is computed then.
	private func levelAccess(_ profile: AdaptyProfile?, isVerified: Bool) -> [String: PremiumAccess]? {
		guard !productLevels.isEmpty, let profile else { return nil }
		// PM-10 row 13: the map and the dashboard disagree about a product. Nothing is closed for it —
		// Adapty opens its level, the receipt the map's — so the only trace is this line.
		for level in profile.accessLevels.values where level.isActive && levels.contains(level.id) {
			if let mapped = productLevels[level.vendorProductId], mapped != level.id {
				debugLog(tag: Self.tag, "Adapty opens \"\(level.id)\" by \(level.vendorProductId), which productLevels ties to \"\(mapped)\" — both may open; check the map against the dashboard")
			}
		}
		return Dictionary(uniqueKeysWithValues: levels.map { ($0, PremiumAccess(profile: profile, levels: [$0], isVerified: isVerified)) })
	}

	/// PM-06: Adapty answered about the premium access level. The delegate push (`didLoadLatestProfile`)
	/// comes in here — a one-way entrance that is deliberately not part of the `refresh()` barrier.
	/// `levelAccess` is the same profile read per level (PM-10); `nil` without a map.
	func apply(adapty: PremiumAccess?, levelAccess: [String: PremiumAccess]? = nil) {
		// The push takes its number here, on arrival, because that is when its answer was made — a
		// `refresh()` already in flight asked an older question and loses to it.
		apply(adapty: adapty, apple: nil, levelAccess: levelAccess, generation: nextGeneration())
	}

	/// A ticket for one question. Taken under the lock so two callers never share one.
	private func nextGeneration() -> Int {
		lock.lock()
		generation += 1
		let ticket = generation
		lock.unlock()
		return ticket
	}

	private func apply(
		adapty: PremiumAccess?,
		apple: ReceiptAnswer?,
		levelAccess: [String: PremiumAccess]? = nil,
		levelReceipts: [String: ReceiptAnswer] = [:],
		localPurchase: Bool = false,
		purchasedLevel: String? = nil,
		generation: Int
	) {
		lock.lock()
		// PM-06 row 2: an answer to an older question than the one already applied is dropped whole —
		// no write, no notification. A local purchase is the exception and is never dropped: money
		// that just cleared is newer than any source answer, and the mark it carries is the only thing
		// holding access open until Adapty has seen the payment. Without the exception a slow purchase
		// overtaken by an ordinary refresh would lose that mark, and the counter meant to stop a
		// flicker would cost someone the access they paid for.
		guard localPurchase || generation > appliedGeneration else {
			debugLog(tag: Self.tag, "apply: generation \(generation) dropped — generation \(appliedGeneration) already applied")
			lock.unlock()
			return
		}
		appliedGeneration = max(appliedGeneration, generation)
		// PM-02 row 8: only a verified answer closes the question. The profile the SDK pushes out of
		// its own storage on activation is the last launch remembered, not a check — treating it as
		// an answer would cancel the very retry this exists for. The receipt does not close it either:
		// it cannot see a subscription bought outside the App Store, and it needs no network anyway.
		if adapty?.isVerified == true {
			isQuestionOpen = false
		}
		// The local-purchase mark and its cache-demotion trick now live entirely in
		// PremiumResolver.resolve — this just hands over what it has and takes back the verdict.
		let now = Date()
		let state = PremiumResolver.resolve(adapty: adapty, apple: apple, cached: store.cached, localPurchase: localPurchase, now: now)
		// PM-02 rows 2 and 6: one store write per refresh. An answer that resolves to the state already
		// cached writes nothing, so a receipt landing before Adapty cannot flash an intermediate
		// value at the UI and be overwritten a moment later.
		if state != store.cached {
			store.cached = state
		}
		// PM-10: every level through the same arbiter, each with only its own inputs, written before
		// the flag mirror below can post — an observer woken by it already reads the new levels.
		var levelChanged = false
		if !productLevels.isEmpty {
			let before = store.levels
			var after: [String: PremiumState] = [:]
			for level in levels {
				after[level] = PremiumResolver.resolve(
					adapty: levelAccess?[level],
					apple: levelReceipts[level],
					cached: before[level],
					localPurchase: level == purchasedLevel,
					now: now
				)
			}
			if after != before {
				store.levels = after
			}
			levelChanged = levels.contains { (before[$0]?.isPremium ?? false) != (after[$0]?.isPremium ?? false) }
		}
		// Both stores move under the same lock: the cached state and the flag mirror must never
		// disagree, which is exactly what happens if the mirror is written after unlock.
		// The mirror is assigned every time — its own setter notifies on change only.
		let wasPremium = store.premium
		store.premium = state.isPremium
		// PM-10 rows 18-19: a level that changed under an unchanged `isPremium` posts the one
		// notification the mirror did not; when both changed, the mirror's is the only one.
		if levelChanged, wasPremium == state.isPremium {
			DispatchQueue.main.async {
				NotificationCenter.default.post(name: .premiumDidChange, object: nil)
			}
		}
		debugLog(
			tag: Self.tag,
			"apply: isPremium \(state.isPremium), source \(state.source.rawValue), verified \(state.isVerified), expires \(state.expiresAt.map(String.init(describing:)) ?? "never") (gen \(generation))"
		)
		if !productLevels.isEmpty {
			// PM-10 row 26: every level, open or closed, with the source that decided it.
			let stored = store.levels
			let summary = levels.sorted().map { level in
				stored[level].map { "\(level) \($0.isPremium ? "open" : "closed") (\($0.source.rawValue))" } ?? "\(level) closed (none)"
			}
			debugLog(tag: Self.tag, "apply: levels \(summary.joined(separator: ", ")), purchased level \(purchasedLevel ?? "none")")
		}
		lock.unlock()
	}

	// MARK: - PremiumServicing: paywalls and remote config, pass straight through to Adapty.

	func hasPaywall(placement: String) -> Bool {
		adapty?.hasPaywall(placement: placement) ?? false
	}

	func paywallState(placement: String) -> PaywallState {
		adapty?.paywallState(placement: placement) ?? .unavailable
	}

	func remoteValue<T>(placement: String, key: String) -> RemoteValue<T> {
		adapty?.remoteValue(placement: placement, key: key) ?? .notReady
	}

	func logPaywallOpen(placement: String) {
		adapty?.logPaywallOpen(placement: placement)
	}

	/// Everything the package could not make work and no retry will fix — an empty key, a device id
	/// that arrived too late, a placement that does not exist, a product the paywall does not sell.
	/// Each cause appears once. Print it in DEBUG, ship it to Crashlytics, or assert on it in a test.
	var configurationIssues: [String] {
		ConfigurationIssues.shared.all
	}

	// MARK: - PremiumServicing: restore and purchase.

	/// StoreKit restore, then the same barrier `refresh()` runs, then the caller hears about it.
	/// Nothing is left for the caller to chase: by the time `completion` fires, `isPremium` is
	/// already the answer. This is the defect the rewrite exists for — `Subtitle Video Translator`
	/// returned success from its own restore and left premium off until the next launch.
	func restore(completion: @escaping (RestoreOutcome) -> Void) {
		guard let apple else {
			DispatchQueue.main.async { completion(.failed) }
			return
		}
		// PM-02: the paywall the restore was started from is still on screen, so the barrier behind
		// it gets the impatient deadline.
		let deadline = waitingTimeout
		Task { [weak self] in
			// No timeout around this one on purpose: StoreKit may be showing an account prompt,
			// and there is no continuation to leak — the deadline guard belongs to the sources.
			let outcome = await apple.restore()
			debugLog(tag: Self.tag, "restore → \(outcome)")
			await self?.resolveBoth(localPurchase: outcome == .restored, timeout: deadline)
			DispatchQueue.main.async { completion(outcome) }
		}
	}

	/// Buys through Adapty and settles the state the same way `restore` does — one resolve, one
	/// write, one notification — before the completion runs. Not an optimistic flag waiting for
	/// the delegate push to confirm it: a finished verdict.
	func purchase(_ productId: String, placement: String, completion: @escaping (PurchaseOutcome) -> Void) {
		guard let adapty else {
			DispatchQueue.main.async { completion(.failed) }
			return
		}
		// PM-04 row 7: one purchase at a time. A second call while the first is still in flight is
		// refused here, before the SDK sees it — two payment dialogs stacked on each other is the
		// defect, and neither Adapty nor StoreKit stops them from being asked for.
		lock.lock()
		let wasPurchasing = isPurchasing
		isPurchasing = true
		lock.unlock()
		guard !wasPurchasing else {
			DispatchQueue.main.async { completion(.failed) }
			return
		}
		// PM-02: same as `restore` — the user just paid and is watching the paywall wait. And the
		// verdict behind this barrier is held by the mark anyway, so a slow Adapty has nothing to
		// add to it.
		let deadline = waitingTimeout
		Task { [weak self] in
			let outcome: PurchaseOutcome
			// Whether this device just paid for something. Drives the local-purchase mark, which
			// holds premium open against an Adapty denial recorded before the payment landed.
			var didPay = false
			switch await adapty.buy(productId: productId, placement: placement) {
				case .success:
					outcome = .purchased
					didPay = true
				case .cancelled:
					outcome = .cancelled
				case .pending:
					// Ask to Buy waiting for a parent, or a purchase call that never came back inside
					// its deadline. Neither bought nor refused: no access, no error, and no second
					// attempt offered — the answer arrives on its own through the payment queue and
					// the profile push (AD-04 row 1).
					outcome = .pending
				case .unavailable:
					// Permanent for this device, this storefront, or this product: parental controls,
					// a product missing from the store, a promotional offer the store refuses to sign.
					// Falling back to StoreKit would buy that discounted product at full price
					// (AD-04 rows 3 and 5).
					outcome = .unavailable
				case .failed:
					outcome = .failed
				case .retryWithStoreKit:
					// Adapty's own request failed — not the payment. The fallback stays INSIDE the
					// facade: an app that had to buy through StoreKit itself and report back would
					// be a branch leaving the single entrance and returning through the back door.
					// No Apple side wired up means there is no fallback to run, so it is a failure.
					outcome = await self?.apple?.purchase(productId: productId) ?? .failed
					didPay = outcome == .purchased
					// Adapty just failed to serve the purchase, so it does not know about it yet —
					// ask it to upload the local receipt and refresh its profile, closing the window
					// the mark exists to cover. Only when the fallback itself actually succeeded.
					if didPay {
						adapty.syncReceipt()
					}
			}
			if didPay {
				// PM-04 row 14: the placement the money came from, written by the package because it
				// is the only side that has both halves — the app knows the placement but not that
				// Apple charged, the Adapty layer knows neither once the fallback took over. Same
				// `didPay` as the mark above on purpose: one condition, not two that drift apart.
				adapty.setProfileValue(value: placement, key: "purchasePlace")
			}
			debugLog(tag: Self.tag, "purchase '\(productId)' on '\(placement)' → \(outcome), didPay \(didPay)")
			// PM-10 rows 3-4: the mark goes on the level the map ties this product to — the same for
			// Adapty's purchase and the StoreKit fallback, since both set `didPay`.
			let purchasedLevel = didPay ? self?.productLevels[productId] : nil
			await self?.resolveBoth(localPurchase: didPay, purchasedLevel: purchasedLevel, timeout: deadline)
			self?.endPurchase()
			DispatchQueue.main.async { completion(outcome) }
		}
	}

	/// The single exit of `purchase` — bought, cancelled, failed and the StoreKit fallback all come
	/// through here, so a finished purchase can never leave the next one blocked.
	private func endPurchase() {
		lock.lock()
		isPurchasing = false
		lock.unlock()
	}

	/// One line per product in the list a paywall is about to draw — what it will actually show and
	/// which of the three sources answered for it, PM-07's merge made concrete. Region/storefront is
	/// not in `PremiumProduct` on purpose: it is `StoreKit.Product`'s own pricing-locale field
	/// (`StoreKitService.describe(_:)` logs it at the raw fetch), and this facade type stays free of
	/// a StoreKit import so it keeps compiling against every `Checks/` script that never links the
	/// real SDK.
	private static func describe(_ product: PremiumProduct, source: String) -> String {
		let period = product.subscriptionPeriod.map { "\($0.numberOfUnits) \($0.unit.rawValue)" } ?? "none"
		let offer = product.introductoryOffer.map {
			"\($0.paymentMode.rawValue) \($0.numberOfPeriods)×\($0.period.numberOfUnits) \($0.period.unit.rawValue) at \($0.localizedPrice ?? $0.price.description)"
		} ?? "none"
		return "\(product.id): \(product.localizedPrice ?? "nil") (\(product.price) \(product.currencyCode ?? "?")), period \(period), intro \(offer), source \(source)"
	}

	// MARK: - PremiumServicing: active subscriptions.

	/// PM-09. Read-only on purpose: nothing here goes through `askAdapty` or `apply`, so no generation
	/// number is taken, nothing is written to the store and nobody is notified — a profile that
	/// disagrees with the verdict (a promo, a local purchase) is none of this operation's business.
	///
	/// The deadline is the screen one, `waitingTimeout`, like `purchase` and `restore`; the loser of
	/// `withTimeout` is dropped by its single-resume guard, so the callback below fires once either way.
	func activeSubscriptionIds(completion: @escaping (Set<String>?) -> Void) {
		// An inactive layer is "I do not know" at once. Asking it would cost the whole deadline for an
		// answer that cannot come.
		guard let adapty, adapty.isActive else {
			debugLog(tag: Self.tag, level: .error, "activeSubscriptionIds: the Adapty layer is inactive — nil without asking")
			DispatchQueue.main.async { completion(nil) }
			return
		}
		let deadline = waitingTimeout
		Task {
			// `withTimeout` is `nil` when the deadline won, and `profile()` is `nil` when Adapty gave
			// none — the same answer to this question, so one `flatMap` folds both.
			let profile = await withTimeout(deadline) { await adapty.profile() }.flatMap { $0 }
			guard let profile else {
				debugLog(tag: Self.tag, level: .error, "activeSubscriptionIds: no profile from Adapty within \(deadline)s (timeout or no answer) — nil")
				DispatchQueue.main.async { completion(nil) }
				return
			}
			// The id is the vendor product id the subscription carries, not the dictionary key, and
			// `isActive` is Adapty's own flag with no rule of ours on top: a grace period is active, a
			// date in the past on an active one changes nothing.
			let ids = Set(profile.subscriptions.values.filter(\.isActive).map(\.vendorProductId))
			debugLog(tag: Self.tag, "activeSubscriptionIds: \(ids.count) active subscription id(s)")
			DispatchQueue.main.async { completion(ids) }
		}
	}

	// MARK: - PremiumServicing: prices.
	// Two sources, one list: Adapty says WHICH products are on the placement (it owns the paywall),
	// StoreKit says what they cost (it owns the storefront). Adapty's price is what its dashboard
	// last synced; the store's is what the user is actually charged, so the store wins whenever it
	// answers.

	func product(_ productId: String, placement: String, completion: @escaping (PremiumProduct?) -> Void) {
		products(placement: placement) { completion($0.first { $0.id == productId }) }
	}

	/// PM-07 row 12: `isActive` is asked for here, not inferred. A layer that never came up answers
	/// `.notReady` about every placement — letter for letter what a live layer says while its paywall
	/// is still on the way — so the fallback below cannot tell the two apart on its own. The fallback
	/// is for "the paywall did not load"; a layer that is off for the run sells nothing at all,
	/// because `AdaptyService.buyProduct` refuses on this same flag, and pricing the configured ids
	/// there would draw a paywall of real prices with every button dead. An empty list is the honest
	/// answer, and it is the answer an app shipped without monetisation wants anyway.
	func products(placement: String, completion: @escaping ([PremiumProduct]) -> Void) {
		guard let adapty, adapty.isActive else {
			DispatchQueue.main.async { completion([]) }
			return
		}
		let apple = self.apple
		let productIds = self.productIds
		let priceCache = self.priceCache
		Task {
			let listed: [PremiumProduct]
			switch await adapty.products(placement: placement) {
				case .products(let products):
					listed = products
				case .notReady:
					debugLog(tag: Self.tag, "'\(placement)' has no paywall yet — pricing the configured ids from the store")
					listed = []
				case .failed:
					debugLog(tag: Self.tag, level: .error, "Adapty could not list the products of '\(placement)' — pricing the configured ids from the store")
					listed = []
			}
			if listed.isEmpty {
				// The placement did not load — an unloaded paywall must not leave a screen with no
				// prices at all. Fall back to the ids handed to `init` and price them from the store
				// directly; an id the store also stayed silent about falls back to the price cache,
				// and one the cache never saw either is simply not in the result.
				let fresh = await apple?.products(ids: productIds) ?? [:]
				let merged = await priceCache.merge(fresh: fresh)
				let fromCache = await priceCache.cached(ids: productIds.subtracting(merged.keys))
				for product in merged.values {
					debugLog(tag: Self.tag, Self.describe(product, source: "StoreKit"))
				}
				for product in fromCache.values {
					debugLog(tag: Self.tag, Self.describe(product, source: "PriceCache"))
				}
				DispatchQueue.main.async { completion(Array(merged.values) + Array(fromCache.values)) }
				return
			}
			let ids = Set(listed.map(\.id))
			let fresh = await apple?.products(ids: ids) ?? [:]
			let merged = await priceCache.merge(fresh: fresh)
			let fromCache = await priceCache.cached(ids: ids.subtracting(merged.keys))
			// PM-07: fresh StoreKit beats the price cache beats Adapty's own copy — the store's
			// last-known answer is more accurate than Adapty's, and Adapty is the fallback of last
			// resort, for an id neither this session nor any previous one ever priced.
			let result = listed.map { merged[$0.id] ?? fromCache[$0.id] ?? $0 }
			for product in result {
				let source = merged[product.id] != nil ? "StoreKit" : (fromCache[product.id] != nil ? "PriceCache" : "Adapty")
				debugLog(tag: Self.tag, Self.describe(product, source: source))
			}
			DispatchQueue.main.async { completion(result) }
		}
	}
}
