import AudioToolbox
import Foundation

/// Turns what a server sends for an AAC request into plain AAC (ADTS), chunk by chunk.
///
/// Navidrome sends ADTS as it is. Ampache 8 wraps the AAC in a fragmented MP4, which comes
/// out damaged for songs over a few minutes (see `FragmentedMP4.length(ofUnfinished:)`),
/// and older Ampache sends ADTS labelled as MP4. So the bytes decide,
/// not the content type, and everything ends up as ADTS, which plays while it arrives. The
/// copy that stays on the phone is then packed by `SeekableAAC`.
///
/// Throws `NotAAC` before any output when the server sent something else. An older
/// Navidrome without an AAC setting answers with the untouched original, a newer one with
/// Opus, and an Ampache without the encoder with nothing at all.
struct AACUnwrapper {
    struct NotAAC: Error {}
    struct Damaged: Error {}

    private enum Mode { case undecided, plain, mp4 }

    private var mode = Mode.undecided
    private var pending: [UInt8] = []
    private var mp4 = FragmentedMP4()

    /// The AAC that `data` completes, which can be empty while a header is still arriving.
    mutating func read(_ data: Data) throws -> Data {
        if mode == .plain { return data }
        pending.append(contentsOf: data)
        if mode == .undecided {
            guard pending.count >= 12 else { return Data() }
            if Self.isADTS(pending) {
                mode = .plain
                defer { pending = [] }
                return Data(pending)
            }
            guard Array(pending[4..<8]) == Array("ftyp".utf8) else { throw NotAAC() }
            mode = .mp4
        }
        do {
            return try mp4.read(&pending)
        } catch is Damaged where !mp4.hasOutput {
            throw NotAAC()
        }
    }

    /// Call when the response has ended. An empty or cut-off header is no AAC either.
    func finish() throws {
        guard mode == .plain || (mode == .mp4 && mp4.hasOutput) else { throw NotAAC() }
    }

    /// True for the unwrapped layout, whose length differs from the response's.
    var isRewriting: Bool { mode == .mp4 }

    /// The sync word, with the two layer bits that tell AAC from MP3 at zero.
    private static func isADTS(_ bytes: [UInt8]) -> Bool {
        bytes[0] == 0xFF && bytes[1] & 0xF6 == 0xF0
    }

    /// True when the content type alone says this is no AAC, so a large original isn't
    /// downloaded just to be thrown away. Unknown types get the benefit of the doubt.
    static func rulesOut(mimeType: String?) -> Bool {
        guard let mime = mimeType?.lowercased() else { return false }
        if mime == "application/ogg" || mime.hasPrefix("text/") || mime.contains("xml") || mime.contains("json") {
            return true
        }
        guard mime.hasPrefix("audio/") else { return false }
        return !["aac", "aacp", "x-aac", "mp4", "m4a", "x-m4a", "mp4a-latm"].contains(String(mime.dropFirst(6)))
    }

    /// Checks a finished download, and replaces an MP4 with its plain AAC.
    static func plainAAC(from file: URL) throws -> URL {
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var unwrapper = AACUnwrapper()
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var writer: FileHandle?
        defer { try? writer?.close() }
        do {
            while let chunk = try reader.read(upToCount: 256 * 1024), !chunk.isEmpty {
                let audio = try unwrapper.read(chunk)
                if unwrapper.mode == .plain { return file }
                guard !audio.isEmpty else { continue }
                if writer == nil {
                    guard FileManager.default.createFile(atPath: output.path, contents: nil) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    writer = try FileHandle(forWritingTo: output)
                }
                try writer?.write(contentsOf: audio)
            }
            try unwrapper.finish()
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
        try? FileManager.default.removeItem(at: file)
        return output
    }
}

/// Packs plain AAC into a regular M4A, which has a table of where every frame starts.
///
/// Without one the engine guesses a position from the size of the first frames. That works
/// for MP3 at a constant bitrate, but AAC spends little on a quiet intro, and a jump to the
/// middle of the song could land a minute off.
enum SeekableAAC {
    /// Replaces the plain file and returns the new one. Should that fail, the plain one
    /// still plays, so it is returned as it was.
    static func file(replacing plain: URL) async -> URL {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try pack(plain, into: output)
            try? FileManager.default.removeItem(at: plain)
            return output
        } catch {
            PlayTrace.error("could not index AAC", details: "\(error)")
            try? FileManager.default.removeItem(at: output)
            return plain
        }
    }

