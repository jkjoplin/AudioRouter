import XCTest
@testable import audio_router

// XCTest (not swift-testing) so `swift test` works with the Command Line Tools
// toolchain, which does not ship the `Testing` module. Covers the pure logic that
// can be verified without real audio hardware / TCC permissions.
final class HotkeyModifierTests: XCTestCase {
    // Device-dependent CGEventFlags bits.
    private let rAlt: UInt64 = 0x40
    private let lAlt: UInt64 = 0x20
    private let rCmd: UInt64 = 0x10
    private let anyAlt: UInt64 = 0x0008_0000
    private let fnBit: UInt64 = 0x0080_0000

    func testRightOptionMatchesOnlyRightSide() {
        XCTAssertTrue(HotkeyModifier.rightOption.matches(rawFlags: rAlt | anyAlt))
        XCTAssertFalse(HotkeyModifier.rightOption.matches(rawFlags: lAlt | anyAlt))
        XCTAssertFalse(HotkeyModifier.rightOption.matches(rawFlags: 0))
    }

    func testLeftOptionMatchesOnlyLeftSide() {
        XCTAssertTrue(HotkeyModifier.leftOption.matches(rawFlags: lAlt | anyAlt))
        XCTAssertFalse(HotkeyModifier.leftOption.matches(rawFlags: rAlt | anyAlt))
    }

    func testEitherOptionMatchesCoalescedBit() {
        XCTAssertTrue(HotkeyModifier.option.matches(rawFlags: anyAlt))
        XCTAssertFalse(HotkeyModifier.option.matches(rawFlags: rCmd))
    }

    func testFnMatchesSecondaryFnBit() {
        XCTAssertTrue(HotkeyModifier.fn.matches(rawFlags: fnBit))
        XCTAssertFalse(HotkeyModifier.fn.matches(rawFlags: anyAlt))
    }

    func testModifierIsCodableViaRawValue() throws {
        let original = HotkeyModifier.rightCommand
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(HotkeyModifier.self, from: data)
        XCTAssertEqual(original, decoded)
    }
}

final class ConfigTests: XCTestCase {
    func testHotkeyBindingRoundTrips() throws {
        let binding = HotkeyBinding(modifier: .rightOption, deviceUID: "Klipsch-USB-UID")
        let data = try JSONEncoder().encode(binding)
        let decoded = try JSONDecoder().decode(HotkeyBinding.self, from: data)
        XCTAssertEqual(binding, decoded)
    }

    func testAppConfigDecodesLegacyFileWithoutVersionOrBindings() throws {
        // The prototype's routes.json had only routes + lastUpdated.
        let legacy = """
        { "routes": [ { "appBundleID": "com.spotify.client", "deviceUID": "Klipsch", "volume": 0.9 } ],
          "lastUpdated": 0 }
        """.data(using: .utf8)!
        let config = try JSONDecoder().decode(AppConfig.self, from: legacy)
        XCTAssertEqual(config.version, 1)
        XCTAssertEqual(config.routes.count, 1)
        XCTAssertEqual(config.routes.first?.appBundleID, "com.spotify.client")
        XCTAssertEqual(config.routes.first?.volume, 0.9)
        XCTAssertTrue(config.hotkeyBindings.isEmpty)
    }

    func testAppConfigRoundTripsRoutesAndBindings() throws {
        let config = AppConfig(
            routes: [RouteConfig(appBundleID: "com.apple.Music", appName: "Music", deviceUID: "dev", volume: 1.0)],
            hotkeyBindings: [HotkeyBinding(modifier: .rightOption, deviceUID: "dev")]
        )
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        XCTAssertEqual(decoded.routes.count, 1)
        XCTAssertEqual(decoded.hotkeyBindings.count, 1)
        XCTAssertEqual(decoded.hotkeyBindings.first?.modifier, .rightOption)
    }

    func testRouteConfigIdentifierPrefersBundleID() {
        XCTAssertEqual(RouteConfig(appBundleID: "com.x", appName: "X", deviceUID: "d").appIdentifier, "com.x")
        XCTAssertEqual(RouteConfig(appBundleID: nil, appName: "X", deviceUID: "d").appIdentifier, "X")
    }
}

final class DeviceVolumeMappingTests: XCTestCase {
    func testVolumeStepsMatchMacOSConvention() {
        XCTAssertEqual(DeviceVolume.step, 1.0 / 16.0, accuracy: 0.0001)
        XCTAssertEqual(DeviceVolume.fineStep, 1.0 / 64.0, accuracy: 0.0001)
    }
}

final class InstalledAppEnumeratorTests: XCTestCase {
    /// The picker routes installed apps by bundle ID (the macOS-26 tap target). This locks
    /// the exclusion to bundle-ID keying — a regression that matched on display name, or
    /// dropped the bundle ID, would dead-end the route and fail here.
    func testCandidatesExcludeAlreadyListedByBundleID() {
        let installed = [
            InstalledAppInfo(bundleID: "com.spotify.client", name: "Spotify"),
            InstalledAppInfo(bundleID: "com.apple.Music", name: "Music"),
        ]
        let result = InstalledAppEnumerator.candidates(from: installed,
                                                       excludingIDs: ["com.spotify.client"])
        XCTAssertEqual(result.map(\.bundleID), ["com.apple.Music"])
        // A display name in the exclusion set must NOT remove an app — matching is by ID.
        let byName = InstalledAppEnumerator.candidates(from: installed, excludingIDs: ["Spotify"])
        XCTAssertEqual(byName.count, 2)
    }

    /// `/System/Applications` is always populated on macOS, so a real scan should yield
    /// apps that each carry a non-empty, unique bundle ID.
    func testListReturnsAppsWithUniqueNonEmptyBundleIDs() {
        let apps = InstalledAppEnumerator.list()
        XCTAssertFalse(apps.isEmpty, "Expected at least the system apps to be discovered")
        XCTAssertTrue(apps.allSatisfy { !$0.bundleID.isEmpty })
        XCTAssertEqual(Set(apps.map(\.bundleID)).count, apps.count, "Bundle IDs should be de-duplicated")
    }
}
