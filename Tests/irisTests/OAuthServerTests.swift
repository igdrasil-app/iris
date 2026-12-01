import XCTest
@testable import iris

/// The authorization server of --public-url: its metadata, registration, and the token endpoint. Codes are minted
/// here with `mintCode`, as /authorize does once the owner's pairing code was entered (OAuthAuthorizeTests).
final class OAuthServerTests: XCTestCase {
    let token = String(repeating: "t", count: 43)
    let origin = "https://mac.example.ts.net"
    let redirect = "https://claude.ai/api/mcp/auth_callback"
    private var folder = ""
    private var server: AuthorizationServer!
    private var uptime: TimeInterval = 0

    /// A registration's uptime, 10 seconds after the last: never at the per-minute limit unless a test means it.
    private func tick() -> TimeInterval {
        uptime += 10
        return uptime
    }

    /// With a pairing window open at `now`, as registration needs.
    private func register(_ body: Data, now: Date = Date()) -> OAuthReply {
        // A window is opened only when none is open at `now`: opening one starts the minute's count again.
        if (try? readPairingWindow(server.pairingFile))??.isOpen(at: Int(now.timeIntervalSince1970)) != true {
            _ = try! openPairingWindow(server.pairingFile, now: now)
        }
        return server.register(body, now: now, uptime: tick())
    }

    /// The client the codes below are for, as /register would have saved it.
    private func seedClient() throws {
        try updateClientStore(server.clientStore) { clients in
            clients = [OAuthClient(id: "iris_c_one", redirectURIs: [self.redirect],
                                   registeredAt: Int(Date().timeIntervalSince1970))]
        }
    }

