import Foundation

/// Downloads a song the way the settings ask for it. A server that turns out not to make
/// AAC is asked for MP3 at the same bitrate, and remembered in `AACSupport`.
enum TranscodeDownload {
    struct Result {
        var file: URL
        /// What the file really is, which is what it has to be stored as.
        var quality: AudioTranscodeQuality
    }

    /// Ampache may send nothing while it converts the whole song, which for a long mix on a
    /// small server takes minutes.
    private static let patience: TimeInterval = 180

    static func fetch(
        id: String,
        maxBitrate: Int?,
        format: StreamFormat,
        from urlProvider: any StreamURLProviding,
        session: ProgressDownloadSession,
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> Result {
        // One session per song: it stays in memory for good unless it is closed.
        defer { session.cancel() }
        let quality = AudioTranscodeQuality.from(format: format, maxBitrate: maxBitrate)
        let url = try await urlProvider.downloadURL(forPlayableId: id, maxBitrate: maxBitrate, format: format)
        guard quality.isAAC else {
            return Result(file: try await session.download(from: url, onProgress: onProgress), quality: quality)
        }
        let server = await AACSupport.shared.server(ofPlayableId: id)
        do {
            let file = try await session.download(
                from: url,
                accepts: { !AACUnwrapper.rulesOut(mimeType: $0.mimeType) },
                patience: patience,
                onProgress: onProgress
            )
            do {
                let plain = try AACUnwrapper.plainAAC(from: file)
                return Result(file: await SeekableAAC.file(replacing: plain), quality: quality)
            } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
        } catch where error is AACUnwrapper.NotAAC || error is ProgressDownloadSession.Refused
            || (error as? URLError)?.code == .timedOut {
            try Task.checkCancellation()
            let substitute = quality.withoutAAC
            let mp3URL = try await urlProvider.downloadURL(
                forPlayableId: id,
                maxBitrate: substitute.maxBitRate,
                format: .mp3
            )
            let file = try await session.download(from: mp3URL, onProgress: onProgress)
            // A song no format works for says nothing about AAC.
            guard (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 > 0 else {
                try? FileManager.default.removeItem(at: file)
                throw URLError(.zeroByteResource)
            }
            // Nor does one that took too long.
            if (error as? URLError)?.code != .timedOut {
                await AACSupport.shared.note(.refuses, for: server)
            }
            return Result(file: file, quality: substitute)
        }
    }
}
