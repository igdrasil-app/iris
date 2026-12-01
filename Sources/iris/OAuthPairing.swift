import ArgumentParser
import Foundation

// The owner's pairing window: `iris remote connect` opens it at the Mac, and while it is open, and only then, an
// assistant can register at /register and sign in at /authorize with the code it shows. One window signs in one
// assistant.

let pairingFileName = "http-oauth-pairing"
let pairingWindowSeconds = 600
/// Wrong codes are counted, but a window closes only at this many: a stranger who can reach the server must not be
/// able to close the owner's window, and 10,000 guesses of 60 bits get nowhere.
let maxPairingAttempts = 10_000
let pairingCodeLength = 12
private let pairingFileLimit = 4096

/// Crockford's base32 without I, L, O and U, which read as other characters: 12 of them are 60 bits.
private let pairingAlphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

/// The window as the pairing file holds it: the code's SHA-256 digest only, when it closes (wall time, seconds since
/// 1970), and the wrong codes entered so far.
struct PairingWindow: Codable, Equatable, Versioned {
    var version: Int
    var sha256: String
    var expiresAt: Int
    var wrongAttempts: Int

    /// Open until it expires or the last wrong code. A window that would close more than `pairingWindowSeconds` from
    /// now is closed: a clock set back never keeps one open longer than that.
    func isOpen(at seconds: Int) -> Bool {
        seconds < expiresAt && expiresAt - seconds <= pairingWindowSeconds && wrongAttempts < maxPairingAttempts
    }
}

func pairingPath(_ stateDir: String) -> String {
    (stateDir as NSString).expandingTildeInPath + "/" + pairingFileName
}

/// A new code, each character drawn uniformly from the system's cryptographic generator.
func newPairingCode() -> String {
    String((0..<pairingCodeLength).map { _ in pairingAlphabet[Int.random(in: 0..<pairingAlphabet.count)] })
}

/// As it is shown: XXXX-XXXX-XXXX.
func shownPairingCode(_ code: String) -> String {
    stride(from: 0, to: code.count, by: 4).map { String(code.dropFirst($0).prefix(4)) }.joined(separator: "-")
}

/// The code as typed, the way Crockford reads it: dashes and spaces left out, any case, I and L as 1, O as 0. Nil
/// unless `pairingCodeLength` characters of the alphabet remain.
func normalizedPairingCode(_ typed: String) -> String? {
    var code = ""
    for character in typed.uppercased() {
        switch character {
        case "-", " ": continue
        case "I", "L": code.append("1")
        case "O": code.append("0")
        default: code.append(character)
        }
    }
    guard code.count == pairingCodeLength, code.allSatisfy(pairingAlphabet.contains) else { return nil }
    return code
}

/// The window in the file at `path`; nil when there is none. Read without its lock: each change replaces the file
/// whole or removes it, so a reader sees one window or none.
func readPairingWindow(_ path: String) throws -> PairingWindow? {
    do {
        return try readStateStore(path, PairingWindow.self, noun: "pairing file", limit: pairingFileLimit)
    } catch {
        // Closed between the look and the read.
        var info = stat()
        if lstat(path, &info) != 0 && errno == ENOENT { return nil }
        throw error
    }
}

/// Opens a window of `pairingWindowSeconds`, replacing any other, and returns its code and when it closes.
func openPairingWindow(_ path: String, now: Date = Date()) throws -> (code: String, expiresAt: Int) {
    let code = newPairingCode()
    let expiresAt = Int(now.timeIntervalSince1970) + pairingWindowSeconds
    try withScopeLock(path) {
        try writeStateStore(path, PairingWindow(version: 1, sha256: tokenDigest(code), expiresAt: expiresAt, wrongAttempts: 0),
                            noun: "pairing file", limit: pairingFileLimit)
    }
    return (code, expiresAt)
}

/// Closes the window; whether one was open.
@discardableResult
func closePairingWindow(_ path: String, now: Date = Date()) throws -> Bool {
    try withScopeLock(path) {
        let open = (try? readPairingWindow(path))?.isOpen(at: Int(now.timeIntervalSince1970)) == true
        try removePairingFile(path)
        return open
    }
}

