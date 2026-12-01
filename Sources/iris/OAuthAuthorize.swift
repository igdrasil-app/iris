import CryptoKit
import Foundation

// /authorize, the one page a browser sees: it shows where a sign-in returns to and asks for the pairing code the
// owner opened at the Mac (`iris remote connect`). Only the right code, entered on the page's own form, mints an
// authorization code. Every value the page shows was checked first and is escaped; it runs no script.

let authorizePath = "/authorize"
let maxStateLength = 512

/// What /authorize answers: a page, never cached, or a redirect to the client's redirect URI.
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
    case malformed, unknownClient, badRedirect, noWindow, badState, unavailable, refused(Int)

    var status: Int {
        switch self {
        case .noWindow: 403
        case .unavailable: 503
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
        case .unavailable:
            "Iris could not read what it keeps for sign-ins. Try again shortly."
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
    /// true for the POST of the page's form.
    func authorize(_ form: [String: String]?, submitted: Bool, now: Date = Date(),
                   uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
                   afterAttemptSaved: () -> Void = {}) -> AuthorizeReply {
        let request: AuthorizeRequest
        switch check(form, now: now) {
        case .answered(let reply): return reply
        case .valid(let valid): request = valid
        }
        guard submitted, let form else {
            return AuthorizeReply(answer: .page(status: 200, html: consentPage(request),
                                                formTarget: formTarget(request.redirectURI)),
                                  marks: ["authorize-page"])
        }
        switch form["decision"] {
        case "cancel":
            return AuthorizeReply(answer: .redirect(errorLocation(request, "access_denied", "the owner cancelled the sign-in")),
                                  marks: ["authorize-cancelled"])
        case "approve":
            break
        default:
            return errorPage(.malformed)
        }
        let attempt: PairingAttempt
        do {
            attempt = try tryPairingCode(pairingFile, form["pairing_code"] ?? "", now: now, afterSave: afterAttemptSaved)
        } catch {
            return errorPage(.unavailable, mark: "pairing-failed")
        }
        switch attempt {
        case .closed:
            return errorPage(.noWindow, mark: "pairing-closed")
        case .wrong(let left):
            let text = left == 0
                ? "That code is not the one shown on the Mac. That was the last try: the pairing window is now closed. Open "
                    + "a new one on your Mac (iris remote connect) and start the sign-in again."
                : "That code is not the one shown on the Mac. \(left) \(left == 1 ? "try is" : "tries are") left before the "
                    + "pairing window closes. Go back, check the code on your Mac, and enter it again."
            return AuthorizeReply(answer: .page(status: 400, html: messagePage("Wrong pairing code", text), formTarget: nil),
                                  marks: ["pairing-wrong"] + (left == 0 ? ["pairing-closed"] : []))
        case .right:
            guard let code = mintCode(client: request.client, redirectURI: request.redirectURI, challenge: request.challenge,
                                      resource: protectedResource(origin), uptime: uptime) else {
                return AuthorizeReply(answer: .redirect(errorLocation(request, "temporarily_unavailable",
                                                                      "too many sign-ins under way; try again shortly")),
                                      marks: ["code-limit"])
            }
            return AuthorizeReply(answer: .redirect(redirectLocation(request.redirectURI, [("code", code)]
                + (request.state.map { [("state", $0)] } ?? []) + [("iss", origin)])), marks: ["code-issued"])
        }
    }

    /// The request's client and redirect URI first: until both are known good, and a window is open, every problem is
    /// a page, never a redirect (OAuth 2.1 4.1.2.1). After that, a problem goes back to the client as OAuth's error.
    private func check(_ form: [String: String]?, now: Date) -> AuthorizeCheck {
        guard let form else { return .answered(errorPage(.malformed)) }
        guard let client = form["client_id"] else { return .answered(errorPage(.unknownClient)) }
        let registered: OAuthClient?
        do {
            registered = try readClientStore(clientStore).first { sameBytes($0.id, client) }
        } catch {
            return .answered(errorPage(.unavailable, mark: "client-store-failed"))
        }
        guard let registered else { return .answered(errorPage(.unknownClient)) }
        // Checked as a registration is, too: the loopback match takes any digits as the port.
        guard let redirectURI = form["redirect_uri"], isRedirectURI(redirectURI),
              registered.redirectURIs.contains(where: { redirectMatches(redirectURI, registered: $0) }) else {
            return .answered(errorPage(.badRedirect))
        }
        do {
            guard try readPairingWindow(pairingFile)?.isOpen(at: Int(now.timeIntervalSince1970)) == true else {
                return .answered(errorPage(.noWindow, mark: "pairing-closed"))
            }
        } catch {
            return .answered(errorPage(.unavailable, mark: "pairing-failed"))
        }
        // The state goes back as it came, so one that cannot is a page, not a redirect.
        let state = form["state"]
        if let state, !(state.utf8.count <= maxStateLength && state.utf8.allSatisfy({ (0x20...0x7E).contains($0) })) {
            return .answered(errorPage(.badState))
        }
        func refused(_ error: String, _ description: String) -> AuthorizeCheck {
            .answered(AuthorizeReply(answer: .redirect(redirectLocation(redirectURI, [("error", error), ("error_description", description)]
                + (state.map { [("state", $0)] } ?? []) + [("iss", origin)])), marks: ["authorize-refused", error]))
        }
        guard let responseType = form["response_type"] else { return refused("invalid_request", "response_type is missing") }
        guard responseType == "code" else { return refused("unsupported_response_type", "response_type must be code") }
        guard let challenge = form["code_challenge"], form["code_challenge_method"] == "S256" else {
            return refused("invalid_request", "PKCE is required: code_challenge with code_challenge_method S256")
        }
        guard challenge.utf8.count == 43, isBase64URL(Substring(challenge)) else {
            return refused("invalid_request", "code_challenge must be an S256 challenge: 43 base64url characters")
        }
        if let resource = form["resource"], !isResource(resource, of: origin) {
            return refused("invalid_target", "resource must be this server's MCP endpoint")
        }
        if let scope = form["scope"], !scope.split(separator: " ").allSatisfy({ $0 == grantScope }) {
            return refused("invalid_scope", "the only scope is mcp")
        }
        let names = ["response_type", "client_id", "redirect_uri", "code_challenge", "code_challenge_method", "state",
                     "resource", "scope"]
        return .valid(AuthorizeRequest(client: client, redirectURI: redirectURI, challenge: challenge, state: state,
                                       fields: names.compactMap { name in form[name].map { (name, $0) } }))
    }

    private func errorLocation(_ request: AuthorizeRequest, _ error: String, _ description: String) -> String {
        redirectLocation(request.redirectURI, [("error", error), ("error_description", description)]
            + (request.state.map { [("state", $0)] } ?? []) + [("iss", origin)])
    }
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

private func percentEncoded(_ value: String) -> String {
    value.utf8.map { byte in
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || (0x30...0x39).contains(byte) || "-._~".utf8.contains(byte)
            ? String(UnicodeScalar(byte)) : String(format: "%%%02X", byte)
    }.joined()
}

/// The CSP source of the redirect URI's origin, for form-action: a browser applies it to the redirect after the form
/// is sent. A host CSP cannot spell (an IPv6 literal, [::1]) gives the scheme alone; nothing of the URI goes into the
/// header unless it is only letters, digits, dots and dashes.
func formTarget(_ redirectURI: String) -> String {
    let scheme = redirectURI.hasPrefix("https://") ? "https" : "http"
    guard let parts = URLComponents(string: redirectURI), let host = parts.percentEncodedHost, !host.isEmpty,
          host.utf8.allSatisfy({ (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || (0x30...0x39).contains($0)
              || $0 == 0x2E || $0 == 0x2D }) else { return scheme + ":" }
    return scheme + "://" + host + (parts.port.map { ":\($0)" } ?? "")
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
        + "<input id=\"code\" name=\"pairing_code\" required maxlength=\"12\" autocomplete=\"off\" autocapitalize=\"characters\" "
        + "spellcheck=\"false\" placeholder=\"XXXX-XXXX\"></p>"
        + "<button type=\"submit\" name=\"decision\" value=\"approve\">Connect</button>"
        + "<button type=\"submit\" name=\"decision\" value=\"cancel\" formnovalidate>Cancel</button></form>"
    return page("Connect an assistant to Iris", body)
}

/// The headers of every /authorize page: never cached, never framed, no script, the form only to this origin and the
/// redirect's. Referrer-Policy same-origin keeps Origin on the form's POST (Fetch sends null for no-referrer) and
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
