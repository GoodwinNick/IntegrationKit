#!/bin/sh
# AdaptyService self-check — PM-07 rows 8 and 10, PM-04 row 8. No XCTest, no Xcode project.
# First time `AdaptyService.swift` itself compiles inside a check: the `Adapty` stub grows past the
# single `AdaptyProfile` type the other checks need, into the paywall/product/profile-parameters
# surface `AdaptyService` actually calls.
#
# A non-zero exit here is the expected, healthy outcome until the paywall retry and the StoreKit
# fallback are implemented — this script still uses `set -e` and exits non-zero on a genuine compile
# failure, same as every other check.
set -e
cd "$(dirname "$0")/.."
work="${TMPDIR:-/tmp}/adapty-service-check"
rm -rf "$work"
mkdir -p "$work"
swiftc -emit-module -emit-library -static \
	-module-name Adapty \
	-emit-module-path "$work/Adapty.swiftmodule" \
	-o "$work/libAdapty.a" \
	Checks/Stubs/Adapty/AdaptyProfile.swift \
	Checks/Stubs/Adapty/AdaptyError.swift \
	Checks/Stubs/Adapty/AdaptyConfiguration.swift \
	Checks/Stubs/Adapty/AdaptyRemoteConfig.swift \
	Checks/Stubs/Adapty/AdaptyFlow.swift \
	Checks/Stubs/Adapty/AdaptySubscriptionPeriod.swift \
	Checks/Stubs/Adapty/AdaptySubscriptionOfferType.swift \
	Checks/Stubs/Adapty/AdaptySubscriptionOffer.swift \
	Checks/Stubs/Adapty/AdaptyPaywallProduct.swift \
	Checks/Stubs/Adapty/AdaptyPromotedProduct.swift \
	Checks/Stubs/Adapty/AdaptyPurchaseResult.swift \
	Checks/Stubs/Adapty/AdaptyUnfinishedTransaction.swift \
	Checks/Stubs/Adapty/AdaptyInstallationDetails.swift \
	Checks/Stubs/Adapty/AdaptyExternalAttributionProvider.swift \
	Checks/Stubs/Adapty/AdaptyIntegrationIdentifier.swift \
	Checks/Stubs/Adapty/AdaptyProfileParameters.swift \
	Checks/Stubs/Adapty/AdaptyDelegate.swift \
	Checks/Stubs/Adapty/Adapty.swift
# Since 0.8.0 `AdaptyService` reads a successful purchase's transaction and hands a verified one to
# `FirebaseAnalyticsMirror` (FA-04), so the mirror and the two Firebase stub modules it imports are
# part of this slice.
swiftc -emit-module -emit-library -static \
	-module-name FirebaseCore \
	-emit-module-path "$work/FirebaseCore.swiftmodule" \
	-o "$work/libFirebaseCore.a" \
	Checks/Stubs/FirebaseCrashlytics/FirebaseApp.swift
swiftc -emit-module -emit-library -static \
	-module-name FirebaseAnalytics \
	-emit-module-path "$work/FirebaseAnalytics.swiftmodule" \
	-o "$work/libFirebaseAnalytics.a" \
	Checks/Stubs/FirebaseAnalytics/Analytics.swift
swiftc -o "$work/check" -I "$work" -L "$work" -lAdapty -lFirebaseCore -lFirebaseAnalytics \
	Checks/Cases/AdaptyServiceCheck.swift \
	Sources/IntegrationKit/Support/LogLevel.swift \
	Sources/IntegrationKit/Support/DebugLog.swift \
	Sources/IntegrationKit/Support/StatisticsSwitch.swift \
	Sources/IntegrationKit/Support/ConfigurationIssues.swift \
	Sources/IntegrationKit/Firebase/FirebaseAnalyticsMirror.swift \
	Sources/IntegrationKit/Support/SingleResume.swift \
	Sources/IntegrationKit/Support/WithTimeout.swift \
	Sources/IntegrationKit/Amplitude/AnalyticsTracking.swift \
	Sources/IntegrationKit/Adapty/PurchaseVerdict.swift \
	Sources/IntegrationKit/Adapty/AdaptyProductsAnswer.swift \
	Sources/IntegrationKit/Adapty/AdaptyDeadlines.swift \
	Sources/IntegrationKit/Adapty/AdaptyServicing.swift \
	Sources/IntegrationKit/Adapty/AdaptyService.swift \
	Sources/IntegrationKit/Premium/Protocols/AdaptyPremiumProviding.swift \
	Sources/IntegrationKit/Premium/Models/PaywallState.swift \
	Sources/IntegrationKit/Premium/Models/RemoteValue.swift \
	Sources/IntegrationKit/Premium/Models/PremiumProduct.swift \
	Sources/IntegrationKit/Premium/Models/PremiumProduct+Adapty.swift \
	Sources/IntegrationKit/Premium/Models/PremiumPeriod.swift \
	Sources/IntegrationKit/Premium/Models/PremiumPeriod+Adapty.swift \
	Sources/IntegrationKit/Premium/Models/PremiumOffer.swift \
	Sources/IntegrationKit/Premium/Models/PremiumOffer+Adapty.swift \
	Sources/IntegrationKit/Premium/Helpers/StorePrice.swift
exec "$work/check"
