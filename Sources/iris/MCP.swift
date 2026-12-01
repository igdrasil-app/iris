import ArgumentParser
import Foundation

struct MCP: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Serve the calendar, notes, reminders and contacts commands as MCP tools over stdio, or the read tools (and, if turned on, the calendar, reminder, note and contact writes) over HTTP.",
        // Lines stay under 80 columns: help wraps at 80 when piped, and a wrapped command no longer pastes.
        discussion: """
            Hosts start this, not people. Tools: calendars, events, add_event, update_event, delete_event, note_folders, notes, search_notes, show_note, add_note, reminder_lists, reminders, add_reminder, update_reminder, complete_reminder, delete_reminder, contacts, show_contact, add_contact, append_contact, with the fields of the commands. add_note creates a new note; no tool changes or deletes one. add_contact adds a contact and append_contact adds emails, phones and addresses to one; no tool replaces, removes or deletes anything in Contacts. Contacts are offered over HTTP only when the scope file shares them (below). A call still running after 60 seconds is stopped and returns an error, so the server keeps answering. Each host adds iris with its own line; Claude Code, Codex and Grok CLI:

              claude mcp add --scope user iris -- iris mcp
              codex mcp add iris -- iris mcp
              grok mcp add iris -- iris mcp

            OpenClaw's Gateway has its own PATH, so it gets the binary inside the app:

              openclaw mcp add iris \\
                --command /Applications/Iris.app/Contents/MacOS/iris --arg mcp

            Cursor and Claude Desktop are apps without Homebrew on their PATH, so they get the binary inside the app too, in these files:

              ~/.cursor/mcp.json
              ~/Library/Application Support/Claude/claude_desktop_config.json

              { "mcpServers": { "iris": {
                  "command": "/Applications/Iris.app/Contents/MacOS/iris",
                  "args": ["mcp"] } } }

            Hermes (~/.hermes/config.yaml):

              mcp_servers:
                iris:
                  command: iris
                  args: [mcp]

            Muse Code (~/.config/muse/settings.json):

              { "schema_version": 1, "mcpServers": { "iris": {
                  "command": "iris", "args": ["mcp"] } } }

            Over HTTP the reminder tools are offered only when the scope file names reminder lists (below): reminder_lists and reminders, and add_reminder, update_reminder, complete_reminder and delete_reminder only when it also turns reminder writes on.

            Over HTTP, for a host that cannot start a process on this Mac:

              iris mcp --http

            serves the read tools (calendars, events, note_folders, notes, search_notes, show_note, reminder_lists and reminders when the scope file names reminder lists, and contacts and show_contact when it shares contacts), and the calendar, reminder, note and contact writes only if the scope file turns them on (below), at http://127.0.0.1:8765/mcp, with no sessions: a request gets one JSON reply and a notification an empty 202; a request with an Expect header is refused (417). At most 16 connections and 4 tool calls at a time, and 60 seconds for a request to arrive. It prints one JSON line on stdout once it listens, then one line per request on stderr: time, methods, tool, status, duration; never arguments, results or the token. It listens on 127.0.0.1 only. Iris never makes it reachable from another machine; a proxy of your own can, and then the calendars, notes, reminders and contacts in its scope are reachable from wherever that proxy is, behind one token (and, with --public-url, the OAuth access tokens in the token store).

            Every request needs the header Authorization: Bearer <token>, but for the metadata, /register, /token and the sign-in page /authorize with --public-url (below). The token is read once at start from --token-file, by default ~/Library/Application Support/Iris/http-token: a file of yours that only you can read (mode 600), holding at least 32 characters. The server never creates it; the menu bar's Remote access switch does when there is none, and so does this:

              mkdir -p ~/Library/Application\\ Support/Iris
              (umask 077; openssl rand -base64 32 \\
                > ~/Library/Application\\ Support/Iris/http-token)

            With --public-url, which only the menu bar's Remote access switch passes (set in the menu's Settings › Public Address…, or by defaults write app.igdrasil.iris remoteAccessPublicURL https://<host>; a server started any other way with it does not start, a guard against a mistake rather than a security boundary, since whoever can set its environment can read the token file too), the server is also an OAuth protected resource at <origin>/mcp. It accepts, besides the token, an OAuth access token from the token store http-oauth-tokens in --state-dir: issued for exactly <origin>/mcp with the scope mcp, not expired and not revoked, read from the store at each request, so a revoked one is refused at once; the store keeps the secret part of every token only as a SHA-256 digest (a grant's id, in plain text, is part of its refresh token and never shown), and one that is not yours alone, is a link or has a second name is not read. The state folder is then checked at start as with writes on. The store is read only for a POST to /mcp with no Origin header; when it cannot be read, such a request whose token is not the token but has an access token's shape gets 503, not 401, so a client keeps its token, and the log marks it token-store-failed. Any other method on /mcp with no Origin gets 405, as with the token, without a read. A caller with one gets the same scope, guards, write count and log as with the token. A 401 then carries WWW-Authenticate: Bearer resource_metadata="<origin>/.well-known/oauth-protected-resource/mcp" (and error="invalid_token" when the token sent does not have the shape of an access token Iris issues, iris_at_ and 43 characters, which is told without reading the store, or the store was read and does not hold it), and GET /.well-known/oauth-protected-resource/mcp answers without a token, unless the request carries an Origin header or a body, with the metadata (RFC 9728): {"resource": "<origin>/mcp", "authorization_servers": ["<origin>"], "bearer_methods_supported": ["header"]}. Only there: /.well-known/oauth-protected-resource answers as any unknown path. The origin is only ever the one given, never one read from a request.

            The server is then also its own OAuth authorization server, issuer <origin>. GET /.well-known/oauth-authorization-server answers as that metadata does, with the RFC 8414 document: authorization endpoint <origin>/authorize, token endpoint <origin>/token, registration endpoint <origin>/register, response type code, grant types authorization_code and refresh_token, PKCE with S256 only, public clients only (token_endpoint_auth_method none), no scopes listed. POST /register (Content-Type application/json) and POST /token (application/x-www-form-urlencoded) answer without a token, to a request with no Origin header and a body of at most 4 KiB; any other method gets 405. /register registers a public client (RFC 7591) with 1 to 4 redirect URIs, each https, or http to localhost, 127.0.0.1 or [::1], with no fragment and at most 512 characters; it keeps only those, never the name the client gives, in the client store http-oauth-clients in --state-dir. At most 10 registrations a minute, all callers together, and at most 32 clients are kept: one with no sign-in still in use and no sign-in under way is removed an hour after it registered, and the oldest of those first when the store is full, but never one registered in the last 15 minutes; full of those, a registration gets 503 temporarily_unavailable, and full of clients signed in, 400. /register answers only while a pairing window is open (below); outside one it gets 403 access_denied, with nothing parsed or kept and no registration counted; a new window starts the minute's count again. Anyone who can reach <origin> can still register while a window is open, up to these limits, and so crowd it: opening a new window is the remedy, since when the client store is full a client registered before the window opened, with no sign-in in use or under way, gives way at once. /token takes an authorization code (single use, 60 seconds, held in memory only, bound to the client, which must still be registered, the redirect URI, compared byte for byte, an S256 code challenge and <origin>/mcp; client_id and code_verifier required; redirect_uri optional, as OAuth 2.1 dropped it, but when given the authorization request's exactly; resource optional but, when given, <origin>/mcp) or a refresh token with its client_id. It issues an access token for <origin>/mcp with the scope mcp, good for an hour, and a refresh token, good for 30 days from issue; each refresh replaces both, and a refresh token already replaced, presented again, revokes the sign-in, but for a retry after a lost reply: the one replaced last, within 30 seconds of that refresh and before its successor was used, is refreshed once more, once only, and the pair it had issued ends. A grant, and a client kept by it, is removed only a day after it could last be used. A code used a second time within 10 minutes of being issued, even at the same moment, is refused and revokes what it issued; a store that failed before anything was issued leaves the code good for a retry. A client that sends an Authorization header to /token gets 401 invalid_client (WWW-Authenticate: Basic realm="iris", or Bearer realm="iris" when it sent a Bearer token). A request refused for its form (an Origin header, its Content-Type, its length or its framing) gets an invalid_request error in JSON. Replies are JSON with Cache-Control: no-store; an error is one of RFC 6749's, in Iris's own words. A store that cannot be read or saved answers 503 temporarily_unavailable, so a client keeps its refresh token. Codes come only from /authorize, the sign-in page, and only for the owner's pairing code: iris remote connect, at the Mac, opens a window of 10 minutes and prints its code (see iris help remote connect), kept in the pairing file http-oauth-pairing in --state-dir as a SHA-256 digest only, read at each /register and /authorize request. GET /authorize (no Origin header, no body; any Accept) takes response_type code, client_id, redirect_uri, code_challenge with code_challenge_method S256, and optionally state (at most 512 printable ASCII characters), resource (<origin>/mcp, scheme and host in any case) and scope (mcp); each at most once, an empty one as none, any other ignored. A client that is not registered, a redirect URI that does not match one it registered (byte for byte, or for http to the loopback interface on any port), a state Iris does not accept, or no open window, gets an error page and is never redirected; nor is any other request error: each is a page, never a redirect, since nothing is sent to an address before the owner's code is entered (OAuth 2.1 7.12.2). Otherwise the page names the host the sign-in returns to, says it gives the access set in Iris, warns to continue only after opening the window yourself, and asks for the code, 12 characters (dashes, spaces and case do not matter). Its form POSTs back to /authorize (application/x-www-form-urlencoded, at most 4 KiB, and an Origin header equal to <origin> exactly, or 403), which checks everything again and then compares the code: wrong, an error page, and nothing changes: a stranger cannot close the window by guessing (the code has 60 bits: a flood of a million guesses in the window's 10 minutes has about one chance in a trillion); right, a code is minted, the window closes (if no code can be minted it stays open and the page says to try again shortly) and the browser is sent to the redirect URI with code, state and iss=<origin> (RFC 9207; the metadata says authorization_response_iss_parameter_supported). Cancel shows a page saying the assistant will not be connected, and sends nothing to the assistant. The same form sent again within 30 seconds gets the same redirect, with the same code, while that code is unused at /token; once it is used, a page that says the assistant is already connected (or, when its exchange failed, that the sign-in did not finish). A window whose file cannot be removed after its code is minted is held closed by the server and overwritten as expired; if even that fails, a restart of the server within the 10 minutes would see it open again. Pages carry Cache-Control: no-store, X-Frame-Options: DENY, X-Content-Type-Options: nosniff, Referrer-Policy: same-origin, and Content-Security-Policy: default-src 'none', the page's one style by its hash, form-action 'self' and the redirect URI's scheme alone (https:, or http: for a loopback one), frame-ancestors 'none', base-uri 'none'; they run no script. The request log marks oauth-register, oauth-token, oauth-authorize, client-registered, register-limit, register-closed, grant-issued, grant-refreshed, grant-revoked, token-store-failed, client-store-failed, authorize-page, authorize-error, authorize-cancelled, pairing-wrong, pairing-closed, pairing-failed, code-limit, code-issued, code-repeated, code-spent, code-unfinished, and for a request error the OAuth error code it would be, never a query, body, code, pairing code, state, verifier, token or client name.

            Callers see only the calendars, note folders and reminder lists named in the scope file, read once at start from --scope-file, by default ~/Library/Application Support/Iris/http-scope. Without one the server does not start. Any other calendar, folder or list does not exist for them: naming it, or the id of a note no allowed folder shows, gets the same error as a name or id that matches nothing. A note is in scope when an allowed folder shows it, smart folders included; its folder, folderId and account are null when the folder it is kept in is not allowed, and a folder's parent is null when that is not allowed. The file is JSON, a file of yours that only you can read (mode 600); the server never creates it; the menu bar's Remote access switch makes one that shares nothing when there is none, and this makes one:

              (umask 077; echo '{"calendars": ["Work"], "folders": "all"}' \\
                > ~/Library/Application\\ Support/Iris/http-scope)

            The keys calendars and folders must be there; lists, for reminder lists, is optional. Each holds a list of names or ids, from iris calendar calendars, iris notes folders and iris reminders lists, or "all"; [] allows none. A name that several calendars, folders or lists share includes each; one that matches nothing stops the start. Names are matched to ids at start, so restart the server after changing the file. A calendar, folder or list renamed later stays in scope, one deleted later drops out, and one created later is not in scope, even under an allowed name; "all" is every one, those created later included.

            Without lists, or with [], no reminder tool is offered and Reminders is not asked at start. With names or "all", reminder_lists and reminders are offered, read only unless reminder writes are on (below), and the server does not start without Reminders access:

              (umask 077; echo '{"calendars": ["Work"], "folders": "all",
                "lists": ["Errands"]}' \\
                > ~/Library/Application\\ Support/Iris/http-scope)

            Contacts are shared whole or not at all: "contacts": "all" offers contacts and show_contact over every contact, read only unless contact writes are on (below); [] or no key offers neither, and any other value stops the start. A call never shows the Contacts permission dialog (each carries --never-ask): while Iris was never asked, it answers an error that says to choose Read Only, Read & Write or Allow Contacts Access… under Contacts in the Iris menu:

              (umask 077; echo '{"calendars": ["Work"], "folders": "all",
                "contacts": "all"}' \\
                > ~/Library/Application\\ Support/Iris/http-scope)

            Calendar writes are off unless the scope file also says "writes": true (false or no key: off; any other value stops the start):

              (umask 077; echo \\
                '{"calendars": ["Work"], "folders": "all", "writes": true}' \\
                > ~/Library/Application\\ Support/Iris/http-scope)

            Then add_event, update_event and delete_event are offered too, in the scope's calendars only: an event is created in, changed in, moved to or deleted from an allowed calendar, and any other answers as one that does not exist, with nothing changed. Notes and reminders stay read only unless their writes are on (below). Whoever holds the token can then change those events, so the guards below are there for a mistaken or misled assistant:

            update_event and delete_event then refuse, with nothing changed, an event that has anyone on it but you: an attendee, or an organizer who is not you. Changing or deleting such an event can notify them or cancel their meeting, which cannot be taken back. A change to all future occurrences of a repeating event (span future) is refused too, since the people on later occurrences cannot be checked; one occurrence at a time still works. Each call carries --only-mine, and the tools do not offer onlyMine. To let callers change and delete those events too, the scope file also says "sharedEvents": true (false or no key: refused; any other value, or true without "writes": true, stops the start):

              (umask 077; echo '{"calendars": ["Work"], "folders": "all",
                "writes": true, "sharedEvents": true}' \\
                > ~/Library/Application\\ Support/Iris/http-scope)

            Reminder writes are off unless the scope file says "reminderWrites": true, with reminder lists named in lists; "writes" does not turn them on (false or no key: off; any other value, or true without lists or with [], stops the start):

              (umask 077; echo '{"calendars": ["Work"], "folders": "all",
                "lists": ["Errands"], "reminderWrites": true}' \\
                > ~/Library/Application\\ Support/Iris/http-scope)

            Then add_reminder, update_reminder, complete_reminder and delete_reminder are offered too, in the scope's lists only: a reminder is added to, changed in, moved to, completed in or deleted from an allowed list, and any other answers as one that does not exist, with nothing changed. delete_reminder refuses a repeating reminder, with nothing deleted, since deleting it deletes every occurrence: each call carries --not-repeating, and the tool does not offer notRepeating. Delete such a reminder on the Mac, or complete its occurrences one at a time. A series that has ended, its last occurrence completed, has nothing left to lose and is deleted.

            Note writes are off unless the scope file says "noteWrites": true, with folders named in folders or "all"; no other key turns them on (false or no key: off; any other value, or true with folders [], stops the start):

              (umask 077; echo '{"calendars": ["Work"],
                "folders": ["Inbox"], "noteWrites": true}' \\
                > ~/Library/Application\\ Support/Iris/http-scope)

            Then add_note is offered too, in the scope's folders only: a note is created in an allowed folder, and any other answers as one that does not exist, with nothing made. It refuses, with nothing created, Recently Deleted, a smart folder, a folder of an account other than iCloud or On My Mac, and a folder shared with other people: each call carries --not-shared, and the tool does not offer notShared. It creates a new note from plain text; nothing changes, adds to or deletes an existing note, over HTTP or anywhere, since Notes' scripting rewrites a note's whole body on any change, which drops its images and turns its checklists into plain bullets.

            Contact writes are off unless the scope file says "contactWrites": true, with "contacts": "all"; no other key turns them on (false or no key: off; any other value, or true without "contacts": "all", stops the start):

              (umask 077; echo '{"calendars": [], "folders": [],
                "contacts": "all", "contactWrites": true}' \\
                > ~/Library/Application\\ Support/Iris/http-scope)

            Then add_contact and append_contact are offered too: a contact is added in the default account, or emails, phone numbers and postal addresses are added to one, after those it has. append_contact refuses, with nothing written, a value the contact already has or one given twice, and a person whose cards in several accounts are linked (a change would reach every card); Contacts itself refuses a contact that has a note, with nothing written. They pass the same guards, in the same count and record. Nothing in Contacts is replaced, removed or deleted, over HTTP or anywhere.

            One write at a time, calendar, reminder, note and contact writes alike; reads go on meanwhile. At most 20 write calls that are not given back, every kind counted together, reach their command in any rolling hour; past that a call is refused and says in how many minutes, and at what time (ISO 8601), the next is possible. A call counts once it reached Calendar, Reminders, Notes or Contacts, or when its outcome is not known (an error after the change was sent, stopped at 60 seconds, or cut short). One the command refuses before any change is given back: invalid arguments, not found or out of scope, a read-only calendar or list, an event with other people on it, a repeating event or reminder it will not change, a folder it will not add to, a duplicate or linked contact. So is a call the server could not start (it is stopping). Those refusals are capped at 60 in any rolling hour: at the cap no write is allowed until it lifts, a write call is refused, uncounted, and says when the next is possible, and the budget says writesLeft 0, with writesResetAt when the cap lifts. The cap is kept in memory only, so restarting the server resets it. The budget, {"writesLeft", "writesPerHour", "writesResetAt"}, the write calls allowed now and when all are free again (null when none is counted, never early), comes with every response to a write tool call once the server has started: as a text part after a tool result, refused or not, or as the error's data. The tool write_budget, offered with any write tool, gives the same without being counted, and an error while the server is starting; it is answered by the server, not a command, and not offered over stdio. delete_event with span future is refused: a whole series is deleted on the Mac. add_event with repeat still creates a whole series in one call; changing a whole series with update_event and span future needs "sharedEvents": true.

            Two files in --state-dir, by default ~/Library/Application Support/Iris, mode 600 with no access control list (and, with --public-url whether writes are on or not, the token store http-oauth-tokens and the client store http-oauth-clients, which the server reads and changes, and the pairing file http-oauth-pairing, which iris remote connect writes, each replaced whole under a lock of its own). The folder is created owner-only when missing; one that exists must be yours, writable by no one else and without an access control list that lets others in, or the server does not start. One server with any writes on uses a folder at a time; a second one on the same folder does not start. http-write-times holds the times of the write calls counted in the last hour, saved before each one runs, so the limit holds across a restart, and saved again without it when the command refused it; a write whose count cannot be saved is refused, and one whose count cannot be given back stays counted. The times are kept on a clock that setting the date does not move; after a restart of the Mac, those saved count as just made. A missing file counts as no writes; one that cannot be read, as a full hour. http-writes.log records each write that reached its command: time, tool, whether it failed, and the text iris returned, for a success the event, reminder, note or contact as it now is, so a wrong change can be undone by hand. It holds calendar, reminder, note and contact content, unlike the request log. When it passes 4 MB it is trimmed to its newest lines; the newest entry is always kept whole. When a write's outcome is not known (stopped at 60 seconds, or cut short), the caller is told to check with events, reminders, notes or contacts before repeating it, and that is recorded too. The request log on stderr marks what the guards did, never what was written: write-busy, span-refused, write-limit, refusal-limit, times-failed, refunded, refund-failed, record-failed.

            Who can call it: a web page in your browser is stopped by the token, and by the refusal of every request that carries an Origin header (with --public-url, all but the sign-in page's own form, whose POST must carry <origin> as its Origin). Another user of this Mac, and anything that arrives through your own proxy, is stopped by the token; with --public-url, the metadata, /register, /token and /authorize answer without it, and an access token is issued only for the code of a pairing window you opened at the Mac. A process running as you on this Mac is not stopped: it can read the token file, or run iris itself.

            A host adds it by URL and header; for Claude Code:

              claude mcp add --transport http iris-http \\
                http://127.0.0.1:8765/mcp \\
                --header "Authorization: Bearer <token>"
            """
    )

    @Flag(help: "Serve the read tools, and the calendar, reminder, note and contact writes if the scope file turns them on, over HTTP on 127.0.0.1 instead of stdio.")
    var http = false

    @Option(help: "With --http: the port. Default: 8765.")
    var port: Int?

    @Option(help: "With --http: the file that holds the token. Default: ~/Library/Application Support/Iris/http-token.")
    var tokenFile: String?

    @Option(help: "With --http: the file that names the calendars, note folders and reminder lists callers may read, whether they may read every contact (all or none), whether they may change events and reminders, whether they may create notes, and whether they may add contacts and add to them. Default: ~/Library/Application Support/Iris/http-scope.")
    var scopeFile: String?

    @Option(help: "With --http and any writes on: the folder for http-writes.log and http-write-times; with --public-url, also of the token store http-oauth-tokens, the client store http-oauth-clients and the pairing file http-oauth-pairing. Default: ~/Library/Application Support/Iris.")
    var stateDir: String?

    @Option(name: .customLong("public-url"),
            help: "With --http, set only by the Iris app's Remote access switch: the https origin, like https://mac.example.ts.net, where a proxy of yours makes this server reachable. Accepts OAuth access tokens issued for <origin>/mcp besides the token, serves their metadata, the authorization server's registration and token endpoints, and the sign-in page /authorize, where an assistant signs in with the code of a pairing window opened by iris remote connect.")
    var publicURL: String?

    func validate() throws {
        if !http && (port != nil || tokenFile != nil || scopeFile != nil || stateDir != nil || publicURL != nil) {
            throw ValidationError("--port, --token-file, --scope-file, --state-dir and --public-url need --http")
        }
        if let port, !(1...65535).contains(port) { throw ValidationError("--port must be between 1 and 65535") }
        if let publicURL {
            do { _ = try publicOrigin(publicURL) } catch { throw ValidationError("\(error)") }
        }
    }

    func run() throws {
        // Checked here, not in validate: the app and remote status parse a running server's arguments in their own
        // environment. The public URL is the app's setting, and the switch is where remote access is turned on.
        if publicURL != nil && ProcessInfo.processInfo.environment[reportActivityVariable] != "1" {
            throw ValidationError("--public-url is passed only by the Iris app's Remote access switch; set it in the menu's Settings › Public Address… and turn the switch on")
        }
        if http {
            return try serveHTTP(port: port ?? defaultHTTPPort, tokenFile: tokenFile ?? defaultTokenFile,
                                 scopeFile: scopeFile ?? defaultScopeFile, stateDir: stateDir ?? defaultStateDir,
                                 publicOrigin: publicURL)
        }
        // One JSON-RPC message per line in, one per line out. EOF is the host saying goodbye.
        while let line = readLine() {
            if line.allSatisfy(\.isWhitespace) { continue }
            guard let response = respond(to: line, offering: tools) else { continue }
            let data = try JSONSerialization.data(withJSONObject: response, options: [.sortedKeys, .withoutEscapingSlashes])
            FileHandle.standardOutput.write(data + Data("\n".utf8))
        }
    }
}