    private static func pack(_ plain: URL, into output: URL) throws {
        var source: AudioFileID?
        try check(AudioFileOpenURL(plain as CFURL, .readPermission, kAudioFileAAC_ADTSType, &source))
        guard let source else { throw CocoaError(.fileReadUnknown) }
        defer { AudioFileClose(source) }

        var format = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioFileGetProperty(source, kAudioFilePropertyDataFormat, &formatSize, &format))
        // How to decode the frames, which M4A keeps apart from them.
        var cookieSize: UInt32 = 0
        try check(AudioFileGetPropertyInfo(source, kAudioFilePropertyMagicCookieData, &cookieSize, nil))
        var cookie = [UInt8](repeating: 0, count: Int(cookieSize))
        try check(AudioFileGetProperty(source, kAudioFilePropertyMagicCookieData, &cookieSize, &cookie))

        var target: AudioFileID?
        try check(AudioFileCreateWithURL(output as CFURL, kAudioFileM4AType, &format, .eraseFile, &target))
        guard let target else { throw CocoaError(.fileWriteUnknown) }
        do {
            try check(AudioFileSetProperty(target, kAudioFilePropertyMagicCookieData, cookieSize, cookie))
            try copyFrames(from: source, to: target)
            // Moves the table to the front, where the engine can read it first.
            try check(AudioFileOptimize(target))
        } catch {
            AudioFileClose(target)
            throw error
        }
        try check(AudioFileClose(target))
    }

    private static func copyFrames(from source: AudioFileID, to target: AudioFileID) throws {
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        var frames = [AudioStreamPacketDescription](repeating: .init(), count: 256)
        var position: Int64 = 0
        while true {
            var byteCount = UInt32(buffer.count)
            var count = UInt32(frames.count)
            let status = AudioFileReadPacketData(source, false, &byteCount, &frames, position, &count, &buffer)
            guard status == noErr || status == kAudioFileEndOfFileError else { try check(status); return }
            guard count > 0 else { break }
            try check(AudioFileWritePackets(target, false, byteCount, frames, position, &count, buffer))
            position += Int64(count)
        }
        guard position > 0 else { throw CocoaError(.fileReadCorruptFile) }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}

/// Reads the AAC track out of a fragmented MP4 as it arrives: `moov` describes the track,
/// each `moof` lists the sizes of the frames in the `mdat` after it, and every frame gets
/// an ADTS header.
///
/// A regular MP4 keeps that list in one table the server can only write at the very end,
/// so none of them streams one. It counts as "not AAC" and the caller asks for MP3.
private struct FragmentedMP4 {
    private struct Run {
        /// Where in the file its first frame starts. Nil: right after the previous run, or
        /// at the start of the next `mdat`.
        var start: Int?
        var sizes: ArraySlice<Int>
    }

    /// Far above any real index. Keeps a damaged length from collecting the whole file.
    private static let largestIndex = 32 * 1024 * 1024

    private(set) var hasOutput = false
    private var track: MP4Track?
    private var runs: ArraySlice<Run> = []
    /// Position in the file of the first pending byte.
    private var position = 0
    /// End of the `mdat` being read. `Int.max` when it runs to the end of the file.
    private var mdatEnd: Int?
    /// End of a box with nothing of interest in it.
    private var skipEnd: Int?

