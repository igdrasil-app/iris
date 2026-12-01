import CryptoKit
import Foundation

// /authorize, the one page a browser sees: it shows where a sign-in returns to and asks for the pairing code the
// owner opened at the Mac (`iris remote connect`). Only the right code, entered on the page's own form, mints an
// authorization code. Every value the page shows was checked first and is escaped; it runs no script.

let authorizePath = "/authorize"
let maxStateLength = 512

/// What /authorize answers: a page, never cached, or, only with a code, a redirect to the client's redirect URI.
enum AuthorizeAnswer: Equatable {
    /// `formTarget`: the CSP source the page's form may lead to, the redirect URI's origin; nil for a page with no form.
    case page(status: Int, html: String, formTarget: String?)
    case redirect(String)
}

struct AuthorizeReply: Equatable {
    var answer: AuthorizeAnswer
    var marks: [String] = []
}

/// A request whose client, redirect URI and every other parameter passed, and while a window is open.
struct AuthorizeRequest {
    let client: String
    let redirectURI: String
    let challenge: String
    let state: String?
    /// The parameters to send back with the form, each checked: printable ASCII only.
    let fields: [(String, String)]
}

private enum AuthorizeCheck {
    case answered(AuthorizeReply)
    case valid(AuthorizeRequest)
}

/// The fixed error pages. None shows anything the request held.
enum AuthorizeProblem {
    case malformed, unknownClient, badRedirect, noWindow, badState, tooLong, unavailable, busy, request(String), refused(Int)

    var status: Int {
        switch self {
        case .noWindow: 403
        case .unavailable, .busy: 503
        case .refused(let status): status
        default: 400
        }
    }

    var text: String {
        switch self {
        case .malformed:
            "The sign-in request is not one Iris can read. Start the sign-in again from the assistant."
        case .unknownClient:
            "This assistant is not registered with Iris, or its registration has expired. Open a pairing window on your "
                + "Mac (iris remote connect), then add the connector in the assistant again."
        case .badRedirect:
            "The address this sign-in would return to is not one the assistant registered, so Iris will not send it there."
        case .noWindow:
            "No pairing window is open on the Mac, so no assistant can sign in now. If you are connecting an assistant "
                + "yourself, open one on your Mac (iris remote connect) and start the sign-in again. If you did not start "
                + "this, close this page."
        case .badState:
            "The sign-in request carries a state value Iris does not accept (at most \(maxStateLength) printable ASCII "
                + "characters). Start the sign-in again from the assistant."
        case .tooLong:
            "The sign-in request is too long for this page to send back. Start the sign-in again from the assistant."
        case .unavailable:
            "Iris could not read what it keeps for sign-ins. Try again shortly."
        case .busy:
            "Too many sign-ins are under way. The pairing window is still open: go back and try again shortly."
        case .request(let text):
            "The assistant's sign-in request is not one Iris takes: " + text + " Nothing was sent back to it."
        case .refused(405):
            "This page takes only GET and POST."
        case .refused(403):
            "This page takes a sign-in only from its own form, opened in your browser."
        case .refused:
            "The request is not one this page takes. Start the sign-in again from the assistant."
        }
    }
}

