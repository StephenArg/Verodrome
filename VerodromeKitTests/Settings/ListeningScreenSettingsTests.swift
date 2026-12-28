import XCTest
@testable import VerodromeKit

/// The iPhone's listening screens: on until turned off, never left with none to show, and
/// stored without tripping over files from other versions.
final class ListeningScreenSettingsTests: XCTestCase {
    func testOnByDefaultWithAllScreens() {
        let settings = ListeningScreenSettings.default
        XCTAssertTrue(settings.isEnabled)
        XCTAssertEqual(settings.screens, Set(ListeningScreen.allCases))
        XCTAssertEqual(ListeningScreen.allCases.filter(\.showsLyrics), [.wall, .stars, .turntable])
        XCTAssertFalse(settings.separatesSideways)
        XCTAssertTrue(settings.showsUpright)
        XCTAssertTrue(settings.showsControls)
        XCTAssertFalse(settings.staysWhenTouched)
        XCTAssertEqual(settings.change, .everySong)
        XCTAssertEqual(settings.delay.rawValue, 45)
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
        XCTAssertEqual(settings.selection(sideways: true), [.clock])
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
            isEnabled: false, screens: [.record], sidewaysScreens: [.clock, .stars],
            showsUpright: false, showsControls: false, change: .everyFiveMinutes, delay: .oneMinute,
            opensWhenTurned: false, staysWhenTouched: true, wake: .always
        )
        let data = try JSONEncoder().encode(settings)
        XCTAssertEqual(try JSONDecoder().decode(ListeningScreenSettings.self, from: data), settings)
    }

    func testUnknownNamesFallBackToDefaults() throws {
        let json = #"{"screens":["hologram"],"sidewaysScreens":["hologram"],"change":"never","delay":20,"wake":"maybe"}"#
        let settings = try JSONDecoder().decode(ListeningScreenSettings.self, from: Data(json.utf8))
        XCTAssertEqual(settings, .default)
    }

    /// A selection saved before the lyric screens existed gets them once, and they can then
    /// be taken out for good.
    func testNewScreensStartOutOn() throws {
        let json = #"{"screens":["cover","clock"],"sidewaysScreens":["sound"]}"#
        var settings = try JSONDecoder().decode(ListeningScreenSettings.self, from: Data(json.utf8))
        XCTAssertEqual(settings.screens, [.cover, .clock, .wall, .stars, .turntable])
        XCTAssertEqual(settings.sidewaysScreens, [.sound, .wall, .stars, .turntable])

        settings.setScreen(.wall, enabled: false, sideways: false)
        settings.setScreen(.stars, enabled: false, sideways: true)
        let again = try JSONDecoder().decode(ListeningScreenSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(again.screens, [.cover, .clock, .stars, .turntable])
        XCTAssertEqual(again.sidewaysScreens, [.sound, .wall, .turntable])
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

    // MARK: - Which screen shows

    /// The screens that `lyrics.count` songs in a row get, one song each.
    private func screens(
        _ settings: ListeningScreenSettings, for lyrics: [ListeningScreenRotation.Lyrics]
    ) -> [ListeningScreen] {
        var rotation = ListeningScreenRotation()
        return lyrics.map {
            rotation.play(UUID(), change: settings.change)
            rotation.settle(settings, sideways: false, lyrics: $0)
            return rotation.current
        }
    }

    func testGoesThroughTheSelectionInOrder() {
        let settings = ListeningScreenSettings(screens: [.colors, .cover, .record])
        XCTAssertEqual(screens(settings, for: Array(repeating: .none, count: 5)), [.cover, .record, .colors, .cover, .record])
        XCTAssertEqual(screens(ListeningScreenSettings(screens: [.clock]), for: [.none, .timed, .none]), [.clock, .clock, .clock])
    }

    func testLyricScreensOnlyShowForSongsWithLyrics() {
        let settings = ListeningScreenSettings(screens: [.sound, .wall, .stars])
        XCTAssertEqual(
            screens(settings, for: [.none, .timed, .timed, .none, .none, .timed]),
            [.sound, .wall, .stars, .sound, .sound, .wall]
        )
    }

    func testOtherSongsGetARandomScreenWhenOnlyLyricScreensAreSelected() {
        let settings = ListeningScreenSettings(screens: [.wall, .stars])
        var seen: Set<ListeningScreen> = []
        for _ in 0..<40 {
            let shown = screens(settings, for: [.none, .none, .timed, .none, .timed])
            XCTAssertFalse(shown[0].showsLyrics)
            XCTAssertFalse(shown[1].showsLyrics)
            XCTAssertNotEqual(shown[0], shown[1], "a new song brings another one")
            XCTAssertEqual(shown[2], .wall)
            XCTAssertEqual(shown[4], .stars, "the round carries on where it was")
            seen.formUnion([shown[0], shown[1], shown[3]])
        }
        XCTAssertEqual(seen, Set(ListeningScreen.allCases.filter { !$0.showsLyrics }))
    }

    func testWaitsForLyricsBeforeChanging() {
        let settings = ListeningScreenSettings(screens: [.cover, .wall])
        var rotation = ListeningScreenRotation()
        rotation.play(UUID(), change: .everySong)
        rotation.settle(settings, sideways: false, lyrics: .none)
        XCTAssertEqual(rotation.current, .cover)

        rotation.play(UUID(), change: .everySong)
        rotation.settle(settings, sideways: false, lyrics: .loading)
        XCTAssertEqual(rotation.current, .cover)
        rotation.settle(settings, sideways: false, lyrics: .timed)
        XCTAssertEqual(rotation.current, .wall)

        // Nothing to wait for when none of the selected screens shows lyrics.
        let plain = ListeningScreenSettings(screens: [.clock, .sound])
        rotation.play(UUID(), change: .everySong)
        rotation.settle(plain, sideways: false, lyrics: .loading)
        XCTAssertEqual(rotation.current, .clock)
    }

    func testOpeningBeforeTheLyricsAreThere() {
        let song = UUID()
        var rotation = ListeningScreenRotation()
        let lyricsOnly = ListeningScreenSettings(screens: [.stars])
        rotation.play(song, change: .everySong)
        rotation.settle(lyricsOnly, sideways: false, lyrics: .loading, isOpening: true)
        XCTAssertFalse(rotation.current.showsLyrics)
        rotation.settle(lyricsOnly, sideways: false, lyrics: .timed)
        XCTAssertEqual(rotation.current, .stars, "the stand-in makes way for the one selected")

        // One the user selected stays, even if lyrics arrive after all.
        rotation = ListeningScreenRotation()
        let both = ListeningScreenSettings(screens: [.clock, .stars])
        rotation.play(song, change: .everySong)
        rotation.settle(both, sideways: false, lyrics: .loading, isOpening: true)
        rotation.settle(both, sideways: false, lyrics: .timed)
        XCTAssertEqual(rotation.current, .clock)
    }

    func testChangingByTheClockInsteadOfTheSong() {
        let settings = ListeningScreenSettings(screens: [.cover, .clock, .turntable], change: .everyMinute)
        var rotation = ListeningScreenRotation()
        func settle(_ lyrics: ListeningScreenRotation.Lyrics) -> ListeningScreen {
            rotation.settle(settings, sideways: false, lyrics: lyrics)
            return rotation.current
        }
        rotation.play(UUID(), change: settings.change)
        XCTAssertEqual(settle(.timed), .cover)
        rotation.play(UUID(), change: settings.change)
        XCTAssertEqual(settle(.timed), .cover, "a new song alone changes nothing")
        rotation.moveOn()
        XCTAssertEqual(settle(.timed), .clock)
        rotation.moveOn()
        XCTAssertEqual(settle(.timed), .turntable)
        rotation.play(UUID(), change: settings.change)
        XCTAssertEqual(settle(.none), .cover, "no lyrics to show, so it can't stay")
    }

    func testTurningThePhoneKeepsAScreenThatSuitsBothWays() {
        let settings = ListeningScreenSettings(screens: [.cover, .clock], sidewaysScreens: [.clock, .sound])
        var rotation = ListeningScreenRotation()
        rotation.settle(settings, sideways: false, lyrics: .none)
        XCTAssertEqual(rotation.current, .cover)
        rotation.settle(settings, sideways: true, lyrics: .none)
        XCTAssertEqual(rotation.current, .clock)
        rotation.settle(settings, sideways: false, lyrics: .none)
        XCTAssertEqual(rotation.current, .clock)
    }
}