    mutating func read(_ pending: inout [UInt8]) throws -> Data {
        var output = Data()
        var used = 0
        defer {
            pending.removeFirst(used)
            position += used
        }
        while used < pending.count {
            if let end = mdatEnd {
                let isDone = try readFrames(pending, &used, upTo: end, into: &output)
                guard isDone else { break }
                mdatEnd = nil
                continue
            }
            if let end = skipEnd {
                used += min(end - position - used, pending.count - used)
                guard position + used == end else { break }
                skipEnd = nil
                continue
            }
            guard let box = MP4Box(pending, at: used) else { break }
            guard box.size >= box.headerSize else { throw AACUnwrapper.Damaged() }
            if box.type == "mdat" {
                // No track or no frame list yet: a regular MP4, or not audio.
                guard track != nil, !runs.isEmpty else { throw AACUnwrapper.NotAAC() }
                mdatEnd = box.size == .max ? .max : position + used + box.size
                used += box.headerSize
                continue
            }
            guard box.type == "moov" || box.type == "moof" else {
                skipEnd = box.size == .max ? .max : position + used + box.size
                continue
            }
            let isUnfinished = box.type == "moof" && box.size == .max
            guard let size = isUnfinished ? try Self.length(ofUnfinished: pending[used...]) : box.size else { break }
            guard size <= Self.largestIndex else { throw AACUnwrapper.Damaged() }
            guard used + size <= pending.count else { break }
            let body = pending[(used + box.headerSize)..<(used + size)]
            if box.type == "moov" {
                guard let found = MP4Track(moov: body) else { throw AACUnwrapper.NotAAC() }
                track = found
            } else if let track {
                runs.append(contentsOf: Self.runs(in: body, track: track, moofStart: isUnfinished ? nil : position + used))
            }
            used += size
        }
        return output
    }

    /// The length of a `moof` that says zero. ffmpeg fills lengths in afterwards, which it
    /// can't do in a pipe once the start of the box has left its buffer. So a song of more
    /// than a few minutes arrives with zeros for this box and the ones around its frame
    /// list, and with the lengths themselves as stray bytes behind the list, where they
    /// push the audio away from where the list says it is. The frames are fine, though, and
    /// start with the `mdat` right after those strays. Nil while more bytes are needed.
    private static func length(ofUnfinished moof: ArraySlice<UInt8>) throws -> Int? {
        guard let traf = MP4Box.children(of: moof.dropFirst(8), named: "traf").first,
              let trun = MP4Box.children(of: traf, named: "trun").first,
              var fields = MP4Fields(fullBox: trun), fields.int(4) != nil
        else { return nil }
        guard fields.flags & 0x1 != 0 else { throw AACUnwrapper.Damaged() }
        guard let audioStart = fields.int(4) else { return nil }
        let listEnd = audioStart - 8
        guard (8...largestIndex).contains(listEnd) else { throw AACUnwrapper.Damaged() }
        for length in stride(from: listEnd, through: listEnd + 32, by: 4) {
            guard moof.count >= length + 8 else { return nil }
            if MP4Box(moof.dropFirst(length))?.type == "mdat" { return length }
        }
        throw AACUnwrapper.Damaged()
    }

    /// False when more bytes are needed.
    private mutating func readFrames(
        _ bytes: [UInt8], _ used: inout Int, upTo end: Int, into output: inout Data
    ) throws -> Bool {
        guard let track else { throw AACUnwrapper.Damaged() }
        while var run = runs.first {
            // Frames of a later `mdat`.
            if let start = run.start, start >= end { break }
            if let start = run.start, start > position + used {
                let skipped = min(start - position - used, bytes.count - used)
                used += skipped
                guard position + used == start else { return false }
            }
            run.start = nil
            while let size = run.sizes.first {
                guard position + used + size <= end else { throw AACUnwrapper.Damaged() }
                guard used + size <= bytes.count else {
                    runs[runs.startIndex] = run
                    return false
                }
                output.append(contentsOf: try track.header(frameSize: size))
                output.append(contentsOf: bytes[used..<(used + size)])
                used += size
                hasOutput = true
                run.sizes = run.sizes.dropFirst()
            }
            runs = runs.dropFirst()
        }
        if end == .max {
            used = bytes.count
            return false
        }
        let rest = min(end - position - used, bytes.count - used)
        used += rest
        return position + used == end
    }

