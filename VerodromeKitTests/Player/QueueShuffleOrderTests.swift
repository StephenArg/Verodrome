import XCTest
@testable import VerodromeKit

/// What shuffle does with the rows that aren't part of the album or playlist: songs the user
/// queued by hand, and the radio that carries on after the last track.
@MainActor
final class QueueShuffleOrderTests: XCTestCase {
    private let queue = PlayQueueHandler()

    private func song(_ id: String) -> QueueItem { QueueItem(playableId: id, title: id) }

    private func radio(_ id: String) -> QueueItem {
        var item = song(id)
        item.isRadioContinuation = true
        return item
    }

    private var ids: [String] { queue.activeQueue.map(\.playableId) }

    private func start(_ items: [QueueItem], at index: Int = 0) {
        queue.replaceContext(with: items, startAt: index)
    }

    func testQueuedSongsStayNextWhenShuffling() {
        start((0..<12).map { song("s\($0)") }, at: 3)
        queue.enqueueEphemeral([song("q0"), song("q1")])
        for _ in 0..<5 {
            queue.setShuffle(.on)
            XCTAssertEqual(Array(ids.prefix(3)), ["s3", "q0", "q1"])
            XCTAssertEqual(queue.currentIndex, 0)
            queue.setShuffle(.off)
            XCTAssertEqual(ids, ["s0", "s1", "s2", "s3", "q0", "q1"] + (4..<12).map { "s\($0)" })
            XCTAssertEqual(queue.currentItem?.playableId, "s3")
        }
    }

    func testAPlayingQueuedSongKeepsItsPlaceWhenShuffleIsTurnedOff() {
        start((0..<6).map { song("s\($0)") })
        queue.enqueueEphemeral([song("q0"), song("q1")])
        queue.setShuffle(.on)
        _ = queue.advance()
        XCTAssertEqual(queue.currentItem?.playableId, "q0")
        queue.setShuffle(.off)
        XCTAssertEqual(queue.currentItem?.playableId, "q0")
        XCTAssertEqual(ids, ["s0", "q0", "q1", "s1", "s2", "s3", "s4", "s5"])
    }

    func testRadioSongsAreNotDoubledWhenShuffleIsTurnedOff() {
        start((0..<4).map { song("s\($0)") } + [radio("r0"), radio("r1")])
        queue.setShuffle(.on)
        XCTAssertEqual(Array(ids.suffix(2)), ["r0", "r1"])
        queue.setShuffle(.off)
        XCTAssertEqual(ids, ["s0", "s1", "s2", "s3", "r0", "r1"])
    }

    func testShufflingWhileARadioSongPlaysStaysOnIt() {
        start((0..<4).map { song("s\($0)") } + [radio("r0"), radio("r1")], at: 4)
        queue.setShuffle(.on)
        XCTAssertEqual(queue.currentItem?.playableId, "r0")
        XCTAssertEqual(Set(ids.prefix(4)), ["s0", "s1", "s2", "s3"])
        queue.setShuffle(.off)
        XCTAssertEqual(queue.currentItem?.playableId, "r0")
        XCTAssertEqual(ids, ["s0", "s1", "s2", "s3", "r0", "r1"])
    }

    func testTheSameSongTwiceKeepsBothRows() {
        start([song("a"), song("b"), song("a"), song("c")], at: 2)
        let playing = queue.currentItem?.entryId
        queue.setShuffle(.on)
        XCTAssertEqual(queue.currentItem?.entryId, playing)
        XCTAssertEqual(ids.sorted(), ["a", "a", "b", "c"])
        queue.setShuffle(.off)
        XCTAssertEqual(queue.currentItem?.entryId, playing)
        XCTAssertEqual(queue.currentIndex, 2)
        XCTAssertEqual(ids, ["a", "b", "a", "c"])
    }
}
