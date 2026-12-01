import XCTest
@testable import iris

/// The owner's pairing window and /authorize: the only way a code is minted over the wire.
final class OAuthAuthorizeTests: XCTestCase {
    let token = String(repeating: "t", count: 43)
    let origin = "https://mac.example.ts.net"
    let redirect = "https://claude.ai/api/mcp/auth_callback"
    let verifier = String(repeating: "v", count: 50)
    private var folder = ""
    private var http: HTTPServer!
    private var server: AuthorizationServer { http.authorization! }
    private var pairing: String { server.pairingFile }

    override func setUpWithError() throws {
        folder = NSTemporaryDirectory() + "iris-oauth-authorize-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        http = HTTPServer(token: token, offering: [], writes: nil, note: "", reportsActivity: false,
                          oauth: OAuthResource(origin: origin, store: folder + "/" + tokenStoreName))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: folder)
    }

    private func head(_ method: String, _ target: String, _ headers: [(String, String)]) -> RequestHead {
        RequestHead(method: method, target: target, headers: headers.map { ($0.0.lowercased(), $0.1) })
    }

    /// One request through the server's own gate and handlers, as a connection would take it.
    private func send(_ method: String, _ target: String, headers: [(String, String)] = [], body: Data = Data(),
                      log: UnsafeMutablePointer<LogEntry>? = nil) -> Reply {
        var entry = LogEntry()
        defer { log?.pointee = entry }
        let request = head(method, target, headers + (body.isEmpty ? [] : [("Content-Length", String(body.count))]))
        switch http.admit(request, &entry) {
        case .reply(let reply): return reply
        case .oauthBody(let endpoint, _): return http.answerOAuth(endpoint, body, request, &entry)
        case .body: return Reply(status: 299)    // let through to /mcp
        }
    }

    private func encoded(_ pairs: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return pairs.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed)!)" }.joined(separator: "&")
    }

    private func registerClient(_ uris: [String]? = nil) throws -> String {
        let body = try JSONSerialization.data(withJSONObject: ["redirect_uris": uris ?? [redirect]])
        let reply = send("POST", registerPath, headers: [("Content-Type", "application/json")], body: body)
        XCTAssertEqual(reply.status, 201)
        return try XCTUnwrap((try JSONSerialization.jsonObject(with: reply.body!) as? [String: Any])?["client_id"] as? String)
    }

    private func parameters(_ client: String, state: String? = "xyz", redirectURI: String? = nil,
                            extra: [(String, String)] = []) -> [(String, String)] {
        [("response_type", "code"), ("client_id", client), ("redirect_uri", redirectURI ?? redirect),
         ("code_challenge", codeChallenge(verifier)), ("code_challenge_method", "S256"),
         ("resource", protectedResource(origin)), ("scope", "mcp")] + (state.map { [("state", $0)] } ?? []) + extra
    }

    private func get(_ pairs: [(String, String)]) -> Reply { send("GET", authorizePath + "?" + encoded(pairs)) }

    private func post(_ pairs: [(String, String)], origin given: String? = nil, log: UnsafeMutablePointer<LogEntry>? = nil) -> Reply {
        send("POST", authorizePath, headers: [("Origin", given ?? origin), ("Content-Type", "application/x-www-form-urlencoded")],
             body: Data(encoded(pairs).utf8), log: log)
    }

    private func text(_ reply: Reply) -> String { String(decoding: reply.encoded, as: UTF8.self) }

    private func location(_ reply: Reply) -> URLComponents? {
        reply.headers.first { $0.0 == "Location" }.flatMap { URLComponents(string: $0.1) }
    }

    private func query(_ reply: Reply) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (location(reply)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    }

    func testPairingFile() throws {
        let opened = try openPairingWindow(pairing)
        XCTAssertEqual(opened.code.count, 8)
        let stored = try String(contentsOfFile: pairing, encoding: .utf8)
        XCTAssertFalse(stored.contains(opened.code), "the digest only")
        XCTAssertTrue(stored.contains(tokenDigest(opened.code)))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: pairing)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(pairingStatus(pairing)["open"] as? Bool, true)
        XCTAssertFalse("\(pairingStatus(pairing))".contains(opened.code))

        // Typed in any case, with a dash or spaces, I and L as 1 and O as 0.
        XCTAssertEqual(normalizedPairingCode(" ab1d-0fgh "), "AB1D0FGH")
        XCTAssertEqual(normalizedPairingCode("abId-OfgL"), "AB1D0FG1")
        XCTAssertNil(normalizedPairingCode("ABCD-EFGU"), "U is not in the alphabet")
        XCTAssertNil(normalizedPairingCode("ABCD-EFG"))
        XCTAssertEqual(shownPairingCode("ABCDEFGH"), "ABCD-EFGH")
        XCTAssertNotNil(normalizedPairingCode(newPairingCode()))

        // Each attempt is saved before its code is compared.
        var savedCount: Int?
        XCTAssertEqual(try tryPairingCode(pairing, "0000-0000", afterSave: { savedCount = try? readPairingWindow(self.pairing)?.wrongAttempts }),
                       .wrong(left: 4))
        XCTAssertEqual(savedCount, 1)
        // The right code, typed loosely, closes the window: one window signs in one assistant.
        XCTAssertEqual(try tryPairingCode(pairing, shownPairingCode(opened.code).lowercased()), .right)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pairing))
        XCTAssertEqual(try tryPairingCode(pairing, opened.code), .closed)

        // Five wrong codes close it; the right one after that finds it closed.
        let next = try openPairingWindow(pairing)
        XCTAssertEqual(try (1...5).map { _ in try tryPairingCode(pairing, "0000-0000") },
                       [.wrong(left: 4), .wrong(left: 3), .wrong(left: 2), .wrong(left: 1), .wrong(left: 0)])
        XCTAssertEqual(try tryPairingCode(pairing, next.code), .closed)

        // Ten minutes, and never longer from now, whatever the clock did.
        let now = Date()
        let timed = try openPairingWindow(pairing, now: now)
        XCTAssertTrue(try readPairingWindow(pairing)!.isOpen(at: Int(now.timeIntervalSince1970) + 599))
        XCTAssertFalse(try readPairingWindow(pairing)!.isOpen(at: Int(now.timeIntervalSince1970) + 600))
        XCTAssertFalse(try readPairingWindow(pairing)!.isOpen(at: Int(now.timeIntervalSince1970) - 3600), "clock set back")
        XCTAssertEqual(try tryPairingCode(pairing, timed.code, now: now.addingTimeInterval(600)), .closed)

        // A typed code that is not one is wrong, never compared with what an empty digest would be.
        try writeStateStore(pairing, PairingWindow(version: 1, sha256: "", expiresAt: Int(Date().timeIntervalSince1970) + 60,
                                                   wrongAttempts: 0), noun: "pairing file", limit: 4096)
        XCTAssertEqual(try tryPairingCode(pairing, ""), .wrong(left: 4))

        // Running it again replaces the window and its code; --close closes it.
        let first = try openPairingWindow(pairing)
        let second = try openPairingWindow(pairing)
        XCTAssertEqual(try tryPairingCode(pairing, first.code), .wrong(left: 4))
        XCTAssertTrue(try closePairingWindow(pairing))
        XCTAssertFalse(try closePairingWindow(pairing))
        XCTAssertEqual(try tryPairingCode(pairing, second.code), .closed)
        XCTAssertEqual(pairingStatus(pairing)["open"] as? Bool, false)

        // A store others can read is refused, and so the window is closed to the server.
        _ = try openPairingWindow(pairing)
        chmod(pairing, 0o644)
        XCTAssertThrowsError(try readPairingWindow(pairing))
        XCTAssertTrue(pairingStatus(pairing)["open"] is NSNull)
    }

    /// Sixteen connections at once compare five codes at most.
    func testAttemptsAtOnce() throws {
        let opened = try openPairingWindow(pairing)
        let lock = NSLock()
        var outcomes: [PairingAttempt] = []
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            let outcome = (try? tryPairingCode(pairing, "0000-0000")) ?? .closed
            lock.withLock { outcomes.append(outcome) }
        }
        XCTAssertEqual(outcomes.filter { $0 != .closed }.count, 5)
        XCTAssertEqual(try tryPairingCode(pairing, opened.code), .closed)
    }

    func testRegistrationNeedsTheWindow() throws {
        let body = try JSONSerialization.data(withJSONObject: ["redirect_uris": [redirect]])
        var entry = LogEntry()
        for _ in 0..<(registrationsPerMinute + 2) {
            let refused = send("POST", registerPath, headers: [("Content-Type", "application/json")], body: body, log: &entry)
            XCTAssertEqual(refused.status, 403)
            XCTAssertEqual((try JSONSerialization.jsonObject(with: refused.body!) as? [String: Any])?["error"] as? String, "access_denied")
        }
        XCTAssertEqual(entry.marks, ["oauth-register", "register-closed"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.clientStore), "nothing written")
        _ = try openPairingWindow(pairing)
        for _ in 0..<registrationsPerMinute { _ = try registerClient() }    // no slot was used by the refusals
        _ = try closePairingWindow(pairing)
        XCTAssertEqual(send("POST", registerPath, headers: [("Content-Type", "application/json")], body: body).status, 403)
    }

    func testOrdering() throws {
        _ = try openPairingWindow(pairing)
        let client = try registerClient(["http://127.0.0.1:3000/cb", redirect])
        func isPage(_ reply: Reply, _ status: Int, _ why: String) {
            XCTAssertEqual(reply.status, status, why)
            XCTAssertNil(location(reply), "never a redirect: \(why)")
            XCTAssertTrue(text(reply).contains("Content-Type: text/html; charset=utf-8\r\n"), why)
        }
        // A bad client or redirect URI is a page, whatever else is wrong, window open or not.
        let bad = [("response_type", "token")]
        isPage(get(parameters("iris_c_unknown", extra: bad).filter { $0.0 != "response_type" } + bad), 400, "unknown client")
        isPage(get(parameters(client).filter { $0.0 != "client_id" }), 400, "no client")
        isPage(get(parameters(client, redirectURI: "https://evil.example/cb")), 400, "unregistered redirect")
        isPage(get(parameters(client, redirectURI: redirect + "/")), 400, "not the same bytes")
        isPage(get(parameters(client).filter { $0.0 != "redirect_uri" }), 400, "no redirect")
        isPage(get(parameters(client, redirectURI: "http://127.0.0.1:99999999/cb")), 400, "a loopback port no URI has")
        isPage(get(parameters(client) + [("client_id", client)]), 400, "a parameter twice")
        isPage(get(parameters(client, state: String(repeating: "s", count: 513))), 400, "state too long")
        isPage(get(parameters(client, state: "a\u{1}b")), 400, "state with a control character")
        // Any loopback port is the registered loopback URI.
        XCTAssertEqual(get(parameters(client, redirectURI: "http://127.0.0.1:51004/cb")).status, 200)

        // Client and redirect good: other problems go back to the client, with state and iss.
        for (extra, error) in [([("response_type", "token")], "unsupported_response_type"),
                               ([("code_challenge_method", "plain")], "invalid_request"),
                               ([("code_challenge", "short")], "invalid_request"),
                               ([("resource", "https://other.example/mcp")], "invalid_target"),
                               ([("scope", "mcp admin")], "invalid_scope")] {
            let pairs = parameters(client).filter { pair in !extra.contains { $0.0 == pair.0 } } + extra
            let reply = get(pairs)
            XCTAssertEqual(reply.status, 302, error)
            var entry = LogEntry()
            _ = send("GET", authorizePath + "?" + encoded(pairs), log: &entry)
            XCTAssertEqual(entry.marks, ["oauth-authorize", "authorize-refused", error])
            XCTAssertEqual(query(reply), ["error": error, "error_description": query(reply)["error_description"] ?? "",
                                          "state": "xyz", "iss": origin], error)
        }
        // The resource in another case, no resource, no scope: all fine.
        XCTAssertEqual(get(parameters(client).filter { $0.0 != "resource" && $0.0 != "scope" }).status, 200)
        XCTAssertEqual(get(parameters(client).filter { $0.0 != "resource" } + [("resource", "HTTPS://MAC.example.ts.net/mcp")]).status, 200)

        // With no window open, even a request that would redirect is a page.
        _ = try closePairingWindow(pairing)
        isPage(get(parameters(client, extra: []).filter { $0.0 != "response_type" } + bad), 403, "no window")
        isPage(get(parameters(client)), 403, "no window")
    }

    func testPageEscapingAndHeaders() throws {
        _ = try openPairingWindow(pairing)
        let client = try registerClient(["https://a.example:8443/cb?next=1&x=2", "http://[::1]/cb"])
        let state = #"<script>alert("x")</script>&'"#
        let reply = get(parameters(client, state: state, redirectURI: "https://a.example:8443/cb?next=1&x=2"))
        XCTAssertEqual(reply.status, 200)
        let page = String(decoding: reply.body!, as: UTF8.self)
        XCTAssertFalse(page.contains("<script"), "no script, the state escaped")
        XCTAssertTrue(page.contains("value=\"&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt;&amp;&#39;\""))
        XCTAssertTrue(page.contains("<p class=\"host\">a.example:8443</p>"))
        XCTAssertTrue(page.contains("https://a.example:8443/cb?next=1&amp;x=2"))
        XCTAssertTrue(page.contains("Continue only if you just opened Connect yourself"))
        XCTAssertTrue(page.contains("<form method=\"post\" action=\"/authorize\">"))
        let headers = text(reply)
        for header in ["Cache-Control: no-store", "X-Frame-Options: DENY", "X-Content-Type-Options: nosniff",
                       "Referrer-Policy: same-origin",
                       "Content-Security-Policy: default-src 'none'; style-src \(pageStyleSource); form-action 'self' https://a.example:8443; frame-ancestors 'none'; base-uri 'none'"] {
            XCTAssertTrue(headers.contains("\r\n" + header + "\r\n"), header)
        }
        XCTAssertTrue(htmlEscaped("<>\"'&é") == "&lt;&gt;&quot;&#39;&amp;é")
        // Every reflected value, a redirect URI and a state with markup in them included (no registered URI can hold
        // these, but the page escapes whatever it is given).
        let marked = AuthorizeRequest(client: "c", redirectURI: #"https://a.example/"><b x='y'>&"#, challenge: "x",
                                      state: nil, fields: [("redirect_uri", #"https://a.example/"><b x='y'>&"#), ("state", #"'"><i>"#)])
        let markedPage = consentPage(marked)
        XCTAssertFalse(markedPage.contains("<b x") || markedPage.contains("<i>"))
        XCTAssertTrue(markedPage.contains("value=\"https://a.example/&quot;&gt;&lt;b x=&#39;y&#39;&gt;&amp;\""))
        XCTAssertTrue(markedPage.contains("value=\"&#39;&quot;&gt;&lt;i&gt;\""))
        XCTAssertTrue(markedPage.contains("<p class=\"uri\">https://a.example/&quot;&gt;&lt;b x=&#39;y&#39;&gt;&amp;</p>"))

        // A host CSP cannot spell gives the scheme only; the loopback page says it is a program, not a site.
        XCTAssertEqual(formTarget("http://[::1]:5000/cb"), "http:")
        XCTAssertEqual(formTarget("http://127.0.0.1:5000/cb"), "http://127.0.0.1:5000")
        XCTAssertEqual(formTarget("https://a.example/cb;x"), "https://a.example")
        let loopback = get(parameters(client, redirectURI: "http://[::1]:5000/cb"))
        XCTAssertTrue(String(decoding: loopback.body!, as: UTF8.self).contains("a program on the computer this browser runs on"))
        XCTAssertTrue(text(loopback).contains("form-action 'self' http:;"))

        // Error pages have the same headers, no form, and show nothing the request held.
        let error = get(parameters("iris_c_" + state))
        XCTAssertTrue(text(error).contains("form-action 'none'"))
        XCTAssertTrue(text(error).contains("X-Frame-Options: DENY"))
        XCTAssertFalse(text(error).contains("alert"))
    }

    func testGate() {
        let lookup: (String) throws -> Bool = { _ in XCTFail("no token is looked up"); return false }
        func check(_ method: String, _ headers: [(String, String)], _ expected: Gate, _ why: String) {
            XCTAssertEqual(gate(head(method, authorizePath + "?a=1", headers), token: token, accessToken: lookup, origin: origin),
                           expected, why)
        }
        let form = ("Content-Type", "application/x-www-form-urlencoded")
        check("GET", [], .oauth(.authorize, bodyLength: 0), "a navigation")
        check("GET", [("Accept", "text/html,application/xhtml+xml")], .oauth(.authorize, bodyLength: 0), "a browser's Accept")
        check("GET", [("Origin", origin)], .refuse(status: 403), "an Origin on GET")
        check("GET", [("Content-Length", "3")], .refuse(status: 400), "a GET body")
        check("POST", [("Origin", origin), form, ("Content-Length", "10")], .oauth(.authorize, bodyLength: 10), "the page's form")
        check("POST", [form, ("Content-Length", "10")], .refuse(status: 403), "no Origin")
        check("POST", [("Origin", "null"), form, ("Content-Length", "10")], .refuse(status: 403), "null")
        check("POST", [("Origin", "https://evil.example"), form, ("Content-Length", "10")], .refuse(status: 403), "another")
        check("POST", [("Origin", origin + "/"), form, ("Content-Length", "10")], .refuse(status: 403), "not exact")
        check("POST", [("Origin", "HTTPS://MAC.example.ts.net"), form, ("Content-Length", "10")], .refuse(status: 403), "case")
        check("POST", [("Origin", origin), ("Origin", origin), form, ("Content-Length", "10")], .refuse(status: 403), "two")
        check("POST", [("Origin", origin), ("Content-Type", "application/json"), ("Content-Length", "10")],
              .refuse(status: 415), "not a form")
        check("POST", [("Origin", origin), form, ("Content-Length", "4097")], .refuse(status: 413), "over 4 KiB")
        check("POST", [("Origin", origin), form, ("Content-Length", "10"), ("Expect", "100-continue")], .refuse(status: 417), "Expect")
        check("PUT", [], .refuse(status: 405), "PUT")
        check("HEAD", [], .refuse(status: 405), "HEAD")
        // Without the origin, the path is unknown, as with OAuth off.
        XCTAssertEqual(gate(head("GET", authorizePath, []), token: token, accessToken: lookup), .refuse(status: 401))

        // The refusals are pages, with the page's headers; 405 names both methods.
        let refused = send("POST", authorizePath, headers: [form, ("Content-Length", "2")], body: Data("a=".utf8))
        XCTAssertEqual(refused.status, 403)
        XCTAssertTrue(text(refused).contains("X-Frame-Options: DENY"))
        XCTAssertTrue(text(send("DELETE", authorizePath)).contains("Allow: GET, POST\r\n"))
    }

    func testLocation() {
        XCTAssertEqual(redirectLocation("https://a.example/cb", [("code", "c"), ("state", "a b&c=d/é"), ("iss", origin)]),
                       "https://a.example/cb?code=c&state=a%20b%26c%3Dd%2F%C3%A9&iss=https%3A%2F%2Fmac.example.ts.net")
        XCTAssertEqual(redirectLocation("https://a.example/cb?x=1", [("code", "c")]), "https://a.example/cb?x=1&code=c")
        XCTAssertEqual(redirectLocation("https://a.example/cb?", [("code", "c")]), "https://a.example/cb?code=c")
        XCTAssertEqual(redirectLocation("https://a.example/cb?x=1&", [("code", "c")]), "https://a.example/cb?x=1&code=c")
    }

    /// The whole sign-in, through the server's request handling.
    func testFullSignIn() throws {
        let code = try openPairingWindow(pairing).code
        let client = try registerClient()
        let state = "s t+a/te=?&"
        let request = parameters(client, state: state)

        var entry = LogEntry()
        let page = send("GET", authorizePath + "?" + encoded(request), log: &entry)
        XCTAssertEqual(page.status, 200)
        XCTAssertEqual(entry.marks, ["oauth-authorize", "authorize-page"])

        // A wrong code: a page that says so, the count left; the window stays.
        let wrong = post(request + [("pairing_code", "0000-0000"), ("decision", "approve")], log: &entry)
        XCTAssertEqual(wrong.status, 400)
        XCTAssertTrue(String(decoding: wrong.body!, as: UTF8.self).contains("4 tries are left"))
        XCTAssertEqual(entry.marks, ["oauth-authorize", "pairing-wrong"])
        // From another origin, or none, nothing is tried.
        XCTAssertEqual(post(request + [("pairing_code", code), ("decision", "approve")], origin: "https://evil.example").status, 403)
        XCTAssertEqual(try readPairingWindow(pairing)?.wrongAttempts, 1)

        let right = post(request + [("pairing_code", shownPairingCode(code)), ("decision", "approve")], log: &entry)
        XCTAssertEqual(right.status, 302)
        XCTAssertEqual(entry.marks, ["oauth-authorize", "code-issued"])
        XCTAssertFalse(entry.marks.joined().contains(code))
        XCTAssertTrue(text(right).contains("\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n"))
        let back = query(right)
        XCTAssertEqual(location(right)?.host, "claude.ai")
        XCTAssertEqual(back["state"], state, "the state exactly as sent")
        XCTAssertEqual(back["iss"], origin)
        let issued = try XCTUnwrap(back["code"])

        // The code gets tokens, and the access token reaches /mcp.
        let exchange = send("POST", tokenPath, headers: [("Content-Type", "application/x-www-form-urlencoded")],
                            body: Data(encoded([("grant_type", "authorization_code"), ("code", issued), ("client_id", client),
                                                ("redirect_uri", redirect), ("code_verifier", verifier)]).utf8))
        XCTAssertEqual(exchange.status, 200)
        let access = try XCTUnwrap((try JSONSerialization.jsonObject(with: exchange.body!) as? [String: Any])?["access_token"] as? String)
        XCTAssertEqual(send("POST", "/mcp", headers: [("Authorization", "Bearer \(access)")], body: Data("{}".utf8)).status, 299)

        // The window is closed: the same code again, and a new GET, are pages.
        XCTAssertFalse(FileManager.default.fileExists(atPath: pairing))
        let again = post(request + [("pairing_code", code), ("decision", "approve")])
        XCTAssertEqual(again.status, 403)
        XCTAssertNil(location(again))
        XCTAssertEqual(get(request).status, 403)

        // Cancel goes back with access_denied, the state and iss.
        _ = try openPairingWindow(pairing)
        let cancelled = post(request + [("decision", "cancel")])
        XCTAssertEqual(query(cancelled)["error"], "access_denied")
        XCTAssertEqual(query(cancelled)["state"], state)
        XCTAssertEqual(query(cancelled)["iss"], origin)
    }

    /// With OAuth off, /authorize answers as any unknown path (also in OAuthServerTests.testOffAnswersAsUnknown).
    func testOff() {
        let off = HTTPServer(token: token, offering: [], writes: nil, note: "", reportsActivity: false, oauth: nil)
        var entry = LogEntry()
        guard case .reply(let reply) = off.admit(head("GET", authorizePath + "?client_id=x", []), &entry) else {
            return XCTFail("let through")
        }
        XCTAssertEqual(String(decoding: reply.encoded, as: UTF8.self),
                       "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nWWW-Authenticate: Bearer\r\nConnection: close\r\n\r\n")
    }
}