extension AuthorizationServer {
    /// /authorize: `form` is the GET's query or the POST's body, parsed (nil when it could not be); `submitted` is
    /// true for the POST of the page's form. Every answer is a page but one: the redirect with a code, after the right
    /// pairing code (OAuth 2.1 7.12.2: no redirect before the owner is known).
    func authorize(_ form: [String: String]?, submitted: Bool, now: Date = Date(),
                   uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> AuthorizeReply {
        guard let form else { return errorPage(.malformed) }
        let redirectURI: String
        switch checkClient(form) {
        case .failure(let failure): return failure.reply
        case .success(let uri): redirectURI = uri
        }
        if submitted {
            switch form["decision"] {
            case "cancel":
                return AuthorizeReply(answer: .page(status: 200, html: messagePage("Cancelled", "Cancelled. You can close this "
                    + "tab; the assistant will not be connected."), formTarget: nil), marks: ["authorize-cancelled"])
            case "approve": break
            default: return errorPage(.malformed)
            }
        }
        let request: AuthorizeRequest
        switch check(form, redirectURI: redirectURI) {
        case .answered(let reply): return reply
        case .valid(let valid): request = valid
        }
        guard submitted else {
            do {
                guard try openWindow(now: now) != nil else { return errorPage(.noWindow, mark: "pairing-closed") }
            } catch {
                return errorPage(.unavailable, mark: "pairing-failed")
            }
            // The form must come back whole: a page whose form would send more than the POST takes is not shown.
            guard formBody(request.fields).utf8.count <= maxOAuthBody else { return errorPage(.tooLong) }
            return AuthorizeReply(answer: .page(status: 200, html: consentPage(request),
                                                formTarget: formTarget(request.redirectURI)),
                                  marks: ["authorize-page"])
        }
        // A form sent twice (a double click, a reload) gets the answer the first got, while its code is unused.
        let key = form["pairing_code"].flatMap(normalizedPairingCode).map { submitKey(form, code: $0) }
        func repeated() -> AuthorizeReply? {
            guard let key, let found = repeatedSubmit(key, uptime: uptime) else { return nil }
            switch found {
            case .unused(let location): return AuthorizeReply(answer: .redirect(location), marks: ["code-repeated"])
            case .connected:
                return AuthorizeReply(answer: .page(status: 200, html: messagePage("Already connected",
                    "Already connected. You can close this tab."), formTarget: nil), marks: ["code-repeated", "code-spent"])
            case .unfinished:
                return AuthorizeReply(answer: .page(status: 200, html: messagePage("Sign-in not finished",
                    "This sign-in did not finish. Start it again from the assistant."), formTarget: nil),
                                      marks: ["code-repeated", "code-unfinished"])
            }
        }
        if let answer = repeated() { return answer }
        var location: String?
        let attempt: PairingAttempt
        do {
            attempt = try tryPairingCode(pairingFile, form["pairing_code"] ?? "", now: now, refused: isSpentWindow,
                                         spend: spendWindow, beforeLock: { beforePairingLock?() }) {
                guard let code = mintCode(client: request.client, redirectURI: request.redirectURI,
                                          challenge: request.challenge, resource: protectedResource(origin), uptime: uptime) else {
                    return false
                }
                let minted = redirectLocation(request.redirectURI, [("code", code)]
                    + (request.state.map { [("state", $0)] } ?? []) + [("iss", origin)])
                location = minted
                // Remembered under the pairing lock, so a second submit that waited for it finds it.
                if let key { rememberSubmit(key, location: minted, code: code, uptime: uptime) }
                return true
            }
        } catch {
            return errorPage(.unavailable, mark: "pairing-failed")
        }
        switch attempt {
        case .closed:
            return repeated() ?? errorPage(.noWindow, mark: "pairing-closed")
        case .wrong:
            return AuthorizeReply(answer: .page(status: 400, html: messagePage("Wrong pairing code",
                "That code is not the one shown on the Mac. Go back, check the code on your Mac, and enter it again."),
                                                formTarget: nil), marks: ["pairing-wrong"])
        case .notMinted:
            return errorPage(.busy, mark: "code-limit")
        case .right(_, let closed):
            guard let location else { return errorPage(.busy, mark: "code-limit") }
            // closed false: the file could not be removed, and the window is held closed (spent under the lock).
            return AuthorizeReply(answer: .redirect(location), marks: ["code-issued"] + (closed ? [] : ["pairing-failed"]))
        }
    }

    /// The client and its redirect URI: until both are known good, a problem is a page that names no address.
    private func checkClient(_ form: [String: String]) -> Result<String, AuthorizeFailure> {
        guard let client = form["client_id"] else { return .failure(AuthorizeFailure(errorPage(.unknownClient))) }
        let registered: OAuthClient?
        do {
            registered = try readClientStore(clientStore).first { sameBytes($0.id, client) }
        } catch {
            return .failure(AuthorizeFailure(errorPage(.unavailable, mark: "client-store-failed")))
        }
        guard let registered else { return .failure(AuthorizeFailure(errorPage(.unknownClient))) }
        // Checked as a registration is, too: the loopback match takes any digits as the port.
        guard let redirectURI = form["redirect_uri"], isRedirectURI(redirectURI),
              registered.redirectURIs.contains(where: { redirectMatches(redirectURI, registered: $0) }) else {
            return .failure(AuthorizeFailure(errorPage(.badRedirect)))
        }
        return .success(redirectURI)
    }

    /// Every parameter but the client, the redirect URI and the window. Each problem is a page, never a redirect.
    private func check(_ form: [String: String], redirectURI: String) -> AuthorizeCheck {
        let state = form["state"]
        if let state, !(state.utf8.count <= maxStateLength && state.utf8.allSatisfy({ (0x20...0x7E).contains($0) })) {
            return .answered(errorPage(.badState))
        }
        func refused(_ error: String, _ text: String) -> AuthorizeCheck { .answered(errorPage(.request(text), mark: error)) }
        guard form["response_type"] == "code" else { return refused("unsupported_response_type", "response_type must be code.") }
        guard let challenge = form["code_challenge"], form["code_challenge_method"] == "S256",
              challenge.utf8.count == 43, isBase64URL(Substring(challenge)) else {
            return refused("invalid_request", "PKCE is required: an S256 code_challenge of 43 base64url characters.")
        }
        if let resource = form["resource"], !isResource(resource, of: origin) {
            return refused("invalid_target", "resource must be this server's MCP endpoint.")
        }
        // Absent, empty (as absent), or exactly mcp.
        if let scope = form["scope"], scope != grantScope { return refused("invalid_scope", "The only scope is mcp.") }
        return .valid(AuthorizeRequest(client: form["client_id"] ?? "", redirectURI: redirectURI, challenge: challenge,
                                       state: state, fields: submittedNames.compactMap { name in form[name].map { (name, $0) } }))
    }

    /// What makes two submits the same: every field the form sends, each hashed on its own (so no two forms run
    /// together the same), and the code typed, normalised.
    private func submitKey(_ form: [String: String], code: String) -> String {
        tokenDigest((submittedNames.map { tokenDigest(form[$0].map { "1" + $0 } ?? "0") } + [tokenDigest(code)]).joined())
    }
}

/// The request's parameters the page's form sends back.
private let submittedNames = ["response_type", "client_id", "redirect_uri", "code_challenge", "code_challenge_method", "state",
                              "resource", "scope"]

/// The longest pairing code the page's field takes.
let pairingCodeFieldLength = 24

/// The most the page's form can send: its fields, the longest code its field takes, and the decision.
func formBody(_ fields: [(String, String)]) -> String {
    (fields + [("pairing_code", String(repeating: "X", count: pairingCodeFieldLength)), ("decision", "approve")])
        .map { "\($0.0)=\(percentEncoded($0.1))" }.joined(separator: "&")
}

struct AuthorizeFailure: Error {
    let reply: AuthorizeReply
    init(_ reply: AuthorizeReply) { self.reply = reply }
}

func errorPage(_ problem: AuthorizeProblem, mark: String? = nil) -> AuthorizeReply {
    AuthorizeReply(answer: .page(status: problem.status, html: messagePage("Iris could not sign in this assistant", problem.text),
                                 formTarget: nil),
                   marks: ["authorize-error"] + (mark.map { [$0] } ?? []))
}

/// The redirect URI with these parameters added to its query, each percent-encoded but for unreserved characters.
/// The URI has no fragment (`isRedirectURI`).
func redirectLocation(_ redirectURI: String, _ parameters: [(String, String)]) -> String {
    let query = parameters.map { "\($0.0)=\(percentEncoded($0.1))" }.joined(separator: "&")
    guard let mark = redirectURI.firstIndex(of: "?") else { return redirectURI + "?" + query }
    let existing = redirectURI[redirectURI.index(after: mark)...]
    return redirectURI + (existing.isEmpty || existing.hasSuffix("&") ? "" : "&") + query
}

func percentEncoded(_ value: String) -> String {
    value.utf8.map { byte in
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || (0x30...0x39).contains(byte) || "-._~".utf8.contains(byte)
            ? String(UnicodeScalar(byte)) : String(format: "%%%02X", byte)
    }.joined()
}

/// The CSP source the page's form may lead to: the redirect URI's scheme alone, https: or http: for a loopback one.
/// Browsers apply form-action to every redirect after the form is sent, so a client's callback that redirects again, or
/// one at an IP literal (which CSP host matching does not match), would be blocked by its origin; the form's own action
/// is fixed and the page runs no script.
func formTarget(_ redirectURI: String) -> String {
    redirectURI.hasPrefix("https://") ? "https:" : "http:"
}

/// Every scalar HTML reads as markup escaped, one by one, for text and quoted attributes alike, as `noteHTML` does.
func htmlEscaped(_ text: String) -> String {
    var escaped = ""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "&": escaped += "&amp;"
        case "<": escaped += "&lt;"
        case ">": escaped += "&gt;"
        case "\"": escaped += "&quot;"
        case "'": escaped += "&#39;"
        default: escaped.unicodeScalars.append(scalar)
        }
    }
    return escaped
}

