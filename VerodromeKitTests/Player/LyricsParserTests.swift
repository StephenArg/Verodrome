import XCTest
@testable import VerodromeKit

final class LyricsParserTests: XCTestCase {
    func testPlainLyricsHaveNoTimestamps() {
        let lines = LyricsParser.parse("Line one\nLine two\n\nLine three")
        XCTAssertEqual(lines.map(\.text), ["Line one", "Line two", "", "Line three"])
        XCTAssertTrue(lines.allSatisfy { $0.start == nil })
        XCTAssertFalse(LyricsParser.isSynced(lines))
    }

    func testHundredthsAndMillisecondFractions() {
        let lines = LyricsParser.parse("[00:12.34]Hundredths\n[00:13.456]Milliseconds\n[01:05]Whole seconds")
        XCTAssertTrue(LyricsParser.isSynced(lines))
        XCTAssertEqual(lines.map(\.text), ["Hundredths", "Milliseconds", "Whole seconds"])
        XCTAssertEqual(lines[0].start ?? 0, 12.34, accuracy: 0.001)
        XCTAssertEqual(lines[1].start ?? 0, 13.456, accuracy: 0.001)
        XCTAssertEqual(lines[2].start ?? 0, 65, accuracy: 0.001)
    }

    func testMetadataTagsAreSkipped() {
        let lines = LyricsParser.parse("[ar:Alpha]\n[ti:Song One]\n[00:01.00]Only lyric")
        XCTAssertEqual(lines.map(\.text), ["Only lyric"])
    }

    func testOffsetTagShiftsTimestamps() {
        // A positive LRC offset means the lyrics should appear earlier.
        let lines = LyricsParser.parse("[offset:500]\n[00:10.00]Shifted")
        XCTAssertEqual(lines[0].start ?? 0, 9.5, accuracy: 0.001)
    }

    func testMultipleTimestampsOnOneLineAreExpanded() {
        let lines = LyricsParser.parse("[00:05.00][01:05.00]Chorus\n[00:30.00]Verse")
        XCTAssertEqual(lines.map(\.text), ["Chorus", "Verse", "Chorus"])
        XCTAssertEqual(lines.map { $0.start ?? 0 }, [5, 30, 65])
        XCTAssertEqual(lines.map(\.id), [0, 1, 2])
    }

    func testEmptyTimedLinesAreDropped() {
        let lines = LyricsParser.parse("[00:00.00]\n[00:05.00]Only line")
        XCTAssertEqual(lines.map(\.text), ["Only line"])
    }

    // MARK: - Word timings

    func testWordTagsAreTakenOutOfTheText() {
        let line = LyricsParser.parse("[00:10.00]<00:10.00>Hello <00:10.50>big <00:11.00>world<00:12.00>")[0]
        XCTAssertEqual(line.text, "Hello big world")
        XCTAssertEqual(line.words, [
            LyricWord(text: "Hello ", start: 10, end: 10.5),
            LyricWord(text: "big ", start: 10.5, end: 11),
            LyricWord(text: "world", start: 11, end: 12)
        ])
        XCTAssertTrue(LyricsParser.hasWordTimings([line]))
    }

    func testWordsAlwaysJoinUpToTheLine() {
        let raw = [
            "[00:01.00] <00:01.00> Spaces <00:02.00> around <00:03.00> ",
            "[00:04.00]Before <00:05.00>the tags",
            "[00:06.00]<00:06.00>syl<00:06.20>la<00:06.40>bles <00:06.60>눈을",
            "[00:07.00]<00:07.00>one<00:07.50> <00:08.00>pause"
        ].joined(separator: "\n")
        for line in LyricsParser.parse(raw) {
            XCTAssertFalse(line.words.isEmpty)
            XCTAssertEqual(line.words.map(\.text).joined(), line.text)
        }
        XCTAssertEqual(LyricsParser.parse(raw).map(\.text), ["Spaces  around", "Before the tags", "syllables 눈을", "one pause"])
    }

    func testOtherAngleBracketsAreLyrics() {
        let lines = LyricsParser.parse("[00:01.00]I <3 you <i>so</i>\n[00:02.00]a < b")
        XCTAssertEqual(lines.map(\.text), ["I <3 you <i>so</i>", "a < b"])
        XCTAssertFalse(LyricsParser.hasWordTimings(lines))
    }

    func testRepeatedLinesAndTheOffsetMoveTheWords() {
        let lines = LyricsParser.parse("[offset:500]\n[00:10.00][01:10.00]<00:10.00>La <00:11.00>la<00:12.00>")
        XCTAssertEqual(lines.map { $0.words.map(\.start) }, [[9.5, 10.5], [69.5, 70.5]])
        XCTAssertEqual(lines[1].words.last?.end, 71.5)
    }

    func testAWordBrightensOverItsOwnLength() {
        let word = LyricWord(text: "long", start: 10, end: 12)
        XCTAssertEqual(word.sungFraction(at: 9.9), 0)
        XCTAssertEqual(word.sungFraction(at: 11), 0.5, accuracy: 0.001)
        XCTAssertEqual(word.sungFraction(at: 30), 1)
        XCTAssertEqual(LyricWord(text: "x", start: 10, end: nil).sungFraction(at: 10.5), 1)
        XCTAssertEqual(LyricWord(text: "x", start: 10, end: 10).sungFraction(at: 10), 1)
    }

    /// The explicit check looks for whole words, which syllable tags would cut up.
    func testWordTagsDoNotHideWordsFromTheExplicitCheck() {
        XCTAssertTrue(LyricsExplicitMatcher.isExplicit("[00:01.00]<00:01.00>dam<00:01.50>nit", words: ["damnit"]))
    }

    func testActiveIndexBoundaries() {
        let lines = LyricsParser.parse("[00:05.00]One\n[00:10.00]Two\n[00:15.00]Three")
        XCTAssertNil(LyricsParser.activeIndex(in: lines, at: 0))
        XCTAssertNil(LyricsParser.activeIndex(in: lines, at: 4.99))
        XCTAssertEqual(LyricsParser.activeIndex(in: lines, at: 5), 0)
        XCTAssertEqual(LyricsParser.activeIndex(in: lines, at: 9.9), 0)
        XCTAssertEqual(LyricsParser.activeIndex(in: lines, at: 10), 1)
        XCTAssertEqual(LyricsParser.activeIndex(in: lines, at: 999), 2)
    }

    func testActiveIndexIsNilForUnsyncedLyrics() {
        let lines = LyricsParser.parse("Line one\nLine two")
        XCTAssertNil(LyricsParser.activeIndex(in: lines, at: 42))
    }

    func testEmptyInputProducesNoLines() {
        XCTAssertTrue(LyricsParser.parse("").isEmpty)
        XCTAssertTrue(LyricsParser.parse("   \n  ").isEmpty)
    }

    func testTimestampRendering() {
        XCTAssertEqual(LyricsParser.timestamp(forMilliseconds: 0), "[00:00.00]")
        XCTAssertEqual(LyricsParser.timestamp(forMilliseconds: 12_340), "[00:12.34]")
        XCTAssertEqual(LyricsParser.timestamp(forMilliseconds: 65_500), "[01:05.50]")
        XCTAssertEqual(LyricsParser.timestamp(forMilliseconds: -100), "[00:00.00]")
    }
}
