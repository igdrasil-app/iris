import ArgumentParser
import XCTest
@testable import iris

/// OAuth with --public-url: the origin it takes, the metadata and the challenge, which tokens the gate lets in,
/// and the token store. Tokens are made here; OAuthServerTests has the endpoints that issue them.
final class OAuthTests: XCTestCase {
    let token = String(repeating: "t", count: 43)
    let origin = "https://mac.example.ts.net"
    private var folder = ""

    override func setUpWithError() throws {
        folder = NSTemporaryDirectory() + "iris-oauth-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: folder)
    }

    private func head(_ headers: [(String, String)], method: String = "POST", target: String = "/mcp") -> RequestHead {
        RequestHead(method: method, target: target, headers: headers.map { ($0.0.lowercased(), $0.1) })
    }

    private func grant(_ access: String, resource: String? = nil, scope: String = "mcp", expiresIn: Int = 3600,
                       issuedIn: Int = 0) -> OAuthGrant {
        let now = Int(Date().timeIntervalSince1970)
        return OAuthGrant(client: "client-1", resource: resource ?? protectedResource(origin), scope: scope, issuedAt: now + issuedIn,
                          access: .init(sha256: tokenDigest(access), expiresAt: now + expiresIn), refresh: nil)
    }

    func testPublicOrigin() {
        for good in ["https://mac.example.ts.net", "https://iris-test.invalid", "https://a.b:8443", "https://10.0.0.1"] {
            XCTAssertEqual(try publicOrigin(good), good)
        }
        for bad in ["http://mac.example.ts.net", "https://mac.example.ts.net/", "https://mac.example.ts.net/mcp",
                    "https://Mac.example.ts.net", "HTTPS://mac.example.ts.net", "https://localhost", "https://a.b:443",
                    "https://a.b:0", "https://a.b:65536", "https://a.b:080", "https://a.b:", "https://user@a.b",
                    "https://a.b?x", "https://a.b#x", "https://-a.b", "https://a-.b", "https://a..b", "https://[::1]",
                    "https://a.b\"", "https://a.b, error=x", "mac.example.ts.net", ""] {
            XCTAssertThrowsError(try publicOrigin(bad), bad)
        }
    }

    /// Only a server the app started takes --public-url: no other could have a sign-in approved.
    func testOnlyTheAppPassesAPublicURL() throws {
        let previous = ProcessInfo.processInfo.environment[reportActivityVariable]
        defer { if let previous { setenv(reportActivityVariable, previous, 1) } else { unsetenv(reportActivityVariable) } }
        // A token file that is not there: a run that passes the check stops at it, with nothing served.
        let arguments = ["--http", "--public-url", origin, "--token-file", folder + "/none"]
        unsetenv(reportActivityVariable)
        XCTAssertEqual(try MCP.parse(arguments).publicURL, origin, "parsed anywhere, as the app reads a running server's")
        XCTAssertThrowsError(try MCP.parse(arguments).run()) { XCTAssertTrue($0 is ValidationError, "\($0)") }
        setenv(reportActivityVariable, "1", 1)
        XCTAssertThrowsError(try MCP.parse(arguments).run()) { XCTAssertTrue($0 is IrisError, "\($0)") }
        XCTAssertThrowsError(try MCP.parse(["--http", "--public-url", origin + "/"]))
        XCTAssertThrowsError(try MCP.parse(["--public-url", origin]), "needs --http")
    }