// Two generations of the protocol are in use. Since 2026-07-28 every request carries its
// version in `_meta` and there is no handshake; before that a client sends `initialize`
// once. Claude Code probes with the new form and falls back to the old one, so we answer both.
let modernVersion = "2026-07-28"
let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
let versionKey = "io.modelcontextprotocol/protocolVersion"

private let serverInfo: [String: Any] = [
    "name": "iris",
    "version": installedVersion() ?? "dev",
]

private let instructions = """
    Apple Calendar, Notes, Reminders and Contacts on this Mac. Use these tools for anything in them, not the \
    apps' windows, AppleScript or screen control; use those only when none of these tools covers the task. \
    In Notes: search_notes or notes finds a note and its id; show_note gives its text unless \
    the note is password protected; add_note, where offered, creates a new note from plain text. \
    An existing note cannot be changed, added to or deleted. \
    Apple Reminders can be read, added, changed, completed and deleted, where reminder_lists, reminders, \
    add_reminder, update_reminder, complete_reminder and delete_reminder are offered; completing a repeating \
    reminder needs occurrence, its current due date, and it stays open, due on its next occurrence, \
    unless that was the last one of a series that ends, which completes the reminder itself; \
    a reminder's due date and time are as kept in the reminder, and its at is the moment in the Mac's zone. \
    In Apple Contacts: contacts finds a contact and its id by name, email address or phone number; show_contact gives \
    the rest of the card; add_contact, where offered, adds a contact, and append_contact adds emails, phone numbers \
    and addresses to one. Nothing in a contact can be replaced, removed or deleted. \
    Dates in: 2026-10-13, 2026-10-13T09:00 (local time), or ISO 8601 with an offset or Z; \
    a bare date given as an end (to, end, until) includes that whole day. Dates out: ISO 8601 in the Mac's zone. \
    Changing or deleting a recurring event needs occurrence (one occurrence) or span future (the whole series). \
    An occurrence changed on its own is detached: its own id, recurring false, detached true. By that id, the default span this \
    changes or deletes only this occurrence; span future still reaches the occurrences after it.
    """

