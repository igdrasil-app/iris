import Foundation
import Network

/// The tools offered over HTTP: the read tools, by name, and the calendar writes (`httpWriteToolNames`), reminder
/// writes (`httpReminderWriteToolNames`), note write (`httpNoteWriteToolNames`) and contact writes
/// (`httpContactWriteToolNames`) when the scope file turns them on.
/// Allowlists, so a tool added to iris later stays off HTTP until it is named in one.
let httpToolNames = ["calendars", "events", "note_folders", "notes", "search_notes", "show_note",
                     "reminder_lists", "reminders", "contacts", "show_contact"]

let defaultHTTPPort = 8765
let defaultTokenFile = "~/Library/Application Support/Iris/http-token"

/// The tools a server with this scope offers, each limited to it. The reminder tools, reads and writes, only
/// when the scope names lists or says "all": a calendar or folder tool stays with none allowed and answers
/// empty, but a scope file written before reminders came to HTTP has no lists, and offers what it did then.
/// The contacts tools, reads and writes, only when the scope shares contacts. add_note only when the scope names
/// folders or says "all". write_budget with any write tool.
func httpOffering(_ scope: HTTPScope) throws -> [Tool] {
    let names = httpToolNames + (scope.writes ? httpWriteToolNames : [])
        + (scope.reminderWrites ? httpReminderWriteToolNames : [])
        + (scope.noteWrites && scope.folders?.isEmpty != true ? httpNoteWriteToolNames : [])
        + (scope.contactWrites ? httpContactWriteToolNames : [])
    let offering = try tools
        .filter { names.contains($0.name) && !($0.scope == .lists && scope.lists?.isEmpty == true)
            && !($0.scope == .contacts && !scope.contacts) }
        .map { try $0.limited(to: scope) }
    return offering + (offering.contains { isHTTPWrite($0.name) } ? [writeBudgetTool] : [])
}

/// `respond` does not narrow the instructions; over HTTP these sentences do. They name no calendar, folder
/// or list of the scope.
private func scopeNote(_ offering: [Tool]) -> String {
    let kinds = offering.contains { $0.scope == .lists } ? "calendars, note folders and reminder lists" : "calendars and note folders"
    let contactsWritable = offering.contains { httpContactWriteToolNames.contains($0.name) }
    let contacts = !offering.contains { $0.scope == .contacts } ? ""
        : contactsWritable ? " Every contact is available." : " Contacts are read only, and every contact is available."
    return " Only the \(kinds) its owner chose are available here; any other does not exist for this endpoint." + contacts
}

private func readOnlyNote(_ offering: [Tool]) -> String {
    " This endpoint is read only: it offers \(offering.map(\.name).joined(separator: ", ")), "
        + "and cannot create, change or delete anything." + scopeNote(offering)
}

