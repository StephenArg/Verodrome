import XCTest
@testable import VerodromeKit

final class DeepLinkRouterTests: XCTestCase {
    func testPlayQuery() {
        let url = URL(string: "verodrome://play?q=Hello%20World")!
        XCTAssertEqual(DeepLinkRouter.parse(url), .play(query: "Hello World"))
    }

    func testXCallbackSearch() {
        let url = URL(string: "verodrome://x-callback-url/search?query=jazz")!
        XCTAssertEqual(DeepLinkRouter.parse(url), .search(query: "jazz"))
    }

    func testQueriesWithSignsInThemArriveWhole() {
        for (link, query) in [
            ("verodrome://play?q=100%25%20Pure", "100% Pure"),
            ("verodrome://play?q=Rock%20%26%20Roll%20%2B%20More", "Rock & Roll + More"),
            ("verodrome://play?q=Hello%2520World", "Hello World")
        ] {
            XCTAssertEqual(DeepLinkRouter.parse(URL(string: link)!), .play(query: query))
        }
    }

    func testNavigateLibrary() {
        let url = URL(string: "verodrome://library")!
        XCTAssertEqual(DeepLinkRouter.parse(url), .navigate(destination: "library"))
    }
}