struct RPCError: Error {
    let code: Int
    let message: String
}

/// What a tool call came to: its result, whether its command started, and whether the command said it changed
/// nothing (`endedUnchanged`), which only a write over HTTP is asked to say.
struct ToolCall {
    var result: [String: Any]
    var started = false
    var unchanged = false
}

/// Stands around a tool call that passed the unknown-tool and arguments checks: it may answer without
/// calling `run`, and it sees what the call came to. Over stdio there is none.
typealias ToolCallGuard = (_ tool: Tool, _ arguments: [String: Any], _ run: () throws -> ToolCall) throws -> [String: Any]

/// The reply to one message, or nil when none is due: a notification, or a stray response.
/// `offering` is every tool this caller may list or call: one outside it is not listed, and a call
/// to it is an unknown tool, answered before any process starts. The instructions and the tools'
/// own descriptions are not narrowed; a caller that offers fewer tools has to see to those itself.
func respond(to line: String, offering: [Tool], guarded: ToolCallGuard? = nil) -> [String: Any]? {
    guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else {
        return failure(id: NSNull(), code: -32700, message: "parse error")
    }
    guard let message = json as? [String: Any] else { return failure(id: NSNull(), code: -32600, message: "invalid request") }
    guard message["method"] != nil else { return nil }
    guard let method = message["method"] as? String else {
        return failure(id: message["id"] ?? NSNull(), code: -32600, message: "invalid request")
    }
    guard let id = message["id"] else { return nil }
    let params = message["params"] as? [String: Any] ?? [:]
    let requested = (params["_meta"] as? [String: Any])?[versionKey] as? String
    if let requested, requested != modernVersion {
        return failure(id: id, code: -32022, message: "unsupported protocol version",
                       data: ["supported": [modernVersion], "requested": requested])
    }
    do {
        var result = try handle(method, params, offering, guarded)
        if requested != nil {
            result["resultType"] = "complete"
            result["_meta"] = ["io.modelcontextprotocol/serverInfo": serverInfo]
        }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    } catch let error as RPCError {
        return failure(id: id, code: error.code, message: error.message)
    } catch {
        return failure(id: id, code: -32603, message: "\(error)")
    }
}