/// For a server with calendar, reminder, note or contact writes on, or several.
private func writableNote(_ offering: [Tool], _ scope: HTTPScope) -> String {
    let notesWritable = offering.contains { httpNoteWriteToolNames.contains($0.name) }
    var note = " This endpoint offers \(offering.map(\.name).joined(separator: ", "))."
    if scope.writes {
        note += " Calendar events can be created, "
            + "changed and deleted only in the calendars its owner chose, at most \(writesPerHour) write calls an hour; "
            + "deleting all future occurrences of a recurring event (delete_event with span future) is not available "
            + "here and must be done on the Mac."
            + (scope.sharedEvents ? "" : " Events with other people on them (attendees, or an organizer other than the "
                + "owner) cannot be changed or deleted here and must be changed on the Mac; nor can all future occurrences of a "
                + "recurring event be changed at once (update_event with span future): change one occurrence at a time.")
    }
    if scope.reminderWrites {
        note += " Reminders can be added, changed, completed and deleted only in the reminder lists its owner chose, "
            + (scope.writes ? "within the same limit, every write counted together"
                : "at most \(writesPerHour) write calls an hour")
            + "; deleting a repeating reminder, which would delete every occurrence, is not available here: delete it "
            + "on the Mac, or complete its occurrences one at a time. A series that has ended, its last occurrence "
            + "completed, has nothing left to lose and can be deleted."
    }
    if notesWritable {
        note += " New notes can be created from plain text (add_note) only in the note folders its owner chose, "
            + (scope.writes || scope.reminderWrites ? "within the same limit, every write counted together"
                : "at most \(writesPerHour) write calls an hour")
            + "; Recently Deleted, smart folders, folders of accounts other than iCloud or On My Mac and folders shared "
            + "with other people are refused, and an existing "
            + "note cannot be changed, added to or deleted here."
    }
    if offering.contains(where: { httpContactWriteToolNames.contains($0.name) }) {
        note += " Contacts can be added (add_contact), and emails, phone numbers and postal addresses added to one "
            + "(append_contact), "
            + (scope.writes || scope.reminderWrites || notesWritable ? "within the same limit, every write counted together"
                : "at most \(writesPerHour) write calls an hour")
            + "; a value a contact already has and a person whose cards in several accounts are linked are refused, "
            + "Contacts itself can refuse a contact with a note, and nothing in a contact can be replaced, removed or "
            + "deleted here."
    }
    note += " Once the server has started, every response to a write tool call carries the budget, as a text part "
        + "after a tool result or as the error's data: JSON with writesLeft (the write calls this endpoint allows "
        + "now), writesPerHour and writesResetAt (when all are free again, and at the refusal cap the later of that and the cap lifting; null when none is used and the cap is not reached). write_budget "
        + "gives the same without using one. Check it before a bulk change, and leave room to undo it. At most "
        + "\(writesPerHour) write calls that are not given back in any rolling hour: a write call uses one when it "
        + "reached the app, or when its outcome is not known; one refused before any change (not found, out of scope, "
        + "read only, a duplicate, invalid arguments) is given back, but those refusals are capped at "
        + "\(refusalsPerHour) an hour, and at the cap no write is allowed until it lifts, which writesLeft 0 and "
        + "writesResetAt show."
    // What cannot be changed here at all.
    var readOnly: [String] = []
    if !scope.writes { readOnly.append("calendar events") }
    if !notesWritable { readOnly.append("notes") }
    if !scope.reminderWrites && offering.contains(where: { $0.scope == .lists }) { readOnly.append("reminders") }
    guard let last = readOnly.popLast() else { return note + scopeNote(offering) }
    let things = readOnly.isEmpty ? last : readOnly.joined(separator: ", ") + " and " + last
    return note + " " + things.prefix(1).uppercased() + things.dropFirst() + " are read only." + scopeNote(offering)
}

/// What the write guards' refusals say the writes change: "calendar", "reminder or note", "calendar, reminder or contact".
func writeNoun(_ scope: HTTPScope) -> String {
    var kinds: [String] = []
    if scope.writes { kinds.append("calendar") }
    if scope.reminderWrites { kinds.append("reminder") }
    if scope.noteWrites { kinds.append("note") }
    if scope.contactWrites { kinds.append("contact") }
    guard let last = kinds.popLast() else { return "calendar" }
    return kinds.isEmpty ? last : kinds.joined(separator: ", ") + " or " + last
}

private let maxConnections = 16      // one more is closed as soon as it arrives
private let maxToolCalls = 4
private let slotWait = 5             // seconds a tool call waits for a free slot, then 503
private let requestDeadline = 60     // seconds to send the head and the body, however slowly
private let writeDeadline = 600      // seconds to take a reply: a note can run to megabytes
private let replyWait = 10           // seconds a stopping server waits for write replies to be sent
private let maxHead = (maxHeaders + 1) * (maxHeadLine + 2)

// Under 2026-07-28 these JSON-RPC errors also carry an HTTP status (Streamable HTTP, Request Metadata).
private let modernErrorStatus = [-32022: 400, -32020: 400, -32601: 404]

