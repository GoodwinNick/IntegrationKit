//
//  StatisticsSwitch.swift
//  IntegrationKit
//

import Foundation

/// The user's answer to "may this app send statistics", as the app last gave it in this process. On
/// until the app says otherwise. The package does not store it: the app owns the setting and says it on
/// every launch.
enum StatisticsSwitch {
	private static let lock = NSLock()
	private static var enabled = true

	static var isEnabled: Bool {
		get { lock.withLock { enabled } }
		set { lock.withLock { enabled = newValue } }
	}
}