/// The caller holds the lock.
private func removePairingFile(_ path: String) throws {
    guard unlink(path) == 0 || errno == ENOENT else {
        throw IrisError("cannot remove \(path): \(String(cString: strerror(errno)))")
    }
}

enum PairingAttempt: Equatable {
    case closed               // no window open: none, expired, or closed by wrong codes
    case wrong(left: Int)     // 0 when this one closed the window
    case right                // a code was minted, and the window is closed: it signs in one assistant
    case notMinted            // the right code, but no code could be minted: the window stays open
}

/// One code entered at /authorize, under the pairing file's lock. The attempt is counted and saved before the code is
/// compared, so attempts made at once can never compare more than `maxPairingAttempts` codes. For the right code, `mint`
/// runs under the lock, and the window closes only when it made a code. `afterSave` is for tests.
func tryPairingCode(_ path: String, _ typed: String, now: Date = Date(), afterSave: () -> Void = {},
                    mint: () -> Bool = { true }) throws -> PairingAttempt {
    try withScopeLock(path) {
        guard var window = try readPairingWindow(path), window.isOpen(at: Int(now.timeIntervalSince1970)) else {
            return .closed
        }
        window.wrongAttempts += 1
        try writeStateStore(path, window, noun: "pairing file", limit: pairingFileLimit)
        afterSave()
        if let code = normalizedPairingCode(typed), sameDigest(tokenDigest(code), window.sha256) {
            guard mint() else { return .notMinted }
            try removePairingFile(path)
            return .right
        }
        if window.wrongAttempts >= maxPairingAttempts { try removePairingFile(path) }
        return .wrong(left: maxPairingAttempts - window.wrongAttempts)
    }
}

/// Two hex digests compared in full, whatever differs first.
func sameDigest(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8), y = Array(b.utf8)
    var difference: UInt8 = x.count == y.count ? 0 : 1
    for index in x.indices where index < y.count { difference |= x[index] ^ y[index] }
    return difference == 0
}

struct RemoteConnect: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "connect",
        abstract: "Open a 10-minute window in which one assistant can sign in to iris mcp --http with OAuth, and show its pairing code.",
        discussion: """
            For you at this Mac, not for agents: it is not an MCP tool, over stdio or HTTP. It works only with a server the Iris app's Remote access switch started with a public URL (defaults key remoteAccessPublicURL), whether or not that server runs now.

            Open the window, then add the connector in the assistant with <public URL>/mcp. Its browser opens <public URL>/authorize, a page that names where the sign-in returns to and asks for the code. Enter the code printed here, only if you opened this window yourself just now: a link someone else sent you can look the same. The assistant then gets the access set in Iris, nothing more.

            While the window is open, and only then, the server registers assistants (/register) and shows the sign-in page. The window closes after 10 minutes, at the first right code (one window signs in one assistant), or with --close; a wrong code does not close it (the code has 60 bits, and wrong codes are counted: only 10,000 close it). Running this again closes any open window and opens a new one with a new code. Anyone who can reach the public URL can still register while a window is open, up to the registration limits, and so crowd it; if the assistant cannot register, open a new window and try again.

            Prints one JSON object: code, the pairing code, 12 characters, as XXXX-XXXX-XXXX (dashes, spaces and case do not matter when it is entered), and closesAt, when the window closes (ISO 8601). With --close: closed, whether a window was open.

            The window is the file http-oauth-pairing in the state folder: the code's SHA-256 digest only, never the code, when the window closes, and the wrong codes so far; mode 600, replaced whole under its own lock, removed when the window closes. The server reads it at each /register and /authorize request.
            """
    )

    @Option(help: "The state folder of the server. Default: ~/Library/Application Support/Iris, as iris mcp --http.")
    var stateDir: String?

    @Flag(help: "Close the window instead of opening one.")
    var close = false

    func run() throws {
        let directory = stateDir ?? defaultStateDir
        try checkStateFolder(directory)
        let path = pairingPath(directory)
        let object: [String: Any]
        if close {
            object = ["closed": try closePairingWindow(path)]
        } else {
            let window = try openPairingWindow(path)
            object = ["code": shownPairingCode(window.code),
                      "closesAt": iso(Date(timeIntervalSince1970: TimeInterval(window.expiresAt)))]
        }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    }
}