/// Serves the read tools, and the calendar, reminder, note and contact writes when the scope file says so, on 127.0.0.1
/// until SIGTERM or SIGINT, then stops any tool call still running. Every tool call is limited to the scope pinned
/// here, at start. `stateDir` holds the write record and the count of recent writes, one for every kind of
/// write; with all off it is not touched, but for the OAuth token and client stores when `publicOrigin` is given.
func serveHTTP(port: Int, tokenFile: String, scopeFile: String, stateDir: String, publicOrigin: String? = nil) throws {
    let token = try readToken((tokenFile as NSString).expandingTildeInPath)
    let scope = try readScope((scopeFile as NSString).expandingTildeInPath)
    let offering = try httpOffering(scope)
    if publicOrigin != nil { try checkStateFolder(stateDir) }
    // Any write offered is guarded, whichever kind.
    let writes = offering.contains(where: { isHTTPWrite($0.name) })
        ? try WriteGuard(stateDir: stateDir, noun: writeNoun(scope)) : nil
    // A client gone mid-reply is an error on that one write, not the end of the server.
    signal(SIGPIPE, SIG_IGN)
    let stop = DispatchSemaphore(value: 0)
    let signals = [SIGTERM, SIGINT].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { stop.signal() }
        source.resume()
        return source
    }

    let server = HTTPServer(token: token, offering: offering, writes: writes,
                            note: writes == nil ? readOnlyNote(offering) : writableNote(offering, scope),
                            reportsActivity: ProcessInfo.processInfo.environment[reportActivityVariable] == "1",
                            oauth: publicOrigin.map { OAuthResource(origin: $0, store: (stateDir as NSString).expandingTildeInPath + "/" + tokenStoreName) })
    // Requests arrive as soon as the listener is up; a write waits until the count is read back. The turn
    // is always given back: a semaphore freed while taken stops the process.
    writes?.turn.wait()
    // A listener that dies while serving ends the server the way a signal does, then with an error.
    // Written on the listener's queue, read here; a signal can let this thread go on while it is written.
    let failureLock = NSLock()
    var listenerFailure: String?
    let listener: NWListener
    do {
        listener = try server.listen(on: port) { message in
            failureLock.withLock { listenerFailure = message }
            stop.signal()
        }
    } catch {
        writes?.turn.signal()
        throw error
    }
    writes?.seed()
    writes?.turn.signal()
    if let line = try? JSONSerialization.data(withJSONObject: readyLine(port: port, offering: server.offering, scope),
                                              options: [.sortedKeys]) {
        try? FileHandle.standardOutput.write(contentsOf: line + Data("\n".utf8))
    }

    stop.wait()
    listener.cancel()
    stopToolCalls()
    // A write that started is recorded before its reply begins; its reply gets a bounded time to be sent.
    // A client that takes longer to read it than that is left behind: the record still holds the outcome.
    _ = writes?.replies.wait(timeout: .now() + .seconds(replyWait))
    signals.forEach { $0.cancel() }
    if let failure = failureLock.withLock({ listenerFailure }) { throw IrisError(failure) }
}

/// What the ready line says: how many calendars, folders and lists are in scope, never which; contacts "all" or
/// none ([]).
func readyLine(port: Int, offering: [Tool], _ scope: HTTPScope) -> [String: Any] {
    ["address": "127.0.0.1", "port": port, "tools": offering.map(\.name),
     "calendars": scope.calendars.map { $0.count as Any } ?? "all",
     "folders": scope.folders.map { $0.count as Any } ?? "all",
     "lists": scope.lists.map { $0.count as Any } ?? "all",
     "contacts": scope.contacts ? "all" as Any : [String](),
     "writes": scope.writes, "sharedEvents": scope.sharedEvents, "reminderWrites": scope.reminderWrites,
     "noteWrites": scope.noteWrites, "contactWrites": scope.contactWrites]
}

/// The token, read once.
func readToken(_ path: String) throws -> String {
    let directory = (path as NSString).deletingLastPathComponent
    let recipe = "create one: mkdir -p \"\(directory)\" && (umask 077; openssl rand -base64 32 > \"\(path)\")"
    let data = try readPrivateFile(path, noun: "token file", recipe: recipe, limit: 4096)
    let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard token.count >= 32, token.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
        throw IrisError("\(path) must hold a token of at least 32 characters, ASCII without spaces; \(recipe)")
    }
    return token
}

/// A file of at most `limit` bytes that must be a regular file of this user's that no one else may read.
/// `noun` and `recipe` say in the errors what the file is and how to make one. A link is followed unless
/// `followLinks` is false, when it is refused.
/// `oneName`: a file with more than one link is refused too.
func readPrivateFile(_ path: String, noun: String, recipe: String, limit: Int, followLinks: Bool = true,
                     oneName: Bool = false) throws -> Data {
    // Non-blocking, so a FIFO without a writer cannot hold the open; the check below refuses it.
    let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followLinks ? 0 : O_NOFOLLOW))
    guard descriptor >= 0 else {
        if errno == ENOENT { throw IrisError("no \(noun) at \(path); \(recipe)") }
        throw IrisError("cannot read the \(noun) \(path): \(String(cString: strerror(errno)))")
    }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    // Checked on the open file, so what is checked is what is read.
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else {
        throw IrisError("\(path) is not a \(noun); \(recipe)")
    }
    guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
        throw IrisError("\(path) must be yours and readable by you only: chmod 600 \"\(path)\"")
    }
    if oneName && hasSecondName(info.st_nlink) { throw IrisError("\(path) has another name (a hard link); remove that one") }
    // An extended ACL can let others read a file whatever its mode. No ACL is nil with ENOENT.
    errno = 0
    if let acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) {
        var entry: acl_entry_t?
        let hasEntry = acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry) == 0
        acl_free(UnsafeMutableRawPointer(acl))
        if hasEntry { throw IrisError("\(path) has an access control list, which can let others read it; remove it: chmod -N \"\(path)\"") }
    } else if errno != ENOENT {
        throw IrisError("cannot read the access control list of \(path): \(String(cString: strerror(errno)))")
    }
    return try file.readToEnd() ?? Data()
}

