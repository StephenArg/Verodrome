import XCTest
@testable import VerodromeKit

/// Long A–Z lists on a screen that shows only so many rows.
final class IndexedListLayoutTests: XCTestCase {
    private typealias Group = IndexedListLayout.Group<String>
    private typealias Section = IndexedListLayout.Section<String>

    /// `count` titles for each letter, such as "s007".
    private func letters(_ counts: KeyValuePairs<String, Int>) -> [Group] {
        counts.map { letter, count in
            Group(
                title: letter, indexTitle: letter,
                items: (0..<count).map { letter.lowercased() + String(format: "%03d", $0) }
            )
        }
    }

    private func alphabet(_ count: Int) -> [Group] {
        "ABCDEFGHIJKLMNOPQRSTUVWXYZ".flatMap { letters([String($0): count]) } + letters(["#": count])
    }

    private func layout(_ groups: [Group], limit: Int, opensMore: Bool = true) -> [Section] {
        IndexedListLayout.sections(groups, limit: limit, opensMore: opensMore) { $0 }
    }

    private func rowCount(_ sections: [Section]) -> Int {
        sections.reduce(0) { $0 + $1.shownCount + ($1.isComplete ? 0 : 1) }
    }

    func testAListThatFitsIsShownWhole() {
        let sections = layout(letters(["A": 3, "B": 0, "C": 2]), limit: 5)
        XCTAssertEqual(sections.map(\.group.title), ["A", "C"], "no header for a letter without entries")
        XCTAssertTrue(sections.allSatisfy(\.isComplete))
        XCTAssertTrue(layout([], limit: 5).isEmpty)
    }

    func testCrowdedLettersShareTheRowsShortOnesLeaveOver() {
        let sections = layout(letters(["A": 100, "B": 2, "C": 100, "#": 1]), limit: 23)
        XCTAssertEqual(sections.map(\.shownCount), [9, 2, 9, 1])
        XCTAssertEqual(sections.map(\.isComplete), [false, true, false, true])
        XCTAssertEqual(rowCount(sections), 23)
        XCTAssertEqual(sections[0].group.items.count, 100, "the opening row has all of them")
    }

    func testEveryLetterIsThereWhateverTheSize() {
        for limit in [27, 28, 40, 53, 54, 200, 500] {
            for count in [1, 7, 8, 30, 450] {
                let sections = layout(alphabet(count), limit: limit)
                XCTAssertEqual(sections.count, 27, "\(limit) rows, \(count) each")
                XCTAssertLessThanOrEqual(rowCount(sections), limit, "\(limit) rows, \(count) each")
                XCTAssertTrue(sections.allSatisfy { $0.shownCount >= 0 })
            }
        }
    }

    func testAnOpenedLetterIsDividedByTheLettersThatFollow() {
        let titles = ["sad", "say", "sea", "she", "sun"].flatMap { start in (0..<50).map { "\(start) \($0)" } }
        let sections = layout([Group(title: "S", indexTitle: "S", items: titles)], limit: 60)
        XCTAssertEqual(sections.map(\.group.title), ["Sa", "Se", "Sh", "Su"])
        XCTAssertEqual(sections.map(\.group.indexTitle), ["A", "E", "H", "U"])
        XCTAssertEqual(sections[0].group.items.count, 100)
        XCTAssertEqual(rowCount(sections), 60)
    }

    /// Everything in "The" starts with "the", so the next letter that differs counts.
    func testSharedWordsAreSkipped() {
        let titles = ["the band", "the cure", "the who"].flatMap { name in (0..<10).map { "\(name) \($0)" } }
        let sections = layout([Group(title: "Th", indexTitle: "H", items: titles)], limit: 12)
        XCTAssertEqual(sections.map(\.group.title), ["The B", "The C", "The W"])
        XCTAssertEqual(sections.map(\.group.indexTitle), ["B", "C", "W"])

        let mixed = (0..<10).map { "the \($0)" } + (0..<10).map { "then \($0)" }
        let parts = layout([Group(title: "Th", indexTitle: "H", items: mixed)], limit: 12)
        XCTAssertEqual(parts.map(\.group.title), ["The", "Then"])
        XCTAssertEqual(parts.map(\.group.indexTitle), [nil, "N"], "a space is no index letter")
    }

    func testEqualTitlesEndAtTheLimit() {
        let sections = layout([Group(title: "I", indexTitle: "I", items: Array(repeating: "intro", count: 50))], limit: 20)
        XCTAssertEqual(sections.count, 1)
        XCTAssertEqual(sections[0].shownCount, 20)
        XCTAssertTrue(sections[0].isComplete, "there is nothing more to open")
    }

    /// Some cars allow 12 rows.
    func testFewerRowsThanLettersBecomeRanges() {
        let sections = layout(alphabet(30), limit: 12)
        XCTAssertEqual(sections.map(\.group.title), ["A–C", "D–F", "G–I", "J–L", "M–O", "P–R", "S–U", "V–X", "Y–#"])
        XCTAssertEqual(sections.reduce(0) { $0 + $1.group.items.count }, 27 * 30)
        XCTAssertTrue(sections.allSatisfy { $0.shownCount == 0 && $0.group.indexTitle == nil })

        let opened = layout([sections[0].group], limit: 12)
        XCTAssertEqual(opened.map(\.group.title), ["A", "B", "C"])
        XCTAssertEqual(rowCount(opened), 12)
    }

    func testTheLastScreenHasNoRowsThatOpenMore() {
        let sections = layout(letters(["A": 10, "B": 10, "C": 10]), limit: 15, opensMore: false)
        XCTAssertEqual(sections.map(\.shownCount), [10, 5])
        XCTAssertTrue(sections.allSatisfy(\.isComplete))
    }

    /// Following the opening rows leads to every single entry of a large library.
    func testNothingIsLostInALargeLibrary() {
        let starts = ["the ", "a ", "love ", "st", "sh", "b", "m", "in the "]
        var titles = Set<String>()
        for number in 0..<12_000 {
            let word = String(number * 7_919 % 456_976, radix: 26).map { String(UnicodeScalar(97 + Int(String($0), radix: 26)!)!) }.joined()
            titles.insert(starts[number % starts.count] + word)
        }
        let groups = Dictionary(grouping: titles.sorted()) { String($0.prefix(1)).uppercased() }
            .sorted { $0.key < $1.key }
            .map { Group(title: $0.key, indexTitle: $0.key, items: $0.value) }

        var found = Set<String>()
        var deepest = 0
        func open(_ groups: [Group], depth: Int) {
            deepest = max(deepest, depth)
            let sections = layout(groups, limit: 200, opensMore: depth < 5)
            XCTAssertLessThanOrEqual(rowCount(sections), 200)
            for section in sections {
                found.formUnion(section.group.items.prefix(section.shownCount))
                if !section.isComplete { open([section.group], depth: depth + 1) }
            }
        }
        open(groups, depth: 2)
        XCTAssertEqual(found.count, titles.count)
        XCTAssertLessThanOrEqual(deepest, 5, "CarPlay stacks five screens")
    }
}