private let pageStyle = "body{font:16px/1.5 -apple-system,system-ui,sans-serif;max-width:34rem;margin:2rem auto;padding:0 1rem;"
    + "color:#111;background:#fff}.host{font-size:1.6rem;font-weight:600;word-break:break-all;margin:.25rem 0}"
    + ".uri{color:#555;font-size:.85rem;word-break:break-all}.warn{border:2px solid #b45309;border-radius:.5rem;padding:.75rem}"
    + "input{font:1.5rem ui-monospace,monospace;letter-spacing:.1em;width:11ch;padding:.25rem}"
    + "button{font-size:1rem;padding:.5rem 1.25rem;margin:1rem .5rem 0 0}"
    + "@media (prefers-color-scheme:dark){body{color:#eee;background:#111}.uri{color:#aaa}}"

/// The page's one style element, allowed by its hash: no inline style else, and no script, can run.
let pageStyleSource = "'sha256-" + Data(SHA256.hash(data: Data(pageStyle.utf8))).base64EncodedString() + "'"

private func page(_ title: String, _ body: String) -> String {
    "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\">"
        + "<title>\(htmlEscaped(title))</title><style>\(pageStyle)</style></head>"
        + "<body><h1>\(htmlEscaped(title))</h1>\(body)</body></html>"
}

