//
//  Storage.swift
//  IntegrationKit — Checks/Stubs/AmplitudeSwift
//
//  Stand-in for the SDK's `Storage` (Amplitude-Swift 1.20.x): what the package reads, writes and
//  resets in the two stores of an instance. As in the SDK, `reset()` takes the ids along with the
//  events, and the stores of one API key are the same between launches.
//

import Foundation

public enum StorageKey: String, CaseIterable {
	case EVENTS = "events"
	case USER_ID = "user_id"
	case DEVICE_ID = "device_id"
}

public protocol Storage {
	func write(key: StorageKey, value: Any?) throws
	func read<T>(key: StorageKey) -> T?
	func reset()
}

public final class StubStorage: Storage {
	public static let events = StubStorage()
	public static let identifies = StubStorage()

	public var queued: [String] = []
	public var values: [String: Any] = [:]

	public func write(key: StorageKey, value: Any?) throws { values[key.rawValue] = value }
	public func read<T>(key: StorageKey) -> T? { key == .EVENTS ? queued as? T : values[key.rawValue] as? T }
	public func reset() {
		queued = []
		values = [:]
	}
}
