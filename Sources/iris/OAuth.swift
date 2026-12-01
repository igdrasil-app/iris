import CryptoKit
import Foundation

// `iris mcp --http --public-url` as an OAuth protected resource: the metadata document, the 401's challenge, and
// the store of the access tokens it accepts besides the static token. They are issued in OAuthServer.swift.

/// RFC 9728 puts the well-known string between the host and the resource's path, /mcp. Only there: a document at
/// the root would have to name the origin as its resource (RFC 9728 3.3), and tokens are for /mcp alone.
let metadataPath = "/.well-known/oauth-protected-resource/mcp"
/// The one scope a grant may hold now.
let grantScope = "mcp"
let issuedSlack = 300

let tokenStoreName = "http-oauth-tokens"
let maxGrants = 64
private let tokenStoreLimit = 131072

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

/// The RFC 9728 document. No scopes_supported, here or in the authorization server's metadata: a client that is
/// told none asks for none, and every grant gets the one scope there is, mcp. No resource_name, which would only
/// tell anyone what answers here.
func resourceMetadata(_ origin: String) -> [String: Any] {
    ["resource": protectedResource(origin), "authorization_servers": [origin], "bearer_methods_supported": ["header"]]
}

/// The WWW-Authenticate value of a 401 with OAuth on. `presented`: the token store was asked, and said no.
func oauthChallenge(_ origin: String, presented: Bool) -> String {
    #"Bearer resource_metadata="\#(origin + metadataPath)""# + (presented ? #", error="invalid_token""# : "")
}

/// One sign-in: its access token and refresh token, kept as SHA-256 digests only. Revoking it removes the row.
/// `id` names the grant inside its refresh tokens (`refreshToken`), so a refresh token that names it but is no
/// longer its current one is known to be a rotated one presented again. Version 1 of the store, with `id` optional:
/// a grant written before refresh tokens were issued has none and cannot be refreshed.
struct OAuthGrant: Codable, Equatable {
    struct Token: Codable, Equatable {
        var sha256: String         // lower-case hex of the token's UTF-8 bytes
        var expiresAt: Int         // seconds since 1970
    }
    var client: String
    var resource: String
    var scope: String
    var issuedAt: Int              // when its tokens were last issued
    var access: Token
    var refresh: Token?
    var id: String? = nil
    /// The refresh token rotated out last, and when: presented again soon after, it is a retry, not a replay.
    var previous: Retired? = nil
    /// When its code was exchanged, and the host of the redirect URI its sign-in returned to, which a refresh keeps;
    /// none in a grant written before the menu showed them.
    var connectedAt: Int? = nil
    var redirectHost: String? = nil

    struct Retired: Codable, Equatable {
        var sha256: String
        var rotatedAt: Int
    }

    /// What makes it the same grant across a change: its access digest changes at each refresh.
    var key: String { id ?? access.sha256 }

    /// Whether it can still be used, its access token or its refresh token.
    func isLive(at seconds: Int) -> Bool { max(access.expiresAt, refresh?.expiresAt ?? 0) > seconds }