private func handle(_ method: String, _ params: [String: Any], _ offering: [Tool],
                    _ guarded: ToolCallGuard?) throws -> [String: Any] {
    switch method {
    case "server/discover":
        return cacheable(["supportedVersions": [modernVersion], "capabilities": ["tools": [:]], "instructions": instructions])
    case "initialize":
        let requested = params["protocolVersion"] as? String ?? ""
        return ["protocolVersion": legacyVersions.contains(requested) ? requested : legacyVersions[0],
                "capabilities": ["tools": [:]], "serverInfo": serverInfo, "instructions": instructions]
    case "ping":
        return [:]
    case "tools/list":
        return cacheable(["tools": offering.map(\.definition)])
    case "tools/call":
        return try call(params, offering, guarded)
    default:
        throw RPCError(code: -32601, message: "method not found: \(method)")
    }
}

/// Since 2026-07-28 a discovery or list result must say how long it may be cached; the tools
/// never change while the process runs. Older clients ignore the two fields.
private func cacheable(_ result: [String: Any]) -> [String: Any] {
    result.merging(["ttlMs": 3_600_000, "cacheScope": "public"]) { result, _ in result }
}

private func failure(id: Any, code: Int, message: String, data: [String: Any]? = nil) -> [String: Any] {
    var error: [String: Any] = ["code": code, "message": message]
    if let data { error["data"] = data }
    return ["jsonrpc": "2.0", "id": id, "error": error]
}