/// More than one link. None is a file renamed over or removed while it was being opened, which a reader of the old
/// store may well see; refusing that would answer 503 for nothing.
func hasSecondName(_ links: nlink_t) -> Bool { links > 1 }

final class HTTPServer {
    let token: String
    let offering: [Tool]
    let writes: WriteGuard?              // nil when writes are off
    let note: String                     // appended to the instructions
    let reportsActivity: Bool            // started by the menu app, which reads the activity lines
    let oauth: OAuthResource?            // nil unless started with a public URL
    let authorization: AuthorizationServer?   // with it, the authorization server
    private let queue = DispatchQueue(label: "iris.http")
    private var open = 0                 // connections, counted on `queue`
    private let slots = DispatchSemaphore(value: maxToolCalls)

    init(token: String, offering: [Tool], writes: WriteGuard?, note: String, reportsActivity: Bool, oauth: OAuthResource?) {
        self.token = token
        self.offering = offering
        self.writes = writes
        self.note = note
        self.reportsActivity = reportsActivity
        self.oauth = oauth
        authorization = oauth.map { AuthorizationServer(origin: $0.origin, tokenStore: $0.store) }
    }

    /// Listening on 127.0.0.1 and nothing else, or an error that names the port. If the listener dies later,
    /// `stopped` gets the message.
    func listen(on port: Int, stopped: @escaping (String) -> Void) throws -> NWListener {
        guard let number = NWEndpoint.Port(rawValue: UInt16(port)) else { throw IrisError("no such port: \(port)") }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: number)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [self] connection in accept(connection) }

        let settled = DispatchSemaphore(value: 0)
        var failure: NWError?
        var listening = false
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                listening = true
                settled.signal()
            case .failed(let error), .waiting(let error):
                guard listening else { failure = error; settled.signal(); return }
                // The listener died while serving: nothing more can arrive, so the server ends.
                stopped("stopped listening on 127.0.0.1:\(port): \(error)")
            default:
                break
            }
        }
        listener.start(queue: queue)
        settled.wait()
        guard let failure else { return listener }
        listener.cancel()
        if case .posix(.EADDRINUSE) = failure {
            throw IrisError("port \(port) is in use on 127.0.0.1; stop what holds it or choose another with --port")
        }
        throw IrisError("cannot listen on 127.0.0.1:\(port): \(failure)")
    }

    private func accept(_ connection: NWConnection) {
        guard open < maxConnections else { connection.forceCancel(); return }
        open += 1
        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .failed: connection.cancel()
            case .cancelled:
                open -= 1                        // the one place a connection is counted out
                connection.stateUpdateHandler = nil   // the handler holds the connection; let both go
            default: break
            }
        }
        connection.start(queue: queue)
        // Each connection gets a thread of its own: a tool call blocks it for up to a minute.
        let thread = Thread { [self] in serve(connection) }
        thread.stackSize = 8 << 20               // JSONSerialization recurses once per level of nesting
        thread.start()
    }

    // One request per connection: read it, answer with Connection: close, close.
    private func serve(_ connection: NWConnection) {
        let started = DispatchTime.now()
        var entry = LogEntry()
        guard let reply = handle(connection, &entry) else { connection.cancel(); return }
        // A stopping server waits for a write's reply until its connection is closed, not only sent.
        defer { if reply.holdsWriteTurn { writes?.replies.leave() } }
        // A write is over once its reply begins: a client reading it slowly must not hold up the next write.
        if reply.holdsWriteTurn { writes?.turn.signal() }
        let sent = DispatchSemaphore(value: 0)
        connection.send(content: reply.encoded, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in sent.signal() })
        let delivered = sent.wait(timeout: .now() + .seconds(writeDeadline)) == .success
        if reply.holdsSlot { slots.signal() }
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
        writeError(([iso(Date()), entry.httpMethod, entry.rpcMethod, entry.tool, String(reply.status),
                     String(format: "%.3fs", seconds)] + entry.marks + (delivered ? [] : ["write-timeout"]))
            .joined(separator: " "))
        guard delivered else { connection.forceCancel(); return }
        // Input left unread at close makes the kernel send a reset, which can destroy the reply before
        // the client reads it; so whatever else the client sends is read and dropped, for 2 seconds at most.
        let drain = DispatchTime.now() + .seconds(2)
        while case .data = receive(connection, atMost: 65536, by: drain) {}
        connection.cancel()
    }

    /// The reply to the request on this connection, or nil when the client sent nothing and left.
    private func handle(_ connection: NWConnection, _ entry: inout LogEntry) -> Reply? {
        let deadline = DispatchTime.now() + .seconds(requestDeadline)
        let blankLine = Data("\r\n\r\n".utf8)
        var buffer = Data()
        var headEnd: Range<Data.Index>?
        while headEnd == nil {
            if buffer.count > maxHead { return Reply(status: 431) }
            // Only the new bytes are searched, and the three before them: a blank line can straddle two reads.
            let searchFrom = max(0, buffer.count - 3)
            switch receive(connection, atMost: 65536, by: deadline) {
            case .data(let data): buffer += data
            case .closed: return buffer.isEmpty ? nil : Reply(status: 400)
            case .timedOut: return Reply(status: 408)
            }
            headEnd = buffer.range(of: blankLine, in: searchFrom..<buffer.count)
            // A bare LF line end would never reach a CRLF blank line; refuse it now, not at the deadline.
            if headEnd == nil && buffer.range(of: Data("\n\n".utf8), in: searchFrom..<buffer.count) != nil {
                return Reply(status: 400)
            }
        }
        // Until the head is whole and parsed its token cannot be seen, so the refusals above and this
        // 400 are the only answers given without one, but, with OAuth on, the two metadata documents,
        // /register, /token and /authorize (`gate`).
        guard let headEnd, let head = parseHead(Array(buffer[..<headEnd.lowerBound])) else { return Reply(status: 400) }
        entry.httpMethod = label(head.method, among: httpMethods)

        let admission = admit(head, &entry)
        switch admission {
        case .reply(let reply):
            return reply
        case .body(let length), .oauthBody(_, let length):
            var body = Data(buffer[headEnd.upperBound...])
            while body.count < length {
                switch receive(connection, atMost: length - body.count, by: deadline) {
                case .data(let data): body += data
                case .closed: return Reply(status: 400)      // shorter than it said
                case .timedOut: return Reply(status: 408)
                }
            }
            if case .oauthBody(let endpoint, _) = admission {
                return answerOAuth(endpoint, Data(body.prefix(length)), head, &entry)
            }
            return answer(Data(body.prefix(length)), head, &entry)
        }
    }

    enum Admission {
        case reply(Reply)
        case body(length: Int)
        case oauthBody(OAuthEndpoint, length: Int)
    }

    /// What the gate makes of a parsed head: a reply now, or a body of this length to read.
    func admit(_ head: RequestHead, _ entry: inout LogEntry) -> Admission {
        let accessToken = oauth.map { oauth in
            { (given: String) throws -> Bool in
                acceptsAccessToken(given, grants: try readTokenStore(oauth.store), resource: protectedResource(oauth.origin))
            }
        }
        switch gate(head, token: token, accessToken: accessToken, origin: oauth?.origin) {
        case .refuse(status: 503):
            // The gate's one 503: the token store could not be read. Not a 401, so a client keeps a token that
            // may well be good.
            entry.marks.append("token-store-failed")
            return .reply(failure(503, id: NSNull(), -32603, "the server could not read its sign-ins, and nothing was "
                + "done; try again shortly"))
        case .refuse(let status):
            guard let oauth else { return .reply(Reply(status: status)) }
            let path = head.target.prefix(while: { $0 != "?" })
            // The sign-in page's refusals are pages too, with its headers.
            if path == authorizePath {
                let page = errorPage(.refused(status))
                var reply = pageReply(page)
                reply.allow = "GET, POST"
                // A HEAD's answer has no body.
                if head.method == "HEAD" { reply.body = nil }
                entry.marks += ["oauth-authorize"] + page.marks
                return .reply(reply)
            }
            // The authorization server's endpoints refuse a request's form in OAuth's words, in fixed text.
            if path == registerPath || path == tokenPath, let description = endpointRefusals[status] {
                var reply = json(status, oauthError("invalid_request", description).body)
                reply.noStore = true
                return .reply(reply)
            }
            let isMetadata = path == metadataPath || path == authorizationMetadataPath
            return .reply(Reply(status: status, challenge: oauthChallenge(oauth.origin, presented: false),
                                allow: isMetadata ? "GET" : "POST"))
        case .invalidToken:
            return .reply(Reply(status: 401, challenge: oauthChallenge(oauth?.origin ?? "", presented: true)))
        case .metadata:
            return .reply(json(200, resourceMetadata(oauth?.origin ?? "")))
        case .authorizationMetadata:
            return .reply(json(200, authorizationMetadata(oauth?.origin ?? "")))
        case .oauth(let endpoint, let length):
            return .oauthBody(endpoint, length: length)
        case .accept(let length):
            return .body(length: length)
        }
    }

    /// The authorization server's answer to a body the gate let through to /register or /token. The log gets the
    /// endpoint and what was done, in fixed words, never what was sent or returned.
    func answerOAuth(_ endpoint: OAuthEndpoint, _ body: Data, _ head: RequestHead, _ entry: inout LogEntry) -> Reply {
        guard let authorization else { return Reply(status: 404) }
        if endpoint == .authorize {
            // A GET's parameters are its query; a POST's, the form it sends, whatever its target's query.
            let query = head.target.firstIndex(of: "?").map { head.target[head.target.index(after: $0)...] } ?? ""
            let submitted = head.method == "POST"
            let answered = authorization.authorize(parseForm(submitted ? body : Data(query.utf8)), submitted: submitted)
            entry.marks += ["oauth-authorize"] + answered.marks
            return pageReply(answered)
        }
        let answered = endpoint == .register ? authorization.register(body)
            : authorization.token(body, authorization: head.values("authorization"))
        entry.marks += [endpoint == .register ? "oauth-register" : "oauth-token"] + answered.marks
        var reply = json(answered.status, answered.body)
        reply.noStore = true
        if let challenge = answered.challenge { reply.challenge = challenge }
        return reply
    }

    private func answer(_ body: Data, _ head: RequestHead, _ entry: inout LogEntry) -> Reply {
        // The body is one JSON value, read as strict UTF-8, and respond gets that same text: raw newlines
        // in it are whitespace inside the value and cannot start a second message.
        guard let text = String(data: body, encoding: .utf8),
              let value = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else {
            return failure(400, id: NSNull(), -32700, "parse error")
        }
        if value is [Any] { return failure(400, id: NSNull(), -32600, "batches are not supported; send one message per request") }
        guard let message = value as? [String: Any] else { return failure(400, id: NSNull(), -32600, "invalid request") }
        let method = message["method"] as? String
        let params = message["params"] as? [String: Any] ?? [:]
        entry.rpcMethod = label(message["method"], among: rpcMethods)
        if method == "tools/call" { entry.tool = label(params["name"], among: offering.map(\.name)) }
        // A notification or a client's response: accepted, and there is nothing to do.
        guard message["method"] != nil, let id = message["id"] else { return Reply(status: 202) }

        // respond reads the same text the same way, so this is the tool it will call.
        let name = params["name"] as? String
        let writeCall = method == "tools/call" && writes != nil && offering.contains { $0.name == name }
            && name.map(isHTTPWrite) == true
        let modern = (params["_meta"] as? [String: Any])?[versionKey] != nil
        if let problem = headerProblem(head, method, params, modern: modern) {
            return failure(400, id: id, modern ? -32020 : -32600, problem, budget: writeCall ? writes?.budget() : nil)
        }
        // A request made with the token, as it arrives; the name the client gives is for the menu only, never the log.
        if reportsActivity, let method {
            writeError(activityLine(ActivityReport(time: Date(), name: clientLabel(method: method, params: params))))
        }
        guard writeCall, let writes else {
            return reply(to: text, method, id: id, modern: modern, &entry)
        }
        // One write at a time, waited for before a tool-call slot.
        guard writes.turn.wait(timeout: .now() + .seconds(slotWait)) == .success else {
            entry.marks.append("write-busy")
            return failure(503, id: id, -32603, "busy: another \(writes.noun) change is still running, and this one "
                + "was not made; try again shortly", budget: writes.budget())
        }
        // Counted out in serve once the reply is sent; a stopping server waits for that.
        writes.replies.enter()
        var written = reply(to: text, method, id: id, modern: modern, &entry, write: true)
        written.holdsWriteTurn = true
        return written
    }

    /// `write`: a call to a write tool, holding the write turn; any JSON-RPC error answering it gets the budget.
    private func reply(to text: String, _ method: String?, id: Any, modern: Bool, _ entry: inout LogEntry,
                       write: Bool = false) -> Reply {
        // A slot is held until the reply is written, so clients that read slowly cannot pile up replies.
        let holdsSlot = method == "tools/call"
        if holdsSlot && slots.wait(timeout: .now() + .seconds(slotWait)) == .timedOut {
            return failure(503, id: id, -32603, "busy; try again shortly", budget: write ? writes?.budget() : nil)
        }
        var marks: [String] = []
        var guarded: ToolCallGuard?
        if let writes {
            guarded = { tool, arguments, run in try writes.call(tool, arguments, run, marks: &marks) }
        }
        let answered = respond(to: text, offering: offering, guarded: guarded)
        entry.marks += marks
        guard var response = answered else { return Reply(status: 202, holdsSlot: holdsSlot) }
        if write { response = withBudget(response, writes?.budget()) }

        if let method, ["initialize", "server/discover", "tools/list"].contains(method),
           var result = response["result"] as? [String: Any] {
            if let instructions = result["instructions"] as? String { result["instructions"] = instructions + note }
            // The list is this endpoint's, not every client's of iris.
            if result["cacheScope"] != nil { result["cacheScope"] = "private" }
            response["result"] = result
        }
        var status = 200
        if modern, let code = (response["error"] as? [String: Any])?["code"] as? Int {
            status = modernErrorStatus[code] ?? 200
        }
        return json(status, response, holdsSlot: holdsSlot)
    }

    /// `budget`: given for a write call, sent as the error's data.
    private func failure(_ status: Int, id: Any, _ code: Int, _ message: String, budget: WriteBudget? = nil) -> Reply {
        json(status, withBudget(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]], budget))
    }

    private func json(_ status: Int, _ object: [String: Any], holdsSlot: Bool = false) -> Reply {
        // data(withJSONObject:) raises an exception Swift cannot catch on what it cannot encode; check first.
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return Reply(status: 500, body: Data(#"{"error":{"code":-32603,"message":"internal error"},"id":null,"jsonrpc":"2.0"}"#.utf8),
                         holdsSlot: holdsSlot)
        }
        return Reply(status: status, body: data, holdsSlot: holdsSlot)
    }
}