func messagePage(_ title: String, _ text: String) -> String {
    page(title, "<p>\(htmlEscaped(text))</p>")
}

/// The sign-in page: where the sign-in returns to, from the redirect URI that matched the registration, never a
/// name the client gave itself; the warning; and the form, which sends the request back with the code.
func consentPage(_ request: AuthorizeRequest) -> String {
    let parts = URLComponents(string: request.redirectURI)
    let host = (parts?.percentEncodedHost ?? "") + (parts?.port.map { ":\($0)" } ?? "")
    let loopback = !request.redirectURI.hasPrefix("https://")
    let hidden = request.fields.map {
        "<input type=\"hidden\" name=\"\(htmlEscaped($0.0))\" value=\"\(htmlEscaped($0.1))\">"
    }.joined()
    let body = "<p>An assistant is asking to use Iris on your Mac, with the access you set in Iris: the calendars, notes, "
        + "reminders and contacts you chose there, and nothing else.</p>"
        + "<p>If you enter the code, the sign-in returns to:</p>"
        + "<p class=\"host\">\(htmlEscaped(host))</p><p class=\"uri\">\(htmlEscaped(request.redirectURI))</p>"
        + (loopback ? "<p>That is a program on the computer this browser runs on, not a website. Continue only if you "
            + "started this sign-in from an app on this computer.</p>" : "")
        + "<p class=\"warn\"><strong>Continue only if you just opened Connect yourself on your Mac</strong> (iris remote "
        + "connect) to add this assistant. A link someone else sent you can look exactly the same. If you did not start "
        + "this, choose Cancel.</p>"
        + "<form method=\"post\" action=\"\(authorizePath)\">\(hidden)"
        + "<p><label for=\"code\">Pairing code shown on your Mac</label><br>"
        + "<input id=\"code\" name=\"pairing_code\" required maxlength=\"\(pairingCodeFieldLength)\" autocomplete=\"off\" autocapitalize=\"characters\" "
        + "spellcheck=\"false\" placeholder=\"XXXX-XXXX-XXXX\"></p>"
        + "<p class=\"uri\">12 characters, as shown on the Mac; dashes, spaces and capitals do not matter.</p>"
        + "<button type=\"submit\" name=\"decision\" value=\"approve\">Connect</button>"
        + "<button type=\"submit\" name=\"decision\" value=\"cancel\" formnovalidate>Cancel</button></form>"
    return page("Connect an assistant to Iris", body)
}

/// The headers of every /authorize page: never cached, never framed, no script, the form only to this origin and the
/// redirect's scheme. Referrer-Policy same-origin keeps Origin on the form's POST (Fetch sends null for no-referrer) and
/// sends no Referer to the client.
func pageHeaders(formTarget: String?) -> [(String, String)] {
    let formAction = formTarget.map { "'self' " + $0 } ?? "'none'"
    return [("Cache-Control", "no-store"), ("X-Frame-Options", "DENY"), ("X-Content-Type-Options", "nosniff"),
            ("Referrer-Policy", "same-origin"),
            ("Content-Security-Policy", "default-src 'none'; style-src \(pageStyleSource); form-action \(formAction); "
                + "frame-ancestors 'none'; base-uri 'none'")]
}

/// The redirect's: never cached, and no Referer to the client.
let redirectHeaders = [("Cache-Control", "no-store"), ("Referrer-Policy", "no-referrer")]
