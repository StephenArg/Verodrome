import AVFoundation
import XCTest
@testable import VerodromeKit

/// Stored files have no ending, and the engine can't play an M4A like that whose table of
/// contents comes after the sound.
@MainActor
final class TableFirstM4ATests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("TableFirst-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A rising tone, so sound from the wrong place in the file wouldn't go unnoticed. Exported,
    /// because that writes the table last.
    private func tone(seconds: Double, loudness: Double = 0.2) async throws -> URL {
        let url = folder.appendingPathComponent("\(UUID().uuidString).m4a")
        let plain = folder.appendingPathComponent("\(UUID().uuidString).wav")
        try writeTone(to: plain, seconds: seconds, loudness: loudness)
        let export = try XCTUnwrap(AVAssetExportSession(asset: AVURLAsset(url: plain), presetName: AVAssetExportPresetAppleM4A))
        export.outputURL = url
        export.outputFileType = .m4a
        export.shouldOptimizeForNetworkUse = false
        await export.export()
        if let error = export.error { throw error }
        XCTAssertEqual(try boxes(of: url).last, "moov", "not a file that needs it")
        return url
    }

    private func writeTone(to url: URL, seconds: Double, loudness: Double) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        ])
        let frames = AVAudioFrameCount(44_100 * seconds)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0..<Int(frames) {
            let time = Double(frame) / 44_100
            let value = Float(sin(2 * .pi * (200 + 100 * time) * time) * loudness)
            channels[0][frame] = value
            channels[1][frame] = value
        }
        try file.write(from: buffer)
    }

    private func sound(of url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: try XCTUnwrap(buffer.floatChannelData)[0], count: Int(buffer.frameLength)))
    }

    private func boxes(of url: URL) throws -> [String] {
        var rest = [UInt8](try Data(contentsOf: url))[...]
        var names: [String] = []
        while let box = MP4Box(rest) {
            names.append(box.type)
            rest = rest.dropFirst(min(box.size, rest.count))
        }
        return names
    }

    func testTheTableMovesToTheFrontAndTheSoundStaysTheSame() async throws {
        let url = try await tone(seconds: 6)
        let before = try sound(of: url)
        let size = try Data(contentsOf: url).count
        XCTAssertTrue(TableFirstM4A.isNeeded(for: url))

        await TableFirstM4A.rearrange(url)
        XCTAssertEqual(try boxes(of: url).prefix(2), ["ftyp", "moov"])
        XCTAssertFalse(TableFirstM4A.isNeeded(for: url))
        XCTAssertEqual(try Data(contentsOf: url).count, size)
        XCTAssertGreaterThan(before.count, 5 * 44_100)
        XCTAssertTrue(try sound(of: url) == before)

        // Asked again, nothing changes.
        let once = try Data(contentsOf: url)
        await TableFirstM4A.rearrange(url)
        XCTAssertEqual(try Data(contentsOf: url), once)
    }

    func testEveryListOfPlacesIsAdjusted() async throws {
        typealias Writer = AACUnwrapperTests
        func file(_ places: [Int], tableFirst: Bool) -> [UInt8] {
            func track(_ list: [UInt8]) -> [UInt8] {
                Writer.box("trak", Writer.box("mdia", Writer.box("minf", Writer.box("stbl", list))))
            }
            let short = Writer.box("stco", Writer.number(0) + Writer.number(2) + places.prefix(2).flatMap { Writer.number($0) })
            let long = Writer.box("co64", Writer.number(0) + Writer.number(1) + Writer.number(places[2], bytes: 8))
            let table = Writer.box("moov", track(short) + track(long))
            let sound = Writer.box("free", [0, 0]) + Writer.box("mdat", [1, 2, 3, 4])
            let end = Writer.box("mdat", [5, 6])
            let type = Writer.box("ftyp", Array("M4A ".utf8))
            return type + (tableFirst ? table + sound : sound + table) + end
        }
        // Two pieces in front of the table, which move back by its length, and one behind it.
        let table = file([0, 0, 0], tableFirst: true).count - 12 - 10 - 12 - 10
        let url = folder.appendingPathComponent("two")
        try Data(file([30, 32, 12 + 10 + 12 + table + 8], tableFirst: false)).write(to: url)
        await TableFirstM4A.rearrange(url)
        XCTAssertEqual(
            [UInt8](try Data(contentsOf: url)),
            file([30 + table, 32 + table, 12 + 10 + 12 + table + 8], tableFirst: true)
        )
    }

    func testOtherFilesAreLeftAlone() async throws {
        typealias Writer = AACUnwrapperTests
        let type = Writer.box("ftyp", Array("M4A ".utf8))
        let sound = Writer.box("mdat", [1, 2, 3, 4])
        let files: [String: [UInt8]] = [
            "empty": [],
            "mp3": [0xFF, 0xFB, 0x90, 0x44] + [UInt8](repeating: 0, count: 4000),
            "flac": Array("fLaC".utf8) + [UInt8](repeating: 0, count: 4000),
            "table first": Writer.header() + sound,
            "cut off": Array((type + sound + Writer.box("moov", [UInt8](repeating: 0, count: 50))).dropLast(20)),
            "no table": type + sound,
            "unreadable table": type + sound + Writer.box("moov", Writer.box("cmov", [1, 2, 3])),
            "list longer than its box": type + sound + Writer.box("moov", Writer.box("trak", Writer.box("mdia", Writer.box(
                "minf", Writer.box("stbl", Writer.box("stco", Writer.number(0) + Writer.number(900) + Writer.number(20)))
            )))),
        ]
        for (name, bytes) in files {
            let url = folder.appendingPathComponent(name)
            try Data(bytes).write(to: url)
            await TableFirstM4A.rearrange(url)
            XCTAssertEqual([UInt8](try Data(contentsOf: url)), bytes, name)
        }
    }

    /// See `QueueHandoffTests`: a player has to outlive the sound the simulator asks for.
    private static var retired: [BackendAudioPlayer] = []

    /// The real engine, with a (silent) song and episode as the cache stores them.
    func testAStoredM4APlaysAndCanBeSkippedThrough() async throws {
        let cache = FilePlayableCache(root: folder.appendingPathComponent("cache"))
        for kind in [PlayableRef.Kind.song, .podcastEpisode] {
            _ = try cache.storePlayable(id: "1", kind: kind, from: try await tone(seconds: 20, loudness: 0), reason: .queuePrefetch)
            let backend = BackendAudioPlayer(urlProvider: DownloadManagerTests.HeldURLProvider(), cache: cache)
            Self.retired.append(backend)
            defer { backend.stop() }
            try await backend.play(item: QueueItem(playableId: "1", kind: kind, title: "One"), maxBitrate: nil, format: .original)
            func reaches(_ seconds: TimeInterval) async throws -> Bool {
                for _ in 0..<500 where backend.currentTime < seconds { try await Task.sleep(nanoseconds: 10_000_000) }
                return backend.currentTime >= seconds
            }
            var isThere = try await reaches(0.3)
            XCTAssertTrue(isThere, "\(kind) doesn't start")
            backend.seek(to: 12)
            isThere = try await reaches(12.3)
            XCTAssertTrue(isThere, "\(kind) doesn't go on after a jump")
            XCTAssertLessThan(backend.currentTime, 16)
        }
    }
}
