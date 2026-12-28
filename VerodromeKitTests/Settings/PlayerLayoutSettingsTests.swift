import XCTest
@testable import VerodromeKit

/// The full-screen player's bottom row and song details.
final class PlayerLayoutSettingsTests: XCTestCase {
    func testStartsAsThePlayerAlwaysWas() {
        let layout = PlayerLayoutSettings.default
        XCTAssertEqual(layout.buttons, [.airPlay, .lyrics, .speed, .share, .playlist, .queue])
        XCTAssertEqual(layout.hiddenButtons, [.sleepTimer])
        XCTAssertTrue(layout.showsFavorite && layout.showsAlbum && layout.showsArtist && layout.showsBadges)
    }

    func testCombiningSwapsThePlaylistButtonForTheSleepTimerWhereItStands() {
        var layout = PlayerLayoutSettings(buttons: [.playlist, .queue, .lyrics])
        layout.setCombined(true)
        XCTAssertEqual(layout.buttons, [.sleepTimer, .queue, .lyrics])
        XCTAssertTrue(layout.hiddenButtons.contains(.playlist))
        layout.setCombined(false)
        XCTAssertEqual(layout.buttons, [.playlist, .queue, .lyrics])
    }

    func testCombiningLeavesTheUsersOwnChoicesAlone() {
        var both = PlayerLayoutSettings(buttons: [.sleepTimer, .playlist])
        both.setCombined(true)
        XCTAssertEqual(both.buttons, [.sleepTimer, .playlist])

        var neither = PlayerLayoutSettings(buttons: [.queue])
        neither.setCombined(true)
        XCTAssertEqual(neither.buttons, [.queue], "a hidden button doesn't bring the other one in")
    }

    func testFewerButtonsAreDrawnLarger() {
        let scales = (1...7).map(PlayerLayoutSettings.iconScale(buttonCount:))
        XCTAssertEqual(scales, scales.sorted(by: >))
        XCTAssertEqual(PlayerLayoutSettings.iconScale(buttonCount: 6), 1, "the usual row keeps its size")
        XCTAssertGreaterThan(PlayerLayoutSettings.iconScale(buttonCount: 5), 1)
    }

    func testStoredNamesFromOtherVersions() throws {
        let json = #"{"buttons":["queue","hologram","queue","share"]}"#
        let layout = try JSONDecoder().decode(PlayerLayoutSettings.self, from: Data(json.utf8))
        XCTAssertEqual(layout.buttons, [.queue, .share])
        XCTAssertTrue(layout.showsArtist)

        let empty = PlayerLayoutSettings(buttons: [], showsFavorite: false, showsBadges: false)
        XCTAssertEqual(try JSONDecoder().decode(PlayerLayoutSettings.self, from: JSONEncoder().encode(empty)), empty)
    }

    @MainActor
    func testStoreKeepsTheRowInStepWithTheCombinedButton() throws {
        let suiteName = "PlayerLayoutSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let snapshotKey = "com.verodrome.settings.snapshot.v1"

        let store = SettingsStore(defaults: defaults)
        store.setCombinesFavoriteAndPlaylists(true)
        store.save()
        XCTAssertEqual(store.playerLayout.buttons, [.airPlay, .lyrics, .speed, .share, .sleepTimer, .queue])
        XCTAssertEqual(SettingsStore(defaults: defaults).playerLayout, store.playerLayout)

        // Updating from a version without the layout, with the buttons already combined.
        var blob = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: snapshotKey))) as? [String: Any]
        )
        XCTAssertNotNil(blob.removeValue(forKey: "playerLayout"))
        defaults.set(try JSONSerialization.data(withJSONObject: blob), forKey: snapshotKey)
        XCTAssertTrue(SettingsStore(defaults: defaults).playerLayout.buttons.contains(.sleepTimer))
    }
}