/// The server answers one request at a time, so a call that never ends (a permission dialog nobody
/// answers, an app that does not respond) would silence it. The notes commands give Notes 30 seconds
/// per request and then fail with a clearer message, so this sits above that; legitimate calls take seconds.
private let toolDeadline = 60

private let argumentsTooLong = "the arguments are too long for one call"

/// Tool processes running now, so a server on its way out can stop them; once stopped, none starts.
private let toolProcessesLock = NSLock()
private var toolProcesses: [Process: ServerIdentity?] = [:]
private var toolCallsStopped = false

/// Stops new tool calls and ends the ones running, so a server on its way out leaves none behind: each
/// is in a process group of its own, out of reach of a signal aimed at the server's group. Each gets
/// SIGTERM; one still running 2 seconds later gets SIGKILL, and after 2 more seconds this returns, so
/// it takes 4 seconds at most. Each signal goes through `signalChild`, so not to a pid already given to
/// another process when it looks; a process that survives SIGKILL for 2 seconds is left.
func stopToolCalls() {
    toolProcessesLock.lock()
    toolCallsStopped = true
    let running = toolProcesses
    toolProcessesLock.unlock()
    for (process, identity) in running { signalChild(process, identity, SIGTERM) }
    waitForExit(Array(running.keys), seconds: 2)
    for (process, identity) in running { signalChild(process, identity, SIGKILL) }
    waitForExit(Array(running.keys), seconds: 2)
}

