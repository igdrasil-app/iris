import CryptoKit
import Foundation

// `iris mcp --http --public-url` as its own OAuth authorization server: the RFC 8414 metadata, client registration
// (RFC 7591), and the token endpoint, for public clients with PKCE. Authorization codes are made only by
// `mintCode`, which /authorize (OAuthAuthorize.swift) calls once the owner's pairing code was entered; nothing else
// makes one.

/// RFC 8414 for an issuer with no path: the origin itself, which is also where clients of MCP 2025-03-26 look.
let authorizationMetadataPath = "/.well-known/oauth-authorization-server"
let registerPath = "/register"
let tokenPath = "/token"
let maxOAuthBody = 4096

let accessTokenLifetime = 3600
/// From the last refresh: a client that has not refreshed for this long signs in again.
let refreshTokenLifetime = 30 * 86400
let codeLifetime: TimeInterval = 60
/// A sign-in's form sent again this soon (a double click, a reload) gets the same redirect, and the same code.
let repeatSubmitMemory: TimeInterval = 30
/// A used code is remembered this long after it was minted, so a late second use still revokes what it issued.
let spentCodeMemory: TimeInterval = 600
/// Grants, and the clients they keep, are removed only once they have been over this long: a clock that jumps
/// forward for a moment never deletes a sign-in.
let pruneAfter = 86400
/// A registration with no sign-in that can still be used is removed this long after it was made.
let unusedClientLifetime = 3600
/// Never evicted younger than this, so a flood of registrations cannot push out one that is signing in.
let newClientGrace = 900
/// Registrations a minute, all callers together: nothing is keyed on a peer, which is always the proxy.
let registrationsPerMinute = 10
/// A refresh token just rotated out still rotates once more for this long, for a client whose reply was lost.
let refreshRetryWindow = 30
let maxClients = 32
let maxCodes = 32
let maxRedirectURIs = 4
let maxRedirectURILength = 512

let clientStoreName = "http-oauth-clients"
/// Room for `maxClients` with the longest redirect URIs, so the count, not the size, is what fills it.
private let clientStoreLimit = 262144

let accessTokenPrefix = "iris_at_"
let refreshTokenPrefix = "iris_rt_"
private let codePrefix = "iris_ac_"
private let clientPrefix = "iris_c_"

func authorizationMetadata(_ origin: String) -> [String: Any] {
    ["issuer": origin,
     "authorization_endpoint": origin + "/authorize",
     "token_endpoint": origin + tokenPath,
     "registration_endpoint": origin + registerPath,
     "response_types_supported": ["code"],
     "grant_types_supported": ["authorization_code", "refresh_token"],
     "code_challenge_methods_supported": ["S256"],
     "token_endpoint_auth_methods_supported": ["none"],
     "authorization_response_iss_parameter_supported": true]
}

/// `bytes` random bytes in base64url without padding: 16 give 22 characters, 32 give 43.
/// The system's generator, which on Apple platforms is the kernel's cryptographic one.
func randomText(bytes: Int) -> String {
    base64URL(Data((0..<bytes).map { _ in UInt8.random(in: .min ... .max) }))
}

func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

func isBase64URL(_ text: Substring) -> Bool {
    text.utf8.allSatisfy { (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D || $0 == 0x5F }
}

/// What an access token Iris issues looks like: the prefix and 43 characters. Anything else is refused without
/// reading the token store.
func hasAccessTokenShape(_ token: String) -> Bool {
    token.utf8.count == accessTokenPrefix.utf8.count + 43 && token.hasPrefix(accessTokenPrefix)
        && isBase64URL(token.dropFirst(accessTokenPrefix.count))
}

/// A refresh token: the prefix, the grant's id (22 characters) and a secret of 43.
func refreshToken(grant id: String) -> String { refreshTokenPrefix + id + randomText(bytes: 32) }

/// The grant id a refresh token names, when it has the shape of one.
func refreshTokenGrant(_ token: String) -> String? {
    guard token.utf8.count == refreshTokenPrefix.utf8.count + 22 + 43, token.hasPrefix(refreshTokenPrefix),
          isBase64URL(token.dropFirst(refreshTokenPrefix.count)) else { return nil }
    return String(token.dropFirst(refreshTokenPrefix.count).prefix(22))
}

/// What RFC 7636 makes of a verifier with S256.
func codeChallenge(_ verifier: String) -> String { base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) }