    override func setUpWithError() throws {
        folder = NSTemporaryDirectory() + "iris-oauth-server-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        server = AuthorizationServer(origin: origin, tokenStore: folder + "/" + tokenStoreName)
        _ = try openPairingWindow(server.pairingFile)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: folder)
    }

    private func head(_ headers: [(String, String)], method: String = "POST", target: String) -> RequestHead {
        RequestHead(method: method, target: target, headers: headers.map { ($0.0.lowercased(), $0.1) })
    }

    private func form(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return Data(pairs.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed)!)" }
            .joined(separator: "&").utf8)
    }

    private func json(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    private let verifier = String(repeating: "v", count: 20) + "-._~" + String(repeating: "w", count: 30)

    /// A code as /authorize mints it, for `client`, the redirect URI and `verifier`.
    private func code(client: String = "iris_c_one", uptime: TimeInterval = 1000) -> String {
        server.mintCode(client: client, redirectURI: redirect, challenge: codeChallenge(verifier),
                        resource: protectedResource(origin), uptime: uptime)!
    }

    private func exchange(_ code: String, client: String = "iris_c_one", redirectURI: String? = nil, verifier: String? = nil,
                          extra: [(String, String)] = [], uptime: TimeInterval = 1001, now: Date = Date()) -> OAuthReply {
        server.token(form([("grant_type", "authorization_code"), ("code", code), ("client_id", client),
                           ("redirect_uri", redirectURI ?? redirect), ("code_verifier", verifier ?? self.verifier)] + extra),
                     now: now, uptime: uptime)
    }

    private func refresh(_ token: String, client: String = "iris_c_one", extra: [(String, String)] = [],
                         now: Date = Date()) -> OAuthReply {
        server.token(form([("grant_type", "refresh_token"), ("refresh_token", token), ("client_id", client)] + extra), now: now)
    }

    private func accepted(_ access: String) throws -> Bool {
        acceptsAccessToken(access, grants: try readTokenStore(server.tokenStore), resource: protectedResource(origin))
    }

    func testAuthorizationMetadata() {
        XCTAssertEqual(authorizationMetadata(origin) as NSDictionary, [
            "issuer": "https://mac.example.ts.net",
            "authorization_endpoint": "https://mac.example.ts.net/authorize",
            "token_endpoint": "https://mac.example.ts.net/token",
            "registration_endpoint": "https://mac.example.ts.net/register",
            "response_types_supported": ["code"],
            "grant_types_supported": ["authorization_code", "refresh_token"],
            "code_challenge_methods_supported": ["S256"],
            "token_endpoint_auth_methods_supported": ["none"],
            "authorization_response_iss_parameter_supported": true,
        ] as NSDictionary)
        XCTAssertNil(authorizationMetadata(origin)["scopes_supported"], "as the resource metadata: no scopes listed")
        XCTAssertNil(resourceMetadata(origin)["scopes_supported"])
        let never: (String) throws -> Bool = { _ in XCTFail("no token is looked up"); return false }
        for target in [authorizationMetadataPath, authorizationMetadataPath + "?x=1"] {
            XCTAssertEqual(gate(head([], method: "GET", target: target), token: token, accessToken: never), .authorizationMetadata)
        }
        XCTAssertEqual(gate(head([("Origin", "https://example.com")], method: "GET", target: authorizationMetadataPath),
                            token: token, accessToken: never), .refuse(status: 403))
        XCTAssertEqual(gate(head([("Content-Length", "2")], method: "GET", target: authorizationMetadataPath), token: token,
                            accessToken: never), .refuse(status: 400))
        let http = HTTPServer(token: token, offering: [], writes: nil, note: "", reportsActivity: false,
                              oauth: OAuthResource(origin: origin, store: server.tokenStore))
        var entry = LogEntry()
        guard case .reply(let reply) = http.admit(head([], method: "GET", target: authorizationMetadataPath), &entry) else {
            return XCTFail("answered")
        }
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: reply.body!) as? NSDictionary, authorizationMetadata(origin) as NSDictionary)
        guard case .reply(let post) = http.admit(head([("Content-Length", "0")], target: authorizationMetadataPath), &entry) else {
            return XCTFail("answered")
        }
        XCTAssertTrue(String(decoding: post.encoded, as: UTF8.self).contains("Allow: GET\r\n"))
    }

    /// With OAuth off, each new path answers as any unknown path: 401 without the token, 404 with it, the same bytes.
    func testOffAnswersAsUnknown() {
        let off = HTTPServer(token: token, offering: [], writes: nil, note: "", reportsActivity: false, oauth: nil)
        for target in [authorizationMetadataPath, registerPath, tokenPath, "/authorize", "/unknown"] {
            for method in ["GET", "POST"] {
                for (auth, status) in [([(String, String)](), 401), ([("Authorization", "Bearer \(token)")], 404)] {
                    var headers = auth + [("Content-Length", "2")]
                    if target == tokenPath { headers.append(("Content-Type", "application/x-www-form-urlencoded")) }
                    if target == registerPath { headers.append(("Content-Type", "application/json")) }
                    let request = head(headers, method: method, target: target)
                    XCTAssertEqual(gate(request, token: token), .refuse(status: status), "\(method) \(target)")
                    var entry = LogEntry()
                    guard case .reply(let reply) = off.admit(request, &entry) else { return XCTFail("\(target) let through") }
                    let expected = status == 401
                        ? "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nWWW-Authenticate: Bearer\r\nConnection: close\r\n\r\n"
                        : "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    XCTAssertEqual(String(decoding: reply.encoded, as: UTF8.self), expected, "\(method) \(target)")
                }
            }
        }
    }

    func testEndpointGate() {
        let never: (String) throws -> Bool = { _ in XCTFail("no token is looked up"); return false }
        for (target, type, endpoint) in [(registerPath, "application/json", OAuthEndpoint.register),
                                         (tokenPath, "application/x-www-form-urlencoded", .token)] {
            func check(_ headers: [(String, String)], method: String = "POST", _ expected: Gate, _ why: String) {
                XCTAssertEqual(gate(head(headers, method: method, target: target), token: token, accessToken: never), expected,
                               "\(target): \(why)")
            }
            let good = [("Content-Type", type), ("Content-Length", "10")]
            check(good, .oauth(endpoint, bodyLength: 10), "no token needed")
            check(good + [("Authorization", "Bearer wrong")], .oauth(endpoint, bodyLength: 10), "a token changes nothing")
            check([("Content-Type", type.uppercased() + "; charset=UTF-8"), ("Content-Length", "10")],
                  .oauth(endpoint, bodyLength: 10), "parameters and case")
            check(good + [("Origin", "https://evil.example")], .refuse(status: 403), "from a browser")
            check(good, method: "GET", .refuse(status: 405), "GET")
            check([("Content-Type", "text/plain"), ("Content-Length", "10")], .refuse(status: 415), "content type")
            check([("Content-Length", "10")], .refuse(status: 415), "no content type")
            check(good + [("Content-Type", type)], .refuse(status: 415), "two content types")
            check([("Content-Type", type), ("Content-Length", "4097")], .refuse(status: 413), "longer than 4 KiB")
            check([("Content-Type", type), ("Content-Length", "4096")], .oauth(endpoint, bodyLength: 4096), "4 KiB")
            check([("Content-Type", type), ("Transfer-Encoding", "chunked")], .refuse(status: 400), "chunked")
            check(good + [("Content-Length", "10")], .refuse(status: 400), "two lengths")
            check(good + [("Expect", "100-continue")], .refuse(status: 417), "Expect")
        }
        // /mcp is as it was: these never let a request to it through without a token.
        XCTAssertEqual(gate(head([("Content-Type", "application/json"), ("Content-Length", "2")], target: "/mcp"),
                            token: token, accessToken: never), .refuse(status: 401))
        XCTAssertEqual(gate(head([("Content-Length", "2")], target: tokenPath + "/x"), token: token, accessToken: never),
                       .refuse(status: 401))
    }

    /// A bearer that is not the token and has not the access token's shape is invalid without a store read.
    func testTokenShape() {
        var reads = 0
        let counting: (String) throws -> Bool = { _ in reads += 1; return false }
        for junk in ["wrong", accessTokenPrefix + String(repeating: "a", count: 42), accessTokenPrefix + String(repeating: "a", count: 44),
                     accessTokenPrefix + String(repeating: "a", count: 42) + "=", "iris_rt_" + String(repeating: "a", count: 43),
                     String(repeating: "a", count: 51)] {
            XCTAssertEqual(gate(head([("Authorization", "Bearer \(junk)"), ("Content-Length", "2")], target: "/mcp"),
                                token: token, accessToken: counting), .invalidToken, junk)
        }
        XCTAssertEqual(reads, 0)
        let shaped = accessTokenPrefix + randomText(bytes: 32)
        XCTAssertTrue(hasAccessTokenShape(shaped))
        XCTAssertEqual(gate(head([("Authorization", "Bearer \(shaped)"), ("Content-Length", "2")], target: "/mcp"),
                            token: token, accessToken: counting), .invalidToken)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(randomText(bytes: 16).count, 22)
        XCTAssertNotNil(refreshTokenGrant(refreshToken(grant: randomText(bytes: 16))))
    }

    func testRegistration() throws {
        let reply = register(json(["redirect_uris": [redirect, "http://127.0.0.1:33418/callback"],
                                          "client_name": "Claude <script>", "token_endpoint_auth_method": "none",
                                          "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
                                          "logo_uri": "https://example.com/logo.png", "scope": "admin"]))
        XCTAssertEqual(reply.status, 201)
        let id = try XCTUnwrap(reply.body["client_id"] as? String)
        XCTAssertTrue(id.hasPrefix("iris_c_") && id.count == 29, id)
        XCTAssertEqual(reply.body["token_endpoint_auth_method"] as? String, "none")
        XCTAssertEqual(reply.body["redirect_uris"] as? [String], [redirect, "http://127.0.0.1:33418/callback"])
        XCTAssertEqual(reply.body["grant_types"] as? [String], ["authorization_code", "refresh_token"])
        XCTAssertNil(reply.body["client_name"], "not registered, so not returned")
        XCTAssertNil(reply.body["client_secret"])
        XCTAssertNil(reply.body["logo_uri"], "ignored, not kept")
        let stored = try readClientStore(server.clientStore)
        XCTAssertEqual(stored.map(\.id), [id])
        XCTAssertFalse(try String(contentsOfFile: server.clientStore, encoding: .utf8).contains("Claude"), "no name on disk")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: server.clientStore)[.posixPermissions] as? Int, 0o600)
        XCTAssertFalse(try String(contentsOfFile: server.clientStore, encoding: .utf8).contains("logo"))

        // Omitted, the method is none, and the client is told so.
        XCTAssertEqual(register(json(["redirect_uris": [redirect]])).body["token_endpoint_auth_method"] as? String, "none")

        func refused(_ body: Any, _ error: String, _ why: String) {
            let data = (body as? Data) ?? (try! JSONSerialization.data(withJSONObject: body))
            let reply = register(data)
            XCTAssertEqual(reply.status, 400, why)
            XCTAssertEqual(reply.body["error"] as? String, error, why)
        }
        for bad: Any in [[], ["http://example.com/cb"], ["https://a.b/cb#x"], ["https://user@a.b/cb"], ["https://a.b\\@c/cb"],
                         ["https://a.b/c b"], ["https://a.b/\u{7}"], ["https://a.b/é"], ["https://" + String(repeating: "a", count: 510)],
                         Array(repeating: redirect, count: 5), ["javascript:alert(1)"], ["https:///cb"], ["HTTPS://a.b/cb"],
                         ["http://localhost.evil.com/cb"], ["http://127.0.0.1:0/cb"], [redirect, 7], "https://a.b/cb",
                         // Hosts that are not plain: escapes, which show one host and are another (a dot, a line
                         // break, a right-to-left mark, a slash), capitals, a bracket other than [::1], an underscore.
                         ["https://claude%2Eai/cb"], ["https://claude.ai%0a/cb"], ["https://claude.ai%E2%80%AE/cb"],
                         ["https://Claude.ai/cb"], ["https://xn--cld-ula.ai%2F/cb"], ["http://[::2]/cb"],
                         ["https://a_b.c/cb"]] {
            refused(["redirect_uris": bad], "invalid_redirect_uri", "\(bad)")
        }
        refused(["client_name": "x"], "invalid_redirect_uri", "none given")
        for good in ["http://localhost:8080/callback", "http://[::1]:9/cb", "https://a.b:8443/cb?x=1", "http://127.0.0.1/cb",
                     "https://xn--bcher-kva.example/cb", "https://a.b/cb%20x"] {
            XCTAssertEqual(register(json(["redirect_uris": [good]])).status, 201, good)
        }
        refused(["redirect_uris": [redirect], "token_endpoint_auth_method": "client_secret_basic"], "invalid_client_metadata", "secret")
        refused(["redirect_uris": [redirect], "token_endpoint_auth_method": 1], "invalid_client_metadata", "not text")
        refused(["redirect_uris": [redirect], "grant_types": ["client_credentials"]], "invalid_client_metadata", "grant")
        refused(["redirect_uris": [redirect], "response_types": ["token"]], "invalid_client_metadata", "implicit")
        refused(["redirect_uris": [redirect], "response_types": []], "invalid_client_metadata", "no response type")
        refused(["redirect_uris": [redirect], "grant_types": ["refresh_token"]], "invalid_client_metadata", "no code grant")
        refused(Data("[1]".utf8), "invalid_client_metadata", "not an object")
        refused(Data("{".utf8), "invalid_client_metadata", "not JSON")
        refused(Data([0x7B, 0xFF, 0x7D]), "invalid_client_metadata", "not UTF-8")
    }

    /// Registrations nobody signs in with go after an hour, and first when the store is full; one with a live grant
    /// stays; full of those, a new one is refused.
    func testRegistrationCap() throws {
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        func register(at seconds: Int) -> OAuthReply {
            self.register(json(["redirect_uris": [redirect]]), now: start.addingTimeInterval(TimeInterval(seconds)))
        }
        var ids: [String] = []
        for index in 0..<maxClients { ids.append(register(at: index).body["client_id"] as! String) }
        XCTAssertEqual(try readClientStore(server.clientStore).count, maxClients)
        // Full of clients younger than 15 minutes: refused for now, none evicted.
        let young = register(at: 100)
        XCTAssertEqual(young.status, 503)
        XCTAssertEqual(young.body["error"] as? String, "temporarily_unavailable")
        XCTAssertEqual(try readClientStore(server.clientStore).map(\.id), ids)
        // Older, the oldest unused one makes room.
        let next = register(at: 1000).body["client_id"] as! String
        let afterOne = try readClientStore(server.clientStore).map(\.id)
        XCTAssertEqual(afterOne.count, maxClients)
        XCTAssertFalse(afterOne.contains(ids[0]))
        XCTAssertTrue(afterOne.contains(next))

        // An hour on, every unused one is gone.
        XCTAssertEqual(register(at: 1000 + unusedClientLifetime).status, 201)
        XCTAssertEqual(try readClientStore(server.clientStore).count, 1)

        // Live grants keep their clients, past the hour and against the cap.
        let base = Int(start.timeIntervalSince1970)
        try FileManager.default.removeItem(atPath: server.clientStore)
        var live: [String] = []
        for index in 0..<maxClients { live.append(register(at: index).body["client_id"] as! String) }
        try updateTokenStore(server.tokenStore) { grants in
            grants = live.map { client in
                OAuthGrant(client: client, resource: protectedResource(self.origin), scope: grantScope, issuedAt: base,
                           access: .init(sha256: tokenDigest(UUID().uuidString), expiresAt: base + 60),
                           refresh: .init(sha256: tokenDigest(UUID().uuidString), expiresAt: base + 10 * 86400),
                           id: randomText(bytes: 16))
            }
        }
        let full = register(at: 2 * unusedClientLifetime)
        XCTAssertEqual(full.status, 400)
        XCTAssertEqual(full.body["error"] as? String, "invalid_client_metadata")
        XCTAssertEqual(Set(try readClientStore(server.clientStore).map(\.id)), Set(live))
        // Once those grants have ended, the clients go too.
        XCTAssertEqual(register(at: 11 * 86400).status, 201)
        XCTAssertEqual(try readClientStore(server.clientStore).count, 1)

        // The longest registrations fill the store by count, never by size: one more still makes room.
        try FileManager.default.removeItem(atPath: server.clientStore)
        let long = (0..<maxRedirectURIs).map { "https://a.example/" + String(repeating: "\($0)", count: maxRedirectURILength - 18) }
        let name = String(repeating: "n", count: 200)
        for index in 0...maxClients {
            let reply = self.register(json(["redirect_uris": long, "client_name": name]),
                                 now: start.addingTimeInterval(TimeInterval(index * 100)))
            XCTAssertEqual(reply.status, 201, "\(index)")
        }
        XCTAssertEqual(try readClientStore(server.clientStore).count, maxClients)
    }

    func testPKCEAndCodes() throws {
        try seedClient()
        // A plain challenge (the verifier itself) or anything but 43 base64url characters is never minted.
        XCTAssertNil(server.mintCode(client: "c", redirectURI: redirect, challenge: verifier, resource: protectedResource(origin)))
        XCTAssertNil(server.mintCode(client: "c", redirectURI: redirect, challenge: String(repeating: "+", count: 43),
                                     resource: protectedResource(origin)))

        // A plain challenge that happens to look like an S256 one is minted, but its verifier fails the S256 check.
        let plain = randomText(bytes: 32)
        let plainCode = server.mintCode(client: "iris_c_one", redirectURI: redirect, challenge: plain,
                                        resource: protectedResource(origin), uptime: 1000)!
        XCTAssertEqual(exchange(plainCode, verifier: plain).body["error"] as? String, "invalid_grant")

        // The wrong verifier spends the code: the right one after it gets nothing.
        let first = code()
        XCTAssertEqual(exchange(first, verifier: verifier + "x").body["error"] as? String, "invalid_grant")
        XCTAssertEqual(exchange(first).body["error"] as? String, "invalid_grant")
        // So do a missing verifier, the wrong client, the wrong redirect URI, and another resource.
        let missing = code()
        let noVerifier = server.token(form([("grant_type", "authorization_code"), ("code", missing), ("client_id", "iris_c_one"),
                                            ("redirect_uri", redirect)]), uptime: 1001)
        XCTAssertEqual(noVerifier.body["error"] as? String, "invalid_request")
        XCTAssertEqual(exchange(missing).body["error"] as? String, "invalid_grant")
        for (reply, expected) in [(exchange(code(), client: "iris_c_two"), "invalid_grant"),
                                  (exchange(code(), redirectURI: redirect + "/"), "invalid_grant"),
                                  (exchange(code(), verifier: String(verifier.prefix(42))), "invalid_grant"),
                                  (exchange(code(), extra: [("resource", "https://other.example/mcp")]), "invalid_target"),
                                  (exchange(code(), extra: [("resource", origin)]), "invalid_target"),
                                  (exchange(code(), uptime: 1000 + codeLifetime), "invalid_grant"),
                                  (exchange("iris_ac_" + randomText(bytes: 32)), "invalid_grant")] {
            XCTAssertEqual(reply.status, 400)
            XCTAssertEqual(reply.body["error"] as? String, expected)
        }
        XCTAssertEqual(try readTokenStore(server.tokenStore), [], "nothing issued")

        // The right verifier, the resource absent or given in another case, issues tokens bound to /mcp.
        let good = code()
        let reply = exchange(good)
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.marks, ["grant-issued"])
        XCTAssertEqual(reply.body["token_type"] as? String, "Bearer")
        XCTAssertEqual(reply.body["expires_in"] as? Int, 3600)
        XCTAssertEqual(reply.body["scope"] as? String, "mcp")
        let access = try XCTUnwrap(reply.body["access_token"] as? String)
        let refreshToken = try XCTUnwrap(reply.body["refresh_token"] as? String)
        XCTAssertTrue(hasAccessTokenShape(access))
        XCTAssertNotNil(refreshTokenGrant(refreshToken))
        XCTAssertTrue(try accepted(access))
        XCTAssertEqual(exchange(code(), extra: [("resource", "HTTPS://MAC.example.ts.net/mcp")]).status, 200)
        let stored = try String(contentsOfFile: server.tokenStore, encoding: .utf8)
        XCTAssertFalse(stored.contains(access) || stored.contains(refreshToken), "digests only")

        // Used again, the code is refused and what it issued revoked.
        let again = exchange(good)
        XCTAssertEqual(again.body["error"] as? String, "invalid_grant")
        XCTAssertEqual(again.marks, ["grant-revoked"])
        XCTAssertFalse(try accepted(access))
        XCTAssertEqual(refresh(refreshToken).body["error"] as? String, "invalid_grant")
        XCTAssertEqual(try readTokenStore(server.tokenStore).count, 1, "the other sign-in stays")
    }

    /// The whole path a sign-in takes once /authorize has approved it: code, tokens, a call to /mcp, a refresh, and a
    /// rotated refresh token presented again, which ends the sign-in.
    func testRefreshRotation() throws {
        try seedClient()
        let http = HTTPServer(token: token, offering: [], writes: nil, note: "", reportsActivity: false,
                              oauth: OAuthResource(origin: origin, store: server.tokenStore))
        func call(_ access: String) -> Bool {
            var entry = LogEntry()
            guard case .body = http.admit(head([("Authorization", "Bearer \(access)"), ("Content-Length", "2")], target: "/mcp"),
                                          &entry) else { return false }
            return true
        }
        let first = exchange(code())
        let access1 = first.body["access_token"] as! String
        let refresh1 = first.body["refresh_token"] as! String
        XCTAssertTrue(call(access1))
        // What the menu shows of it: when it connected, and the host its sign-in returned to.
        let made = try XCTUnwrap(readTokenStore(server.tokenStore).first)
        XCTAssertNotNil(made.connectedAt)
        XCTAssertEqual(made.redirectHost, "claude.ai")

        // Another client, another scope or resource: refused, and nothing rotated.
        XCTAssertEqual(refresh(refresh1, client: "iris_c_two").body["error"] as? String, "invalid_grant")
        XCTAssertEqual(refresh(refresh1, extra: [("scope", "mcp admin")]).body["error"] as? String, "invalid_scope")
        XCTAssertEqual(refresh(refresh1, extra: [("resource", "https://other.example/mcp")]).body["error"] as? String, "invalid_target")
        XCTAssertTrue(call(access1))

        let second = refresh(refresh1, extra: [("scope", "mcp"), ("resource", protectedResource(origin))])
        XCTAssertEqual(second.status, 200)
        XCTAssertEqual(second.marks, ["grant-refreshed"])
        let access2 = second.body["access_token"] as! String
        let refresh2 = second.body["refresh_token"] as! String
        XCTAssertNotEqual(refresh1, refresh2)
        XCTAssertEqual(refreshTokenGrant(refresh1), refreshTokenGrant(refresh2), "the same grant")
        XCTAssertFalse(call(access1), "the old access token ends with the refresh")
        XCTAssertTrue(call(access2))
        let refreshed = try XCTUnwrap(readTokenStore(server.tokenStore).first)
        XCTAssertEqual(refreshed.connectedAt, made.connectedAt, "a refresh keeps when it connected")
        XCTAssertEqual(refreshed.redirectHost, made.redirectHost)

        // The rotated one again: the grant ends, its current tokens with it.
        let reused = refresh(refresh1, now: Date().addingTimeInterval(TimeInterval(refreshRetryWindow + 1)))
        XCTAssertEqual(reused.body["error"] as? String, "invalid_grant")
        XCTAssertEqual(reused.marks, ["grant-revoked"])
        XCTAssertFalse(call(access2))
        XCTAssertEqual(refresh(refresh2).body["error"] as? String, "invalid_grant")
        XCTAssertEqual(try readTokenStore(server.tokenStore), [])

        // A thief who refreshed twice is caught when the client presents the first one, however old.
        let start = exchange(code())
        let stolen = start.body["refresh_token"] as! String
        let thief1 = refresh(stolen).body["refresh_token"] as! String
        let thief2 = refresh(thief1).body["refresh_token"] as! String
        let thiefAccess = refresh(thief2).body["access_token"] as! String
        XCTAssertTrue(call(thiefAccess))
        XCTAssertEqual(refresh(stolen).marks, ["grant-revoked"])
        XCTAssertFalse(call(thiefAccess))

        // A refresh token expires 30 days after it was issued; a junk one of the right shape is just invalid.
        let late = exchange(code())
        let lateRefresh = late.body["refresh_token"] as! String
        XCTAssertEqual(refresh(lateRefresh, now: Date().addingTimeInterval(TimeInterval(refreshTokenLifetime + 1)))
            .body["error"] as? String, "invalid_grant")
        XCTAssertEqual(refresh("iris_rt_" + randomText(bytes: 16) + randomText(bytes: 32)).marks, [])
        XCTAssertEqual(refresh(lateRefresh).status, 200, "neither of those touched it")
    }

    func testTokenRequests() throws {
        try seedClient()
        XCTAssertEqual(parseForm(Data("a=1&b=x+y%2B%C3%A9&c=&d".utf8)), ["a": "1", "b": "x y+é"])
        for bad in ["a=1&a=2", "a=%zz", "a=%", "a=%FF", "=1", "a=1\u{7}"] {
            XCTAssertNil(parseForm(Data(bad.utf8)), bad)
        }
        XCTAssertNil(parseForm(Data([0x61, 0x3D, 0xC3, 0xA9])), "raw bytes past ASCII")

        func error(_ body: String) -> String? { server.token(Data(body.utf8)).body["error"] as? String }
        XCTAssertEqual(error("grant_type=client_credentials"), "unsupported_grant_type")
        XCTAssertEqual(error("grant_type=password&username=a"), "unsupported_grant_type")
        XCTAssertEqual(error("code=x"), "invalid_request")
        XCTAssertEqual(error("grant_type=authorization_code&grant_type=refresh_token"), "invalid_request")
        XCTAssertEqual(error("grant_type=refresh_token&client_id=a"), "invalid_request")
        XCTAssertEqual(error("grant_type=refresh_token&client_id=a&refresh_token=junk"), "invalid_grant")

        // A client that tries to authenticate is told only public clients are served, in its own scheme.
        let basic = server.token(Data("grant_type=refresh_token".utf8), authorization: ["Basic YTpi"])
        XCTAssertEqual(basic.status, 401)
        XCTAssertEqual(basic.body["error"] as? String, "invalid_client")
        XCTAssertEqual(basic.challenge, #"Basic realm="iris""#)

        // The server's reply: JSON, never cached, the caller's text never in it, the log in fixed words only.
        let http = HTTPServer(token: token, offering: [], writes: nil, note: "", reportsActivity: false,
                              oauth: OAuthResource(origin: origin, store: server.tokenStore))
        let secret = "SECRET" + randomText(bytes: 16)
        let target = tokenPath + "?code=" + secret + "&state=" + secret
        let tokenHead = head([("Content-Type", "application/x-www-form-urlencoded"), ("Content-Length", "100")], target: target)
        var entry = LogEntry()
        guard case .oauthBody(.token, length: 100) = http.admit(tokenHead, &entry) else { return XCTFail("let through") }
        let reply = http.answerOAuth(.token, Data("grant_type=\(secret)&code=\(secret)&code_verifier=\(secret)".utf8), tokenHead, &entry)
        let text = String(decoding: reply.encoded, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\n"), text)
        XCTAssertTrue(text.contains("\r\nCache-Control: no-store\r\n"))
        XCTAssertFalse(text.contains(secret))
        XCTAssertEqual(entry.marks, ["oauth-token"])
        XCTAssertEqual([entry.rpcMethod, entry.tool], ["-", "-"])

        let issued = exchange(code())
        let access = issued.body["access_token"] as! String
        entry = LogEntry()
        let body = form([("grant_type", "refresh_token"), ("refresh_token", issued.body["refresh_token"] as! String),
                         ("client_id", "iris_c_one")])
        let refreshed = http.answerOAuth(.token, body, tokenHead, &entry)
        XCTAssertEqual(refreshed.status, 200)
        XCTAssertTrue(String(decoding: refreshed.encoded, as: UTF8.self).contains("\r\nCache-Control: no-store\r\n"))
        XCTAssertEqual(entry.marks, ["oauth-token", "grant-refreshed"])
        XCTAssertFalse(entry.marks.joined().contains(access))

        entry = LogEntry()
        let registered = http.answerOAuth(.register, json(["redirect_uris": [redirect], "client_name": secret]),
                                          head([], target: registerPath), &entry)
        XCTAssertEqual(registered.status, 201)
        XCTAssertTrue(String(decoding: registered.encoded, as: UTF8.self).hasPrefix("HTTP/1.1 201 Created\r\n"))
        XCTAssertEqual(entry.marks, ["oauth-register", "client-registered"])

        // An unreadable store: 503, so a client keeps a refresh token that may be good.
        chmod(server.tokenStore, 0o644)
        entry = LogEntry()
        let failed = http.answerOAuth(.token, body, tokenHead, &entry)
        XCTAssertEqual(failed.status, 503)
        XCTAssertEqual(entry.marks, ["oauth-token", "token-store-failed"])
    }

    func testRegistrationLimitAndSignInsUnderWay() throws {
        // At most 10 registrations a minute, all callers together.
        let body = json(["redirect_uris": [redirect]])
        for second in 0..<registrationsPerMinute {
            XCTAssertEqual(server.register(body, uptime: 5000 + TimeInterval(second)).status, 201)
        }
        let over = server.register(body, uptime: 5030)
        XCTAssertEqual(over.status, 503)
        XCTAssertEqual(over.body["error"] as? String, "temporarily_unavailable")
        XCTAssertEqual(over.marks, ["register-limit"])
        XCTAssertEqual(server.register(body, uptime: 5061).status, 201, "a minute after the first")

        // A client signing in (a code minted and not expired) is never the one evicted, however old.
        try FileManager.default.removeItem(atPath: server.clientStore)
        uptime = 6000
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        var ids: [String] = []
        for index in 0..<maxClients {
            ids.append(register(json(["redirect_uris": [redirect]]), now: start.addingTimeInterval(TimeInterval(index)))
                .body["client_id"] as! String)
        }
        _ = server.mintCode(client: ids[0], redirectURI: redirect, challenge: codeChallenge(verifier),
                            resource: protectedResource(origin), uptime: uptime)
        XCTAssertEqual(register(json(["redirect_uris": [redirect]]), now: start.addingTimeInterval(2000)).status, 201)
        let kept = try readClientStore(server.clientStore).map(\.id)
        XCTAssertTrue(kept.contains(ids[0]), "signing in")
        XCTAssertFalse(kept.contains(ids[1]), "the oldest not signing in")
    }

    /// The same code twice at the same moment: the second is refused while the first is still at work, and the
    /// first, once its grant is saved, sees that and revokes it.
    func testCodeReplayedAtOnce() throws {
        try seedClient()
        let replayed = code()
        var second: OAuthReply?
        server.afterGrantSaved = { [unowned self] in
            self.server.afterGrantSaved = nil
            XCTAssertEqual(try? readTokenStore(self.server.tokenStore).count, 1, "the first has saved its grant")
            second = self.exchange(replayed)
        }
        let first = exchange(replayed)
        XCTAssertEqual(second?.body["error"] as? String, "invalid_grant")
        XCTAssertEqual(first.body["error"] as? String, "invalid_grant")
        XCTAssertEqual(first.marks, ["grant-revoked"])
        XCTAssertNil(first.body["access_token"])
        XCTAssertEqual(try readTokenStore(server.tokenStore), [])
    }

    /// A store that fails before anything is issued leaves the code good for the retry its 503 invites.
    func testStoreFailureLeavesTheCode() throws {
        try seedClient()
        try updateTokenStore(server.tokenStore) { _ in }
        try updateTokenStore(server.tokenStore) { grants in
            grants = [OAuthGrant(client: "other", resource: protectedResource(self.origin), scope: grantScope, issuedAt: 0,
                                 access: .init(sha256: tokenDigest("x"), expiresAt: Int(Date().timeIntervalSince1970) + 60))]
        }
        let retried = code()
        chmod(server.tokenStore, 0o644)
        let failed = exchange(retried)
        XCTAssertEqual(failed.status, 503)
        XCTAssertEqual(failed.marks, ["token-store-failed"])
        chmod(server.tokenStore, 0o600)
        XCTAssertEqual(exchange(retried).status, 200)
        XCTAssertEqual(exchange(retried).marks, ["grant-revoked"], "spent for good once issued")

        // So does the client store; and a client no longer registered gets nothing.
        let again = code()
        chmod(server.clientStore, 0o644)
        XCTAssertEqual(exchange(again).marks, ["client-store-failed"])
        chmod(server.clientStore, 0o600)
        try updateClientStore(server.clientStore) { $0 = [] }
        XCTAssertEqual(exchange(again).body["error_description"] as? String, "the client is no longer registered")
    }

    /// A refresh retried after a lost reply: the token rotated out last, within 30 seconds, rotates once more.
    func testRefreshRetryWindow() throws {
        try seedClient()
        let now = Date()
        func later(_ seconds: Int) -> Date { now.addingTimeInterval(TimeInterval(seconds)) }
        let r1 = exchange(code(), now: now).body["refresh_token"] as! String
        let lost = refresh(r1, now: later(100))
        XCTAssertEqual(lost.status, 200)
        let retry = refresh(r1, now: later(110))
        XCTAssertEqual(retry.status, 200, "the retry works")
        XCTAssertFalse(try accepted(lost.body["access_token"] as! String), "the lost pair ends")
        let r3 = retry.body["refresh_token"] as! String
        // Once only: the old token again, even within the 30 seconds, ends the grant.
        XCTAssertEqual(refresh(r1, now: later(115)).marks, ["grant-revoked"])
        XCTAssertEqual(refresh(r3, now: later(116)).body["error"] as? String, "invalid_grant")

        // The pair a retry ended, presented again: replay, the grant ends.
        let c1 = exchange(code(), now: now).body["refresh_token"] as! String
        let c2 = refresh(c1, now: later(100)).body["refresh_token"] as! String
        XCTAssertEqual(refresh(c1, now: later(105)).status, 200)
        XCTAssertEqual(refresh(c2, now: later(106)).marks, ["grant-revoked"])

        // After the window: revoked.
        let a1 = exchange(code(), now: now).body["refresh_token"] as! String
        XCTAssertEqual(refresh(a1, now: later(100)).status, 200)
        XCTAssertEqual(refresh(a1, now: later(100 + refreshRetryWindow + 1)).marks, ["grant-revoked"])

        // After the new token was used: revoked.
        let b1 = exchange(code(), now: now).body["refresh_token"] as! String
        let b2 = refresh(b1, now: later(100)).body["refresh_token"] as! String
        XCTAssertEqual(refresh(b2, now: later(101)).status, 200)
        XCTAssertEqual(refresh(b1, now: later(102)).marks, ["grant-revoked"])
    }

    func testRedirectsAndBytes() throws {
        XCTAssertTrue(redirectMatches("http://127.0.0.1:51004/cb", registered: "http://127.0.0.1:3000/cb"))
        XCTAssertTrue(redirectMatches("http://[::1]:9/cb?x=1", registered: "http://[::1]/cb?x=1"))
        XCTAssertTrue(redirectMatches("http://localhost:8080", registered: "http://localhost:1"))
        XCTAssertFalse(redirectMatches("http://127.0.0.1:1/other", registered: "http://127.0.0.1:1/cb"))
        XCTAssertFalse(redirectMatches("http://localhost:1/cb", registered: "http://127.0.0.1:1/cb"))
        XCTAssertFalse(redirectMatches("https://a.example:444/cb", registered: "https://a.example/cb"), "https: exact")
        XCTAssertFalse(redirectMatches("http://127.0.0.1.evil.example/cb", registered: "http://127.0.0.1/cb"))
        XCTAssertFalse(redirectMatches("http://127.0.0.1:/cb", registered: "http://127.0.0.1:1/cb"))
        // Canonically equivalent is not the same: é precomposed and e with a combining accent.
        XCTAssertTrue("caf\u{E9}" == "cafe\u{301}")
        XCTAssertFalse(sameBytes("caf\u{E9}", "cafe\u{301}"))
        XCTAssertFalse(redirectMatches("https://a.example/caf\u{E9}", registered: "https://a.example/cafe\u{301}"))

        try updateClientStore(server.clientStore) { $0 = [OAuthClient(id: "iris_c_caf\u{E9}", redirectURIs: [], registeredAt: 0)] }
        let loopback = server.mintCode(client: "iris_c_caf\u{E9}", redirectURI: "http://127.0.0.1:3000/cb",
                                       challenge: codeChallenge(verifier), resource: protectedResource(origin), uptime: 1000)!
        XCTAssertEqual(exchange(loopback, client: "iris_c_cafe\u{301}", redirectURI: "http://127.0.0.1:3000/cb").status, 400)
        let other = server.mintCode(client: "iris_c_caf\u{E9}", redirectURI: "http://127.0.0.1:3000/cb",
                                    challenge: codeChallenge(verifier), resource: protectedResource(origin), uptime: 1000)!
        XCTAssertEqual(exchange(other, client: "iris_c_caf\u{E9}", redirectURI: "http://127.0.0.1:4000/cb").status, 400,
                       "at the token step, the authorization request's URI exactly")
        let exact = server.mintCode(client: "iris_c_caf\u{E9}", redirectURI: "http://127.0.0.1:3000/cb",
                                    challenge: codeChallenge(verifier), resource: protectedResource(origin), uptime: 1000)!
        XCTAssertEqual(exchange(exact, client: "iris_c_caf\u{E9}", redirectURI: "http://127.0.0.1:3000/cb").status, 200)
    }

    func testSmallerRules() throws {
        // A store renamed over while it was opened has no link left; only a second name is refused.
        XCTAssertFalse(hasSecondName(0))
        XCTAssertFalse(hasSecondName(1))
        XCTAssertTrue(hasSecondName(2))

        // A made-up refresh token with no grant behind it is refused without taking the lock.
        XCTAssertEqual(refresh("iris_rt_" + randomText(bytes: 16) + randomText(bytes: 32)).body["error"] as? String, "invalid_grant")
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.tokenStore + ".lock"))

        // The gate's refusals at /token and /register are OAuth errors, in fixed words, never cached; 405 is not.
        let http = HTTPServer(token: token, offering: [], writes: nil, note: "", reportsActivity: false,
                              oauth: OAuthResource(origin: origin, store: server.tokenStore))
        for (headers, status) in [([("Origin", "https://evil.example"), ("Content-Length", "2")], 403),
                                  ([("Content-Type", "text/plain"), ("Content-Length", "2")], 415),
                                  ([("Content-Type", "application/json"), ("Content-Length", "5000")], 413),
                                  ([("Content-Type", "application/json"), ("Transfer-Encoding", "chunked")], 400)] {
            var entry = LogEntry()
            guard case .reply(let reply) = http.admit(head(headers, target: registerPath), &entry) else { return XCTFail("\(status)") }
            XCTAssertEqual(reply.status, status)
            XCTAssertEqual((try JSONSerialization.jsonObject(with: reply.body ?? Data()) as? [String: Any])?["error"] as? String,
                           "invalid_request", "\(status)")
            XCTAssertTrue(String(decoding: reply.encoded, as: UTF8.self).contains("\r\nCache-Control: no-store\r\n"))
        }
        var entry = LogEntry()
        guard case .reply(let notAllowed) = http.admit(head([], method: "GET", target: tokenPath), &entry) else { return XCTFail("405") }
        XCTAssertEqual(notAllowed.status, 405)
        XCTAssertNil(notAllowed.body)
    }

    /// A refused registration gives its slot back; a code that issued a grant is remembered 10 minutes from minting;
    /// a grant, and the client it keeps, stays a day past its end.
    func testSlotsMemoryAndPruning() throws {
        let body = json(["redirect_uris": [redirect]])
        try updateClientStore(server.clientStore) { _ in }
        FileManager.default.createFile(atPath: server.clientStore, contents: Data(#"{"version":1,"clients":[]}"#.utf8),
                                       attributes: [.posixPermissions: 0o644])
        for _ in 0..<(registrationsPerMinute + 2) {
            XCTAssertEqual(server.register(body, uptime: 7000).marks, ["client-store-failed"])
        }
        chmod(server.clientStore, 0o600)
        XCTAssertEqual(server.register(body, uptime: 7001).status, 201, "failures used no slot")

        try seedClient()
        let first = code(uptime: 1000)
        let issued = exchange(first, uptime: 1001)
        XCTAssertEqual(issued.status, 200)
        _ = code(uptime: 1500)
        XCTAssertEqual(exchange(first, uptime: 1501).marks, ["grant-revoked"], "within 10 minutes")
        let late = code(uptime: 2000)
        XCTAssertEqual(exchange(late, uptime: 2001).status, 200)
        _ = code(uptime: 2700)
        XCTAssertEqual(exchange(late, uptime: 2701).marks, [], "forgotten after 10 minutes: refused, nothing revoked")

        // A grant over for less than a day stays, and keeps its client; past a day, a new sign-in prunes it.
        let start = Int(Date().timeIntervalSince1970)
        let ended = OAuthGrant(client: "iris_c_one", resource: protectedResource(origin), scope: grantScope, issuedAt: start - 100,
                               access: .init(sha256: tokenDigest("a"), expiresAt: start - 50), id: "ended")
        XCTAssertTrue(ended.isKept(at: start + pruneAfter - 51))
        XCTAssertFalse(ended.isKept(at: start + pruneAfter - 50))
        try updateTokenStore(server.tokenStore) { $0 = [ended] }
        XCTAssertEqual(exchange(code(uptime: 3000), uptime: 3001, now: Date()).status, 200)
        XCTAssertTrue(try readTokenStore(server.tokenStore).contains { $0.id == "ended" }, "a clock a little ahead deletes nothing")
        XCTAssertEqual(exchange(code(uptime: 3100), uptime: 3101,
                                now: Date(timeIntervalSince1970: TimeInterval(start + pruneAfter))).status, 200)
        XCTAssertFalse(try readTokenStore(server.tokenStore).contains { $0.id == "ended" })
    }
}
