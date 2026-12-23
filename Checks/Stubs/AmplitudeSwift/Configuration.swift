//
//  Configuration.swift
//  IntegrationKit — Checks/Stubs/AmplitudeSwift
//
//  Stand-in for `Configuration` (Amplitude-Swift 1.20.x). A class, as in the SDK: the switch the
//  package flips on a running instance is read back through it.
//

import Foundation

public final class Configuration {
	public let apiKey: String
	public var optOut = false
	public var storageProvider: any Storage { StubStorage.events }
	public var identifyStorageProvider: any Storage { StubStorage.identifies }

	public init(apiKey: String) {
		self.apiKey = apiKey
	}
}
