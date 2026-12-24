import XCTest
@testable import VerodromeKit

/// The player's sound animation choices: off until asked for, never left with no
/// animation to show, and stored without tripping over files from other versions.
final class VisualizerSettingsTests: XCTestCase {
    // MARK: - Defaults and rules

    func testOffByDefaultWithEveryAnimationAvailable() {
        let settings = VisualizerSettings.default
        XCTAssertFalse(settings.isEnabled)
        XCTAssertEqual(settings.styles, Set(VisualizerStyle.allCases))
        XCTAssertEqual(VisualizerStyle.allCases.count, 5)
        XCTAssertEqual(settings.placement, .doubleTap)
        XCTAssertFalse(settings.isRevealed)
        XCTAssertEqual(settings.colorMode, .artwork, "matches the cover until something else is asked for")
        XCTAssertNil(settings.colorHex)
        XCTAssertFalse(settings.showsInArtworkSlot)
        XCTAssertFalse(settings.takesDoubleTap)
        XCTAssertEqual(UserSettings.default.visualizer, .default)
    }

    func testTheLastAnimationCannotBeTurnedOff() {
        var settings = VisualizerSettings.default
        for style in VisualizerStyle.allCases.dropLast() {
            XCTAssertTrue(settings.canDisable(style))
            settings.setStyle(style, enabled: false)
        }
        let last = try! XCTUnwrap(VisualizerStyle.allCases.last)
        XCTAssertEqual(settings.styles, [last])
        XCTAssertFalse(settings.canDisable(last))

        settings.setStyle(last, enabled: false)
        XCTAssertEqual(settings.styles, [last], "still there")

        settings.setStyle(.bars, enabled: true)
        XCTAssertTrue(settings.canDisable(last))
        settings.setStyle(last, enabled: false)
        XCTAssertEqual(settings.styles, [.bars])
    }

    func testAnEmptySelectionIsNeverAccepted() {
        XCTAssertEqual(VisualizerSettings(styles: []).styles, Set(VisualizerStyle.allCases))
    }

    func testWhereTheAnimationShows() {
        var settings = VisualizerSettings(isEnabled: true, placement: .replaceArtwork)
        XCTAssertTrue(settings.showsInArtworkSlot, "always, when it replaces the artwork")
        XCTAssertFalse(settings.takesDoubleTap, "double tap stays with lyrics")

        settings.placement = .doubleTap
        XCTAssertFalse(settings.showsInArtworkSlot, "the cover shows until it is double tapped")
        XCTAssertTrue(settings.takesDoubleTap)
        settings.isRevealed = true
        XCTAssertTrue(settings.showsInArtworkSlot)

        settings.isEnabled = false
        XCTAssertFalse(settings.showsInArtworkSlot, "off means off, whatever was showing before")
        XCTAssertFalse(settings.takesDoubleTap)
    }

    // MARK: - Which animation a track gets

    func testATrackKeepsItsAnimation() {
        let all = Set(VisualizerStyle.allCases)
        for track in ["a", "track-17", "0f3c9a"] {
            let first = VisualizerStyle.pick(from: all, trackID: track, salt: 7)
            XCTAssertEqual(VisualizerStyle.pick(from: all, trackID: track, salt: 7), first)
        }
    }

    func testOnlySelectedAnimationsArePicked() {
        let chosen: Set<VisualizerStyle> = [.ring, .seismograph]
        var seen: Set<VisualizerStyle> = []
        for index in 0..<200 {
            seen.insert(VisualizerStyle.pick(from: chosen, trackID: "track-\(index)", salt: 1))
        }
        XCTAssertEqual(seen, chosen, "both get a turn, and nothing else does")

        XCTAssertEqual(VisualizerStyle.pick(from: [.wave], trackID: "anything", salt: 99), .wave)
    }

    func testEveryAnimationGetsAFairShare() {
        let all = Set(VisualizerStyle.allCases)
        var counts: [VisualizerStyle: Int] = [:]
        for index in 0..<1_000 {
            counts[VisualizerStyle.pick(from: all, trackID: "song-\(index)", salt: 42), default: 0] += 1
        }
        for style in VisualizerStyle.allCases {
            // 200 each if perfectly even.
            XCTAssertGreaterThan(counts[style, default: 0], 120, "\(style)")
        }
    }

    func testANewLaunchDealsAgain() {
        let all = Set(VisualizerStyle.allCases)
        let tracks = (0..<100).map { "song-\($0)" }
        let first = tracks.map { VisualizerStyle.pick(from: all, trackID: $0, salt: 1) }
        let second = tracks.map { VisualizerStyle.pick(from: all, trackID: $0, salt: 2) }
        XCTAssertNotEqual(first, second)
    }

    func testNothingPlayingStillHasAnAnswer() {
        XCTAssertEqual(VisualizerStyle.pick(from: [.pulse, .wave], trackID: nil, salt: 5), .wave)
    }

    // MARK: - Storage

