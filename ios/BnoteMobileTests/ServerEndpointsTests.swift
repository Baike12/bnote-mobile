import XCTest
@testable import BnoteMobile

/// One base URL derives both services; these cases must match the Mac's
/// `remote/settings.rs::normalize_base_url` so a URL saved on one side is
/// accepted on the other.
final class ServerEndpointsTests: XCTestCase {
    func testNormalizeAcceptsBaseAndDropsTrailingSlash() throws {
        XCTAssertEqual(
            try ServerEndpoints.normalize("https://realbaike.tech/bnote/").absoluteString,
            "https://realbaike.tech/bnote"
        )
        XCTAssertEqual(
            try ServerEndpoints.normalize("  https://realbaike.tech/bnote  ").absoluteString,
            "https://realbaike.tech/bnote"
        )
        XCTAssertEqual(
            try ServerEndpoints.normalize("http://localhost:8092/bnote").absoluteString,
            "http://localhost:8092/bnote"
        )
        XCTAssertEqual(
            try ServerEndpoints.normalize("http://127.0.0.1:8092").absoluteString,
            "http://127.0.0.1:8092"
        )
    }

    func testNormalizeRejectsServiceSuffixes() {
        XCTAssertThrowsError(try ServerEndpoints.normalize("https://realbaike.tech/bnote/todo"))
        XCTAssertThrowsError(try ServerEndpoints.normalize("https://realbaike.tech/bnote/relay"))
    }

    func testNormalizeRejectsNonHttpsRemoteHosts() {
        XCTAssertThrowsError(try ServerEndpoints.normalize("http://realbaike.tech/bnote"))
        XCTAssertThrowsError(try ServerEndpoints.normalize("ws://realbaike.tech/bnote"))
    }

    func testNormalizeRejectsUserInfoQueryFragmentAndEmpty() {
        XCTAssertThrowsError(try ServerEndpoints.normalize("https://a:b@realbaike.tech/bnote"))
        XCTAssertThrowsError(try ServerEndpoints.normalize("https://realbaike.tech/bnote?x=1"))
        XCTAssertThrowsError(try ServerEndpoints.normalize("https://realbaike.tech/bnote#x"))
        XCTAssertThrowsError(try ServerEndpoints.normalize("   "))
        XCTAssertThrowsError(try ServerEndpoints.normalize("realbaike.tech/bnote"))
    }

    func testEndpointsDeriveFromBase() throws {
        let base = try ServerEndpoints.normalize("https://realbaike.tech/bnote")
        XCTAssertEqual(
            ServerEndpoints.todo(base).absoluteString,
            "https://realbaike.tech/bnote/todo"
        )
        XCTAssertEqual(
            ServerEndpoints.relay(base).absoluteString,
            "wss://realbaike.tech/bnote/relay/ws"
        )
    }

    func testEndpointsDeriveFromRootBase() throws {
        let base = try ServerEndpoints.normalize("https://example.com")
        XCTAssertEqual(ServerEndpoints.todo(base).absoluteString, "https://example.com/todo")
        XCTAssertEqual(ServerEndpoints.relay(base).absoluteString, "wss://example.com/relay/ws")
    }

    func testDefaultBaseIsTheDomainPrefix() {
        XCTAssertEqual(ServerEndpoints.defaultBase, "https://realbaike.tech/bnote")
    }

    func testLegacyIPMapsToDefault() {
        XCTAssertEqual(LegacyMigration.baseFromLegacy("http://101.96.243.197/b-todo"),
                       ServerEndpoints.defaultBase)
        XCTAssertEqual(LegacyMigration.baseFromLegacy("https://101.96.243.197/todo"),
                       ServerEndpoints.defaultBase)
    }

    func testLegacyDomainDropsServiceSuffix() {
        XCTAssertEqual(LegacyMigration.baseFromLegacy("https://realbaike.tech/bnote/todo"),
                       "https://realbaike.tech/bnote")
        XCTAssertEqual(LegacyMigration.baseFromLegacy("https://realbaike.tech/bnote/b-todo"),
                       "https://realbaike.tech/bnote")
        XCTAssertEqual(LegacyMigration.baseFromLegacy("https://realbaike.tech/bnote"),
                       "https://realbaike.tech/bnote")
    }

    func testLegacyUnknownHostKeepsOrigin() {
        XCTAssertEqual(LegacyMigration.baseFromLegacy("https://notes.example.com/x"),
                       "https://notes.example.com/x")
        XCTAssertNil(LegacyMigration.baseFromLegacy(""))
        // Plain http on a remote host has no https successor.
        XCTAssertNil(LegacyMigration.baseFromLegacy("http://notes.example.com/x"))
    }
}
