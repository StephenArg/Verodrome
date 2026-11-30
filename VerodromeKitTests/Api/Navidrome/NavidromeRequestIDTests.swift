import XCTest
@testable import VerodromeKit

final class NavidromeRequestIDTests: XCTestCase {

    func testPre064LeavesOverflowingNanoidAlone() {
        XCTAssertEqual(
            NavidromeRequestID.resolve(
                "zzzzzzzzzzzzzzzzzzzzzz",
                serverTypeName: "navidrome",
                version: "0.63.2 (aa84e645)"
            ),
            "zzzzzzzzzzzzzzzzzzzzzz"
        )
    }

    func test064RemapsOverflowingNanoid() {
        XCTAssertEqual(
            NavidromeRequestID.resolve(
                "zzzzzzzzzzzzzzzzzzzzzz",
                serverTypeName: "navidrome",
                version: "0.64.0"
            ),
            "3LyqmwQBm5IRqlVjNYASwb"
        )
    }

    /// 0.65 kept the 0.64 canonical IDs, so stale local IDs must still be remapped.
    func test065RemapsOverflowingNanoid() {
        XCTAssertEqual(
            NavidromeRequestID.resolve(
                "zzzzzzzzzzzzzzzzzzzzzz",
                serverTypeName: "navidrome",
                version: "0.65.0 (7a1c3e9d)"
            ),
            "3LyqmwQBm5IRqlVjNYASwb"
        )
    }

    func test064LeavesAlreadyCanonicalIdAlone() {
        XCTAssertEqual(
            NavidromeRequestID.resolve(
                "5cLJPkLA5DK2BADhoeotPk",
                serverTypeName: "navidrome",
                version: "0.64.0"
            ),
            "5cLJPkLA5DK2BADhoeotPk"
        )
    }

    func testUnknownVersionDoesNotRewrite() {
        XCTAssertEqual(
            NavidromeRequestID.resolve(
                "zzzzzzzzzzzzzzzzzzzzzz",
                serverTypeName: "navidrome",
                version: nil
            ),
            "zzzzzzzzzzzzzzzzzzzzzz"
        )
    }

    func testNonNavidromeDoesNotRewrite() {
        XCTAssertEqual(
            NavidromeRequestID.resolve(
                "zzzzzzzzzzzzzzzzzzzzzz",
                serverTypeName: "Ampache",
                version: "6.6.0"
            ),
            "zzzzzzzzzzzzzzzzzzzzzz"
        )
    }
}
