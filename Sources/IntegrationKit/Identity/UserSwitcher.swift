//
//  UserSwitcher.swift
//  IntegrationKit
//

import Foundation

/// The one path that changes the user id of a running kit. See `IntegrationKit.switchUser(to:)`.
final class UserSwitcher {
	private static let tag = "UserIdentity"

	/// The id every layer and the Keychain slot agree on. Moves only when a switch is complete.
	private var currentId: String
	private var isSwitching = false
	private let adapty: AdaptyServicing
	private let analytics: AnalyticsTracking
	private let premium: PremiumService
	/// `nil` in a test run.
	private let keychain: KeychainStoring?
	private let appAccount: String

	init(currentId: String, adapty: AdaptyServicing, analytics: AnalyticsTracking, premium: PremiumService, keychain: KeychainStoring?, appAccount: String) {
		self.currentId = currentId
		self.adapty = adapty
		self.analytics = analytics
		self.premium = premium
		self.keychain = keychain
		self.appAccount = appAccount
	}

	@MainActor
	func switchUser(to newId: String) async -> Bool {
		guard !newId.isEmpty else { return false }
		guard newId != currentId else { return true }
		guard !isSwitching else { return false }
		isSwitching = true
		defer { isSwitching = false }
		debugLog(tag: Self.tag, "switching user \(currentId) → \(newId)")
		guard await adapty.switchUser(to: newId) else { return false }
		analytics.setUserId(newId)
		var saved = true
		do {
			try keychain?.write(newId, account: appAccount)
		} catch {
			saved = false
			ConfigurationIssues.shared.record("The new user id was not saved to the Keychain (\(error)) — the next launch starts with the old one", tag: Self.tag)
		}
		await premium.refreshForNewUser()
		if saved {
			currentId = newId
		}
		return saved
	}
}