    func testMetadataAndChallenge() throws {
        let document = resourceMetadata(origin)
        XCTAssertEqual(document as NSDictionary, ["resource": "https://mac.example.ts.net/mcp",
                                                   "authorization_servers": ["https://mac.example.ts.net"],
                                                   "bearer_methods_supported": ["header"]] as NSDictionary)
        XCTAssertEqual(oauthChallenge(origin, presented: false),
                       #"Bearer resource_metadata="https://mac.example.ts.net/.well-known/oauth-protected-resource/mcp""#)
        XCTAssertEqual(oauthChallenge(origin, presented: true),
                       #"Bearer resource_metadata="https://mac.example.ts.net/.well-known/oauth-protected-resource/mcp", error="invalid_token""#)
    }

    /// With OAuth off (no closure) the gate answers each kind of head as before OAuth, the token first; and the
    /// replies' bytes with no challenge or Allow set are those of before.
    func testOffIsUnchanged() {
        let wrong = [("Authorization", "Bearer wrong")]
        let right = [("Authorization", "Bearer \(token)")]
        let cases: [(String, RequestHead, Int)] = [
            ("Origin", head([("Origin", "https://example.com"), ("Content-Length", "2")]), 403),
            ("path", head([("Content-Length", "2")], target: "/other"), 404),
            ("metadata path", head([], method: "GET", target: metadataPath), 404),
            ("GET", head([("Content-Length", "2")], method: "GET"), 405),
            ("DELETE", head([("Content-Length", "2")], method: "DELETE"), 405),
            ("Accept", head([("Accept", "text/html"), ("Content-Length", "2")]), 406),
            ("Expect", head([("Expect", "100-continue"), ("Content-Length", "2")]), 417),
            ("framing", head([("Transfer-Encoding", "chunked")]), 400),
        ]
        for (name, base, status) in cases {
            for (label, auth, expected) in [("right", right, status), ("wrong", wrong, 401), ("none", [], 401)] {
                let request = RequestHead(method: base.method, target: base.target, headers: auth.map { ($0.0.lowercased(), $0.1) } + base.headers)
                XCTAssertEqual(gate(request, token: token), .refuse(status: expected), "\(name), \(label)")
            }
        }
        XCTAssertEqual(String(decoding: Reply(status: 401).encoded, as: UTF8.self),
                       "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nWWW-Authenticate: Bearer\r\nConnection: close\r\n\r\n")
        XCTAssertEqual(String(decoding: Reply(status: 405).encoded, as: UTF8.self),
                       "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nAllow: POST\r\nConnection: close\r\n\r\n")
        let server = HTTPServer(token: token, offering: [], writes: nil, note: "", reportsActivity: false, oauth: nil)
        for path in [metadataPath, "/.well-known/oauth-protected-resource"] {
            XCTAssertEqual(gate(head([], method: "GET", target: path), token: token), .refuse(status: 401), path)
            XCTAssertEqual(gate(head([("Authorization", "Bearer \(token)")], method: "GET", target: path), token: token),
                           .refuse(status: 404), path)
            XCTAssertEqual(text(server, head([], method: "GET", target: path)),
                           "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nWWW-Authenticate: Bearer\r\nConnection: close\r\n\r\n")
        }
    }

    func testMetadataGate() {
        let never: (String) throws -> Bool = { _ in XCTFail("no token is looked up for the metadata"); return false }
        for path in [metadataPath, metadataPath + "?x=1"] {
            XCTAssertEqual(gate(head([], method: "GET", target: path), token: token, accessToken: never), .metadata, path)
        }
        let path = metadataPath
        // A token, right or wrong, changes nothing here.
        for bearer in ["wrong", token] {
            XCTAssertEqual(gate(head([("Authorization", "Bearer \(bearer)")], method: "GET", target: path), token: token,
                                accessToken: never), .metadata)
        }
        XCTAssertEqual(gate(head([("Origin", "https://example.com")], method: "GET", target: path), token: token, accessToken: never),
                       .refuse(status: 403))
        XCTAssertEqual(gate(head([("Content-Length", "0")], method: "POST", target: path), token: token, accessToken: never),
                       .refuse(status: 405))
        XCTAssertEqual(gate(head([("Content-Length", "2")], method: "GET", target: path), token: token, accessToken: never),
                       .refuse(status: 400))
        XCTAssertEqual(gate(head([("Content-Length", "0")], method: "GET", target: path), token: token, accessToken: never),
                       .metadata)
        XCTAssertEqual(gate(head([("Transfer-Encoding", "chunked")], method: "GET", target: path), token: token, accessToken: never),
                       .refuse(status: 400))
        XCTAssertEqual(gate(head([("Accept", "text/html")], method: "GET", target: path), token: token, accessToken: never),
                       .refuse(status: 406))
        // Anything else under .well-known, the root document included, is an unknown path behind the token.
        for other in ["/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/",
                      "/.well-known/oauth-authorization-server/mcp", "/.well-known/openid-configuration",
                      "/.well-known/oauth-protected-resource/mcp/x", "/authorize"] {
            XCTAssertEqual(gate(head([], method: "GET", target: other), token: token, accessToken: never), .refuse(status: 401), other)
            XCTAssertEqual(gate(head([("Authorization", "Bearer \(token)")], method: "GET", target: other), token: token,
                                accessToken: never), .refuse(status: 404), other)
        }
    }

    /// The store is read only for a POST the cheap checks would let through; another method on /mcp gets the 405
    /// the token gets, so a client opening its event stream keeps its token.
    func testStoreReadOnlyWhenTheRestWouldPass() {
        var reads = 0
        let counting: (String) throws -> Bool = { _ in reads += 1; return true }
        let bearer = ("Authorization", "Bearer \(accessTokenPrefix + randomText(bytes: 32))")
        for junk in [head([bearer, ("Origin", "https://example.com"), ("Content-Length", "2")]),
                     head([bearer, ("Content-Length", "2")], target: "/other"),
                     head([("Authorization", "Basic x"), ("Content-Length", "2")]),
                     head([("Content-Length", "2")])] {
            XCTAssertEqual(gate(junk, token: token, accessToken: counting), .refuse(status: 401), junk.target)
        }
        for method in ["GET", "DELETE"] {
            XCTAssertEqual(gate(head([bearer], method: method), token: token, accessToken: counting), .refuse(status: 405), method)
        }
        XCTAssertEqual(gate(head([bearer, ("Origin", "https://example.com")], method: "GET"), token: token, accessToken: counting),
                       .refuse(status: 401))
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(gate(head([bearer, ("Content-Length", "2")]), token: token, accessToken: counting), .accept(bodyLength: 2))
        XCTAssertEqual(reads, 1)
        // The static token never reads it.
        XCTAssertEqual(gate(head([("Authorization", "Bearer \(token)"), ("Content-Length", "2")]), token: token, accessToken: counting),
                       .accept(bodyLength: 2))
        XCTAssertEqual(reads, 1)
    }

    func testAccessTokens() throws {
        let store = folder + "/" + tokenStoreName
        let good = shaped()
        let expired = shaped()
        let elsewhere = shaped()
        let otherScope = shaped()
        let future = shaped()
        // A server with writes on holds the folder's lock for its life; the store has a lock of its own.
        let server = try WriteGuard(stateDir: folder)
        defer { withExtendedLifetime(server) {} }
        try updateTokenStore(store) { grants in
            grants = [grant(good), grant(expired, expiresIn: -1),
                      grant(elsewhere, resource: "https://other.example.com/mcp"), grant(otherScope, scope: "admin"),
                      grant(future, issuedIn: 600)]
        }
        let accessToken = { (given: String) throws -> Bool in
            acceptsAccessToken(given, grants: try readTokenStore(store), resource: protectedResource(self.origin))
        }
        func call(_ bearer: String) -> Gate {
            gate(head([("Authorization", "Bearer \(bearer)"), ("Content-Length", "2")]), token: token, accessToken: accessToken)
        }
        XCTAssertEqual(call(good), .accept(bodyLength: 2))
        XCTAssertEqual(call(token), .accept(bodyLength: 2), "the static token still works")
        XCTAssertEqual(call(expired), .invalidToken)
        XCTAssertEqual(call(elsewhere), .invalidToken, "issued for another resource")
        XCTAssertEqual(call(otherScope), .invalidToken, "a scope other than mcp")
        XCTAssertEqual(call(future), .invalidToken, "issued in the future: the clock was set back")
        XCTAssertEqual(call(shaped()), .invalidToken)
        XCTAssertEqual(call(tokenDigest(good)), .invalidToken, "the digest is not the token")
        XCTAssertEqual(call(""), .invalidToken)
        // An access token is still only for /mcp, without an Origin.
        XCTAssertEqual(gate(head([("Authorization", "Bearer \(good)"), ("Content-Length", "2")], target: "/other"),
                            token: token, accessToken: accessToken), .refuse(status: 401))
        XCTAssertEqual(gate(head([("Authorization", "Bearer \(good)"), ("Origin", "https://example.com"), ("Content-Length", "2")]),
                            token: token, accessToken: accessToken), .refuse(status: 401))

        // Revoked: removed from the store, refused at the next request.
        try updateTokenStore(store) { grants in grants.removeAll { $0.access.sha256 == tokenDigest(good) } }
        XCTAssertEqual(call(good), .invalidToken)
        XCTAssertEqual(call(token), .accept(bodyLength: 2))
    }

    /// The server's own wiring of the gate: the challenge, Allow, the document, and an unreadable store answered 503.
    func testServer() throws {
        let store = folder + "/" + tokenStoreName
        let good = shaped()
        try updateTokenStore(store) { $0 = [self.grant(good)] }
        let server = HTTPServer(token: token, offering: [], writes: nil, note: "", reportsActivity: false,
                                oauth: OAuthResource(origin: origin, store: store))
        let challenge = "WWW-Authenticate: Bearer resource_metadata=\"https://mac.example.ts.net/.well-known/oauth-protected-resource/mcp\""
        XCTAssertEqual(text(server, head([("Content-Length", "2")])),
                       "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\(challenge)\r\nConnection: close\r\n\r\n")
        XCTAssertEqual(text(server, head([("Authorization", "Bearer wrong"), ("Content-Length", "2")])),
                       "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\(challenge), error=\"invalid_token\"\r\nConnection: close\r\n\r\n")
        XCTAssertEqual(text(server, head([("Content-Length", "0")], target: metadataPath)),
                       "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nAllow: GET\r\nConnection: close\r\n\r\n")
        let document = #"{"authorization_servers":["https://mac.example.ts.net"],"bearer_methods_supported":["header"],"resource":"https://mac.example.ts.net/mcp"}"#
        for headers in [[], [("Authorization", "Bearer \(token)")]] {
            XCTAssertEqual(text(server, head(headers, method: "GET", target: metadataPath)),
                           "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(document.utf8.count)\r\n"
                           + "Connection: close\r\n\r\n" + document)
        }
        var entry = LogEntry()
        guard case .body(length: 2) = server.admit(head([("Authorization", "Bearer \(good)"), ("Content-Length", "2")]), &entry) else {
            return XCTFail("an access token from the store is let in")
        }
        XCTAssertEqual(entry.marks, [])
        for method in ["GET", "DELETE"] {
            XCTAssertEqual(text(server, head([("Authorization", "Bearer \(good)")], method: method)),
                           "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nAllow: POST\r\nConnection: close\r\n\r\n", method)
        }
        XCTAssertEqual(text(server, head([("Authorization", "Bearer \(good)"), ("Origin", "https://example.com"), ("Content-Length", "2")])),
                       "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\(challenge)\r\nConnection: close\r\n\r\n",
                       "never read, so not said to be invalid")

        // Fails closed, and says so: an access token gets 503, not 401, so its client keeps it; the token still works.
        chmod(store, 0o644)
        entry = LogEntry()
        let unread = text(server, head([("Authorization", "Bearer \(good)"), ("Content-Length", "2")]), &entry)
        XCTAssertTrue(unread.hasPrefix("HTTP/1.1 503 Service Unavailable\r\n"), unread)
        XCTAssertFalse(unread.contains("WWW-Authenticate"))
        XCTAssertTrue(unread.contains("could not read its sign-ins"))
        XCTAssertEqual(entry.marks, ["token-store-failed"])
        entry = LogEntry()
        guard case .body(length: 2) = server.admit(head([("Authorization", "Bearer \(token)"), ("Content-Length", "2")]), &entry) else {
            return XCTFail("the token works whatever the store")
        }
        XCTAssertEqual(entry.marks, [])
    }

    func testStore() throws {
        let store = folder + "/" + tokenStoreName
        XCTAssertEqual(try readTokenStore(store), [], "no file is no grants")
        let access = UUID().uuidString
        try updateTokenStore(store) { $0.append(grant(access)) }
        let text = try String(contentsOfFile: store, encoding: .utf8)
        XCTAssertFalse(text.contains(access), "only the digest is kept")
        XCTAssertTrue(text.contains(tokenDigest(access)))
        XCTAssertEqual(tokenDigest("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: store)[.posixPermissions] as? Int, 0o600)
        // Replaced whole, through a new file renamed over it: a reader that opened the old one still reads it whole.
        let reader = try XCTUnwrap(FileHandle(forReadingAtPath: store))
        try updateTokenStore(store) { $0.append(grant(UUID().uuidString)) }
        XCTAssertEqual(String(decoding: try reader.readToEnd() ?? Data(), as: UTF8.self), text)
        XCTAssertEqual(try readTokenStore(store).count, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(),
                       [tokenStoreName, tokenStoreName + ".lock"], "no temporary file is left")

        // Bounded: a change that adds past the cap is refused; one that removes is not, whatever the count.
        XCTAssertThrowsError(try updateTokenStore(store) { grants in
            grants += (0..<maxGrants).map { _ in grant(UUID().uuidString) }
        })
        XCTAssertEqual(try readTokenStore(store).count, 2, "nothing written when refused")
        let crowded = (0..<(maxGrants + 2)).map { _ in grant(UUID().uuidString) }
        let encoder = JSONEncoder()
        try replacePrivateFile(store, try encoder.encode(["version": AnyEncodable(1), "grants": AnyEncodable(crowded)]),
                               followLinks: false)
        XCTAssertNoThrow(try updateTokenStore(store) { $0.removeLast() })
        XCTAssertEqual(try readTokenStore(store).count, maxGrants + 1)
        XCTAssertThrowsError(try updateTokenStore(store) { $0.append(self.grant(UUID().uuidString)) })
        XCTAssertThrowsError(try updateTokenStore(store) { grants in
            grants.removeLast()
            grants.append(self.grant(UUID().uuidString))
        }, "one out and one in is still one added above the cap")
        XCTAssertNoThrow(try updateTokenStore(store) { grants in grants[0].access.expiresAt += 60 }, "a change in place adds none")

        // Fails closed: a store others can read, a link, one with a second name, or one that is not version 1 is an
        // error, never no grants.
        chmod(store, 0o644)
        XCTAssertThrowsError(try readTokenStore(store))
        chmod(store, 0o600)
        let link = folder + "/link"
        symlink(store, link)
        XCTAssertThrowsError(try readTokenStore(link))
        let old = folder + "/old"
        XCTAssertEqual(Darwin.link(store, old), 0)
        XCTAssertThrowsError(try readTokenStore(store), "a hard link to an old store would bring back revoked grants")
        unlink(old)
        XCTAssertNoThrow(try readTokenStore(store))
        let other = folder + "/other"
        FileManager.default.createFile(atPath: other, contents: Data(#"{"version": 2, "grants": []}"#.utf8),
                                       attributes: [.posixPermissions: 0o600])
        XCTAssertThrowsError(try readTokenStore(other))
    }

    private func shaped() -> String { accessTokenPrefix + randomText(bytes: 32) }

    private func text(_ server: HTTPServer, _ head: RequestHead) -> String {
        var entry = LogEntry()
        return text(server, head, &entry)
    }

    private func text(_ server: HTTPServer, _ head: RequestHead, _ entry: inout LogEntry) -> String {
        guard case .reply(let reply) = server.admit(head, &entry) else { return "admitted" }
        return String(decoding: reply.encoded, as: UTF8.self)
    }
}

private struct AnyEncodable: Encodable {
    let value: any Encodable
    init(_ value: any Encodable) { self.value = value }
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}