/// A child of this binary just launched, named by its pid and start time for `signalChild`; nil when the lookup
/// fails (the child has exited, the system refuses it, as a host that sandboxes iris can) or names another parent.
func identifyChild(_ process: Process) -> ServerIdentity? {
    let pid = process.processIdentifier
    // Running by Foundation's account before and after: narrows, does not close, the chance of reading a reused pid.
    guard process.isRunning, let now = processStart(pid), now.parent == getpid(), process.isRunning else { return nil }
    return ServerIdentity(pid: pid, started: now.started)
}

/// Sends `signal` to a running child only while its pid has the start time read at launch, so not to a pid
/// already given to another process. No parent check: a debugger attached to a hung child becomes its parent.
/// Without an identity the child is signalled as long as it runs, so it is never left running and never waited
/// for without end. The check and the signal are two calls: a pid freed and given away between them would get it.
func signalChild(_ process: Process, _ identity: ServerIdentity?, _ signal: Int32) {
    let pid = process.processIdentifier
    guard process.isRunning else { return }
    guard let identity else {
        kill(pid, signal)
        return
    }
    guard let now = processStart(pid), identity.names(pid: pid, started: now.started) else { return }
    kill(pid, signal)
}

private func waitForExit(_ processes: [Process], seconds: Double) {
    let deadline = DispatchTime.now() + seconds
    while processes.contains(where: \.isRunning) && DispatchTime.now() < deadline { usleep(10_000) }
}