    /// Whether it stays in the store: until a day after it could last be used.
    func isKept(at seconds: Int) -> Bool { isLive(at: seconds - pruneAfter) }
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
/// one with a second name (a hard link to an old store would bring back revoked grants), too long, or not version 1
/// is an error, and the caller accepts no OAuth token.
func readTokenStore(_ path: String) throws -> [OAuthGrant] {
    try readStateStore(path, TokenStore.self, noun: "token store", limit: tokenStoreLimit)?.grants ?? []
}

/// Changes the store under its own lock (`<path>.lock`, the scope file's kind of lock: the folder's lock is the
/// server's for its life) and replaces it whole, owner-only, so a reader sees the old store or the new. A change that
/// changes nothing writes nothing.
func updateTokenStore(_ path: String, _ change: (inout [OAuthGrant]) throws -> Void) throws {
    try withScopeLock(path) {
        let before = try readTokenStore(path)
        var grants = before
        try change(&grants)
        guard grants != before else { return }
        // A change that adds no grant, a revocation above all, is never refused for the count.
        let keys = Set(before.map(\.key))
        guard grants.count <= maxGrants || grants.allSatisfy({ keys.contains($0.key) }) else {
            throw IrisError("at most \(maxGrants) sign-ins are kept; revoke one first")
        }
        try writeStateStore(path, TokenStore(version: 1, grants: grants), noun: "token store", limit: tokenStoreLimit)
    }
}

/// A store file in the state folder, decoded; nil when there is none. Refused as `readTokenStore` says.
func readStateStore<Store: Decodable & Versioned>(_ path: String, _ type: Store.Type, noun: String, limit: Int) throws -> Store? {
    var info = stat()
    if lstat(path, &info) != 0 && errno == ENOENT { return nil }
    let data = try readPrivateFile(path, noun: noun, recipe: "remove it", limit: limit, followLinks: false, oneName: true)
    guard let store = try? JSONDecoder().decode(type, from: data), store.version == 1 else {
        throw IrisError("\(path) is not a \(noun) Iris can read")
    }
    return store
}

/// Replaces a store file whole, owner-only; the caller holds its lock.
func writeStateStore<Store: Encodable>(_ path: String, _ store: Store, noun: String, limit: Int) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let data = try encoder.encode(store)
    guard data.count <= limit else { throw IrisError("the \(noun) would be too long to read") }
    try replacePrivateFile(path, data, followLinks: false)
}

protocol Versioned {
    var version: Int { get }
}

extension TokenStore: Versioned {}

/// Whether `token` is the access token of a grant for `resource` and `grantScope` that has not expired. Every grant is compared,
/// each digest in full, so the time taken says nothing about which one is near. Expiry follows the wall clock, so a
/// grant issued more than `issuedSlack` seconds in the future is refused: setting the clock back never revives one.
func acceptsAccessToken(_ token: String, grants: [OAuthGrant], resource: String, now: Date = Date()) -> Bool {
    let given = Array(tokenDigest(token).utf8)
    let seconds = Int(now.timeIntervalSince1970)
    var accepted = false
    for grant in grants {
        let stored = Array(grant.access.sha256.utf8)
        var difference: UInt8 = stored.count == given.count ? 0 : 1
        for index in given.indices where index < stored.count { difference |= given[index] ^ stored[index] }
        if difference == 0 && grant.resource == resource && grant.scope == grantScope && grant.access.expiresAt > seconds
            && grant.issuedAt <= seconds + issuedSlack {
            accepted = true
        }
    }
    return accepted
}

/// The state folder, with OAuth on whether or not any write is: created owner-only when missing, and refused unless
/// it is this user's, writable by no one else and without an access control list that lets others in, as
/// `WriteGuard` requires, since the token store in it says who may call.
func checkStateFolder(_ stateDir: String) throws {
    let directory = (stateDir as NSString).expandingTildeInPath
    do {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    } catch {
        throw IrisError("cannot use \(directory) as the state folder: \(error.localizedDescription)")
    }
    try checkExistingStateFolder(directory)
}

/// The same check without making anything: a missing folder passes, since the server makes it.
func checkExistingStateFolder(_ stateDir: String) throws {
    let directory = (stateDir as NSString).expandingTildeInPath
    var info = stat()
    if lstat(directory, &info) != 0 && errno == ENOENT { return }
    let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw IrisError("cannot open the state folder \(directory): \(String(cString: strerror(errno)))") }
    defer { close(descriptor) }
    try checkFolder(descriptor, directory, "the state folder", forbidden: 0o022, only: "writable by you only", fix: "chmod go-w")
}

/// The public URL the switch passes its server, from the app's defaults value: nil when unset or empty, an error
/// when it is not text.
func publicURLSetting(_ value: Any?) throws -> String? {
    guard let value else { return nil }
    guard let text = value as? String else {
        throw IrisError("\(RemoteAccessKey.publicURL) must be text, like https://mac.example.ts.net")
    }
    return text.isEmpty ? nil : text
}

/// What would stop the switch's server with this defaults value for the public URL, in its words; nil when none is
/// set or nothing would. Makes nothing.
func publicURLProblem(_ value: Any?, stateDir: String = defaultStateDir) -> String? {
    do {
        guard let url = try publicURLSetting(value) else { return nil }
        _ = try publicOrigin(url)
        try checkExistingStateFolder(stateDir)
    } catch {
        return "\(error)"
    }
    return nil
}
