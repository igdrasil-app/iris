import CryptoKit
import Foundation

// `iris mcp --http --public-url` as its own OAuth authorization server: the RFC 8414 metadata, client registration
// (RFC 7591), and the token endpoint, for public clients with PKCE. Authorization codes are made only by
// `mintCode`, which /authorize will call once the owner approves a sign-in; nothing else makes one.

/// RFC 8414 for an issuer with no path: the origin itself, which is also where clients of MCP 2025-03-26 look.
let authorizationMetadataPath = "/.well-known/oauth-authorization-server"
let registerPath = "/register"
let tokenPath = "/token"
let maxOAuthBody = 4096

let accessTokenLifetime = 3600
/// From the last refresh: a client that has not refreshed for this long signs in again.
let refreshTokenLifetime = 30 * 86400
let codeLifetime: TimeInterval = 60
/// A registration with no sign-in that can still be used is removed this long after it was made.
let unusedClientLifetime = 3600
let maxClients = 32
let maxCodes = 32
let maxRedirectURIs = 4
let maxRedirectURILength = 512

let clientStoreName = "http-oauth-clients"
/// Room for `maxClients` with the longest redirect URIs and labels, so the count, not the size, is what fills it.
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
     "token_endpoint_auth_methods_supported": ["none"]]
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

private func isBase64URL(_ text: Substring) -> Bool {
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

/// A redirect URI a client may register: https, or http to the loopback interface (MCP: "MUST be either localhost
/// or use HTTPS"), with a host, no user, no fragment, no backslash (which a browser reads as a slash), printable ASCII
/// only, at most `maxRedirectURILength` bytes. Compared later byte for byte.
func isRedirectURI(_ uri: String) -> Bool {
    guard uri.utf8.count <= maxRedirectURILength, uri.utf8.allSatisfy({ (0x21...0x7E).contains($0) }),
          !uri.contains("#"), !uri.contains("\\"), let parts = URLComponents(string: uri),
          parts.user == nil, parts.password == nil, let host = parts.host, !host.isEmpty,
          parts.port.map({ (1...65535).contains($0) }) ?? true else { return false }
    if uri.hasPrefix("https://") { return parts.scheme == "https" }
    return uri.hasPrefix("http://") && parts.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host)
}

/// A client registered with `/register`. Its id is not a secret: it travels in the browser's address bar.
/// `label` is the name it gave, sanitised: what it says about itself, never shown as anything more.
struct OAuthClient: Codable, Equatable {
    var id: String
    var redirectURIs: [String]
    var label: String?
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
    let expires: TimeInterval    // system uptime
    /// Set at the first exchange, whatever its outcome; the grant it made, if it made one.
    var spent = false
    var grant: String?
}

final class AuthorizationServer {
    let origin: String
    let tokenStore: String
    let clientStore: String
    private let lock = NSLock()
    private var codes: [String: AuthorizationCode] = [:]     // by the code's digest

    init(origin: String, tokenStore: String) {
        self.origin = origin
        self.tokenStore = tokenStore
        clientStore = (tokenStore as NSString).deletingLastPathComponent + "/" + clientStoreName
    }