/// The resource a client names, when it is this server's: the scheme and host in any case, as MCP asks servers to
/// take them, the path exactly.
func isResource(_ given: String, of origin: String) -> Bool {
    let expected = protectedResource(origin)
    return given == expected || (given.lowercased() == expected && given.hasSuffix("/mcp"))
}

/// Byte for byte: Swift's == takes canonically equivalent strings as equal.
func sameBytes(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

/// Whether `given` is the registered redirect URI: the same bytes, or for http to the loopback interface the same
/// but for the port, which OAuth 2.1 8.4.2 says a native client may pick at the time of the request.
func redirectMatches(_ given: String, registered: String) -> Bool {
    if sameBytes(given, registered) { return true }
    guard let a = loopbackWithoutPort(given), let b = loopbackWithoutPort(registered) else { return false }
    return sameBytes(a, b)
}

/// An http loopback URI with its port, if any, taken out; nil for any other.
private func loopbackWithoutPort(_ uri: String) -> String? {
    for host in ["localhost", "127.0.0.1", "[::1]"] {
        let prefix = "http://" + host
        guard uri.hasPrefix(prefix) else { continue }
        var rest = uri.utf8.dropFirst(prefix.utf8.count)
        if rest.first == 0x3A {
            let digits = rest.dropFirst().prefix(while: { (0x30...0x39).contains($0) })
            guard !digits.isEmpty else { return nil }
            rest = rest.dropFirst(1 + digits.count)
        }
        guard rest.first.map({ $0 == 0x2F || $0 == 0x3F }) ?? true else { return nil }
        return prefix + String(decoding: rest, as: UTF8.self)
    }
    return nil
}

/// A redirect URI a client may register: https, or http to the loopback interface (MCP: "MUST be either localhost
/// or use HTTPS"), with a plain host (`isPlainHost`), no user, no fragment, no backslash (which a browser reads as a
/// slash), printable ASCII only, at most `maxRedirectURILength` bytes. Compared later byte for byte.
func isRedirectURI(_ uri: String) -> Bool {
    guard uri.utf8.count <= maxRedirectURILength, uri.utf8.allSatisfy({ (0x21...0x7E).contains($0) }),
          !uri.contains("#"), !uri.contains("\\"), let parts = URLComponents(string: uri),
          parts.user == nil, parts.password == nil, let host = parts.encodedHost, isPlainHost(host),
          parts.port.map({ (1...65535).contains($0) }) ?? true else { return false }
    if uri.hasPrefix("https://") { return parts.scheme == "https" }
    return uri.hasPrefix("http://") && parts.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host)
}