/// Why the MCP headers disagree with the body, or nil. Since 2026-07-28 a request repeats its version,
/// method and tool name in headers, and they must match the body; an older request needs none of them.
private func headerProblem(_ head: RequestHead, _ method: String?, _ params: [String: Any], modern: Bool) -> String? {
    let versions = head.values("mcp-protocol-version")
    guard modern else {
        let known = legacyVersions + [modernVersion]
        return versions.allSatisfy(known.contains) ? nil : "unsupported MCP-Protocol-Version header"
    }
    let requested = (params["_meta"] as? [String: Any])?[versionKey] as? String
    guard let requested, versions == [requested] else {
        return "MCP-Protocol-Version header missing or not equal to the body's protocol version"
    }
    guard let method, head.values("mcp-method") == [method] else {
        return "Mcp-Method header missing or not equal to the body's method"
    }
    if method == "tools/call" {
        guard let name = params["name"] as? String, head.values("mcp-name").map(decodedName) == [name] else {
            return "Mcp-Name header missing or not equal to the body's tool name"
        }
    }
    return nil
}

/// Mcp-Name comes as =?base64?…?= when the name is not plain ASCII.
private func decodedName(_ value: String) -> String? {
    guard value.count >= 11, value.hasPrefix("=?base64?"), value.hasSuffix("?=") else { return value }
    guard let data = Data(base64Encoded: String(value.dropFirst(9).dropLast(2))) else { return nil }
    return String(data: data, encoding: .utf8)
}