    func testChoicesSurviveSavingAndLoading() throws {
        var settings = VisualizerSettings(
            isEnabled: true,
            placement: .replaceArtwork,
            isRevealed: true,
            colorMode: .single,
            colorHex: "#FF8800"
        )
        settings.setStyle(.wave, enabled: false)
        settings.setStyle(.ring, enabled: false)

        let data = try JSONEncoder().encode(settings)
        XCTAssertEqual(try JSONDecoder().decode(VisualizerSettings.self, from: data), settings)
    }

    func testEachColorChoiceSurvivesSavingAndLoading() throws {
        XCTAssertEqual(VisualizerColorMode.allCases, [.artwork, .single, .blend])
        for mode in VisualizerColorMode.allCases {
            let settings = VisualizerSettings(colorMode: mode)
            let data = try JSONEncoder().encode(settings)
            XCTAssertEqual(try JSONDecoder().decode(VisualizerSettings.self, from: data).colorMode, mode)
        }
    }

    /// The picked color is kept when another choice is made, so going back to One Color
    /// brings it back.
    func testThePickedColorOutlivesAChangeOfMode() throws {
        var settings = VisualizerSettings(colorMode: .single, colorHex: "#3366CC")
        settings.colorMode = .blend
        let data = try JSONEncoder().encode(settings)
        XCTAssertEqual(try JSONDecoder().decode(VisualizerSettings.self, from: data).colorHex, "#3366CC")
    }

    func testChoicesSavedBeforeColorsMatchTheArtwork() throws {
        let json = #"{"isEnabled":true,"styles":["ring"],"placement":"replaceArtwork","isRevealed":false}"#
        let settings = try JSONDecoder().decode(VisualizerSettings.self, from: Data(json.utf8))
        XCTAssertEqual(settings.colorMode, .artwork)
        XCTAssertNil(settings.colorHex)
        XCTAssertTrue(settings.isEnabled, "and nothing else is lost")
    }

    /// White used to be the default and was saved without anyone choosing it.
    func testTheOldWhiteDefaultBecomesTheNewOne() throws {
        let json = ##"{"isEnabled":true,"styles":["ring"],"placement":"replaceArtwork","colorMode":"white","colorHex":"#3366CC"}"##
        let settings = try JSONDecoder().decode(VisualizerSettings.self, from: Data(json.utf8))
        XCTAssertEqual(settings.colorMode, .artwork)
        XCTAssertEqual(settings.colorHex, "#3366CC", "a color picked earlier is still there for One Color")
        XCTAssertEqual(settings.styles, [.ring])
        XCTAssertEqual(settings.placement, .replaceArtwork)
    }

    func testAnAnimationFromAnotherVersionIsSkipped() throws {
        let json = #"{"isEnabled":true,"styles":["ring","hologram"],"placement":"replaceArtwork"}"#
        let settings = try JSONDecoder().decode(VisualizerSettings.self, from: Data(json.utf8))
        XCTAssertTrue(settings.isEnabled)
        XCTAssertEqual(settings.styles, [.ring])
        XCTAssertEqual(settings.placement, .replaceArtwork)
    }

    func testUnreadableChoicesFallBackToTheDefaults() throws {
        let json = #"{"styles":["hologram"],"placement":"onTheCeiling","colorMode":"ultraviolet"}"#
        let settings = try JSONDecoder().decode(VisualizerSettings.self, from: Data(json.utf8))
        XCTAssertEqual(settings.styles, Set(VisualizerStyle.allCases))
        XCTAssertEqual(settings.placement, .doubleTap)
        XCTAssertEqual(settings.colorMode, .artwork)
        XCTAssertFalse(settings.isEnabled)

        XCTAssertEqual(try JSONDecoder().decode(VisualizerSettings.self, from: Data("{}".utf8)), .default)
    }

    func testSettingsSavedBeforeThisFeatureStillLoad() throws {
        // What an older version wrote: everything but the new key.
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(UserSettings.default)) as? [String: Any]
        )
        XCTAssertNotNil(object.removeValue(forKey: "visualizer"))
        let old = try JSONSerialization.data(withJSONObject: object)
        XCTAssertEqual(try JSONDecoder().decode(UserSettings.self, from: old).visualizer, .default)
    }

    @MainActor
    func testTheStoreKeepsTheChoicesAcrossLaunches() throws {
        let suiteName = "VisualizerSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.visualizer, .default)
        store.visualizer.isEnabled = true
        store.visualizer.placement = .replaceArtwork
        store.visualizer.setStyle(.bars, enabled: false)
        store.visualizer.colorMode = .single
        store.visualizer.colorHex = "#22AA66"
        store.save()

        let relaunched = SettingsStore(defaults: defaults)
        XCTAssertTrue(relaunched.visualizer.isEnabled)
        XCTAssertEqual(relaunched.visualizer.placement, .replaceArtwork)
        XCTAssertEqual(relaunched.visualizer.styles, Set(VisualizerStyle.allCases).subtracting([.bars]))
        XCTAssertEqual(relaunched.visualizer.colorMode, .single)
        XCTAssertEqual(relaunched.visualizer.colorHex, "#22AA66")
        XCTAssertEqual(relaunched.loadUserSettings().visualizer, relaunched.visualizer)
    }
}
