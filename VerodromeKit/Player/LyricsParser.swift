import Foundation

/// One displayable lyric line. `start` is nil for unsynced lyrics.
public struct LyricLine: Identifiable, Hashable, Sendable {
    public let id: Int
    public let start: TimeInterval?
    public let text: String
    /// The line cut into separately timed pieces, for lyrics that say when each word is
    /// sung. Joined together they are exactly `text`. Empty when only the line is timed.
    public let words: [LyricWord]

    public init(id: Int, start: TimeInterval?, text: String, words: [LyricWord] = []) {
        self.id = id
        self.start = start
        self.text = text
        self.words = words
    }
}

/// A word or syllable of a lyric line, along with the spacing after it.
public struct LyricWord: Hashable, Sendable {
    public let text: String
    public let start: TimeInterval
    /// Nil when the lyrics don't say, as for the last word of many files.
    public let end: TimeInterval?

    public init(text: String, start: TimeInterval, end: TimeInterval?) {
        self.text = text
        self.start = start
        self.end = end
    }

    /// Assumed for a word with no known end.
    private static let defaultLength: TimeInterval = 0.3

    /// How much of the word has been sung at `time`, from 0 to 1.
    public func sungFraction(at time: TimeInterval) -> Double {
        guard time >= start else { return 0 }
        let length = end.map { $0 - start } ?? Self.defaultLength
        guard length > 0 else { return 1 }
        return min(1, (time - start) / length)
    }

    fileprivate func shifted(by delta: TimeInterval) -> LyricWord {
        guard delta != 0 else { return self }
        return LyricWord(text: text, start: max(0, start + delta), end: end.map { max(0, $0 + delta) })
    }
}

/// Parses LRC-formatted lyrics (`[mm:ss.xx]text`) into displayable lines, including the
/// word tags of enhanced LRC (`[mm:ss.xx]<mm:ss.xx>word <mm:ss.xx>word<mm:ss.xx>`).
/// Servers that expose timestamps have theirs rendered as LRC upstream, so the
/// whole lyrics pipeline can stay a plain `String`.
public enum LyricsParser {
    /// Tags carrying file metadata rather than a lyric, e.g. `[ar:Artist]`.
    private static let metadataKeys: Set<String> = [
        "ar", "ti", "al", "au", "by", "re", "ve", "length", "offset", "tool", "#"
    ]

    public static func parse(_ raw: String) -> [LyricLine] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var offset: TimeInterval = 0
        var timed: [(start: TimeInterval, text: String, words: [LyricWord])] = []
        var untimed: [String] = []
        var sawTimestamp = false

        for rawLine in trimmed.components(separatedBy: .newlines) {
            var scanner = rawLine[...]
            var stamps: [TimeInterval] = []

            // A line may carry several stamps ("[00:12.00][01:04.00]chorus").
            while let tag = nextTag(in: scanner) {
                if let seconds = parseTimestamp(tag.body) {
                    stamps.append(seconds)
                } else if let value = parseOffsetTag(tag.body) {
                    offset = value
                } else if !isMetadataTag(tag.body) {
                    break
                }
                scanner = tag.remainder
            }

            let (text, words) = splitWords(scanner, lineStart: stamps.first)
            if stamps.isEmpty {
                // Blank separator lines are meaningful spacing in unsynced lyrics,
                // but only noise between timed lines.
                untimed.append(text)
            } else {
                sawTimestamp = true
                guard !text.isEmpty else { continue }
                for stamp in stamps {
                    // The word tags are written for the first stamp; a repeat of the line
                    // sings them just as far apart.
                    timed.append((stamp, text, words.map { $0.shifted(by: stamp - stamps[0]) }))
                }
            }
        }

        if sawTimestamp {
            return timed
                .sorted { $0.start < $1.start }
                .enumerated()
                .map {
                    LyricLine(
                        id: $0.offset,
                        start: max(0, $0.element.start + offset),
                        text: $0.element.text,
                        words: $0.element.words.map { $0.shifted(by: offset) }
                    )
                }
        }

