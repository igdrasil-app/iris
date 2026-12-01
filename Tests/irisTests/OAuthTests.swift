import ArgumentParser
import XCTest
@testable import iris

/// OAuth with --public-url: the origin it takes, the metadata and the challenge, which tokens the gate lets in,
/// and the token store. Tokens are made here; nothing in Iris issues one yet.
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

    private func grant(_ access: String, resource: String? = nil, expiresIn: Int = 3600) -> OAuthGrant {
        let now = Int(Date().timeIntervalSince1970)
        return OAuthGrant(client: "client-1", resource: resource ?? protectedResource(origin), scope: "mcp", issuedAt: now,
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
        XCTAssertEqual(document["resource"] as? String, "https://mac.example.ts.net/mcp")
        XCTAssertEqual(document["authorization_servers"] as? [String], ["https://mac.example.ts.net"])
        XCTAssertEqual(document["bearer_methods_supported"] as? [String], ["header"])
        XCTAssertNil(document["scopes_supported"])
        XCTAssertEqual(oauthChallenge(origin, presented: false),
                       #"Bearer resource_metadata="https://mac.example.ts.net/.well-known/oauth-protected-resource/mcp""#)
        XCTAssertEqual(oauthChallenge(origin, presented: true),
                       #"Bearer resource_metadata="https://mac.example.ts.net/.well-known/oauth-protected-resource/mcp", error="invalid_token""#)
        var reply = Reply(status: 401)
        reply.challenge = oauthChallenge(origin, presented: false)
        XCTAssertTrue(String(decoding: reply.encoded, as: UTF8.self).contains(
            "\r\nWWW-Authenticate: Bearer resource_metadata=\"https://mac.example.ts.net/.well-known/oauth-protected-resource/mcp\"\r\n"))
    }

    /// With OAuth off the replies the gate leads to are the bytes they were before OAuth.
    func testOffIsUnchanged() {
        XCTAssertEqual(String(decoding: Reply(status: 401).encoded, as: UTF8.self),
                       "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nWWW-Authenticate: Bearer\r\nConnection: close\r\n\r\n")
        XCTAssertEqual(String(decoding: Reply(status: 405).encoded, as: UTF8.self),
                       "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nAllow: POST\r\nConnection: close\r\n\r\n")
        for path in metadataPaths {
            XCTAssertEqual(gate(head([], method: "GET", target: path), token: token), .refuse(status: 401), path)
            XCTAssertEqual(gate(head([("Authorization", "Bearer \(token)")], method: "GET", target: path), token: token),
                           .refuse(status: 404), path)
        }
    }

    func testMetadataGate() {
        let never: (String) -> Bool = { _ in XCTFail("no token is looked up for the metadata"); return false }
        for path in metadataPaths + [metadataPaths[0] + "?x=1"] {
            XCTAssertEqual(gate(head([], method: "GET", target: path), token: token, accessToken: never), .metadata, path)
        }
        let path = metadataPaths[0]
        // A token, right or wrong, changes nothing here.
        XCTAssertEqual(gate(head([("Authorization", "Bearer wrong")], method: "GET", target: path), token: token, accessToken: never),
                       .metadata)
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
        // Anything else under .well-known is an unknown path, behind the token.
        for other in ["/.well-known/oauth-protected-resource/", "/.well-known/oauth-authorization-server", "/.well-known/oauth-protected-resource/mcp/x"] {
            XCTAssertEqual(gate(head([], method: "GET", target: other), token: token, accessToken: never), .refuse(status: 401), other)
        }
    }

    func testAccessTokens() throws {
        let store = folder + "/" + tokenStoreName
        let good = UUID().uuidString + UUID().uuidString
        let expired = UUID().uuidString
        let elsewhere = UUID().uuidString
        // A server with writes on holds the folder's lock for its life; the store has a lock of its own.
        let server = try WriteGuard(stateDir: folder)
        defer { withExtendedLifetime(server) {} }
        try updateTokenStore(store) { grants in
            grants = [grant(good), grant(expired, expiresIn: -1),
                      grant(elsewhere, resource: "https://other.example.com/mcp")]
        }
        let accessToken = { (given: String) -> Bool in
            acceptsAccessToken(given, grants: (try? readTokenStore(store)) ?? [], resource: protectedResource(self.origin))
        }
        func call(_ bearer: String) -> Gate {
            gate(head([("Authorization", "Bearer \(bearer)"), ("Content-Length", "2")]), token: token, accessToken: accessToken)
        }
        XCTAssertEqual(call(good), .accept(bodyLength: 2))
        XCTAssertEqual(call(token), .accept(bodyLength: 2), "the static token still works")
        XCTAssertEqual(call(expired), .refuse(status: 401))
        XCTAssertEqual(call(elsewhere), .refuse(status: 401), "issued for another resource")
        XCTAssertEqual(call("unknown"), .refuse(status: 401))
        XCTAssertEqual(call(tokenDigest(good)), .refuse(status: 401), "the digest is not the token")
        XCTAssertEqual(call(""), .refuse(status: 401))
        // An access token is still only for /mcp, without an Origin.
        XCTAssertEqual(gate(head([("Authorization", "Bearer \(good)"), ("Content-Length", "2")], target: "/other"),
                            token: token, accessToken: accessToken), .refuse(status: 404))
        XCTAssertEqual(gate(head([("Authorization", "Bearer \(good)"), ("Origin", "https://example.com"), ("Content-Length", "2")]),
                            token: token, accessToken: accessToken), .refuse(status: 403))

        // Revoked: removed from the store, refused at the next request.
        try updateTokenStore(store) { grants in grants.removeAll { $0.access.sha256 == tokenDigest(good) } }
        XCTAssertEqual(call(good), .refuse(status: 401))
        XCTAssertEqual(call(token), .accept(bodyLength: 2))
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
        // Replaced whole, through a new file renamed over it: a reader holding the old one still reads it whole.
        let before = try FileManager.default.attributesOfItem(atPath: store)[.systemFileNumber] as? Int
        try updateTokenStore(store) { $0.append(grant(UUID().uuidString)) }
        XCTAssertNotEqual(try FileManager.default.attributesOfItem(atPath: store)[.systemFileNumber] as? Int, before)
        XCTAssertEqual(try readTokenStore(store).count, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder).sorted(),
                       [tokenStoreName, tokenStoreName + ".lock"], "no temporary file is left")

        // Bounded.
        XCTAssertThrowsError(try updateTokenStore(store) { grants in
            grants += (0..<maxGrants).map { _ in grant(UUID().uuidString) }
        })
        XCTAssertEqual(try readTokenStore(store).count, 2, "nothing written when refused")

        // Fails closed: a store others can read, a link, or one that is not version 1 is an error, never no grants.
        chmod(store, 0o644)
        XCTAssertThrowsError(try readTokenStore(store))
        chmod(store, 0o600)
        let link = folder + "/link"
        symlink(store, link)
        XCTAssertThrowsError(try readTokenStore(link))
        let other = folder + "/other"
        FileManager.default.createFile(atPath: other, contents: Data(#"{"version": 2, "grants": []}"#.utf8),
                                       attributes: [.posixPermissions: 0o600])
        XCTAssertThrowsError(try readTokenStore(other))
    }
}
