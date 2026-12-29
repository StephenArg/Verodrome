import Foundation

/// Puts the table of contents (`moov`) of a stored M4A in front of its sound.
///
/// Many M4As carry it at the end, podcasts in particular. The engine reads from the front and
/// gives up on such a file unless its name ends in ".m4a", which cached files don't.
enum TableFirstM4A {
    /// A few short reads, so it can be asked before every start.
    static func isNeeded(for file: URL) -> Bool {
        layout(of: file) != nil
    }

    /// Rearranges the file where it lies, without touching the sound itself. One that can't
    /// be rearranged is left as it was.
    static func rearrange(_ file: URL) async {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            // Looked at again: another caller may have been faster.
            guard let layout = layout(of: file) else { return }
            try write(file, as: layout, into: output)
            _ = try FileManager.default.replaceItemAt(file, withItemAt: output)
        } catch {
            PlayTrace.error("could not rearrange M4A", details: "\(error)")
            try? FileManager.default.removeItem(at: output)
        }
    }

    private struct Layout {
        /// Where the table goes: right behind the file type, which has to stay first.
        let target: Int
        let table: Range<Int>
        let end: Int
    }

    /// Nil unless this is an MP4 whose table follows its sound.
    private static func layout(of file: URL) -> Layout? {
        guard let reader = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? reader.close() }
        guard let end = (try? reader.seekToEnd()).map(Int.init) else { return nil }
        var position = 0
        var target: Int?
        var hasPassedSound = false
        while position < end {
            guard (try? reader.seek(toOffset: UInt64(position))) != nil,
                  let header = try? reader.read(upToCount: 16),
                  let box = MP4Box([UInt8](header)[...]),
                  box.size >= box.headerSize, box.size <= end - position else { return nil }
            let next = position + box.size
            switch box.type {
            case "ftyp" where position == 0: target = next
            case "mdat": hasPassedSound = true
            case "moov":
                guard let target, hasPassedSound else { return nil }
                return Layout(target: target, table: position..<next, end: end)
            default: break
            }
            guard target != nil else { return nil }
            position = next
        }
        return nil
    }

    private static func write(_ file: URL, as layout: Layout, into output: URL) throws {
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        guard FileManager.default.createFile(atPath: output.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let writer = try FileHandle(forWritingTo: output)
        defer { try? writer.close() }

        func copy(_ range: Range<Int>) throws {
            try reader.seek(toOffset: UInt64(range.lowerBound))
            var left = range.count
            while left > 0 {
                try autoreleasepool {
                    guard let chunk = try reader.read(upToCount: min(left, 1 << 20)), !chunk.isEmpty else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    try writer.write(contentsOf: chunk)
                    left -= chunk.count
                }
            }
        }

        try reader.seek(toOffset: UInt64(layout.table.lowerBound))
        guard let table = try reader.read(upToCount: layout.table.count), table.count == layout.table.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try copy(0..<layout.target)
        try writer.write(contentsOf: Data(moved([UInt8](table), to: layout.target, from: layout.table.lowerBound)))
        try copy(layout.target..<layout.table.lowerBound)
        try copy(layout.table.upperBound..<layout.end)
    }

    /// The table says where in the file each piece of sound starts. Whatever lies between its
    /// new and its old place moves back by its own length.
    private static func moved(_ table: [UInt8], to target: Int, from source: Int) throws -> [UInt8] {
        guard let header = MP4Box(table[...]) else { throw CocoaError(.fileReadCorruptFile) }
        var boxes = [table.dropFirst(header.headerSize)]
        for name in ["trak", "mdia", "minf", "stbl"] {
            boxes = boxes.flatMap { MP4Box.children(of: $0, named: name) }
        }
        var result = table
        var count = 0
        for (name, width) in [("stco", 4), ("co64", 8)] {
            for list in boxes.flatMap({ MP4Box.children(of: $0, named: name) }) {
                guard var fields = MP4Fields(fullBox: list), let entries = fields.int(4),
                      entries <= list.count / width else { throw CocoaError(.fileReadCorruptFile) }
                for entry in 0..<entries {
                    guard let offset = fields.int(width) else { throw CocoaError(.fileReadCorruptFile) }
                    count += 1
                    guard (target..<source).contains(offset) else { continue }
                    let new = offset + table.count
                    guard width == 8 || new <= Int(UInt32.max) else { throw CocoaError(.fileReadTooLarge) }
                    let place = list.startIndex + 8 + entry * width
                    for byte in 0..<width {
                        result[place + byte] = UInt8(truncatingIfNeeded: new >> (8 * (width - 1 - byte)))
                    }
                }
            }
        }
        // None at all means a table this can't read, such as a compressed one.
        guard count > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }
}