/// A tool call runs this same binary with the matching command line, so a tool does exactly
/// what the command does. Bad input is a tool error the model can fix; an unknown tool is not.
private func call(_ params: [String: Any], _ offering: [Tool], _ guarded: ToolCallGuard?) throws -> [String: Any] {
    let name = params["name"] as? String ?? ""
    guard let tool = offering.first(where: { $0.name == name }) else {
        throw RPCError(code: -32602, message: "unknown tool: \(name)")
    }
    let arguments = params["arguments"] ?? [String: Any]()
    guard let arguments = arguments as? [String: Any] else {
        throw RPCError(code: -32602, message: "arguments must be an object")
    }
    // Only a guard, the HTTP server's, counts writes, so only it asks a write to say it changed nothing.
    let run = { try runTool(tool, arguments, marking: guarded != nil && isHTTPWrite(tool.name)) }
    guard let guarded else { return try run().result }
    return try guarded(tool, arguments, run)
}

private func runTool(_ tool: Tool, _ arguments: [String: Any], marking: Bool) throws -> ToolCall {
    let name = tool.name
    // write_budget has none and is answered by the HTTP server; never launch the binary with no command.
    guard !tool.command.isEmpty else { throw RPCError(code: -32603, message: "\(name) is not a command") }
    let argv: [String]
    do {
        argv = try tool.argv(arguments)
    } catch {
        return ToolCall(result: toolResult("\(error)", isError: true))
    }

    guard let path = executablePath() else { throw RPCError(code: -32603, message: "cannot find the iris binary") }
    // Past 4096 arguments Process raises an exception Swift cannot catch and the server dies. Past the
    // system's limit on their bytes it throws E2BIG instead, caught below.
    guard argv.count <= 4096 else { return ToolCall(result: toolResult(argumentsTooLong, isError: true)) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = argv
    // The whole environment, IRIS_RESPONSIBLE included; the marker's nonce is this call's, never one inherited.
    let nonce = marking ? UUID().uuidString : nil
    var environment = ProcessInfo.processInfo.environment
    environment[unchangedMarkVariable] = nonce
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    let output = Pipe()
    let errors = Pipe()
    process.standardOutput = output
    process.standardError = errors
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    // Started and registered under one lock, so stopToolCalls cannot miss a process that is starting.
    toolProcessesLock.lock()
    if toolCallsStopped {
        toolProcessesLock.unlock()
        throw RPCError(code: -32603, message: "the server is stopping")
    }
    do {
        try process.run()
    } catch {
        toolProcessesLock.unlock()
        let failure = error as NSError
        if failure.domain == NSPOSIXErrorDomain && failure.code == Int(E2BIG) {
            return ToolCall(result: toolResult(argumentsTooLong, isError: true))
        }
        throw error
    }
    let identity = identifyChild(process)
    toolProcesses[process] = identity
    toolProcessesLock.unlock()
    // Every way out below waits for the exit first, so a process leaves the set only once it is gone.
    defer {
        toolProcessesLock.lock()
        toolProcesses[process] = nil
        toolProcessesLock.unlock()
    }
    guard let finished = collect(process, identity, output, errors, exited: exited, within: toolDeadline) else {
        // No "try again": a write may have been saved before the child was stopped, and repeating it would double it.
        return ToolCall(result: toolResult("\(name) did not finish within \(toolDeadline) seconds and was stopped; "
            + "whether it took effect is not known." + (isHTTPWrite(name) ? " " + checkBeforeRepeating(tool) : "")
            + " If a permission dialog is open on this Mac, answer it; if Calendar, Notes, Reminders or Contacts is not "
            + "responding, open it.",
            isError: true), started: true)
    }
    let out = String(decoding: finished.output, as: UTF8.self)
    let (err, marked) = takingUnchangedMark(String(decoding: finished.errors, as: UTF8.self), nonce: nonce)

    if process.terminationStatus == 0 {
        return ToolCall(result: toolResult(out.trimmingCharacters(in: .whitespacesAndNewlines)), started: true)
    }
    // Over stdio and HTTP alike: a write ended by a signal (the server stopping it, or a crash) may have taken effect.
    if process.terminationReason == .uncaughtSignal && isHTTPWrite(name) {
        return ToolCall(result: toolResult("\(name) was stopped before it finished; whether it took effect is not known. "
            + checkBeforeRepeating(tool), isError: true), started: true)
    }
    // ArgumentParser follows a validation message with usage lines; those describe flags, not tool parameters.
    let message = err.split(separator: "\n").prefix { !$0.hasPrefix("Usage:") }.joined(separator: "\n")
    return ToolCall(result: toolResult(message.trimmingCharacters(in: .whitespacesAndNewlines), isError: true),
                    started: true, unchanged: endedUnchanged(process.terminationReason, process.terminationStatus,
                                                             marked: marked))
}

/// What to check before repeating a write whose outcome is not known, with the read tool for what it changes.
func checkBeforeRepeating(_ tool: Tool) -> String {
    let read = switch tool.scope {
    case .lists: "reminders"
    case .folders: "notes"
    // An added contact is found by searching; one added to shows its addresses only in show_contact.
    case .contacts: tool.name == "add_contact" ? "contacts" : "show_contact"
    default: "events"
    }
    if tool.name.hasPrefix("add_") { return "Before repeating it, check with \(read) that it was not already made." }
    if tool.name.hasPrefix("delete_") { return "Before repeating it, check with \(read) whether it was already deleted." }
    return "Before repeating it, check with \(read) whether the change already took effect."
}

/// What a started child of this binary wrote, once it exits; `exited` is signalled by its termination handler.
/// A child still running after `seconds` gets SIGTERM, and SIGKILL 2 seconds later, each through `signalChild`;
/// then this answers nil once it has exited.
func collect(_ process: Process, _ identity: ServerIdentity?, _ output: Pipe, _ errors: Pipe, exited: DispatchSemaphore,
             within seconds: Int) -> (output: Data, errors: Data)? {
    // Both pipes are drained at once: either one can outgrow its buffer, and a full pipe
    // would stop the child before it closes the other.
    var outputBytes = Data()
    var errorBytes = Data()
    let draining = DispatchGroup()
    DispatchQueue.global().async(group: draining) { outputBytes = output.fileHandleForReading.readDataToEndOfFile() }
    DispatchQueue.global().async(group: draining) { errorBytes = errors.fileHandleForReading.readDataToEndOfFile() }
    if exited.wait(timeout: .now() + .seconds(seconds)) == .timedOut {
        signalChild(process, identity, SIGTERM)
        if exited.wait(timeout: .now() + .seconds(2)) == .timedOut {
            signalChild(process, identity, SIGKILL)
            exited.wait()
        }
        // The child is the whole tree: the re-launch in becomeResponsible keeps its pid, and no
        // command starts a process of its own, so its exit closes both pipes.
        draining.wait()
        return nil
    }
    draining.wait()
    return (outputBytes, errorBytes)
}

func toolResult(_ text: String, isError: Bool = false) -> [String: Any] {
    var result: [String: Any] = ["content": [["type": "text", "text": text]]]
    if isError { result["isError"] = true }
    return result
}
