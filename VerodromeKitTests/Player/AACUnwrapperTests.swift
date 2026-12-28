import AudioToolbox
import AVFoundation
import XCTest
@testable import VerodromeKit

/// Whatever a server answers an AAC request with, only plain AAC comes out, or a clear
/// "that's not AAC" before the first byte.
final class AACUnwrapperTests: XCTestCase {
    // MARK: - A small MP4 writer

    static func box(_ type: String, _ body: [UInt8], unfinished: Bool = false) -> [UInt8] {
        number(unfinished ? 0 : body.count + 8) + Array(type.utf8) + body
    }

    static func number(_ value: Int, bytes: Int = 4) -> [UInt8] {
        (0..<bytes).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
    }

    /// `config` is the AudioSpecificConfig. The default is AAC-LC, 44.1 kHz, stereo.
    static func header(config: [UInt8] = [0x12, 0x10], isFragmented: Bool = true) -> [UInt8] {
        let decoder: [UInt8] = [4, UInt8(15 + config.count), 0x40, 0x15] + [UInt8](repeating: 0, count: 11)
            + [5, UInt8(config.count)] + config
        let esds = box("esds", [0, 0, 0, 0, 3, UInt8(3 + decoder.count), 0, 1, 0] + decoder)
        let entry = box("mp4a", [UInt8](repeating: 0, count: 28) + esds)
        let table = box("stbl", box("stsd", number(0) + number(1) + entry))
        let track = box("trak", box("tkhd", [UInt8](repeating: 0, count: 12) + number(1) + [0, 0, 0, 0])
            + box("mdia", box("minf", table)))
        let extends = box("mvex", box("trex", number(0) + number(1) + number(1) + number(1024) + number(0) + number(0)))
        return box("ftyp", Array("iso5".utf8) + number(512))
            + box("moov", box("mvhd", [UInt8](repeating: 0, count: 100)) + track + (isFragmented ? extends : []))
    }

    /// One fragment. `unfinished` is what ffmpeg leaves in a pipe once the list is long: no
    /// lengths around it, and the lengths themselves as strays behind it.
    static func fragment(_ frames: [[UInt8]], unfinished: Bool = false) -> [UInt8] {
        let trackHeader = box("tfhd", number(0x020000) + number(1))
        func moof(audioStart: Int) -> [UInt8] {
            let list = number(0x000201) + number(frames.count) + number(audioStart) + frames.flatMap { number($0.count) }
            let track = trackHeader + box("trun", list, unfinished: unfinished)
            return box("moof", box("mfhd", number(0) + number(1)) + box("traf", track, unfinished: unfinished), unfinished: unfinished)
        }
        let index = moof(audioStart: moof(audioStart: 0).count + 8)
        return index + (unfinished ? number(index.count - 60) + number(index.count - 24) : [])
            + box("mdat", frames.flatMap { $0 })
    }

    static func randomFrames(_ count: Int) -> [[UInt8]] {
        (0..<count).map { _ in (0..<Int.random(in: 5...700)).map { _ in UInt8.random(in: 0...255) } }
    }

    /// AAC-LC, 44.1 kHz, stereo.
    static func plain(_ frames: [[UInt8]]) -> Data {
        Data(frames.flatMap { frame -> [UInt8] in
            let length = frame.count + 7
            return [0xFF, 0xF1, 0x50, 0x80 | UInt8(length >> 11), UInt8(length >> 3 & 0xFF), UInt8(length & 7) << 5 | 0x1F, 0xFC] + frame
        })
    }

    private func unwrap(_ bytes: [UInt8], chunk: Int) throws -> Data {
        var unwrapper = AACUnwrapper()
        var output = Data()
        for start in stride(from: 0, to: bytes.count, by: chunk) {
            output.append(try unwrapper.read(Data(bytes[start..<min(start + chunk, bytes.count)])))
        }
        try unwrapper.finish()
        return output
    }

    // MARK: -

    func testPlainAACPassesThrough() throws {
        let audio = Self.plain(Self.randomFrames(20))
        for chunk in [3, 1000, 100_000] {
            XCTAssertEqual(try unwrap([UInt8](audio), chunk: chunk), audio)
        }
    }

    func testMP4ComesOutAsPlainAACHoweverItIsCutUp() throws {
        let first = Self.randomFrames(40), second = Self.randomFrames(25)
        let file = Self.header() + Self.fragment(first) + Self.fragment(second) + Self.box("mfra", [1, 2, 3])
        for chunk in [1, 7, 500, 100_000] {
            XCTAssertEqual(try unwrap(file, chunk: chunk), Self.plain(first + second), "chunk \(chunk)")
        }
    }

    /// Ampache 8 with a song of more than a few minutes.
    func testMP4WithoutItsLengthsIsRecovered() throws {
        let frames = Self.randomFrames(300)
        let file = Self.header() + Self.fragment(frames, unfinished: true)
        for chunk in [1, 500, 1_000_000] {
            XCTAssertEqual(try unwrap(file, chunk: chunk), Self.plain(frames), "chunk \(chunk)")
        }
    }

