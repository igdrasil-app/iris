import CryptoKit
import Foundation

// What `iris mcp --http` decides from a request's head alone, before it reads the body. Functions of
// bytes and strings with no socket, so the rules can be tested without a server.

let maxHeadLine = 8192
let maxHeaders = 64
let maxBody = 1024 * 1024

/// Browser origins allowed to call. Empty: a request that carries any Origin is refused.
let allowedOrigins: [String] = []

/// The request line and headers of one HTTP/1.x request.
struct RequestHead {
    let method: String
    let target: String
    /// In the order sent, names lowercased. A repeated header stays repeated, so it can be refused.
    let headers: [(name: String, value: String)]

    func values(_ name: String) -> [String] {
        headers.filter { $0.name == name }.map(\.value)
    }
}

/// The head without its closing blank line, read in the narrowest grammar: printable ASCII and tabs,
/// CRLF line ends, a request line of an upper-case method, a target starting with / and HTTP/1.0 or
/// HTTP/1.1, then at most `maxHeaders` lines of `name: value`. Anything else is nil, answered 400.
/// The system's parser, CFHTTPMessage, is not used: it takes bare LF, NUL and folded lines, and drops
/// a header line without a colon without saying so.
func parseHead(_ bytes: [UInt8]) -> RequestHead? {
    guard bytes.allSatisfy({ $0 == 0x09 || $0 == 0x0D || $0 == 0x0A || (0x20...0x7E).contains($0) }) else { return nil }
    let lines = String(decoding: bytes, as: UTF8.self).components(separatedBy: "\r\n")
    guard lines.count <= maxHeaders + 1,
          lines.allSatisfy({ $0.utf8.count <= maxHeadLine && !$0.utf8.contains(0x0D) && !$0.utf8.contains(0x0A) }),
          let requestLine = lines.first else { return nil }

    let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 3,
          (1...16).contains(parts[0].utf8.count), parts[0].utf8.allSatisfy({ (0x41...0x5A).contains($0) }),
          parts[1].hasPrefix("/"), parts[1].utf8.allSatisfy({ (0x21...0x7E).contains($0) }),
          parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else { return nil }

    var headers: [(name: String, value: String)] = []
    for line in lines.dropFirst() {
        // A line that starts with a space or tab continues the one before it (obs-fold): refused.
        guard let colon = line.firstIndex(of: ":"), let first = line.utf8.first, first != 0x20, first != 0x09 else { return nil }
        let name = line[..<colon]
        guard !name.isEmpty, name.utf8.allSatisfy(isTokenCharacter) else { return nil }
        let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        headers.append((name.lowercased(), value))
    }
    return RequestHead(method: parts[0], target: parts[1], headers: headers)
}