        return trimEmptyEdges(untimed)
            .enumerated()
            .map { LyricLine(id: $0.offset, start: nil, text: $0.element) }
    }

    /// Index of the last line that has already started at `time`.
    public static func activeIndex(in lines: [LyricLine], at time: TimeInterval) -> Int? {
        var match: Int?
        for (index, line) in lines.enumerated() {
            guard let start = line.start else { continue }
            if start <= time { match = index } else { break }
        }
        return match
    }

    public static func isSynced(_ lines: [LyricLine]) -> Bool {
        lines.contains { $0.start != nil }
    }

    public static func hasWordTimings(_ lines: [LyricLine]) -> Bool {
        lines.contains { !$0.words.isEmpty }
    }

    /// Renders seconds as an LRC stamp, for producing LRC text from structured
    /// server responses.
    public static func timestamp(forMilliseconds milliseconds: Int) -> String {
        "[\(clock(milliseconds))]"
    }

    /// The same for a word inside a line.
    static func wordTag(forMilliseconds milliseconds: Int) -> String {
        "<\(clock(milliseconds))>"
    }

    private static func clock(_ milliseconds: Int) -> String {
        let clamped = max(0, milliseconds)
        let minutes = clamped / 60_000
        let seconds = (clamped % 60_000) / 1000
        let hundredths = (clamped % 1000) / 10
        return String(format: "%02d:%02d.%02d", minutes, seconds, hundredths)
    }

    // MARK: - Word tags

    /// Takes the word tags out of a line. A tag starts the word after it and ends the one
    /// before; one with nothing after it only ends. Anything else between angle brackets
    /// is part of the lyrics.
    private static func splitWords(_ line: Substring, lineStart: TimeInterval?) -> (text: String, words: [LyricWord]) {
        var pieces: [(start: TimeInterval?, text: String)] = [(lineStart, "")]
        var rest = line
        while let open = rest.firstIndex(of: "<") {
            let afterOpen = rest.index(after: open)
            guard let close = rest[afterOpen...].firstIndex(of: ">"),
                  let start = parseTimestamp(rest[afterOpen..<close])
            else {
                pieces[pieces.count - 1].text += rest[..<afterOpen]
                rest = rest[afterOpen...]
                continue
            }
            pieces[pieces.count - 1].text += rest[..<open]
            pieces.append((start, ""))
            rest = rest[rest.index(after: close)...]
        }
        pieces[pieces.count - 1].text += rest

        let text = pieces.map(\.text).joined().trimmingCharacters(in: .whitespaces)
        guard pieces.count > 1, lineStart != nil else { return (text, []) }

        var words: [LyricWord] = []
        for (index, piece) in pieces.enumerated() where !piece.text.isEmpty {
            guard let start = piece.start else { continue }
            // Backing vocals are written after the lead's words and start earlier again.
            let next = pieces.indices.contains(index + 1) ? pieces[index + 1].start : nil
            words.append(LyricWord(text: piece.text, start: start, end: next.flatMap { $0 >= start ? $0 : nil }))
        }
        words = trimEdges(words)
        return (words.map(\.text).joined(), words)
    }

    private static func trimEdges(_ words: [LyricWord]) -> [LyricWord] {
        var result = words
        while let first = result.first {
            let text = String(first.text.drop(while: \.isWhitespace))
            result[0] = LyricWord(text: text, start: first.start, end: first.end)
            guard text.isEmpty else { break }
            result.removeFirst()
        }
        while let last = result.last {
            var text = last.text
            while text.last?.isWhitespace == true { text.removeLast() }
            result[result.count - 1] = LyricWord(text: text, start: last.start, end: last.end)
            guard text.isEmpty else { break }
            result.removeLast()
        }
        return result
    }

    // MARK: - Tag scanning

    private static func nextTag(in line: Substring) -> (body: Substring, remainder: Substring)? {
        let start = line.drop { $0 == " " || $0 == "\t" }
        guard start.first == "[", let close = start.firstIndex(of: "]") else { return nil }
        let body = start[start.index(after: start.startIndex)..<close]
        return (body, start[start.index(after: close)...])
    }

    private static func isMetadataTag(_ body: Substring) -> Bool {
        guard let colon = body.firstIndex(of: ":") else { return false }
        let key = body[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        return metadataKeys.contains(key)
    }

    private static func parseOffsetTag(_ body: Substring) -> TimeInterval? {
        guard let colon = body.firstIndex(of: ":"),
              body[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "offset",
              let milliseconds = Double(body[body.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        else { return nil }
        // LRC offsets shift the lyrics *earlier* when positive.
        return -milliseconds / 1000
    }

    /// Accepts `mm:ss`, `mm:ss.xx`, `mm:ss.xxx` and `hh:mm:ss(.xxx)`.
    private static func parseTimestamp(_ body: Substring) -> TimeInterval? {
        let parts = body.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }

        var seconds: TimeInterval = 0
        for part in parts.dropLast() {
            guard let value = Double(part), value >= 0 else { return nil }
            seconds = seconds * 60 + value
        }
        guard let last = parts.last,
              let tail = Double(last.replacingOccurrences(of: ",", with: ".")),
              tail >= 0
        else { return nil }
        return seconds * 60 + tail
    }

    private static func trimEmptyEdges(_ lines: [String]) -> [String] {
        var result = lines
        while result.first?.isEmpty == true { result.removeFirst() }
        while result.last?.isEmpty == true { result.removeLast() }
        return result
    }
}
