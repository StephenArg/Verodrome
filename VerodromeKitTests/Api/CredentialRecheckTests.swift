import XCTest
@testable import VerodromeKit

@MainActor
final class CredentialRecheckTests: XCTestCase {
    private let key = AccountInfo(serverURL: "https://music.test", username: "vera").key
    private let otherKey = AccountInfo(serverURL: "https://music.test", username: "otto").key

    /// The server only blocked the login for a while, as Navidrome does after several bad
    /// attempts from the same address.
    func testAcceptedOnTheSecondTry() async {
        let outcome = await outcome { }
        XCTAssertEqual(outcome, .accepted)
    }

    func testRefusedAgain() async {
        let password = await outcome { throw XmlParseError.serverError(code: 40, message: "Wrong username or password") }
        XCTAssertEqual(password, .rejected)
        let apiKey = await outcome { throw XmlParseError.serverError(code: 44, message: "Invalid API key") }
        XCTAssertEqual(apiKey, .rejected)
    }

    func testNoAnswerIsNotARejection() async {
        let offline = await outcome { throw URLError(.notConnectedToInternet) }
        XCTAssertEqual(offline, .inconclusive)
        let serverDown = await outcome { throw BackendApiError.http(status: 502, message: "bad gateway") }
        XCTAssertEqual(serverDown, .inconclusive)
    }

    func testWaitsOutTheServersBlock() {
        XCTAssertGreaterThan(CredentialRecheck.defaultDelay, .seconds(20))
    }

    /// Several requests fail at once when a session dies.
    func testABurstOfRejectionsMakesOneAttempt() async {
        let recheck = CredentialRecheck(delay: .milliseconds(50))
        var attempts = 0
        let done = expectation(description: "finished once")
        for _ in 0..<5 {
            recheck.start(for: key) { attempts += 1 } finish: { _ in done.fulfill() }
        }
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(attempts, 1)
    }

    func testALaterRejectionGetsItsOwnCheck() async {
        let recheck = CredentialRecheck(delay: .milliseconds(5))
        for _ in 0..<2 {
            let done = expectation(description: "finished")
            recheck.start(for: key) { } finish: { _ in done.fulfill() }
            await fulfillment(of: [done], timeout: 2)
        }
    }

    func testCancelledCheckNeverReports() async {
        let recheck = CredentialRecheck(delay: .milliseconds(30))
        let finished = expectation(description: "must not finish")
        finished.isInverted = true
        recheck.start(for: key) { } finish: { _ in finished.fulfill() }
        recheck.cancel()
        await fulfillment(of: [finished], timeout: 0.2)
    }

    /// The account can be switched while the retry is waiting for the server.
    func testCancelDuringTheAttemptNeverReports() async {
        let recheck = CredentialRecheck(delay: .milliseconds(1))
        let started = expectation(description: "attempt started")
        let finished = expectation(description: "must not finish")
        finished.isInverted = true
        recheck.start(for: key) {
            started.fulfill()
            try? await Task.sleep(for: .milliseconds(80))
            throw XmlParseError.serverError(code: 40, message: "Wrong username or password")
        } finish: { _ in finished.fulfill() }
        await fulfillment(of: [started], timeout: 2)
        recheck.cancel()
        await fulfillment(of: [finished], timeout: 0.3)
    }

    func testAnotherAccountReplacesTheCheck() async {
        let recheck = CredentialRecheck(delay: .milliseconds(40))
        let first = expectation(description: "replaced")
        first.isInverted = true
        let second = expectation(description: "finished")
        recheck.start(for: key) { } finish: { _ in first.fulfill() }
        recheck.start(for: otherKey) { } finish: { _ in second.fulfill() }
        await fulfillment(of: [second], timeout: 2)
        await fulfillment(of: [first], timeout: 0.1)
    }

    private func outcome(of attempt: @escaping @MainActor () async throws -> Void) async -> CredentialRecheck.Outcome {
        let recheck = CredentialRecheck(delay: .milliseconds(1))
        return await withCheckedContinuation { continuation in
            recheck.start(for: key, attempt: attempt) { continuation.resume(returning: $0) }
        }
    }
}
