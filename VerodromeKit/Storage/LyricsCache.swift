import Foundation

/// Sidecar lyrics files next to the other Caches roots (`VerodromePlayables`, `VerodromeArtwork`).
///
/// One UTF-8 `.lrc` file per playable id. Empty text is never written — a miss stays a miss so a
/// later server update can still land. Files are excluded from backup.
public final class LyricsCache: @unchecked Sendable {
    private let root: URL
    private let fileManager: FileManager
    private let lock = NSLock()
    /// Files from before this were saved by a version that didn't ask for word timings.
    private let wordTimingsSince: Date
    /// How long lyrics without word timings are taken at face value.
    private static let recheckInterval: TimeInterval = 30 * 24 * 60 * 60

    public init(root: URL? = nil, fileManager: FileManager = .default, wordTimingsSince: Date = .distantPast) {
        self.fileManager = fileManager
        self.wordTimingsSince = wordTimingsSince
        if let root {
            self.root = root
        } else {
            self.root = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("VerodromeLyrics", isDirectory: true)
        }
        try? fileManager.createDirectory(at: self.root, withIntermediateDirectories: true)
        try? excludeFromBackup(self.root)
    }

    public func load(id: String) -> String? {
        let url = fileURL(for: id)
        lock.lock()
        defer { lock.unlock() }
        guard fileManager.fileExists(atPath: url.path),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : text
    }

    /// Stores non-empty lyrics. Whitespace-only / empty strings are ignored (no negative cache).
    @discardableResult
    public func store(id: String, text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let url = fileURL(for: id)
        lock.lock()
        defer { lock.unlock() }
        do {
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
            try excludeFromBackup(url)
            return true
        } catch {
            return false
        }
    }

    /// Whether to ask the server again for lyrics that only have line timings, or none.
    func isDueForRecheck(id: String, now: Date = Date()) -> Bool {
        guard let text = load(id: id), !LyricsParser.hasWordTimings(LyricsParser.parse(text)),
              let saved = try? fileManager.attributesOfItem(atPath: fileURL(for: id).path)[.modificationDate] as? Date
        else { return false }
        return saved < max(wordTimingsSince, now.addingTimeInterval(-Self.recheckInterval))
    }

    /// The server had nothing better, so leave these alone for a while.
    func markRechecked(id: String, now: Date = Date()) {
        try? fileManager.setAttributes([.modificationDate: now], ofItemAtPath: fileURL(for: id).path)
    }

    public func remove(id: String) {
        let url = fileURL(for: id)
        lock.lock()
        defer { lock.unlock() }
        try? fileManager.removeItem(at: url)
    }

    public func fileURL(for id: String) -> URL {
        root.appendingPathComponent("\(sanitizedFileName(id)).lrc")
    }

    private func sanitizedFileName(_ id: String) -> String {
        id.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
    }

    private func excludeFromBackup(_ url: URL) throws {
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutable = url
        try mutable.setResourceValues(resourceValues)
    }
}

/// Shared lookup order for playback and download write-through:
/// disk → server → LRCLIB → embedded ID3.
public enum LyricsLookup {
    /// Resolves lyrics without touching the network when `fetchFromServer` is nil.
    ///
    /// `fetchFromLrcLib` is the optional [LRCLIB](https://lrclib.net) fallback: it runs
    /// only after the server returns nothing, and its hits are cached like any other.
    public static func resolve(
        playableId: String,
        cache: LyricsCache?,
        fetchFromServer: (() async throws -> String?)?,
        fetchFromLrcLib: (() async -> String?)? = nil,
        embeddedLyrics: (() -> String?)?
    ) async -> String? {
        if let cached = cache?.load(id: playableId) {
            return cached
        }

        if let fetchFromServer,
           let text = try? await fetchFromServer(),
           let normalized = nonEmpty(text) {
            cache?.store(id: playableId, text: normalized)
            return normalized
        }

        if let fetchFromLrcLib,
           let text = await fetchFromLrcLib(),
           let normalized = nonEmpty(text) {
            cache?.store(id: playableId, text: normalized)
            return normalized
        }

        if let embedded = embeddedLyrics?(),
           let normalized = nonEmpty(embedded) {
            cache?.store(id: playableId, text: normalized)
            return normalized
        }

        return nil
    }

    /// Local-only path used at track start so artwork can appear before a network round-trip.
    ///
    /// ID3 lyrics are returned for immediate display but deliberately not cached: writing
    /// them through would make the later network pass see a disk hit and skip the server
    /// and LRCLIB, which may have better (synced) lyrics than the embedded tag.
    public static func resolveLocal(
        playableId: String,
        cache: LyricsCache?,
        embeddedLyrics: (() -> String?)?
    ) -> String? {
        if let cached = cache?.load(id: playableId) {
            return cached
        }
        if let embedded = embeddedLyrics?(),
           let normalized = nonEmpty(embedded) {
            return normalized
        }
        return nil
    }

    /// Asks the server again about lyrics saved without word timings, when that is due.
    /// Returns its answer if it replaced the saved ones. Lyrics with less timing than the
    /// saved ones never do: those may have come from LRCLIB because the server had none.
    static func recheck(
        playableId: String,
        cache: LyricsCache,
        fetchFromServer: () async throws -> String?
    ) async -> String? {
        guard cache.isDueForRecheck(id: playableId), let saved = cache.load(id: playableId) else { return nil }
        let response: String?
        do {
            response = try await fetchFromServer()
        } catch {
            return nil
        }
        guard let answer = response.flatMap(nonEmpty), answer != saved,
              timingDetail(answer) >= timingDetail(saved) else {
            cache.markRechecked(id: playableId)
            return nil
        }
        cache.store(id: playableId, text: answer)
        return answer
    }

    private static func timingDetail(_ text: String) -> Int {
        let lines = LyricsParser.parse(text)
        return LyricsParser.hasWordTimings(lines) ? 2 : LyricsParser.isSynced(lines) ? 1 : 0
    }

    private static func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : text
    }
}