/// /authorize's answer as HTTP: a page with its headers, or a 302.
func pageReply(_ reply: AuthorizeReply) -> Reply {
    switch reply.answer {
    case .page(let status, let html, let formTarget):
        return Reply(status: status, body: Data(html.utf8), contentType: "text/html; charset=utf-8",
                     headers: pageHeaders(formTarget: formTarget))
    case .redirect(let location):
        return Reply(status: 302, headers: [("Location", location)] + redirectHeaders)
    }
}

/// What /register and /token say when the gate refuses a request's form.
private let endpointRefusals = [
    400: "the body must have one Content-Length and no Transfer-Encoding",
    403: "this endpoint is not for browsers: send no Origin header",
    413: "the body must be at most \(maxOAuthBody) bytes",
    415: "/register takes application/json and /token application/x-www-form-urlencoded",
]

private let reasons = [
    200: "OK", 201: "Created", 202: "Accepted", 302: "Found", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
    405: "Method Not Allowed", 406: "Not Acceptable", 408: "Request Timeout", 413: "Content Too Large",
    415: "Unsupported Media Type", 417: "Expectation Failed", 431: "Request Header Fields Too Large", 500: "Internal Server Error", 503: "Service Unavailable",
]

struct Reply {
    var status: Int
    var body: Data? = nil
    var holdsSlot = false
    var holdsWriteTurn = false
    var challenge = "Bearer"             // the WWW-Authenticate of a 401
    var allow = "POST"                   // the Allow of a 405
    var noStore = false                  // the authorization server's replies: Cache-Control: no-store
    var contentType = "application/json"
    var headers: [(String, String)] = [] // /authorize's: its page's or its redirect's