    /// A new code for an approved sign-in, or nil when `maxCodes` are waiting or the challenge is not an S256 one.
    /// The caller has checked the client, its redirect URI and the resource. Only /authorize calls this.
    func mintCode(client: String, redirectURI: String, challenge: String, resource: String,
                  uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String? {
        guard challenge.utf8.count == 43, isBase64URL(Substring(challenge)) else { return nil }
        return lock.withLock {
            // A spent code is kept until it would have expired, so a second use is known and its grant revoked.
            codes = codes.filter { $0.value.expires > uptime }
            guard codes.count < maxCodes else { return nil }
            let code = codePrefix + randomText(bytes: 32)
            codes[tokenDigest(code)] = AuthorizationCode(client: client, redirectURI: redirectURI, challenge: challenge,
                                                         resource: resource, expires: uptime + codeLifetime)
            return code
        }
    }

    // MARK: Registration

    /// RFC 7591, for public clients only. Of what a client says about itself, only its redirect URIs and a sanitised
    /// name are kept; anything else it sends is ignored, as RFC 7591 asks.
    func register(_ body: Data, now: Date = Date()) -> OAuthReply {
        guard let text = String(data: body, encoding: .utf8),
              let request = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            return oauthError("invalid_client_metadata", "the body must be one JSON object")
        }
        guard let uris = request["redirect_uris"] as? [String], (1...maxRedirectURIs).contains(uris.count),
              uris.allSatisfy(isRedirectURI) else {
            return oauthError("invalid_redirect_uri", "redirect_uris must list 1 to \(maxRedirectURIs) URIs, each https "
                + "or http to localhost, 127.0.0.1 or [::1], with no fragment and at most \(maxRedirectURILength) characters")
        }
        // Omitted, RFC 7591's default would be client_secret_basic; a public client is registered instead and told so.
        if let method = request["token_endpoint_auth_method"], method as? String != "none" {
            return oauthError("invalid_client_metadata", "only public clients are registered: token_endpoint_auth_method none")
        }
        if let types = request["grant_types"] {
            guard let types = types as? [String], types.allSatisfy(["authorization_code", "refresh_token"].contains) else {
                return oauthError("invalid_client_metadata", "grant_types may be authorization_code and refresh_token only")
            }
        }
        if let types = request["response_types"] {
            guard let types = types as? [String], types.allSatisfy({ $0 == "code" }) else {
                return oauthError("invalid_client_metadata", "response_types may be code only")
            }
        }
        let seconds = Int(now.timeIntervalSince1970)
        let client = OAuthClient(id: clientPrefix + randomText(bytes: 16), redirectURIs: uris,
                                 label: activityLabel(request["client_name"]), registeredAt: seconds)
        // Read without its lock, never holding both.
        let live: Set<String>
        do {
            live = Set(try readTokenStore(tokenStore).filter { $0.isLive(at: seconds) }.map(\.client))
        } catch {
            return storeFailure("token-store-failed")
        }
        var full = false
        do {
            try updateClientStore(clientStore) { clients in
                // A registration with no live grant lasts an hour from when it was made; when the store is full, the
                // oldest of them goes first, so registrations nobody signs in with never keep the owner's out.
                clients.removeAll { !live.contains($0.id) && $0.registeredAt + unusedClientLifetime <= seconds }
                if clients.count >= maxClients, let oldest = clients.indices.filter({ !live.contains(clients[$0].id) })
                    .min(by: { clients[$0].registeredAt < clients[$1].registeredAt }) {
                    clients.remove(at: oldest)
                }
                guard clients.count < maxClients else { full = true; return }
                clients.append(client)
            }
        } catch {
            return storeFailure("client-store-failed")
        }
        if full {
            return oauthError("invalid_client_metadata", "this server keeps at most \(maxClients) clients, all signed in; "
                + "its owner must remove a sign-in first")
        }
        var registered: [String: Any] = [
            "client_id": client.id, "client_id_issued_at": seconds, "redirect_uris": uris,
            "token_endpoint_auth_method": "none", "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
        ]
        if let label = client.label { registered["client_name"] = label }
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
            reply.challenge = header.lowercased().hasPrefix("bearer ") ? "Bearer" : "Basic"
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
            return entry
        }
        guard let found else { return oauthError("invalid_grant", "the code is not valid") }
        if found.spent {
            // A second use: RFC 6749 asks that the grant the first one made be revoked.
            guard let grant = found.grant else { return oauthError("invalid_grant", "the code is not valid") }
            do {
                try updateTokenStore(tokenStore) { $0.removeAll { $0.id == grant } }
            } catch {
                return storeFailure("token-store-failed")
            }
            var reply = oauthError("invalid_grant", "the code was used before; the sign-in it made is revoked")
            reply.marks = ["grant-revoked"]
            return reply
        }
        guard found.expires > uptime, found.resource == protectedResource(origin) else {
            return oauthError("invalid_grant", "the code is not valid")
        }
        guard let client = form["client_id"], let redirectURI = form["redirect_uri"], let verifier = form["code_verifier"] else {
            return oauthError("invalid_request", "client_id, redirect_uri and code_verifier are required")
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
        guard client == found.client, redirectURI == found.redirectURI, (43...128).contains(verifier.utf8.count), unreserved,
              sameSecret(codeChallenge(verifier), found.challenge) else {
            return oauthError("invalid_grant", "the code is not valid for this client, redirect URI and code verifier")
        }
        let seconds = Int(now.timeIntervalSince1970)
        let id = randomText(bytes: 16)
        let access = accessTokenPrefix + randomText(bytes: 32)
        let refresh = refreshToken(grant: id)
        let grant = OAuthGrant(client: client, resource: found.resource, scope: grantScope, issuedAt: seconds,
                               access: .init(sha256: tokenDigest(access), expiresAt: seconds + accessTokenLifetime),
                               refresh: .init(sha256: tokenDigest(refresh), expiresAt: seconds + refreshTokenLifetime), id: id)
        var full = false
        do {
            try updateTokenStore(tokenStore) { grants in
                grants.removeAll { !$0.isLive(at: seconds) }
                guard grants.count < maxGrants else { full = true; return }
                grants.append(grant)
            }
        } catch {
            return storeFailure("token-store-failed")
        }
        if full {
            return oauthError("invalid_grant", "this server keeps at most \(maxGrants) sign-ins; its owner must remove one first")
        }
        lock.withLock { codes[digest]?.grant = id }
        return issued(access, refresh, mark: "grant-issued")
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
        let seconds = Int(now.timeIntervalSince1970)
        enum Outcome { case invalid, reused, issued(String, String) }
        var outcome = Outcome.invalid
        do {
            try updateTokenStore(tokenStore) { grants in
                guard let index = grants.firstIndex(where: { $0.id == id }) else { return }
                let grant = grants[index]
                guard let current = grant.refresh, sameSecret(tokenDigest(token), current.sha256) else {
                    // It names this grant but is not its refresh token: one rotated out, presented again (OAuth 2.1
                    // 4.3.1). Whoever sent it, the grant ends.
                    grants.remove(at: index)
                    outcome = .reused
                    return
                }
                guard grant.client == client, current.expiresAt > seconds, grant.issuedAt <= seconds + issuedSlack,
                      grant.resource == protectedResource(origin), grant.scope == grantScope else { return }
                let access = accessTokenPrefix + randomText(bytes: 32)
                let refresh = refreshToken(grant: id)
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