    func testAnythingElseIsRefusedBeforeAnyOutput() {
        let others: [String: [UInt8]] = [
            "flac": Array("fLaC".utf8) + [UInt8](repeating: 1, count: 500),
            "opus": Array("OggS".utf8) + [UInt8](repeating: 1, count: 500),
            "mp3": [0xFF, 0xFB, 0xB0, 0x00] + [UInt8](repeating: 1, count: 500),
            "tagged mp3": Array("ID3".utf8) + [UInt8](repeating: 0, count: 500),
            "error page": Array("<subsonic-response status=\"failed\">".utf8),
            "nothing": [],
            "regular mp4": Self.header(isFragmented: false) + Self.box("mdat", [UInt8](repeating: 1, count: 500)),
            "he-aac": Self.header(config: [0x2B, 0x92, 0x08, 0x00]) + Self.fragment(Self.randomFrames(5)),
            "cut-off header": Array(Self.header().prefix(90)),
        ]
        for (name, bytes) in others {
            XCTAssertThrowsError(try unwrap(bytes, chunk: 64), name) {
                XCTAssertTrue($0 is AACUnwrapper.NotAAC, "\(name): \($0)")
            }
        }
    }

    func testContentTypesThatSettleIt() {
        for type in ["audio/flac", "audio/mpeg", "audio/ogg", "application/ogg", "text/xml", "application/json"] {
            XCTAssertTrue(AACUnwrapper.rulesOut(mimeType: type), type)
        }
        for type in ["audio/aac", "audio/mp4", "audio/x-m4a", "application/octet-stream", nil] {
            XCTAssertFalse(AACUnwrapper.rulesOut(mimeType: type), type ?? "none")
        }
    }

    func testADownloadedMP4IsReplacedByPlainAAC() throws {
        let frames = Self.randomFrames(2_000)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(Self.header() + Self.fragment(frames, unfinished: true)).write(to: file)

        let output = try AACUnwrapper.plainAAC(from: file)
        defer { try? FileManager.default.removeItem(at: output) }
        XCTAssertEqual(try Data(contentsOf: output), Self.plain(frames))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: - Seekable copies

    /// Three seconds of a real tone as plain AAC. Packing it takes audio that decodes, which
    /// `randomFrames` doesn't.
    static let tone: Data = {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).aac")
        defer { try? FileManager.default.removeItem(at: file) }
        var encoded = AudioStreamBasicDescription()
        encoded.mFormatID = kAudioFormatMPEG4AAC
        encoded.mSampleRate = 44_100
        encoded.mChannelsPerFrame = 2
        let float = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: true)!
        var samples = withExtendedLifetime(float) { float.streamDescription.pointee }
        var target: ExtAudioFileRef?
        ExtAudioFileCreateWithURL(file as CFURL, kAudioFileAAC_ADTSType, &encoded, nil, 0, &target)
        guard let target else { return Data() }
        ExtAudioFileSetProperty(
            target, kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &samples
        )
        var wave = (0..<3 * 44_100).flatMap { time -> [Float] in
            let value = Float(sin(Double(time) * 2 * .pi * 440 / 44_100) * 0.5)
            return [value, value]
        }
        wave.withUnsafeMutableBytes { bytes in
            let buffer = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
            ExtAudioFileWrite(target, 3 * 44_100, &list)
        }
        ExtAudioFileDispose(target)
        return (try? Data(contentsOf: file)) ?? Data()
    }()

    static func frames(inPlain data: Data) -> [Data] {
        var frames: [Data] = []
        var start = 0
        while start + 7 <= data.count {
            let length = Int(data[start + 3] & 3) << 11 | Int(data[start + 4]) << 3 | Int(data[start + 5]) >> 5
            guard length > 7, start + length <= data.count else { break }
            frames.append(Data(data[start + 7..<start + length]))
            start += length
        }
        return frames
    }

    static func frames(inM4A file: URL) throws -> [Data] {
        var opened: AudioFileID?
        XCTAssertEqual(AudioFileOpenURL(file as CFURL, .readPermission, kAudioFileM4AType, &opened), noErr)
        let audio = try XCTUnwrap(opened)
        defer { AudioFileClose(audio) }
        var frames: [Data] = []
        while true {
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            var size = UInt32(buffer.count), count: UInt32 = 1
            var description = AudioStreamPacketDescription()
            let status = AudioFileReadPacketData(audio, false, &size, &description, Int64(frames.count), &count, &buffer)
            guard status == noErr, count == 1 else { break }
            frames.append(Data(buffer.prefix(Int(size))))
        }
        return frames
    }

    func testTheSeekableCopyHasEveryFrameAndItsTableInFront() async throws {
        let frames = Self.frames(inPlain: Self.tone)
        XCTAssertGreaterThan(frames.count, 100)
        let plain = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Self.tone.write(to: plain)
        let file = await SeekableAAC.file(replacing: plain)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertNotEqual(file, plain)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plain.path))
        XCTAssertEqual(try Self.frames(inM4A: file), frames)
        let bytes = try Data(contentsOf: file)
        let table = try XCTUnwrap(bytes.range(of: Data("moov".utf8))), audio = try XCTUnwrap(bytes.range(of: Data("mdat".utf8)))
        XCTAssertLessThan(table.lowerBound, audio.lowerBound)
    }

    func testAFileThatCannotBeIndexedIsKeptAsItIs() async throws {
        let plain = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: plain) }
        try Data("no audio in here".utf8).write(to: plain)
        let file = await SeekableAAC.file(replacing: plain)
        XCTAssertEqual(file, plain)
        XCTAssertEqual(try Data(contentsOf: plain), Data("no audio in here".utf8))
    }
}
