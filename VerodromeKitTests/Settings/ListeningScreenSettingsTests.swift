import XCTest
@testable import VerodromeKit

/// The iPhone's listening screens: on until turned off, never left with none to show, and
/// stored without tripping over files from other versions.
final class ListeningScreenSettingsTests: XCTestCase {
    func testOnByDefaultWithAllFiveScreens() {
        let settings = ListeningScreenSettings.default
        XCTAssertTrue(settings.isEnabled)
        XCTAssertEqual(ListeningScreen.allCases.count, 5)
        XCTAssertEqual(settings.screens, Set(ListeningScreen.allCases))
        XCTAssertFalse(settings.separatesSideways)
        XCTAssertEqual(settings.change, .everySong)
    }

    func testCyclesThroughTheSelectionInOrder() {
        let settings = ListeningScreenSettings(screens: [.colors, .cover, .record])
        XCTAssertEqual((0..<5).map { settings.screen(atStep: $0, sideways: false) }, [.cover, .record, .colors, .cover, .record])
        XCTAssertEqual(settings.screen(atStep: -1, sideways: false), .colors)
    }

    func testOneScreenIsAlwaysThatOne() {
        let settings = ListeningScreenSettings(screens: [.clock])
        XCTAssertEqual(Set((0..<7).map { settings.screen(atStep: $0, sideways: false) }), [.clock])
    }

    func testTheLastScreenCannotBeTakenOut() {
        var settings = ListeningScreenSettings(screens: [.clock, .sound])
        settings.setScreen(.clock, enabled: false, sideways: false)
        XCTAssertFalse(settings.canDisable(.sound, sideways: false))
        settings.setScreen(.sound, enabled: false, sideways: false)
        XCTAssertEqual(settings.screens, [.sound])
        XCTAssertEqual(ListeningScreenSettings(screens: []).screens, Set(ListeningScreen.allCases))
    }

    func testSidewaysFollowsUntilItIsSeparated() {
        var settings = ListeningScreenSettings(screens: [.cover, .clock])
        XCTAssertEqual(settings.selection(sideways: true), [.cover, .clock])

        settings.separatesSideways = true
        XCTAssertEqual(settings.selection(sideways: true), [.cover, .clock], "starts as a copy")
        settings.setScreen(.cover, enabled: false, sideways: true)
        XCTAssertEqual(settings.screen(atStep: 0, sideways: true), .clock)
        XCTAssertEqual(settings.screens, [.cover, .clock], "upright keeps its own")

        settings.separatesSideways = false
        XCTAssertEqual(settings.selection(sideways: true), [.cover, .clock])
    }

    func testHowLongTheScreenStaysOn() {
        let wake = ListeningScreenWake.automatic
        XCTAssertEqual(wake.limit(isCharging: true, isLowPower: true), .infinity)
        XCTAssertEqual(wake.limit(isCharging: false, isLowPower: false), ListeningScreenWake.batteryLimit)
        XCTAssertEqual(wake.limit(isCharging: false, isLowPower: true), 0)
        XCTAssertEqual(ListeningScreenWake.always.limit(isCharging: false, isLowPower: true), .infinity)
        XCTAssertEqual(ListeningScreenWake.never.limit(isCharging: true, isLowPower: false), 0)
    }

    func testRoundTrip() throws {
        let settings = ListeningScreenSettings(
            isEnabled: false, screens: [.record], sidewaysScreens: [.clock, .sound],
            change: .everyFiveMinutes, delay: .oneMinute, opensWhenTurned: false, wake: .always
        )
        let data = try JSONEncoder().encode(settings)
        XCTAssertEqual(try JSONDecoder().decode(ListeningScreenSettings.self, from: data), settings)
    }

    func testUnknownNamesFallBackToDefaults() throws {
        let json = #"{"screens":["hologram"],"sidewaysScreens":["hologram"],"change":"never","delay":7,"wake":"maybe"}"#
        let settings = try JSONDecoder().decode(ListeningScreenSettings.self, from: Data(json.utf8))
        XCTAssertEqual(settings, .default)
    }

    @MainActor
    func testStoredWithTheOtherSettings() throws {
        let suiteName = "ListeningScreenSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let snapshotKey = "com.verodrome.settings.snapshot.v1"

        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.listeningScreens, .default)
        store.listeningScreens.isEnabled = false
        store.save()
        XCTAssertFalse(SettingsStore(defaults: defaults).listeningScreens.isEnabled)

        // An update from a version without the setting turns the screens on.
        var blob = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: snapshotKey))) as? [String: Any]
        )
        XCTAssertNotNil(blob.removeValue(forKey: "listeningScreens"))
        defaults.set(try JSONSerialization.data(withJSONObject: blob), forKey: snapshotKey)
        XCTAssertEqual(SettingsStore(defaults: defaults).listeningScreens, .default)
    }
}