    /// - Parameter moofStart: nil when the positions in the list can't be trusted.
    private static func runs(in moof: ArraySlice<UInt8>, track: MP4Track, moofStart: Int?) -> [Run] {
        var found: [Run] = []
        for traf in MP4Box.children(of: moof, named: "traf") {
            guard let header = MP4Box.children(of: traf, named: "tfhd").first,
                  var fields = MP4Fields(fullBox: header), fields.int(4) == track.id
            else { continue }
            var base = moofStart
            var defaultSize = track.defaultFrameSize
            if fields.flags & 0x1 != 0, let offset = fields.int(8), moofStart != nil { base = offset }
            if fields.flags & 0x2 != 0 { _ = fields.int(4) }
            if fields.flags & 0x8 != 0 { _ = fields.int(4) }
            if fields.flags & 0x10 != 0, let size = fields.int(4) { defaultSize = size }

            for trun in MP4Box.children(of: traf, named: "trun") {
                guard var fields = MP4Fields(fullBox: trun), let count = fields.int(4) else { continue }
                var start: Int?
                if fields.flags & 0x1 != 0, let offset = fields.int(4), let base {
                    start = base &+ Int(Int32(truncatingIfNeeded: offset))
                }
                if fields.flags & 0x4 != 0 { _ = fields.int(4) }
                var sizes: [Int] = []
                for _ in 0..<min(count, trun.count + 1) {
                    if fields.flags & 0x100 != 0 { _ = fields.int(4) }
                    guard let size = fields.flags & 0x200 != 0 ? fields.int(4) : defaultSize else { break }
                    sizes.append(size)
                    if fields.flags & 0x400 != 0 { _ = fields.int(4) }
                    if fields.flags & 0x800 != 0 { _ = fields.int(4) }
                }
                found.append(Run(start: start, sizes: sizes[...]))
            }
        }
        return found
    }
}

/// The AAC track of an MP4, as far as an ADTS header needs it.
private struct MP4Track {
    let id: Int
    let defaultFrameSize: Int
    private let profile: UInt8
    private let rateIndex: UInt8
    private let channels: UInt8

    private static let rates = [
        96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000, 7_350,
    ]

    init?(moov: ArraySlice<UInt8>) {
        for trak in MP4Box.children(of: moov, named: "trak") {
            guard let config = Self.audioConfig(in: trak),
                  let tkhd = MP4Box.children(of: trak, named: "tkhd").first,
                  var fields = MP4Fields(fullBox: tkhd)
            else { continue }
            _ = fields.int(fields.version == 1 ? 16 : 8)
            guard let id = fields.int(4), let parsed = Self.parse(config) else { return nil }
            self.id = id
            (profile, rateIndex, channels) = parsed
            defaultFrameSize = Self.defaultFrameSize(in: moov, track: id)
            return
        }
        return nil
    }

    private static func defaultFrameSize(in moov: ArraySlice<UInt8>, track: Int) -> Int {
        for mvex in MP4Box.children(of: moov, named: "mvex") {
            for trex in MP4Box.children(of: mvex, named: "trex") {
                guard var fields = MP4Fields(fullBox: trex), fields.int(4) == track else { continue }
                _ = fields.int(8)
                return fields.int(4) ?? 0
            }
        }
        return 0
    }

    /// The decoder configuration in `esds`, down from the sample description.
    private static func audioConfig(in trak: ArraySlice<UInt8>) -> ArraySlice<UInt8>? {
        var level = trak
        for name in ["mdia", "minf", "stbl", "stsd"] {
            guard let next = MP4Box.children(of: level, named: name).first else { return nil }
            level = next
        }
        // stsd: version, flags and entry count, then the entries. An audio entry has 28
        // bytes of its own before its boxes, and 16 more in QuickTime's version 1.
        guard let entry = MP4Box.children(of: level.dropFirst(8), named: "mp4a").first, entry.count > 28 else { return nil }
        let isVersion1 = entry[entry.startIndex + 9] == 1
        guard let esds = MP4Box.children(of: entry.dropFirst(isVersion1 ? 44 : 28), named: "esds").first,
              var fields = MP4Fields(fullBox: esds)
        else { return nil }
        // ES descriptor (3) > decoder config (4) > decoder specific info (5).
        guard fields.descriptor(3) != nil, fields.int(2) != nil, let flags = fields.int(1) else { return nil }
        if flags & 0x80 != 0 { _ = fields.int(2) }
        if flags & 0x40 != 0, let length = fields.int(1) { fields.skip(length) }
        if flags & 0x20 != 0 { _ = fields.int(2) }
        guard fields.descriptor(4) != nil, fields.int(1) == 0x40 else { return nil }
        fields.skip(12)
        guard let length = fields.descriptor(5) else { return nil }
        return fields.bytes(length)
    }

