//
//  AmplitudeStatisticsPlugin.swift
//  IntegrationKit
//

import AmplitudeSwift

/// Drops every event while statistics are off. `optOut` stops new calls; an event handed over a moment
/// earlier is still on the SDK's own queue, and this is the last place before it is stored for sending.
nonisolated final class AmplitudeStatisticsPlugin: EnrichmentPlugin {
	override func execute(event: BaseEvent) -> BaseEvent? {
		StatisticsSwitch.isEnabled ? event : nil
	}
}
