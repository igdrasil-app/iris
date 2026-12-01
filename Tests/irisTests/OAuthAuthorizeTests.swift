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

    private func post(_ pairs: [(String, String)], origin given: String? = nil, noOrigin: Bool = false,
                      log: UnsafeMutablePointer<LogEntry>? = nil) -> Reply {
        send("POST", authorizePath, headers: (noOrigin ? [] : [("Origin", given ?? origin)])
                 + [("Content-Type", "application/x-www-form-urlencoded")],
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
        XCTAssertEqual(opened.code.count, 12)
        let stored = try String(contentsOfFile: pairing, encoding: .utf8)
        XCTAssertFalse(stored.contains(opened.code), "the digest only")
        XCTAssertTrue(stored.contains(tokenDigest(opened.code)))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: pairing)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(pairingStatus(pairing)["open"] as? Bool, true)
        XCTAssertFalse("\(pairingStatus(pairing))".contains(opened.code))

        // Typed in any case, with a dash or spaces, I and L as 1 and O as 0.
        XCTAssertEqual(normalizedPairingCode(" ab1d-0fgh-jk mn "), "AB1D0FGHJKMN")
        XCTAssertEqual(normalizedPairingCode("abId-OfgL-0000"), "AB1D0FG10000")
        XCTAssertNil(normalizedPairingCode("ABCD-EFGH-JKMU"), "U is not in the alphabet")
        XCTAssertNil(normalizedPairingCode("ABCD-EFGH-JKM"))
        XCTAssertEqual(shownPairingCode("ABCDEFGHJKMN"), "ABCD-EFGH-JKMN")
        XCTAssertNotNil(normalizedPairingCode(newPairingCode()))

        // A wrong code changes nothing on disk, and takes no lock.
        let before = try Data(contentsOf: URL(fileURLWithPath: pairing))
        try? FileManager.default.removeItem(atPath: pairing + ".lock")
        for _ in 0..<50 { XCTAssertEqual(try tryPairingCode(pairing, "0000-0000-0000"), .wrong) }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: pairing)), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pairing + ".lock"), "no lock taken")
        // The right code, typed loosely, after 50 wrong ones, closes the window: one window signs in one assistant.
        XCTAssertEqual(try tryPairingCode(pairing, shownPairingCode(opened.code).lowercased()),
                       .right(window: tokenDigest(opened.code), closed: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pairing))
        XCTAssertEqual(try tryPairingCode(pairing, opened.code), .closed)

        // The right code with no code minted leaves the window open; the next try mints and closes it.
        let minting = try openPairingWindow(pairing)
        XCTAssertEqual(try tryPairingCode(pairing, minting.code, mint: { false }), .notMinted)
        XCTAssertEqual(try readPairingWindow(pairing)?.isOpen(at: Int(Date().timeIntervalSince1970)), true)
        XCTAssertEqual(try tryPairingCode(pairing, minting.code), .right(window: tokenDigest(minting.code), closed: true))

        // A window the caller holds closed is closed.
        let held = try openPairingWindow(pairing)
        XCTAssertEqual(try tryPairingCode(pairing, held.code, refused: { $0 == tokenDigest(held.code) }), .closed)

        // A file written with the old count of wrong codes still reads.
        try Data(#"{"expiresAt":\#(Int(Date().timeIntervalSince1970) + 60),"sha256":"x","version":1,"wrongAttempts":3}"#.utf8)
            .write(to: URL(fileURLWithPath: pairing))
        XCTAssertEqual(try readPairingWindow(pairing)?.sha256, "x")

        // Ten minutes, and never longer from now, whatever the clock did.
        let now = Date()
        let timed = try openPairingWindow(pairing, now: now)
        XCTAssertTrue(try readPairingWindow(pairing)!.isOpen(at: Int(now.timeIntervalSince1970) + 599))
        XCTAssertFalse(try readPairingWindow(pairing)!.isOpen(at: Int(now.timeIntervalSince1970) + 600))
        XCTAssertFalse(try readPairingWindow(pairing)!.isOpen(at: Int(now.timeIntervalSince1970) - 3600), "clock set back")
        XCTAssertEqual(try tryPairingCode(pairing, timed.code, now: now.addingTimeInterval(600)), .closed)

        // A typed code that is not one is wrong, never compared with what an empty digest would be.
        try writeStateStore(pairing, PairingWindow(version: 1, sha256: "", expiresAt: Int(Date().timeIntervalSince1970) + 60),
                            noun: "pairing file", limit: 4096)
        XCTAssertEqual(try tryPairingCode(pairing, ""), .wrong)

        // Running it again replaces the window and its code; --close closes it.
        let first = try openPairingWindow(pairing)
        let second = try openPairingWindow(pairing)
        XCTAssertEqual(try tryPairingCode(pairing, first.code), .wrong)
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

    /// Sixteen connections at once with wrong codes: none fails, and the window is as it was.
    func testAttemptsAtOnce() throws {
        let opened = try openPairingWindow(pairing)
        let lock = NSLock()
        var outcomes: [PairingAttempt] = []
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            let outcome = (try? tryPairingCode(pairing, "0000-0000-0000")) ?? .closed
            lock.withLock { outcomes.append(outcome) }
        }
        XCTAssertEqual(outcomes, Array(repeating: .wrong, count: 16))
        XCTAssertEqual(try tryPairingCode(pairing, opened.code), .right(window: tokenDigest(opened.code), closed: true))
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
        let full = send("POST", registerPath, headers: [("Content-Type", "application/json")], body: body)
        XCTAssertEqual(full.status, 503, "the minute is full")
        _ = try openPairingWindow(pairing)
        _ = try registerClient()    // a new window starts the minute's count again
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
        let keep = try String(contentsOfFile: pairing, encoding: .utf8)
        _ = try closePairingWindow(pairing)
        isPage(get(parameters("iris_c_unknown").filter { $0.0 != "response_type" } + bad), 400, "unknown client, no window")
        isPage(get(parameters(client, redirectURI: "https://evil.example/cb")), 400, "unregistered redirect, no window")
        try writeStateStore(pairing, try JSONDecoder().decode(PairingWindow.self, from: Data(keep.utf8)), noun: "pairing file",
                            limit: 4096)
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

        // Client and redirect good: other problems are pages too, never a redirect (OAuth 2.1 7.12.2), on GET and POST.
        for (extra, error) in [([("response_type", "token")], "unsupported_response_type"),
                               ([("code_challenge_method", "plain")], "invalid_request"),
                               ([("code_challenge", "short")], "invalid_request"),
                               ([("resource", "https://other.example/mcp")], "invalid_target"),
                               ([("scope", "mcp admin")], "invalid_scope"),
                               ([("scope", "mcp mcp")], "invalid_scope")] {
            let pairs = parameters(client).filter { pair in !extra.contains { $0.0 == pair.0 } } + extra
            var entry = LogEntry()
            let reply = send("GET", authorizePath + "?" + encoded(pairs), log: &entry)
            isPage(reply, 400, error)
            XCTAssertEqual(entry.marks, ["oauth-authorize", "authorize-error", error])
            isPage(post(pairs + [("pairing_code", "0000-0000-0000"), ("decision", "approve")]), 400, "POST " + error)
        }

        // A page whose form would send more than the POST takes is not shown.
        // What the page's form sends at most: its fields percent-encoded, the longest code, and the decision.
        XCTAssertEqual(formBody([("state", "a b\"")]),
                       "state=a%20b%22&pairing_code=" + String(repeating: "X", count: pairingCodeFieldLength) + "&decision=approve")
        // The longest state, every character escaped, still fits with this request; a page that would not is refused.
        let longest = parameters(client, state: String(repeating: "\"", count: maxStateLength))
        XCTAssertLessThanOrEqual(formBody(longest).utf8.count, maxOAuthBody)
        XCTAssertEqual(get(longest).status, 200)
        // The resource in another case, no resource, no scope: all fine.
        XCTAssertEqual(get(parameters(client).filter { $0.0 != "resource" && $0.0 != "scope" }).status, 200)
        XCTAssertEqual(get(parameters(client).filter { $0.0 != "resource" } + [("resource", "HTTPS://MAC.example.ts.net/mcp")]).status, 200)

        // With no window open, even a request that would redirect is a page.
        _ = try closePairingWindow(pairing)
        isPage(get(parameters(client, extra: []).filter { $0.0 != "response_type" } + bad), 400, "no window, a bad request")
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
                       "Content-Security-Policy: default-src 'none'; style-src \(pageStyleSource); form-action 'self' https:; frame-ancestors 'none'; base-uri 'none'"] {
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
        XCTAssertEqual(formTarget("http://127.0.0.1:5000/cb"), "http:")
        XCTAssertEqual(formTarget("http://localhost:5000/cb"), "http:")
        XCTAssertEqual(formTarget("https://192.0.2.1:8443/cb"), "https:", "the scheme alone: an IP literal, a callback that redirects again")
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
        var entry = LogEntry()
        let headReply = send("HEAD", authorizePath, log: &entry)
        XCTAssertEqual(headReply.status, 405)
        XCTAssertNil(headReply.body, "a HEAD's answer has no body")
        XCTAssertEqual(entry.marks, ["oauth-authorize", "authorize-error"])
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
        let windowFile = try Data(contentsOf: URL(fileURLWithPath: pairing))
        let client = try registerClient()
        let state = "s t+a/te=?&"
        let request = parameters(client, state: state)

        var entry = LogEntry()
        let page = send("GET", authorizePath + "?" + encoded(request), log: &entry)
        XCTAssertEqual(page.status, 200)
        XCTAssertEqual(entry.marks, ["oauth-authorize", "authorize-page"])

        XCTAssertTrue(String(decoding: page.body!, as: UTF8.self).contains("12 characters"))
        XCTAssertTrue(String(decoding: page.body!, as: UTF8.self).contains(">\(try XCTUnwrap(signInHost(redirect)))<"),
                      "the host as signInHost gives it")

        // A wrong code: a page that says so; the window stays open.
        let wrong = post(request + [("pairing_code", "0000-0000-0000"), ("decision", "approve")], log: &entry)
        XCTAssertEqual(wrong.status, 400)
        XCTAssertTrue(String(decoding: wrong.body!, as: UTF8.self).contains("Go back, check the code"))
        XCTAssertEqual(entry.marks, ["oauth-authorize", "pairing-wrong"])
        // From another origin, or none, nothing is tried.
        XCTAssertEqual(post(request + [("pairing_code", code), ("decision", "approve")], origin: "https://evil.example").status, 403)
        XCTAssertEqual(post(request + [("pairing_code", code), ("decision", "approve")], noOrigin: true, log: &entry).status, 403)
        XCTAssertEqual(entry.marks, ["oauth-authorize", "authorize-error"])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: pairing)), windowFile, "nothing changed on disk")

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

        // The same form again within 30 seconds (a double click): the same redirect, the same code. Changed in any way,
        // it finds the window closed.
        let twice = post(request + [("pairing_code", shownPairingCode(code)), ("decision", "approve")], log: &entry)
        XCTAssertEqual(twice.headers.first { $0.0 == "Location" }?.1, right.headers.first { $0.0 == "Location" }?.1)
        XCTAssertEqual(entry.marks, ["oauth-authorize", "code-repeated"])
        let submit = request + [("pairing_code", code), ("decision", "approve")]
        let changes = ["response_type": "token", "client_id": "iris_c_other", "redirect_uri": redirect + "x",
                       "code_challenge": codeChallenge(verifier + "x"), "code_challenge_method": "plain",
                       "state": state + "x", "resource": "HTTPS://MAC.example.ts.net/mcp", "scope": "",
                       "pairing_code": "0000-0000-0000"]
        for (name, value) in changes {
            let changed = submit.map { $0.0 == name ? ($0.0, value) : $0 }
            let reply = post(changed)
            XCTAssertNil(location(reply), "\(name) changed: never the first's redirect, nor any other")
            XCTAssertNotEqual(reply.status, 200, name)
        }
        XCTAssertNil(location(post(submit.filter { $0.0 != "state" })), "state left out")

        // The code gets tokens, without redirect_uri (OAuth 2.1), and the access token reaches /mcp.
        let exchange = send("POST", tokenPath, headers: [("Content-Type", "application/x-www-form-urlencoded")],
                            body: Data(encoded([("grant_type", "authorization_code"), ("code", issued), ("client_id", client),
                                                ("code_verifier", verifier)]).utf8))
        XCTAssertEqual(exchange.status, 200)
        let access = try XCTUnwrap((try JSONSerialization.jsonObject(with: exchange.body!) as? [String: Any])?["access_token"] as? String)
        XCTAssertEqual(send("POST", "/mcp", headers: [("Authorization", "Bearer \(access)")], body: Data("{}".utf8)).status, 299)
        // The page, the grant and the menu's row name the same host.
        let grants = try readTokenStore(server.tokenStore)
        XCTAssertEqual(grants.first?.redirectHost, signInHost(redirect))
        XCTAssertEqual(assistantRows(grants, try readClientStore(server.clientStore)).map(\.host), [signInHost(redirect)])

        // The same form once its code was used: a page, never the code again.
        let used = post(submit, log: &entry)
        XCTAssertEqual(used.status, 200)
        XCTAssertNil(location(used))
        XCTAssertTrue(String(decoding: used.body!, as: UTF8.self).contains("Already connected"))
        XCTAssertFalse(text(used).contains(issued))
        XCTAssertEqual(entry.marks, ["oauth-authorize", "code-repeated", "code-spent"])
        XCTAssertEqual(server.authorize(parseForm(Data(encoded(request + [("pairing_code", code), ("decision", "approve")]).utf8)),
                                        submitted: true, uptime: ProcessInfo.processInfo.systemUptime + repeatSubmitMemory + 1)
            .marks, ["authorize-error", "pairing-closed"], "after 30 seconds, it is forgotten: the window is closed")

        // The window is closed: the same code again, and a new GET, are pages.
        XCTAssertFalse(FileManager.default.fileExists(atPath: pairing))
        let again = post(request + [("pairing_code", code), ("decision", "approve")])
        XCTAssertEqual(again.status, 403)
        XCTAssertNil(location(again))
        XCTAssertEqual(get(request).status, 403)

        // Cancel is a page, and sends nothing to the assistant, window or not.
        let cancelled = post(request + [("decision", "cancel")], log: &entry)
        XCTAssertEqual(cancelled.status, 200)
        XCTAssertNil(location(cancelled))
        XCTAssertTrue(String(decoding: cancelled.body!, as: UTF8.self).contains("the assistant will not be connected"))
        XCTAssertEqual(entry.marks, ["oauth-authorize", "authorize-cancelled"])
    }

    /// A right code with no code minted (32 waiting) leaves the window open, and says to try again.
    func testMintBeforeClosing() throws {
        let code = try openPairingWindow(pairing).code
        let client = try registerClient()
        for _ in 0..<maxCodes {
            XCTAssertNotNil(server.mintCode(client: client, redirectURI: redirect, challenge: codeChallenge(verifier),
                                            resource: protectedResource(origin)))
        }
        let busy = post(parameters(client) + [("pairing_code", code), ("decision", "approve")])
        XCTAssertEqual(busy.status, 503)
        XCTAssertNil(location(busy))
        XCTAssertTrue(String(decoding: busy.body!, as: UTF8.self).contains("still open"))
        XCTAssertEqual(try readPairingWindow(pairing)?.isOpen(at: Int(Date().timeIntervalSince1970)), true)
    }

    /// /token takes redirect_uri or not; given, it must be the authorization request's exactly.
    func testTokenRedirectURI() throws {
        let code = try openPairingWindow(pairing).code
        let client = try registerClient(["http://127.0.0.1:3000/cb"])
        let request = parameters(client, redirectURI: "http://127.0.0.1:4000/cb")
        let issued = try XCTUnwrap(query(post(request + [("pairing_code", code), ("decision", "approve")]))["code"])
        func exchange(_ redirectURI: String?) -> Int {
            send("POST", tokenPath, headers: [("Content-Type", "application/x-www-form-urlencoded")],
                 body: Data(encoded([("grant_type", "authorization_code"), ("code", issued), ("client_id", client),
                                     ("code_verifier", verifier)] + (redirectURI.map { [("redirect_uri", $0)] } ?? [])).utf8)).status
        }
        XCTAssertEqual(exchange("http://127.0.0.1:3000/cb"), 400, "the registered one, not the request's: refused")
        XCTAssertEqual(exchange("http://127.0.0.1:4000/cb"), 400, "and the code is spent")
        let again = try openPairingWindow(pairing).code
        let second = try XCTUnwrap(query(post(request + [("pairing_code", again), ("decision", "approve")]))["code"])
        XCTAssertEqual(send("POST", tokenPath, headers: [("Content-Type", "application/x-www-form-urlencoded")],
                            body: Data(encoded([("grant_type", "authorization_code"), ("code", second), ("client_id", client),
                                                ("code_verifier", verifier), ("redirect_uri", "http://127.0.0.1:4000/cb")]).utf8)).status,
                       200, "the request's exactly")
    }

    /// Two submits at once: the second compares while the first holds the right code, waits for the lock, finds the
    /// window closed, and gets the first's answer.
    func testSubmitsAtOnce() throws {
        let code = try openPairingWindow(pairing).code
        let client = try registerClient()
        let submit = parameters(client) + [("pairing_code", code), ("decision", "approve")]
        var first: Reply?
        server.beforePairingLock = { [unowned self] in
            self.server.beforePairingLock = nil
            first = self.post(submit)    // runs whole, minting and closing, before this one takes the lock
        }
        let second = post(submit)
        XCTAssertEqual(first?.status, 302)
        XCTAssertEqual(second.status, 302)
        XCTAssertEqual(location(second), location(first!), "the same answer, the same code")
    }

    /// A window whose file could not be removed after a mint is held closed: it never mints again.
    func testUnremovedWindow() throws {
        let code = try openPairingWindow(pairing).code
        let client = try registerClient()
        let submit = parameters(client) + [("pairing_code", code), ("decision", "approve")]
        server.beforePairingLock = { [unowned self] in chmod(self.folder, 0o500) }
        defer { chmod(folder, 0o700) }
        var entry = LogEntry()
        let right = post(submit, log: &entry)
        server.beforePairingLock = nil
        XCTAssertEqual(right.status, 302)
        XCTAssertEqual(entry.marks, ["oauth-authorize", "code-issued", "pairing-failed"])
        // A second, different submit with the right code, the folder still read-only: nothing minted.
        let second = post(parameters(client, state: "second") + [("pairing_code", code), ("decision", "approve")])
        XCTAssertNil(location(second))
        XCTAssertEqual(second.status, 403)
        chmod(folder, 0o700)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pairing), "the file is still there")
        XCTAssertEqual(get(parameters(client)).status, 403, "but the window is closed")
        XCTAssertNil(location(post(parameters(client, state: "other") + [("pairing_code", code), ("decision", "approve")])))
        let body = try JSONSerialization.data(withJSONObject: ["redirect_uris": [redirect]])
        XCTAssertEqual(send("POST", registerPath, headers: [("Content-Type", "application/json")], body: body).status, 403)
        _ = try openPairingWindow(pairing)
        XCTAssertEqual(get(parameters(client)).status, 200, "a new window opens")
    }

    /// The window reopened between the compare without the lock and the one under it: the old code is wrong.
    func testReopenedMeanwhile() throws {
        let old = try openPairingWindow(pairing).code
        XCTAssertEqual(try tryPairingCode(pairing, old, beforeLock: { _ = try? openPairingWindow(self.pairing) }), .wrong)
    }

    /// The same submit after an exchange that failed (its code spent, no grant): a neutral page, never the code.
    func testRepeatAfterFailedExchange() throws {
        let code = try openPairingWindow(pairing).code
        let client = try registerClient()
        let submit = parameters(client) + [("pairing_code", code), ("decision", "approve")]
        let issued = try XCTUnwrap(query(post(submit))["code"])
        let failed = send("POST", tokenPath, headers: [("Content-Type", "application/x-www-form-urlencoded")],
                          body: Data(encoded([("grant_type", "authorization_code"), ("code", issued), ("client_id", client),
                                              ("code_verifier", verifier + "x")]).utf8))
        XCTAssertEqual(failed.status, 400)
        var entry = LogEntry()
        let again = post(submit, log: &entry)
        XCTAssertNil(location(again))
        XCTAssertTrue(String(decoding: again.body!, as: UTF8.self).contains("This sign-in did not finish"))
        XCTAssertFalse(text(again).contains(issued))
        XCTAssertEqual(entry.marks, ["oauth-authorize", "code-repeated", "code-unfinished"])
    }

    /// When the client store is full, a new window makes room: clients registered before it, signing in nowhere, give
    /// way at once, however young.
    func testFullStoreAcrossWindows() throws {
        _ = try openPairingWindow(pairing)
        let start = Date()
        let body = try JSONSerialization.data(withJSONObject: ["redirect_uris": [redirect]])
        for index in 0..<maxClients {
            XCTAssertEqual(server.register(body, now: start, uptime: TimeInterval(index * 10)).status, 201)
        }
        XCTAssertEqual(server.register(body, now: start, uptime: 1000).status, 503, "full of young clients")
        _ = try openPairingWindow(pairing, now: start.addingTimeInterval(5))
        XCTAssertEqual(server.register(body, now: start.addingTimeInterval(6), uptime: 1010).status, 201, "a new window")
        XCTAssertEqual(try readClientStore(server.clientStore).count, maxClients)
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