    private static func parse(_ config: ArraySlice<UInt8>) -> (UInt8, UInt8, UInt8)? {
        guard config.count >= 2 else { return nil }
        var bits = config.prefix(5).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } << (8 * UInt64(max(0, 5 - config.count)))
        bits <<= 24
        func take(_ count: UInt64) -> Int {
            defer { bits <<= count }
            return Int(bits >> (64 - count))
        }
        // ADTS can only name the first four kinds: Main, LC, SSR and LTP.
        let kind = take(5)
        var rate = take(4)
        if rate == 15 {
            guard config.count >= 5, let index = rates.firstIndex(of: take(24)) else { return nil }
            rate = index
        }
        let channels = take(4)
        guard (1...4).contains(kind), rate < rates.count, (1...7).contains(channels) else { return nil }
        return (UInt8(kind - 1), UInt8(rate), UInt8(channels))
    }

    func header(frameSize: Int) throws -> [UInt8] {
        let length = frameSize + 7
        guard length < 1 << 13 else { throw AACUnwrapper.Damaged() }
        return [
            0xFF, 0xF1,
            profile << 6 | rateIndex << 2 | channels >> 2,
            (channels & 3) << 6 | UInt8(length >> 11),
            UInt8(length >> 3 & 0xFF),
            UInt8(length & 7) << 5 | 0x1F,
            0xFC,
        ]
    }
}

private struct MP4Box {
    let type: String
    let headerSize: Int
    /// Header included. `Int.max` when the box runs to the end of the file.
    let size: Int

    /// Nil until the whole header is there.
    init?(_ bytes: [UInt8], at start: Int) {
        self.init(bytes[start...])
    }

    init?(_ bytes: ArraySlice<UInt8>) {
        var fields = MP4Fields(bytes)
        guard let short = fields.int(4), let name = fields.bytes(4) else { return nil }
        type = String(decoding: name, as: UTF8.self)
        switch short {
        case 0:
            (headerSize, size) = (8, .max)
        case 1:
            guard let long = fields.int(8) else { return nil }
            // Zero, which every caller refuses, for a length no file has.
            (headerSize, size) = (16, (16...(1 << 48)).contains(long) ? long : 0)
        default:
            (headerSize, size) = (8, short)
        }
    }

    /// The contents of the boxes with this name directly inside `bytes`.
    static func children(of bytes: ArraySlice<UInt8>, named name: String) -> [ArraySlice<UInt8>] {
        var found: [ArraySlice<UInt8>] = []
        var rest = bytes
        while let box = MP4Box(rest) {
            let size = min(box.size, rest.count)
            guard size >= box.headerSize else { break }
            if box.type == name { found.append(rest.prefix(size).dropFirst(box.headerSize)) }
            rest = rest.dropFirst(size)
        }
        return found
    }
}

/// Big-endian numbers read one after another. Nil past the end.
private struct MP4Fields {
    private var rest: ArraySlice<UInt8>
    private(set) var version = 0
    private(set) var flags = 0

    init(_ bytes: ArraySlice<UInt8>) { rest = bytes }

    init?(fullBox bytes: ArraySlice<UInt8>) {
        rest = bytes
        guard let version = int(1), let flags = int(3) else { return nil }
        self.version = version
        self.flags = flags
    }

    mutating func bytes(_ count: Int) -> ArraySlice<UInt8>? {
        guard count >= 0, rest.count >= count else { return nil }
        defer { rest = rest.dropFirst(count) }
        return rest.prefix(count)
    }

    mutating func skip(_ count: Int) { _ = bytes(count) }

    /// Fields wider than 8 bytes only get skipped, so their value doesn't matter. An 8-byte
    /// one too large for `Int` comes out negative or nonsensical and fails its range check.
    mutating func int(_ count: Int) -> Int? {
        bytes(count).map { $0.reduce(0) { $0 << 8 | Int($1) } }
    }

    /// Steps into an MPEG-4 descriptor with this tag and returns its length.
    mutating func descriptor(_ tag: Int) -> Int? {
        guard int(1) == tag else { return nil }
        var length = 0
        for _ in 0..<4 {
            guard let byte = int(1) else { return nil }
            length = length << 7 | byte & 0x7F
            if byte & 0x80 == 0 { break }
        }
        return length
    }
}
