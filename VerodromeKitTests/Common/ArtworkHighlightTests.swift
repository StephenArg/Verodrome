import XCTest
@testable import VerodromeKit

/// The color picked from a cover for the sound animations: one that is on the cover,
/// shows over a dimmed copy of it, and isn't thrown by grays or stray pixels.
final class ArtworkHighlightTests: XCTestCase {
    private typealias RGB = (red: UInt8, green: UInt8, blue: UInt8)

    private let navy: RGB = (20, 30, 80)
    private let orange: RGB = (240, 130, 30)
    private let white: RGB = (250, 250, 250)

    /// 4096 pixels, the size covers are sampled at, split by share.
    private func cover(_ parts: [(RGB, share: Double)], alpha: UInt8 = 255) -> [UInt8] {
        parts.flatMap { color, share in
            Array(repeating: [color.red, color.green, color.blue, alpha], count: Int((share * 4096).rounded())).flatMap { $0 }
        }
    }

    private func hue(_ highlight: ArtworkHighlight?) throws -> Double {
        try XCTUnwrap(highlight).hueSaturationChroma.hue * 360
    }

    private func backdrop(of parts: [(RGB, share: Double)]) -> ArtworkHighlight {
        func mean(_ channel: (RGB) -> UInt8) -> Double {
            parts.reduce(0) { $0 + Double(channel($1.0)) / 255 * $1.share } * ArtworkHighlight.backdropBrightness
        }
        return ArtworkHighlight(red: mean(\.red), green: mean(\.green), blue: mean(\.blue))
    }

    func testTheColorThatStandsOutBeatsTheOneTheBackdropIsMadeOf() throws {
        let picked = ArtworkHighlight.pick(rgba: cover([(navy, 0.8), (orange, 0.2)]))
        XCTAssertEqual(try hue(picked), 29, accuracy: 6)
    }

    func testAOneColorCoverIsDrawnInALighterShadeOfItself() throws {
        let picked = try XCTUnwrap(ArtworkHighlight.pick(rgba: cover([(navy, 1)])))
        XCTAssertEqual(try hue(picked), 230, accuracy: 3)
        XCTAssertEqual(max(picked.red, picked.green, picked.blue), 1, accuracy: 0.001)
    }

    func testACoverWithoutColorHasNone() {
        XCTAssertNil(ArtworkHighlight.pick(rgba: cover([((0, 0, 0), 0.5), (white, 0.5)])))
        XCTAssertNil(ArtworkHighlight.pick(rgba: cover([((128, 126, 125), 1)])), "a slight cast is still gray")
    }

    func testAFewStrayPixelsDoNotColorABlackAndWhiteCover() {
        XCTAssertNil(ArtworkHighlight.pick(rgba: cover([(white, 0.997), (orange, 0.003)])))
    }

    func testAPlainColorDoesNotDrownOutAVividOne() throws {
        // A bird in front of a beige wall.
        let picked = ArtworkHighlight.pick(rgba: cover([((190, 170, 130), 0.75), ((20, 110, 200), 0.25)]))
        XCTAssertEqual(try hue(picked), 210, accuracy: 6)
    }

    func testRedsEitherSideOfTheWheelsStartStayRed() throws {
        let picked = try hue(ArtworkHighlight.pick(rgba: cover([((210, 20, 40), 0.5), ((210, 40, 20), 0.5)])))
        XCTAssertLessThan(min(picked, 360 - picked), 5)
    }

    func testEveryPickShowsOnItsBackdrop() throws {
        for step in 0..<36 {
            for (level, other) in [(0.25, RGB(0, 0, 0)), (0.6, RGB(90, 90, 90)), (1.0, white)] {
                let base = ArtworkHighlight(hue: Double(step) / 36, saturation: 0.8)
                func byte(_ value: Double) -> UInt8 { UInt8((value * level * 255).rounded()) }
                let base8: RGB = (byte(base.red), byte(base.green), byte(base.blue))
                let parts: [(RGB, share: Double)] = [(base8, share: 0.5), (other, share: 0.5)]
                let picked = try XCTUnwrap(ArtworkHighlight.pick(rgba: cover(parts)))
                let behind = backdrop(of: parts)
                let most = ArtworkHighlight.white.contrast(with: behind)
                XCTAssertGreaterThanOrEqual(picked.contrast(with: behind), min(3.5, most * 0.7) - 0.05, "hue \(step * 10) at \(level)")
                let off = abs(try hue(picked) - Double(step) * 10)
                XCTAssertLessThan(min(off, 360 - off), 4, "still the cover's color, hue \(step * 10) at \(level)")
            }
        }
    }

    func testNothingToReadGivesNothing() {
        XCTAssertNil(ArtworkHighlight.pick(rgba: []))
        XCTAssertNil(ArtworkHighlight.pick(rgba: [1, 2, 3]))
        XCTAssertNil(ArtworkHighlight.pick(rgba: cover([(orange, 1)], alpha: 0)), "see-through padding is not the cover")
    }

    func testContrastMatchesTheStandard() {
        let black = ArtworkHighlight(red: 0, green: 0, blue: 0)
        XCTAssertEqual(ArtworkHighlight.white.contrast(with: black), 21, accuracy: 0.001)
        XCTAssertEqual(black.contrast(with: black), 1, accuracy: 0.001)
        XCTAssertEqual(ArtworkHighlight.white.distance(to: black), 1, accuracy: 0.001)
    }
}