private func isTokenCharacter(_ byte: UInt8) -> Bool {
    (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
        || "!#$%&'*+-.^_`|~".utf8.contains(byte)
}

enum Gate: Equatable {
    case refuse(status: Int)
    case accept(bodyLength: Int)
    case metadata              // the protected-resource metadata document, OAuth on
    case authorizationMetadata // the authorization server's, OAuth on
    case oauth(OAuthEndpoint, bodyLength: Int)
    case invalidToken          // 401 once the token store, or the token's shape, said no: the one 401 that says error="invalid_token"
}

/// The authorization server's endpoints that take a body, OAuth on.
enum OAuthEndpoint: Equatable {
    case register
    case token
    case authorize

    var contentType: String { self == .register ? "application/json" : "application/x-www-form-urlencoded" }
}

/// Every parsed request passes this before its body is read, in this order: the token, Origin, path,
/// method, Accept, Expect, and the body's framing. Without the right token the answer is 401 whatever else is
/// wrong. The honest exceptions: a head `parseHead` refuses is answered 400 before its token is seen, and with
/// OAuth on (`accessToken` given: whether a bearer token, not the static one, is a valid access token; it throws
/// when the token store cannot be read, answered 503) the two metadata paths are answered without one, to a GET
/// with no Origin and no body only, and /register and /token are, to a POST with no Origin and a small body only;
/// with `origin` given too, /authorize is, to a GET with no Origin and no body, or a POST of a small form whose Origin
/// is `origin` exactly.
func gate(_ head: RequestHead, token: String, accessToken: ((String) throws -> Bool)? = nil, origin: String? = nil) -> Gate {
    let path = head.target.prefix(while: { $0 != "?" })
    if accessToken != nil && (path == metadataPath || path == authorizationMetadataPath) {
        guard head.values("origin").isEmpty else { return .refuse(status: 403) }
        guard head.method == "GET" else { return .refuse(status: 405) }
        if let refusal = acceptAndExpect(head) { return refusal }
        let lengths = head.values("content-length")
        guard head.values("transfer-encoding").isEmpty, lengths.allSatisfy({ $0 == "0" }), lengths.count <= 1 else {
            return .refuse(status: 400)
        }
        return path == metadataPath ? .metadata : .authorizationMetadata
    }
    if accessToken != nil, let origin, path == authorizePath {
        // The one path for browsers. GET is the navigation the client starts, which sends no Origin (Fetch sends one
        // only on other methods, or for CORS, which this endpoint must not support). POST is the page's own form, and
        // must come from the public origin itself: no Origin, null or another is a request this page did not send.
        let origins = head.values("origin")
        switch head.method {
        case "GET":
            guard origins.isEmpty else { return .refuse(status: 403) }
            guard head.values("expect").isEmpty else { return .refuse(status: 417) }
            let lengths = head.values("content-length")
            guard head.values("transfer-encoding").isEmpty, lengths.allSatisfy({ $0 == "0" }), lengths.count <= 1 else {
                return .refuse(status: 400)
            }
            return .oauth(.authorize, bodyLength: 0)
        case "POST":
            guard origins.count == 1, sameBytes(origins[0], origin) else { return .refuse(status: 403) }
            guard head.values("expect").isEmpty else { return .refuse(status: 417) }
            let types = head.values("content-type")
            guard types.count == 1, types[0].split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces).lowercased() == OAuthEndpoint.authorize.contentType else {
                return .refuse(status: 415)
            }
            let framed = framing(head, limit: maxOAuthBody)
            guard case .accept(let length) = framed else { return framed }
            return .oauth(.authorize, bodyLength: length)
        default:
            return .refuse(status: 405)
        }
    }
    if accessToken != nil, let endpoint = [registerPath: OAuthEndpoint.register, tokenPath: .token][String(path)] {
        // Called server to server, never from a page: a browser's request is refused.
        guard head.values("origin").isEmpty else { return .refuse(status: 403) }
        guard head.method == "POST" else { return .refuse(status: 405) }
        if let refusal = acceptAndExpect(head) { return refusal }
        let types = head.values("content-type")
        guard types.count == 1, types[0].split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespaces).lowercased() == endpoint.contentType else { return .refuse(status: 415) }
        let framed = framing(head, limit: maxOAuthBody)
        guard case .accept(let length) = framed else { return framed }
        return .oauth(endpoint, bodyLength: length)
    }
    guard let given = bearerToken(head) else { return .refuse(status: 401) }
    if !sameSecret(given, token) {
        // The store is read only for a POST the checks below would let through, so neither junk nor a browser ever
        // causes a read. Another method on /mcp (a client opening its event stream with GET, or ending with DELETE)
        // gets the 405 the token gets, so a client keeps a token that may be good; the rest 401, as before.
        guard let accessToken, head.values("origin").allSatisfy(allowedOrigins.contains), path == "/mcp" else {
            return .refuse(status: 401)
        }
        guard head.method == "POST" else { return .refuse(status: 405) }
        // Not the shape of an access token Iris issues: invalid without a read.
        guard hasAccessTokenShape(given) else { return .invalidToken }
        do {
            guard try accessToken(given) else { return .invalidToken }
        } catch {
            return .refuse(status: 503)
        }
    }
    guard head.values("origin").allSatisfy(allowedOrigins.contains) else { return .refuse(status: 403) }
    guard path == "/mcp" else { return .refuse(status: 404) }
    guard head.method == "POST" else { return .refuse(status: 405) }
    if let refusal = acceptAndExpect(head) { return refusal }
    return framing(head, limit: maxBody)
}

/// One Content-Length of ASCII digits and no Transfer-Encoding: a body framed two ways is refused (400), and one
/// longer than `limit` is 413.
private func framing(_ head: RequestHead, limit: Int) -> Gate {
    let lengths = head.values("content-length")
    guard lengths.count == 1, head.values("transfer-encoding").isEmpty,
          let digits = lengths.first, !digits.isEmpty, digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else {
        return .refuse(status: 400)
    }
    // Judged by its digits before it is converted, so an enormous number never is.
    let significant = digits.drop(while: { $0 == "0" })
    guard significant.count <= String(limit).count, let length = Int(significant.isEmpty ? "0" : String(significant)),
          length <= limit else { return .refuse(status: 413) }
    return .accept(bodyLength: length)
}

private func acceptAndExpect(_ head: RequestHead) -> Gate? {
    let accept = head.values("accept")
    if !accept.isEmpty && !["application/json", "application/*", "*/*"].contains(where: accept.joined(separator: ",").contains) {
        return .refuse(status: 406)
    }
    // A client that sent Expect waits for 100 Continue before its body, and none is ever sent.
    guard head.values("expect").isEmpty else { return .refuse(status: 417) }
    return nil
}

/// The credential of the one Authorization header, when its scheme is Bearer.
func bearerToken(_ head: RequestHead) -> String? {
    let values = head.values("authorization")
    guard values.count == 1 else { return nil }
    let parts = values[0].split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
    return String(parts[1])
}

/// Compared as SHA-256 digests, every byte without stopping early, so the time taken says nothing about the token.
func sameSecret(_ given: String, _ token: String) -> Bool {
    let a = Array(SHA256.hash(data: Data(given.utf8)))
    let b = Array(SHA256.hash(data: Data(token.utf8)))
    var difference: UInt8 = 0
    for index in a.indices { difference |= a[index] ^ b[index] }
    return difference == 0
}