/// A host the owner can read as it is: lower-case ASCII letters, digits, dots and dashes (an international name only
/// as xn-- punycode), or [::1], the one bracketed form; never a percent escape, which would show one host and be another.
func isPlainHost(_ host: String) -> Bool {
    host == "[::1]" || (!host.isEmpty && host.utf8.allSatisfy {
        (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2E || $0 == 0x2D
    })
}

/// Where a sign-in returns to, as the sign-in page, the grant and the menu all show it: the host, and :port when the
/// URI has one. Nil for a URI without a plain host. The host as written (`encodedHost`): `percentEncodedHost` turns
/// xn-- punycode into escaped Unicode.
func signInHost(_ uri: String) -> String? {
    guard let parts = URLComponents(string: uri), let host = parts.encodedHost, isPlainHost(host) else { return nil }
    return host + (parts.port.map { ":\($0)" } ?? "")
}

/// A client registered with `/register`. Its id is not a secret: it travels in the browser's address bar. The name
/// a client gives itself is never kept.
struct OAuthClient: Codable, Equatable {
    var id: String
    var redirectURIs: [String]
    var registeredAt: Int
}

private struct ClientStore: Codable, Versioned {
    var version: Int
    var clients: [OAuthClient]
}

func readClientStore(_ path: String) throws -> [OAuthClient] {
    try readStateStore(path, ClientStore.self, noun: "client store", limit: clientStoreLimit)?.clients ?? []
}

/// Changes the client store under its own lock, as `updateTokenStore` does the token store. Never called holding
/// that one's lock: each file is replaced whole, so the other is read without its lock.
func updateClientStore(_ path: String, _ change: (inout [OAuthClient]) throws -> Void) throws {
    try withScopeLock(path) {
        let before = try readClientStore(path)
        var clients = before
        try change(&clients)
        guard clients != before else { return }
        try writeStateStore(path, ClientStore(version: 1, clients: clients), noun: "client store", limit: clientStoreLimit)
    }
}

/// A reply of the authorization server: JSON, never cached.
struct OAuthReply {
    var status: Int
    var body: [String: Any]
    /// Fixed words for the request log.
    var marks: [String] = []
    var challenge: String? = nil    // a 401's WWW-Authenticate
}

/// An error as RFC 6749 and 7591 give them. `description` is always Iris's own text, never the caller's.
func oauthError(_ code: String, _ description: String, status: Int = 400) -> OAuthReply {
    OAuthReply(status: status, body: ["error": code, "error_description": description])
}

private func storeFailure(_ mark: String) -> OAuthReply {
    var reply = oauthError("temporarily_unavailable", "the server could not read or save its sign-ins; try again shortly",
                           status: 503)
    reply.marks = [mark]
    return reply
}

/// An authorization code, held in memory only: a restart loses every one. Bound to what /authorize was asked.
struct AuthorizationCode {
    let client: String
    let redirectURI: String
    let challenge: String        // S256
    let resource: String
    let minted: TimeInterval     // system uptime
    let expires: TimeInterval
    /// Set at the first exchange, whatever its outcome, and cleared only when a store failed before anything was
    /// issued; the grant it made, if it made one; and whether it came again while the first was still at work.
    var spent = false
    var grant: String?
    var replayed = false
    /// An exchange of it is under way: its client is signing in, whatever the code's expiry.
    var exchanging = false
}

final class AuthorizationServer {
    let origin: String
    let tokenStore: String
    let clientStore: String
    let pairingFile: String
    private let lock = NSLock()
    private var codes: [String: AuthorizationCode] = [:]     // by the code's digest
    private var registrations: [TimeInterval] = []            // uptimes of the last minute's registrations
    private var registrationWindow: String?                   // the window they were made in, by its code's digest
    /// A sign-in's answer, by the digest of what was submitted, with its code's digest, kept `repeatSubmitMemory`
    /// seconds (system uptime).
    private var submitted: [String: (location: String, code: String, until: TimeInterval)] = [:]
    /// Windows, by their code's digest, that signed in an assistant but whose file could not be removed: never again.
    private var spentWindows: Set<String> = []
    /// For tests: runs once a right pairing code was compared, before the pairing file's lock is taken.
    var beforePairingLock: (() -> Void)?
    /// For tests only: runs once an exchange has saved its grant, before it looks for a replay.
    var afterGrantSaved: (() -> Void)?

    init(origin: String, tokenStore: String) {
        self.origin = origin
        self.tokenStore = tokenStore
        let folder = (tokenStore as NSString).deletingLastPathComponent
        clientStore = folder + "/" + clientStoreName
        pairingFile = folder + "/" + pairingFileName
    }

    /// A new code for an approved sign-in, or nil when `maxCodes` are waiting or the challenge is not an S256 one.
    /// The caller has checked the client, its redirect URI, the resource and the pairing code. Only /authorize calls this.
    func mintCode(client: String, redirectURI: String, challenge: String, resource: String,
                  uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String? {
        guard challenge.utf8.count == 43, isBase64URL(Substring(challenge)) else { return nil }
        return lock.withLock {
            // A code that issued a grant is kept `spentCodeMemory` after it was minted, so a second use revokes it.
            codes = codes.filter {
                $0.value.expires > uptime || $0.value.exchanging || ($0.value.grant != nil && $0.value.minted + spentCodeMemory > uptime)
            }
            guard codes.count < maxCodes else { return nil }
            let code = codePrefix + randomText(bytes: 32)
            codes[tokenDigest(code)] = AuthorizationCode(client: client, redirectURI: redirectURI, challenge: challenge,
                                                         resource: resource, minted: uptime,
                                                         expires: uptime + codeLifetime)
            return code
        }
    }

    enum Repeat: Equatable {
        case unused(String)    // the Location the first got; its code not yet exchanged
        case connected         // its code was exchanged for a grant
        case unfinished        // its code was spent, or is gone, without a grant
    }

    /// What a sign-in submitted just now got, for the same submit again.
    func repeatedSubmit(_ key: String, uptime: TimeInterval) -> Repeat? {
        lock.withLock {
            submitted = submitted.filter { $0.value.until > uptime }
            guard let entry = submitted[key] else { return nil }
            guard let code = codes[entry.code] else { return .unfinished }
            if code.grant != nil { return .connected }
            guard !code.spent, code.expires > uptime else { return .unfinished }
            return .unused(entry.location)
        }
    }

    func rememberSubmit(_ key: String, location: String, code: String, uptime: TimeInterval) {
        lock.withLock { submitted[key] = (location, tokenDigest(code), uptime + repeatSubmitMemory) }
    }

    func isSpentWindow(_ digest: String) -> Bool { lock.withLock { spentWindows.contains(digest) } }

    func spendWindow(_ digest: String) { _ = lock.withLock { spentWindows.insert(digest) } }

    /// The window open now, as this server sees it: nil when none is, or the one open has signed in an assistant.
    func openWindow(now: Date) throws -> PairingWindow? {
        guard let window = try readPairingWindow(pairingFile), window.isOpen(at: Int(now.timeIntervalSince1970)),
              !isSpentWindow(window.sha256) else { return nil }
        return window
    }

    /// Clients with a code that has not expired, or one being exchanged: a sign-in under way.
    private func clientsSigningIn(uptime: TimeInterval) -> Set<String> {
        lock.withLock { Set(codes.values.filter { $0.expires > uptime || $0.exchanging }.map(\.client)) }
    }

    // MARK: Registration

    /// RFC 7591, for public clients only. Of what a client says about itself, only its redirect URIs are kept; anything
    /// else it sends is ignored, as RFC 7591 asks.
    func register(_ body: Data, now: Date = Date(), uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> OAuthReply {
        // Only while the owner's pairing window is open: before the body is parsed, a store written or a slot taken.
        let window: PairingWindow
        do {
            guard let open = try openWindow(now: now) else {
                var reply = oauthError("access_denied", "registration is open only while the owner has opened a pairing "
                    + "window on the Mac (iris remote connect); open one there, then add the connector", status: 403)
                reply.marks = ["register-closed"]
                return reply
            }
            // A new window starts the minute's count again, so registrations made before it cannot crowd it.
            lock.withLock {
                if registrationWindow != open.sha256 { registrations = []; registrationWindow = open.sha256 }
            }
            window = open
        } catch {
            return storeFailure("pairing-failed")
        }
        guard let text = String(data: body, encoding: .utf8),
              let request = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            return oauthError("invalid_client_metadata", "the body must be one JSON object")
        }
        guard let uris = request["redirect_uris"] as? [String], (1...maxRedirectURIs).contains(uris.count),
              uris.allSatisfy(isRedirectURI) else {
            return oauthError("invalid_redirect_uri", "redirect_uris must list 1 to \(maxRedirectURIs) URIs, each https "
                + "or http to localhost, 127.0.0.1 or [::1], with a host of lower-case letters, digits, dots and dashes "
                + "(xn-- for an international name), no fragment, and at most \(maxRedirectURILength) characters")
        }
        // Omitted, RFC 7591's default would be client_secret_basic; a public client is registered instead and told so.
        if let method = request["token_endpoint_auth_method"], method as? String != "none" {
            return oauthError("invalid_client_metadata", "only public clients are registered: token_endpoint_auth_method none")
        }
        if let types = request["grant_types"] {
            guard let types = types as? [String], types.contains("authorization_code"),
                  types.allSatisfy(["authorization_code", "refresh_token"].contains) else {
                return oauthError("invalid_client_metadata", "grant_types must be authorization_code, and refresh_token if any other")
            }
        }
        if let types = request["response_types"] {
            guard let types = types as? [String], types == ["code"] else {
                return oauthError("invalid_client_metadata", "response_types must be [\"code\"]")
            }
        }
        // A slot is taken now and given back unless a client is added, so refusals never use up the minute.
        let allowed = lock.withLock {
            registrations = registrations.filter { $0 > uptime - 60 }
            guard registrations.count < registrationsPerMinute else { return false }
            registrations.append(uptime)
            return true
        }
        var added = false
        defer {
            if allowed && !added {
                lock.withLock { if let slot = registrations.lastIndex(of: uptime) { registrations.remove(at: slot) } }
            }
        }
        guard allowed else {
            var reply = oauthError("temporarily_unavailable", "too many registrations in the last minute; try again shortly",
                                   status: 503)
            reply.marks = ["register-limit"]
            return reply
        }
        let seconds = Int(now.timeIntervalSince1970)
        let client = OAuthClient(id: clientPrefix + randomText(bytes: 16), redirectURIs: uris, registeredAt: seconds)
        enum Outcome { case added, full, busy }
        var outcome = Outcome.added
        var tokenStoreFailed = false
        do {
            try updateClientStore(clientStore) { clients in
                // What is live is read under this lock, so a sign-in that completes meanwhile is not missed: a client
                // with a live grant, or with a code not yet expired (its sign-in under way). The token store is read
                // without its own lock, never holding both.
                let granted: [OAuthGrant]
                do { granted = try readTokenStore(tokenStore) } catch { tokenStoreFailed = true; throw error }
                let live = Set(granted.filter { $0.isKept(at: seconds) }.map(\.client)).union(clientsSigningIn(uptime: uptime))
                // A registration with no live grant lasts an hour from when it was made; when the store is full, the
                // oldest of them goes first, but never one younger than `newClientGrace`.
                clients.removeAll { !live.contains($0.id) && $0.registeredAt + unusedClientLifetime <= seconds }
                if clients.count >= maxClients {
                    let evictable = clients.indices.filter {
                        // One registered before this window opened gives way at once: a new window is the remedy
                        // for one crowded by registrations.
                        !live.contains(clients[$0].id)
                            && (clients[$0].registeredAt + newClientGrace <= seconds || clients[$0].registeredAt < window.openedAt)
                    }
                    if let oldest = evictable.min(by: { clients[$0].registeredAt < clients[$1].registeredAt }) {
                        clients.remove(at: oldest)
                    }
                }
                guard clients.count >= maxClients else { clients.append(client); return }
                outcome = clients.allSatisfy({ live.contains($0.id) }) ? .full : .busy
            }
        } catch {
            return storeFailure(tokenStoreFailed ? "token-store-failed" : "client-store-failed")
        }
        switch outcome {
        case .added: added = true
        case .full:
            return oauthError("invalid_client_metadata", "this server keeps at most \(maxClients) clients, all signed in; "
                + "its owner must remove a sign-in first")
        case .busy:
            var reply = oauthError("temporarily_unavailable", "too many clients registered recently; try again later", status: 503)
            reply.marks = ["register-limit"]
            return reply
        }
        // RFC 7591 3.2.1 asks for all registered metadata back; client_name is not registered, so not returned.
        let registered: [String: Any] = [
            "client_id": client.id, "client_id_issued_at": seconds, "redirect_uris": uris,
            "token_endpoint_auth_method": "none", "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
        ]
        return OAuthReply(status: 201, body: registered, marks: ["client-registered"])
    }

    // MARK: Token endpoint

    /// The token endpoint: `body` is the form, `authorization` the request's Authorization header, if any.
    func token(_ body: Data, authorization: [String] = [], now: Date = Date(),
               uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> OAuthReply {
        // Only public clients: one that tries to authenticate is told so, as RFC 6749 asks, in the scheme it used.
        if let header = authorization.first {
            var reply = oauthError("invalid_client", "only public clients are served: send client_id, no Authorization header",
                                   status: 401)
            reply.challenge = header.lowercased().hasPrefix("bearer ") ? #"Bearer realm="iris""# : #"Basic realm="iris""#
            return reply
        }
        guard let form = parseForm(body) else {
            return oauthError("invalid_request", "the body must be application/x-www-form-urlencoded UTF-8, each parameter once")
        }
        switch form["grant_type"] {
        case "authorization_code": return exchange(form, now: now, uptime: uptime)
        case "refresh_token": return refresh(form, now: now)
        case nil: return oauthError("invalid_request", "grant_type is missing")
        default: return oauthError("unsupported_grant_type", "grant_type must be authorization_code or refresh_token")
        }
    }

    private func exchange(_ form: [String: String], now: Date, uptime: TimeInterval) -> OAuthReply {
        guard let code = form["code"] else { return oauthError("invalid_request", "code is missing") }
        // Spent before anything about it is checked: a code is good for one request, whatever that request holds.
        let digest = tokenDigest(code)
        let found: AuthorizationCode? = lock.withLock {
            guard let entry = codes[digest] else { return nil }
            codes[digest]?.spent = true
            if !entry.spent { codes[digest]?.exchanging = true }
            return entry
        }
        defer { if found?.spent == false { lock.withLock { codes[digest]?.exchanging = false } } }
        guard let found else { return oauthError("invalid_grant", "the code is not valid") }
        if found.spent {
            // A second use: RFC 6749 asks that the grant the first one made be revoked. While the first is still at
            // work, it is told, and revokes its grant once saved.
            guard let grant = found.grant else {
                lock.withLock { codes[digest]?.replayed = true }
                return oauthError("invalid_grant", "the code is not valid")
            }
            return revoke(grant, "the code was used before; the sign-in it made is revoked")
        }
        guard found.expires > uptime, found.resource == protectedResource(origin) else {
            return oauthError("invalid_grant", "the code is not valid")
        }
        guard let client = form["client_id"], let verifier = form["code_verifier"] else {
            return oauthError("invalid_request", "client_id and code_verifier are required")
        }
        // A client of MCP 2025-03-26 sends no resource: the code's own, this server's, stands (RFC 8707 2.1 lets a
        // default be used).
        if let resource = form["resource"], !isResource(resource, of: origin) {
            return oauthError("invalid_target", "resource must be this server's MCP endpoint")
        }
        // PKCE (RFC 7636): 43 to 128 unreserved characters, whose S256 challenge is the one bound to the code.
        let unreserved = verifier.utf8.allSatisfy {
            (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || "-._~".utf8.contains($0)
        }
        // OAuth 2.1 dropped redirect_uri from this request (10.2); a client of OAuth 2.0 that sends it must send the
        // authorization request's, identical (RFC 6749 4.1.3).
        guard sameBytes(client, found.client), form["redirect_uri"].map({ sameBytes($0, found.redirectURI) }) ?? true,
              (43...128).contains(verifier.utf8.count), unreserved, sameSecret(codeChallenge(verifier), found.challenge) else {
            return oauthError("invalid_grant", "the code is not valid for this client, redirect URI and code verifier")
        }
        // Nothing is issued yet: when a store cannot be read or saved, the code is good again, so the 503's "try
        // again" can work. Never once a grant is saved, nor after a second use came.
        func failed(_ mark: String) -> OAuthReply {
            lock.withLock { if codes[digest]?.replayed == false { codes[digest]?.spent = false } }
            return storeFailure(mark)
        }
        let registered: Bool
        do {
            registered = try readClientStore(clientStore).contains { sameBytes($0.id, client) }
        } catch {
            return failed("client-store-failed")
        }
        guard registered else { return oauthError("invalid_grant", "the client is no longer registered") }
        let seconds = Int(now.timeIntervalSince1970)
        let id = randomText(bytes: 16)
        let access = accessTokenPrefix + randomText(bytes: 32)
        let refresh = refreshToken(grant: id)
        let grant = OAuthGrant(client: client, resource: found.resource, scope: grantScope, issuedAt: seconds,
                               access: .init(sha256: tokenDigest(access), expiresAt: seconds + accessTokenLifetime),
                               refresh: .init(sha256: tokenDigest(refresh), expiresAt: seconds + refreshTokenLifetime), id: id,
                               connectedAt: seconds, redirectHost: signInHost(found.redirectURI))
        var full = false
        do {
            try updateTokenStore(tokenStore) { grants in
                grants.removeAll { !$0.isKept(at: seconds) }
                guard grants.count < maxGrants else { full = true; return }
                grants.append(grant)
            }
        } catch {
            return failed("token-store-failed")
        }
        if full {
            return oauthError("invalid_grant", "this server keeps at most \(maxGrants) sign-ins; its owner must remove one first")
        }
        afterGrantSaved?()
        let replayed = lock.withLock {
            codes[digest]?.grant = id
            return codes[digest]?.replayed == true
        }
        if replayed { return revoke(id, "the code was used twice at once; the sign-in it made is revoked") }
        return issued(access, refresh, mark: "grant-issued")
    }

    private func revoke(_ grant: String, _ description: String) -> OAuthReply {
        do {
            try updateTokenStore(tokenStore) { $0.removeAll { $0.id == grant } }
        } catch {
            return storeFailure("token-store-failed")
        }
        var reply = oauthError("invalid_grant", description)
        reply.marks = ["grant-revoked"]
        return reply
    }

    private func refresh(_ form: [String: String], now: Date) -> OAuthReply {
        guard let token = form["refresh_token"], let client = form["client_id"] else {
            return oauthError("invalid_request", "refresh_token and client_id are required")
        }
        if let scope = form["scope"], !scope.split(separator: " ").allSatisfy({ $0 == grantScope }) {
            return oauthError("invalid_scope", "the only scope is mcp")
        }
        if let resource = form["resource"], !isResource(resource, of: origin) {
            return oauthError("invalid_target", "resource must be this server's MCP endpoint")
        }
        guard let id = refreshTokenGrant(token) else { return oauthError("invalid_grant", "the refresh token is not valid") }
        // Looked up without the lock first, so refresh tokens made up with no real grant behind them never take it.
        do {
            guard try readTokenStore(tokenStore).contains(where: { $0.id == id }) else {
                return oauthError("invalid_grant", "the refresh token is not valid")
            }
        } catch {
            return storeFailure("token-store-failed")
        }
        let seconds = Int(now.timeIntervalSince1970)
        let digest = tokenDigest(token)
        enum Outcome { case invalid, reused, issued(String, String) }
        var outcome = Outcome.invalid
        do {
            try updateTokenStore(tokenStore) { grants in
                guard let index = grants.firstIndex(where: { $0.id == id }) else { return }
                let grant = grants[index]
                guard let current = grant.refresh else { return }
                let isCurrent = sameSecret(digest, current.sha256)
                // OAuth 2.1 4.3.1: a rotated-out refresh token presented again ends the grant, since it means the token
                // was taken. One exception, for a client whose reply was lost and that retries: the token rotated out
                // last, within `refreshRetryWindow` seconds of that rotation, rotates once more, and the pair it had
                // issued, never seen by its client, ends. Replay is still detected: if a thief retried first, the
                // client's next refresh presents the token this just ended, and that ends the grant. Once the new
                // token has been used, the old one is no longer the last rotated out, and ends the grant as before.
                let isRetry = !isCurrent && grant.previous.map {
                    sameSecret(digest, $0.sha256) && seconds >= $0.rotatedAt && seconds - $0.rotatedAt <= refreshRetryWindow
                } == true
                guard isCurrent || isRetry else {
                    grants.remove(at: index)
                    outcome = .reused
                    return
                }
                guard sameBytes(grant.client, client), current.expiresAt > seconds, grant.issuedAt <= seconds + issuedSlack,
                      grant.resource == protectedResource(origin), grant.scope == grantScope else { return }
                let access = accessTokenPrefix + randomText(bytes: 32)
                let refresh = refreshToken(grant: id)
                // Once only: the retry clears it, so the old token presented again after that ends the grant.
                grants[index].previous = isCurrent ? .init(sha256: current.sha256, rotatedAt: seconds) : nil
                grants[index].access = .init(sha256: tokenDigest(access), expiresAt: seconds + accessTokenLifetime)
                grants[index].refresh = .init(sha256: tokenDigest(refresh), expiresAt: seconds + refreshTokenLifetime)
                grants[index].issuedAt = seconds
                outcome = .issued(access, refresh)
            }
        } catch {
            return storeFailure("token-store-failed")
        }
        switch outcome {
        case .invalid:
            return oauthError("invalid_grant", "the refresh token is not valid")
        case .reused:
            var reply = oauthError("invalid_grant", "the refresh token was used before; the sign-in is revoked")
            reply.marks = ["grant-revoked"]
            return reply
        case .issued(let access, let refresh):
            return issued(access, refresh, mark: "grant-refreshed")
        }
    }

    private func issued(_ access: String, _ refresh: String, mark: String) -> OAuthReply {
        OAuthReply(status: 200, body: ["access_token": access, "token_type": "Bearer", "expires_in": accessTokenLifetime,
                                       "refresh_token": refresh, "scope": grantScope], marks: [mark])
    }
}

/// An application/x-www-form-urlencoded body, as OAuth 2.1 sends it: nil when it is not printable ASCII, a
/// percent escape is broken, a value is not UTF-8, or a name comes twice. A name with an empty value is left out,
/// as OAuth 2.1 3.2 asks.
func parseForm(_ body: Data) -> [String: String]? {
    guard body.allSatisfy({ (0x20...0x7E).contains($0) }) else { return nil }
    var form: [String: String] = [:]
    var seen: Set<String> = []
    for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let name = formDecoded(parts[0]), !name.isEmpty, seen.insert(name).inserted,
              let value = parts.count == 2 ? formDecoded(parts[1]) : "" else { return nil }
        if !value.isEmpty { form[name] = value }
    }
    return form
}

/// Nil for a broken escape or bytes that are not UTF-8.
private func formDecoded(_ text: Substring) -> String? {
    text.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
}
