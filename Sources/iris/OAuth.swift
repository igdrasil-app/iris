import CryptoKit
import Foundation

// `iris mcp --http --public-url` as an OAuth protected resource: the metadata document, the 401's challenge, and
// the store of the access tokens it accepts besides the static token. Nothing here issues a token.

let protectedResourcePath = "/.well-known/oauth-protected-resource"
/// RFC 9728 puts the well-known string between the host and the resource's path, /mcp; the MCP specification also
/// has clients try it at the root.
let metadataPaths = [protectedResourcePath + "/mcp", protectedResourcePath]

let tokenStoreName = "http-oauth-tokens"
let maxGrants = 64
private let tokenStoreLimit = 65536

/// The owner's public origin, as the server takes it: https, a lower-case host name of at least two labels, an
/// optional port other than 443, and nothing else, so it can go into a header's quoted value as it is.
/// The origin is only ever this, never one read from a request.
func publicOrigin(_ text: String) throws -> String {
    let problem = "--public-url must be an https origin, like https://mac.example.ts.net: lower case, no path, no trailing slash"
    guard text.hasPrefix("https://") else { throw IrisError(problem) }
    let authority = text.dropFirst("https://".count)
    let parts = authority.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count <= 2, let host = parts.first, isHostName(host) else { throw IrisError(problem) }
    if parts.count == 2 {
        let port = parts[1]
        guard (1...5).contains(port.count), port.utf8.allSatisfy({ (0x30...0x39).contains($0) }), port.first != "0",
              let number = Int(port), (1...65535).contains(number) else { throw IrisError(problem) }
        guard number != 443 else { throw IrisError("--public-url: leave out :443, as clients do") }
    }
    return text
}

private func isHostName(_ host: Substring) -> Bool {
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    return host.utf8.count <= 253 && labels.count >= 2 && labels.allSatisfy { label in
        (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
            && label.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }
    }
}

/// The resource a token must be issued for: the MCP endpoint at the public origin.
func protectedResource(_ origin: String) -> String { origin + "/mcp" }

/// The RFC 9728 document, the same at both well-known paths. No scopes_supported: none is defined yet, and a client
/// would ask for what it lists.
func resourceMetadata(_ origin: String) -> [String: Any] {
    ["resource": protectedResource(origin), "authorization_servers": [origin], "bearer_methods_supported": ["header"],
     "resource_name": "Iris"]
}

/// The WWW-Authenticate value of a 401 with OAuth on. `presented`: the request carried a bearer token, which failed.
func oauthChallenge(_ origin: String, presented: Bool) -> String {
    #"Bearer resource_metadata="\#(origin + metadataPaths[0])""# + (presented ? #", error="invalid_token""# : "")
}

/// One sign-in: its access token and, once tokens are issued, its refresh token, kept as SHA-256 digests only.
/// Revoking it removes the row.
struct OAuthGrant: Codable, Equatable {
    struct Token: Codable, Equatable {
        var sha256: String         // lower-case hex of the token's UTF-8 bytes
        var expiresAt: Int         // seconds since 1970
    }
    var client: String
    var resource: String
    var scope: String
    var issuedAt: Int
    var access: Token
    var refresh: Token?
}

private struct TokenStore: Codable {
    var version: Int
    var grants: [OAuthGrant]
}

func tokenDigest(_ token: String) -> String {
    SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
}

/// The grants in the store at `path`; none when there is no file. Read whole each time it is asked, so a grant
/// removed by another process is refused from the next request on. A file that is not this user's alone, a link,
/// too long, or not version 1 is an error, and the caller accepts no OAuth token.
func readTokenStore(_ path: String) throws -> [OAuthGrant] {
    var info = stat()
    if lstat(path, &info) != 0 && errno == ENOENT { return [] }
    let data = try readPrivateFile(path, noun: "token store", recipe: "remove it", limit: tokenStoreLimit, followLinks: false)
    guard let store = try? JSONDecoder().decode(TokenStore.self, from: data), store.version == 1 else {
        throw IrisError("\(path) is not a token store Iris can read")
    }
    return store.grants
}

/// Changes the store under its own lock (`<path>.lock`, the scope file's kind of lock: the folder's lock is the
/// server's for its life) and replaces it whole, owner-only, so a reader sees the old store or the new.
func updateTokenStore(_ path: String, _ change: (inout [OAuthGrant]) throws -> Void) throws {
    try withScopeLock(path) {
        var grants = try readTokenStore(path)
        try change(&grants)
        guard grants.count <= maxGrants else { throw IrisError("at most \(maxGrants) sign-ins are kept; revoke one first") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(TokenStore(version: 1, grants: grants))
        guard data.count <= tokenStoreLimit else { throw IrisError("the token store would be too long to read") }
        try replacePrivateFile(path, data, followLinks: false)
    }
}

/// Whether `token` is the access token of a grant for `resource` that has not expired. Every grant is compared,
/// each digest in full, so the time taken says nothing about which one is near.
func acceptsAccessToken(_ token: String, grants: [OAuthGrant], resource: String, now: Date = Date()) -> Bool {
    let given = Array(tokenDigest(token).utf8)
    let seconds = Int(now.timeIntervalSince1970)
    var accepted = false
    for grant in grants {
        let stored = Array(grant.access.sha256.utf8)
        var difference: UInt8 = stored.count == given.count ? 0 : 1
        for index in given.indices where index < stored.count { difference |= given[index] ^ stored[index] }
        if difference == 0 && grant.resource == resource && grant.access.expiresAt > seconds { accepted = true }
    }
    return accepted
}
