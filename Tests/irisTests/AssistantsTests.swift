import XCTest
@testable import iris

/// What the menu shows of the assistants signed in, what Disconnect removes, and what Settings takes as the address.
final class AssistantsTests: XCTestCase {
    private let origin = "https://mac.example.ts.net"
    private let now = Date(timeIntervalSince1970: 2_000_000_000)
    private var folder = ""

    override func setUpWithError() throws {
        folder = NSTemporaryDirectory() + "iris-assistants-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: folder)
    }

    private func grant(_ id: String, client: String, connectedAt: Int? = nil, host: String? = nil, expiresIn: Int = 3600,
                       resource: String? = nil) -> OAuthGrant {
        let seconds = Int(now.timeIntervalSince1970)
        return OAuthGrant(client: client, resource: resource ?? protectedResource(origin), scope: grantScope, issuedAt: seconds,
                          access: .init(sha256: tokenDigest("a" + id), expiresAt: seconds + min(expiresIn, 3600)),
                          refresh: .init(sha256: tokenDigest("r" + id), expiresAt: seconds + expiresIn), id: id,
                          connectedAt: connectedAt, redirectHost: host)
    }

    private func client(_ id: String, _ uris: [String], registeredAt: Int = 1_999_000_000) -> OAuthClient {
        OAuthClient(id: id, redirectURIs: uris, registeredAt: registeredAt)
    }

    func testPublicAddress() throws {
        XCTAssertNil(try publicAddress(""))
        XCTAssertNil(try publicAddress("  \n"), "empty turns it off")
        XCTAssertEqual(try publicAddress(" https://Mac.Example.ts.net/ "), "https://mac.example.ts.net",
                       "spaces, capitals and a trailing slash are forgiven")
        XCTAssertEqual(try publicAddress("https://mac.example.ts.net:8443"), "https://mac.example.ts.net:8443")
        for (typed, problem) in [
            ("http://mac.example.ts.net", "The address must start with https://."),
            ("mac.example.ts.net", "The address must start with https://."),
            ("https://mac.example.ts.net:443", "Leave out :443."),
            ("https://mac.example.ts.net/mcp", "Leave out /mcp: assistants are given it with /mcp added."),
            ("https://mac.example.ts.net/path", "Enter only https:// and a host name, like https://your-mac.tailnet.ts.net, with no path."),
            ("https://localhost", "Enter only https:// and a host name, like https://your-mac.tailnet.ts.net, with no path."),
        ] {
            XCTAssertThrowsError(try publicAddress(typed), typed) { XCTAssertEqual("\($0)", problem) }
        }
        // Whatever it takes, the server takes as it is.
        for typed in [" https://Mac.Example.ts.net/ ", "https://a.b:1"] {
            let address = try XCTUnwrap(try publicAddress(typed))
            XCTAssertEqual(try publicOrigin(address), address)
        }
    }

    func testRows() {
        let seconds = Int(now.timeIntervalSince1970)
        let clients = [
            client("c1", ["https://claude.ai/api/mcp/auth_callback", "https://other.example/cb"]),
            client("c2", ["https://Claude.AI/cb"], registeredAt: 1_999_500_000),
            client("c3", ["http://127.0.0.1:33418/callback"]),
        ]
        let grants = [
            grant("g1", client: "c1", connectedAt: seconds - 100),         // none kept: its client's first URI's
            grant("g8", client: "c1", connectedAt: seconds - 5, host: "other.example"),  // returned to its second
            grant("g2", client: "c2"),                                     // none of its own: the registration's
            grant("g3", client: "c3", connectedAt: seconds - 50),
            grant("g4", client: "gone", connectedAt: seconds - 10),        // its registration removed
            grant("g5", client: "c1", expiresIn: -1),                      // over: not shown
            grant("g6", client: "c1", resource: "https://old.example.ts.net/mcp"),  // for an address set before
        ]
        let rows = assistantRows(grants, clients, origin: origin, now: now)
        XCTAssertEqual(rows.map(\.host), [nil, "127.0.0.1", "claude.ai", "claude.ai", "other.example"])
        XCTAssertEqual(rows.map(\.key), ["g4", "g3", "g2", "g1", "g8"], "by host, then by when each connected")
        XCTAssertEqual(rows.map(\.sharesHost), [false, false, true, true, false], "two on one host show the time")
        XCTAssertEqual(rows[2].connected, Date(timeIntervalSince1970: 1_999_500_000))
        XCTAssertEqual(rows[3].connected, Date(timeIntervalSince1970: TimeInterval(seconds - 100)))
        XCTAssertEqual(assistantWords(rows[0]).title, "Unknown Assistant")
        XCTAssertNil(assistantWords(AssistantRow(host: nil, connected: nil, sharesHost: false, key: "x")).detail)
        // A refresh token alone keeps a grant usable.
        XCTAssertEqual(assistantRows([grant("g7", client: "c3", expiresIn: 86400)], clients, origin: origin,
                                     now: now.addingTimeInterval(7200)).map(\.key), ["g7"])
        XCTAssertEqual(assistantRows([], clients, origin: origin, now: now), [])
    }

    func testReadAndDisconnect() throws {
        let tokens = folder + "/" + tokenStoreName
        let clients = folder + "/" + clientStoreName
        XCTAssertEqual(readAssistants(setting: nil, stateDir: folder, now: now), .off)
        XCTAssertEqual(readAssistants(setting: "https://bad/", stateDir: folder, now: now), .off)
        XCTAssertEqual(readAssistants(setting: origin, stateDir: folder, now: now), .rows([]), "no stores is none signed in")

        try updateClientStore(clients) { $0 = [self.client("c1", ["https://claude.ai/cb"])] }
        try updateTokenStore(tokens) { $0 = ["g1", "g2", "g3"].map { self.grant($0, client: "c1") } }
        guard case .rows(let rows) = readAssistants(setting: origin, stateDir: folder, now: now) else {
            return XCTFail("rows")
        }
        XCTAssertEqual(rows.map(\.key), ["g1", "g2", "g3"])

        // Exactly the one chosen goes, and the others stay as they were.
        let before = try readTokenStore(tokens)
        XCTAssertTrue(try disconnectAssistant("g2", tokenStore: tokens))
        XCTAssertEqual(try readTokenStore(tokens), [before[0], before[2]])
        XCTAssertFalse(try disconnectAssistant("g2", tokenStore: tokens), "already gone changes nothing")
        XCTAssertEqual(try readClientStore(clients).count, 1, "the registration is left to be pruned")

        chmod(tokens, 0o644)
        guard case .unreadable = readAssistants(setting: origin, stateDir: folder, now: now) else {
            return XCTFail("a store others can read is a problem, never none signed in")
        }
    }
}
