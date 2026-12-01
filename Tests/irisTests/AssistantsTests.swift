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
            ("https://", "Add this Mac's host name after https://."),
            ("https:///", "Add this Mac's host name after https://."),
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
            client("c1", ["https://claude.ai/api/mcp/auth_callback", "https://other.example/cb"]),  // two hosts
            client("c2", ["https://claude.ai/cb", "https://claude.ai/other"], registeredAt: 1_999_500_000),
            client("c3", ["http://127.0.0.1:33418/callback"]),
            // A host registration now refuses, in a client store written before it did: never shown.
            client("c4", ["https://claude%2Eai/cb"]),
            client("c5", ["http://127.0.0.1:1/cb", "http://127.0.0.1:2/cb"]),  // one host on two ports
        ]
        let grants = [
            grant("g1", client: "c1", connectedAt: seconds - 100, host: "claude.ai"),
            grant("g8", client: "c1", connectedAt: seconds - 5, host: "other.example"),  // returned to its second
            grant("g9", client: "c1", connectedAt: seconds - 20),          // none kept, and two hosts: not known
            grant("g2", client: "c2"),                                     // none kept, one host; the registration's date
            grant("g3", client: "c3", connectedAt: seconds - 50),
            grant("g12", client: "c5", connectedAt: seconds - 15),
            grant("g13", client: "gone", connectedAt: seconds - 1, host: "[::1]:9"),
            grant("g4", client: "gone", connectedAt: seconds - 10),        // its registration removed
            grant("g10", client: "c4", connectedAt: seconds - 30),
            grant("g11", client: "c1", connectedAt: seconds - 40, host: "claude%2eai"),  // a kept host not plain: unknown
            grant("g5", client: "c2", expiresIn: -1),                      // over: not shown
            grant("g6", client: "c2", connectedAt: seconds - 60, resource: "https://old.example.ts.net/mcp"),
        ]
        let rows = assistantRows(grants, clients, now: now)
        XCTAssertEqual(rows.map(\.host), ["127.0.0.1", "127.0.0.1", "[::1]", "claude.ai", "claude.ai", "claude.ai",
                                          "other.example", nil, nil, nil, nil], "never a port")
        XCTAssertEqual(rows.map(\.key), ["g3", "g12", "g13", "g2", "g1", "g6", "g8", "g11", "g10", "g9", "g4"],
                       "by host, unknown last, then by when each connected; one for an address set before too")
        XCTAssertEqual(rows.map(\.sharesHost), [true, true, false, true, true, true, false, true, true, true, true])
        XCTAssertEqual(rows[3].connected, Date(timeIntervalSince1970: 1_999_500_000))
        XCTAssertEqual(rows[4].connected, Date(timeIntervalSince1970: TimeInterval(seconds - 100)))
        XCTAssertEqual(assistantWords(rows[7]).title, "Unknown Assistant")
        XCTAssertNil(assistantWords(AssistantRow(host: nil, connected: nil, sharesHost: false, key: "x")).detail)
        XCTAssertEqual(["a.b", "a.b:8443", "[::1]", "[::1]:9", "127.0.0.1:1"].map(withoutPort), ["a.b", "a.b", "[::1]", "[::1]", "127.0.0.1"])
        // A refresh token alone keeps a grant usable.
        XCTAssertEqual(assistantRows([grant("g7", client: "c3", expiresIn: 86400)], clients,
                                     now: now.addingTimeInterval(7200)).map(\.key), ["g7"])
        XCTAssertEqual(assistantRows([], clients, now: now), [])

        // Disconnect names the one chosen: with its date, never a relative one, and time when another has its host.
        XCTAssertEqual(disconnectQuestion(rows[2]), "Disconnect [::1]?")
        let shared = disconnectQuestion(rows[4])
        XCTAssertTrue(shared.hasPrefix("Disconnect claude.ai (connected ") && shared.hasSuffix(")?"), shared)
        XCTAssertFalse(shared.contains("Today") || shared.contains("Yesterday"), shared)
        XCTAssertEqual(disconnectQuestion(AssistantRow(host: "a.b", connected: nil, sharesHost: true, key: "x")), "Disconnect a.b?")
    }

    func testOffered() {
        let on = RemoteServerStatus(phase: .on(port: 8765), pid: 10)
        XCTAssertTrue(assistantsOffered(on, served: origin, setting: origin))
        XCTAssertFalse(assistantsOffered(RemoteServerStatus(), served: origin, setting: origin), "off")
        XCTAssertFalse(assistantsOffered(RemoteServerStatus(phase: .starting, pid: 10), served: origin, setting: origin),
                       "not until it is on")
        XCTAssertFalse(assistantsOffered(on, served: origin, setting: "https://new.example.ts.net"),
                       "the address changed: not until the server given it is on")
        XCTAssertFalse(assistantsOffered(on, served: nil, setting: origin), "started without a public URL")
        XCTAssertFalse(assistantsOffered(on, served: origin, setting: nil), "the address removed")
        XCTAssertFalse(assistantsOffered(RemoteServerStatus(phase: .failed("x"), pid: nil), served: origin, setting: origin))
        XCTAssertFalse(assistantsOffered(RemoteServerStatus(phase: .outside([8765]), pid: nil), served: origin, setting: origin),
                       "a server run outside Iris")
    }

    /// An address change closes the last pairing window the menu opened, by its digest, while it can still be open.
    func testAddressChangeClosesTheLastCode() throws {
        let path = pairingPath(folder)
        let opened = try openPairingWindow(path, now: now)
        let last = (digest: tokenDigest(opened.code), expiresAt: opened.expiresAt)
        XCTAssertNil(codeToClose(nil, now: now))
        XCTAssertNil(codeToClose(last, now: Date(timeIntervalSince1970: TimeInterval(opened.expiresAt))), "expired: nothing to close")
        let digest = try XCTUnwrap(codeToClose(last, now: now))
        XCTAssertTrue(try closePairingWindow(path, only: digest, now: now))
        XCTAssertNil(try readPairingWindow(path))
    }

    func testStopClosesOnlyItsOwnWindow() throws {
        let path = pairingPath(folder)
        let first = try openPairingWindow(path)
        let second = try openPairingWindow(path)
        XCTAssertFalse(try closePairingWindow(path, only: tokenDigest(first.code)), "replaced since: left open")
        XCTAssertEqual(try readPairingWindow(path)?.sha256, tokenDigest(second.code))
        XCTAssertTrue(try closePairingWindow(path, only: tokenDigest(second.code)))
        XCTAssertNil(try readPairingWindow(path))
        XCTAssertFalse(try closePairingWindow(path, only: tokenDigest(second.code)), "none open")
        _ = try openPairingWindow(path)
        XCTAssertTrue(try closePairingWindow(path), "the CLI's --close closes whatever is open")
    }

    func testReadAndDisconnect() throws {
        let tokens = folder + "/" + tokenStoreName
        let clients = folder + "/" + clientStoreName
        XCTAssertEqual(readAssistants(setting: nil, stateDir: folder, now: now), .off)
        XCTAssertEqual(readAssistants(setting: "https://bad/", stateDir: folder, now: now), .off)
        XCTAssertEqual(readAssistants(setting: origin, stateDir: folder, now: now), .rows([]), "no stores is none signed in")

        try updateClientStore(clients) { $0 = [self.client("c1", ["https://claude.ai/cb"])] }
        // Listed for any address: one set before included.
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