    var encoded: Data {
        var head = "HTTP/1.1 \(status) \(reasons[status] ?? "")\r\n"
        if body != nil { head += "Content-Type: \(contentType)\r\n" }
        head += "Content-Length: \(body?.count ?? 0)\r\n"
        if noStore { head += "Cache-Control: no-store\r\n" }
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        if status == 401 { head += "WWW-Authenticate: \(challenge)\r\n" }
        if status == 405 { head += "Allow: \(allow)\r\n" }
        head += "Connection: close\r\n\r\n"
        return Data(head.utf8) + (body ?? Data())
    }
}

/// The server as an OAuth protected resource: its public origin, and the token store it reads on each request and
/// its authorization server changes.
struct OAuthResource {
    let origin: String
    let store: String
}

/// What the request log says about one request. Never arguments, results, the token or the query.
struct LogEntry {
    var httpMethod = "-"
    var rpcMethod = "-"
    var tool = "-"
    /// Fixed words for what the write guards did: write-busy, span-refused, write-limit, refusal-limit, times-failed,
    /// refunded, refund-failed, record-failed; token-store-failed, when the OAuth token store could not be read or
    /// saved, and client-store-failed for the client store; and the authorization server's oauth-register,
    /// oauth-token, client-registered, register-limit, register-closed, grant-issued, grant-refreshed and grant-revoked;
    /// and the sign-in page's oauth-authorize, authorize-page, authorize-error, authorize-cancelled, pairing-wrong,
    /// pairing-closed, pairing-failed, code-limit, code-issued, code-repeated, code-spent and code-unfinished; a request error's page adds its OAuth
    /// error code.
    var marks: [String] = []
}

private let httpMethods = ["GET", "HEAD", "POST", "PUT", "DELETE", "CONNECT", "OPTIONS", "TRACE", "PATCH"]
private let rpcMethods = ["initialize", "server/discover", "ping", "tools/list", "tools/call"]

/// A name the client sent, logged only if it is one of the names this server knows: anything else,
/// a token pasted in the wrong place included, is "-".
private func label(_ value: Any?, among known: [String]) -> String {
    guard let text = value as? String else { return "-" }
    return known.first { $0 == text } ?? "-"
}

private enum Received {
    case data(Data)
    case closed
    case timedOut
}

private func receive(_ connection: NWConnection, atMost limit: Int, by deadline: DispatchTime) -> Received {
    let done = DispatchSemaphore(value: 0)
    var received = Received.closed
    connection.receive(minimumIncompleteLength: 1, maximumLength: limit) { data, _, _, _ in
        if let data, !data.isEmpty { received = .data(data) }
        done.signal()
    }
    return done.wait(timeout: deadline) == .timedOut ? .timedOut : received
}

private func writeError(_ line: String) {
    try? FileHandle.standardError.write(contentsOf: Data((line + "\n").utf8))
}
