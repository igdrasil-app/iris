import Foundation

// The writes of `iris mcp --http`: the calendar writes, offered only when the scope file says "writes": true,
// the reminder writes, only when it says "reminderWrites": true, and the note write, only when it says
// "noteWrites": true, and the contact writes, only when it says "contactWrites": true; and the guards around them all: delete_event reaches one occurrence at most, delete_reminder
// never a repeating reminder but a finished one (its command carries --not-repeating), one write of any kind runs at
// a time, at most `writesPerHour` write calls of every kind together reach their command in any rolling hour,
// counted across restarts, a call the command refuses before any change given back but counted toward
// `refusalsPerHour`, and every write that reached its command is recorded. The scope itself is enforced by the
// commands.

let httpWriteToolNames = ["add_event", "update_event", "delete_event"]
let httpReminderWriteToolNames = ["add_reminder", "update_reminder", "complete_reminder", "delete_reminder"]
let httpNoteWriteToolNames = ["add_note"]
let httpContactWriteToolNames = ["add_contact", "append_contact"]

/// Whether a call to this tool goes through the write guards: every tool but the reads in `httpToolNames`
/// and write_budget, so a tool offered over HTTP that is not named a read is guarded as a write.
func isHTTPWrite(_ name: String) -> Bool {
    !httpToolNames.contains(name) && name != writeBudgetTool.name
}

/// ISO 8601 in the zone this Mac is in now: a server runs for days, and `iso` keeps the zone it first saw.
func zonedISO(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.timeZone = .autoupdatingCurrent
    return formatter.string(from: date)
}

/// The one tool that is not a command: offered over HTTP with any write tool, and answered by
/// the server from the guard's count. Not in `tools`, so never offered over stdio.
let writeBudgetTool = Tool(
    name: "write_budget",
    description: "How many write calls this endpoint allows now, out of writesPerHour in any rolling hour, every write this endpoint offers counted together; and when all are free again. A call counts when it reached Calendar, Reminders, Notes or Contacts, or ended with an outcome not known; one refused before any change is given back, but such refusals are capped at \(refusalsPerHour) an hour, and at the cap no write is allowed until it lifts: writesLeft is then 0 and writesResetAt when it lifts. Check before a bulk change, and leave room to undo it.",
    command: [], scope: nil, parameters: [])

let writesPerHour = 20
/// Write calls refused before any change, not counted toward `writesPerHour`, allowed in any rolling hour; past
/// it every write call is refused, so a model looping on bad arguments still meets a limit.
let refusalsPerHour = 60
let writeWindow = 3600.0                     // seconds

/// Set by the HTTP server on a write tool's process, to a nonce of that call's own: a command that refuses before
/// any change (an `IrisError` marked unchanged) then prints `unchangedLine` on stderr. The nonce keeps text a caller
/// put in an error message from passing for the line.
let unchangedMarkVariable = "IRIS_MARK_UNCHANGED"

func unchangedLine(_ nonce: String) -> String {
    "@unchanged " + nonce
}

/// A command's stderr without the line `unchangedLine(nonce)`, and whether it held one; as it is without a nonce.
func takingUnchangedMark(_ errors: String, nonce: String?) -> (text: String, marked: Bool) {
    guard let nonce else { return (errors, false) }
    let lines = errors.split(separator: "\n", omittingEmptySubsequences: false)
    let kept = lines.filter { $0 != unchangedLine(nonce) }
    return (kept.joined(separator: "\n"), kept.count < lines.count)
}

/// Whether a write's process ended having changed nothing: it exited with a usage error (64, given before anything
/// is looked up) or with the marker. Never one ended by a signal: it may have been stopped after a change.
func endedUnchanged(_ reason: Process.TerminationReason, _ status: Int32, marked: Bool) -> Bool {
    reason == .exit && status != 0 && (status == 64 || marked)
}
let defaultStateDir = "~/Library/Application Support/Iris"
private let recordCap = 4 * 1024 * 1024      // bytes; past this the record keeps its newest half
private let timesFileLimit = 65536           // bytes; a larger times file is not ours, and counts as unreadable

/// True when a delete_event with these arguments could remove more than one occurrence. An allowlist:
/// span passes only absent, null (a tool call reads null as absent) or exactly "this", so no other spelling
/// needs foreseeing. The command itself takes only the exact string "future" for more (parseSpan).
func deletesPastOne(_ arguments: [String: Any]) -> Bool {
    guard let span = arguments["span"], !(span is NSNull) else { return false }
    return span as? String != "this"
}

/// The counted writes a saved times file holds, on the monotonic clock, oldest first: only those of the last
/// window, at most `limit`. Its first line names the boot session the times were taken in. Times of this
/// boot are used as they are. From another boot, or in a file that is not all readable, every entry counts
/// as just made: the monotonic clock starts again at each boot, so after a reboot the ages are not known,
/// and the wall clock is never used, because setting it must not reopen the allowance.
func savedWriteTimes(_ text: String, boot: String, now: Double, window: Double = writeWindow,
                     limit: Int = writesPerHour) -> [Double] {
    guard !text.isEmpty else { return [] }
    // A blank line is kept: it is a line that is not a time. Only the last line's own newline is dropped.
    var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
    if text.last?.isNewline == true { lines.removeLast() }
    let saidBoot = lines.first.flatMap { UUID(uuidString: $0) } != nil
    let sameBoot = saidBoot && lines.first == boot
    if saidBoot { lines.removeFirst() }
    let times = lines.map { Double($0) }
    guard sameBoot, times.allSatisfy({ $0?.isFinite == true }) else {
        return Array(repeating: now, count: min(lines.count, limit))
    }
    return Array(times.compactMap { $0 }.map { min($0, now) }.filter { $0 > now - window }.sorted().suffix(limit))
}

/// Seconds until one more write call may be made; nil when one may be made now. `times` are the counted
/// writes, oldest first, on the clock `now` is read from.
func secondsUntilNextWrite(_ times: [Double], now: Double, window: Double = writeWindow, limit: Int = writesPerHour) -> Double? {
    let recent = times.filter { $0 > now - window }
    guard recent.count >= limit else { return nil }
    // The write that has to age out before the count drops below the limit.
    return recent[recent.count - limit] + window - now
}

/// Whole minutes in `seconds`, rounded up, never 0.
func wholeMinutes(_ seconds: Double) -> Int {
    max(1, Int((seconds / 60).rounded(.up)))
}

/// The first whole second at or after `date`: `iso` drops fractions, and a deadline must never print early.
func wholeSecondUp(_ date: Date) -> Date {
    Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.rounded(.up))
}

/// What a caller is told of the hourly limit: the write calls it allows now, and when all are free again,
/// nil when none is counted.
struct WriteBudget: Equatable {
    let left: Int
    let perHour: Int
    let resetAt: Date?

    /// writesLeft, writesPerHour and writesResetAt, a time in this Mac's zone or null.
    var object: [String: Any] {
        ["writesLeft": left, "writesPerHour": perHour, "writesResetAt": resetAt.map { zonedISO($0) as Any } ?? NSNull()]
    }

    /// `object` as compact JSON.
    var json: String {
        let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

/// The budget the counted writes `times`, on the monotonic clock read as `now`, leave. A monotonic moment
/// becomes wall time as `wallNow` plus its distance from `now`, rounded up to a whole second. While the refused
/// calls `refused` are at `refusalsPerHour`, no write is allowed: none left, and the reset is the later of the cap
/// lifting and all counted writes being free again, so it is never early.
func writeBudget(_ times: [Double], refused: [Double] = [], now: Double, wallNow: Date, window: Double = writeWindow,
                 limit: Int = writesPerHour) -> WriteBudget {
    let recent = times.filter { $0 > now - window }
    let allFree = recent.max().map { $0 + window - now }
    if let wait = secondsUntilNextWrite(refused, now: now, window: window, limit: refusalsPerHour) {
        return WriteBudget(left: 0, perHour: limit,
                           resetAt: wholeSecondUp(wallNow.addingTimeInterval(max(wait, allFree ?? 0))))
    }
    return WriteBudget(left: max(0, limit - recent.count), perHour: limit,
                       resetAt: allFree.map { wholeSecondUp(wallNow.addingTimeInterval($0)) })
}

/// A JSON-RPC response to a write call with the budget as its error's data, when it is an error without data
/// and there is a budget to tell; anything else as it is. A tool result carries it as a text part instead.
func withBudget(_ response: [String: Any], _ budget: WriteBudget?) -> [String: Any] {
    guard var error = response["error"] as? [String: Any], let budget else { return response }
    switch error["data"] {
    case nil: error["data"] = budget.object
    // Data already there (the version refusal's supported and requested) keeps its keys; the budget joins them.
    case let data as [String: Any]: error["data"] = data.merging(budget.object) { kept, _ in kept }
    default: return response
    }
    var response = response
    response["error"] = error
    return response
}

/// What the record keeps of a write's result: whether it is an error, and its text. A result not shaped as
/// a tool result is kept whole and marked an error.
func recordedText(_ result: [String: Any]) -> (error: Bool, text: String) {
    let isError = result["isError"]
    let parts = (result["content"] as? [Any])?.map { part -> String? in
        guard let part = part as? [String: Any], part["type"] as? String == "text" else { return nil }
        return part["text"] as? String
    }
    if let parts, !parts.contains(where: { $0 == nil }),
       isError == nil || CFGetTypeID(isError as CFTypeRef) == CFBooleanGetTypeID() {
        return (isError as? Bool ?? false, parts.compactMap { $0 }.joined(separator: "\n"))
    }
    let whole = JSONSerialization.isValidJSONObject(result)
        ? (try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) }
        : nil
    return (true, "unexpected result: " + (whole ?? "\(result)"))
}

/// The newest whole lines of `data` that fit in `limit` bytes; the newest is kept even when it alone is larger.
func newestLines(_ data: Data, within limit: Int) -> Data {
    var kept: [Data] = []
    var size = 0
    for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
        let entry = Data(line) + Data("\n".utf8)
        if !kept.isEmpty && size + entry.count > limit { break }
        kept.append(entry)
        size += entry.count
    }
    return Data(kept.reversed().joined())
}

final class WriteGuard {
    /// One write at a time. Taken before a tool-call slot, so writes waiting for one another never hold the
    /// slots reads need; given back when the reply begins.
    let turn = DispatchSemaphore(value: 1)
    /// Writes whose reply has not been sent yet: the server waits for them before it exits.
    let replies = DispatchGroup()
    private let folder: FileHandle           // holds the lock on the state folder for the guard's lifetime
    private let timesPath: String
    private let recordPath: String
    /// The counted writes, oldest first, on `monotonicNow`. Changed holding `turn` and `count`; read holding
    /// either, since write_budget reads it without `turn`.
    private var times: [Double] = []
    private var seeded = false               // under `count`: until then there is no budget to tell
    private let count = NSLock()
    /// The write calls given back as refused, oldest first, on `monotonicNow`; held only in memory, so a restart
    /// clears them. Changed holding `turn` and `count`; read holding either.
    private var refusals: [Double] = []
    /// What the writes change, as the refusals name it: "calendar", "reminder", "note", or several, as in
    /// "calendar, reminder or note" (`writeNoun`).
    let noun: String

    /// The folder is created owner-only when it is missing. It must be this user's, writable by no one else,
    /// and not in use by another server: two servers on one folder would each replace the other's count.
    init(stateDir: String, noun: String = "calendar") throws {
        self.noun = noun
        let directory = (stateDir as NSString).expandingTildeInPath
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw IrisError("cannot use \(directory) as the state folder: \(error.localizedDescription)")
        }
        let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw failure(directory) }
        folder = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try checkFolder(descriptor, directory, "the state folder", forbidden: 0o022, only: "writable by you only", fix: "chmod go-w")
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw IrisError("the state folder \(directory) is in use by another iris mcp --http with writes on; "
                + "give each its own --state-dir")
        }
        timesPath = directory + "/http-write-times"
        recordPath = directory + "/http-writes.log"
    }

    /// Counts the writes the times file holds from the last hour, so a restart does not open a fresh allowance,
    /// and saves them back. A missing file is an empty one; one that exists but cannot be read, or is not this
    /// user's, counts as a full hour of writes. Call it once the port is held.
    func seed() {
        let now = monotonicNow()
        let saved = savedTimes().map { savedWriteTimes($0, boot: bootSession, now: now) }
            ?? Array(repeating: now, count: writesPerHour)
        count.withLock {
            times = saved
            seeded = true
        }
        try? saveTimes(saved)                // if it fails, the next write tries again and is refused
    }

    /// A tool call through the guards when it is a write, its result followed by one more text part, the
    /// budget left (a JSON-RPC error gets it as data from the server); write_budget answered here; any other
    /// run as it is. A write is called holding `turn`; `marks` collects the request log's markers.
    func call(_ tool: Tool, _ arguments: [String: Any], _ run: () throws -> ToolCall,
              marks: inout [String]) throws -> [String: Any] {
        if tool.name == writeBudgetTool.name {
            guard arguments.isEmpty else { return toolResult("write_budget takes no parameters", isError: true) }
            guard let budget = budget() else {
                return toolResult("the server is starting; ask again in a moment", isError: true)
            }
            return toolResult(budget.json)
        }
        guard isHTTPWrite(tool.name) else { return try run().result }
        var result = try write(tool, arguments, run, marks: &marks)
        // After the record, which keeps the result as the command gave it.
        if let content = result["content"] as? [Any], let budget = budget() {
            result["content"] = content + [["type": "text", "text": budget.json]]
        }
        return result
    }

    /// The write calls allowed now, and when all are free again; nil until `seed`.
    func budget() -> WriteBudget? {
        count.withLock { seeded ? writeBudget(times, refused: refusals, now: monotonicNow(), wallNow: Date()) : nil }
    }

    private func write(_ tool: Tool, _ arguments: [String: Any], _ run: () throws -> ToolCall,
                       marks: inout [String]) throws -> [String: Any] {
        if tool.name == "delete_event" && deletesPastOne(arguments) {
            marks.append("span-refused")
            return toolResult("Deleting all future occurrences of a recurring event (span future) is not available "
                + "through this endpoint and must be done on the Mac. Nothing was deleted. To delete one occurrence, "
                + "pass occurrence and leave span out or set it to this.", isError: true)
        }
        let now = monotonicNow()
        count.withLock { times.removeAll { $0 <= now - writeWindow } }
        if let wait = secondsUntilNextWrite(times, now: now) {
            let minutes = wholeMinutes(wait)
            let at = zonedISO(wholeSecondUp(Date().addingTimeInterval(wait)))
            marks.append("write-limit")
            return toolResult("The limit of \(writesPerHour) \(noun) write calls an hour through this endpoint is "
                + "reached, so nothing was changed. The next write call is possible in about \(minutes) "
                + "minute\(minutes == 1 ? "" : "s"), at \(at).", isError: true)
        }
        count.withLock { refusals.removeAll { $0 <= now - writeWindow } }
        if let wait = secondsUntilNextWrite(refusals, now: now, limit: refusalsPerHour) {
            let minutes = wholeMinutes(wait)
            let at = zonedISO(wholeSecondUp(Date().addingTimeInterval(wait)))
            marks.append("refusal-limit")
            return toolResult("Too many refused write calls this hour: \(refusalsPerHour) \(noun) write calls through "
                + "this endpoint were refused, so this one was not made and nothing was changed. The next write call is "
                + "possible in about \(minutes) minute\(minutes == 1 ? "" : "s"), at \(at).", isError: true)
        }
        // Counted and saved before the command runs, so a crash cannot forget it; given back once the command says
        // it changed nothing (`giveBack`).
        // Counted in `times` only once saved, so write_budget never tells a count that is not saved; it can tell one
        // that is then given back.
        do {
            try saveTimes(times + [now])
            count.withLock { times.append(now) }
        } catch {
            marks.append("times-failed")
            return toolResult("This \(noun) write call could not be counted toward the hourly limit (the server "
                + "could not save its count of recent writes), so it was not made and nothing was changed. "
                + "Reads still work.", isError: true)
        }

        // A write stopped before it finished already says so (`runTool`), and is recorded as it says.
        let call: ToolCall
        do {
            call = try run()
        } catch {
            // Thrown only before a process is launched (the server stopping, no binary): the caller's call was not
            // refused, so it is given back without counting toward the refusal cap.
            giveBack(now, refused: false, marks: &marks)
            throw error
        }
        // Not started: arguments that make no command line, as a usage error is.
        if !call.started || call.unchanged { giveBack(now, refused: true, marks: &marks) }
        guard call.started else { return call.result }
        do {
            try record(tool.name, call.result)
        } catch {
            marks.append("record-failed")
        }
        return call.result
    }

    /// Takes back the count of the write call made at `at`, which changed nothing, and with `refused` counts it
    /// toward the refusal cap.
    /// Saved first, as a count is: one that cannot be saved stays counted, and is not counted as refused.
    /// Called holding `turn`, so the call's time is still the last of `times`.
    private func giveBack(_ at: Double, refused: Bool, marks: inout [String]) {
        guard times.last == at else { return }
        let kept = Array(times.dropLast())
        do {
            try saveTimes(kept)
        } catch {
            marks.append("refund-failed")
            return
        }
        count.withLock {
            times = kept
            // The cap counts from when the refusal came back, not from when the call began.
            if refused { refusals.append(monotonicNow()) }
        }
        marks.append("refunded")
    }

    /// The times file's text; "" when there is none, nil when it exists but cannot be read or is not this user's.
    private func savedTimes() -> String? {
        let descriptor = open(timesPath, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return errno == ENOENT ? "" : nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_size <= timesFileLimit, let data = try? file.readToEnd() ?? Data() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Replaces the times file with this boot session, then the counted writes' monotonic times, one per line.
    private func saveTimes(_ counted: [Double]) throws {
        let text = bootSession + "\n" + counted.map { String(format: "%.6f\n", $0) }.joined()
        try replaceFile(timesPath, with: Data(text.utf8))
    }

    /// Appends one JSON line for a write that reached its command: the time, the tool, whether it is an error,
    /// and the text the command returned. Unlike the request log this file DOES hold calendar, reminder and note
    /// content, by design: for a success the text is the event, reminder or note as iris printed it, which is what
    /// makes a wrong change undoable by hand. Owner-only, with no access control list; when this line would
    /// take it past `recordCap` it keeps its newest whole lines, the newest always. Called holding `turn`.
    private func record(_ tool: String, _ result: [String: Any]) throws {
        let (error, text) = recordedText(result)
        let entry: [String: Any] = ["time": iso(Date()), "tool": tool, "error": error, "text": text]
        let line = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .withoutEscapingSlashes])
            + Data("\n".utf8)
        // Non-blocking, so a FIFO in its place cannot hold the open; the check below refuses it.
        let descriptor = open(recordPath, O_RDWR | O_APPEND | O_CREAT | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw failure(recordPath) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
            throw IrisError("\(recordPath) is not a file of this user's")
        }
        try makePrivate(descriptor, recordPath)
        if Int(info.st_size) + line.count > recordCap {
            try replaceFile(recordPath, with: newestLines((try file.readToEnd() ?? Data()) + line, within: recordCap / 2))
        } else {
            try file.write(contentsOf: line)
        }
    }
}

/// Seconds on a clock that counts sleep and never jumps, so a write's age is its real age. It starts again
/// at each boot.
private func monotonicNow() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9
}

/// This boot's session id; "" if it cannot be read, which no saved file matches.
private let bootSession: String = {
    var size = 0
    guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return "" }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return "" }
    return String(cString: buffer)
}()

/// Writes `data` to a new owner-only file beside `path`, flushes it and renames it over `path`, so a crash
/// leaves the old file or the new one, whole. The new file's name is unique and created exclusively, so
/// nothing already there, a FIFO or a stale file, can hold or break the save.
private func replaceFile(_ path: String, with data: Data) throws {
    let temporary = path + "." + UUID().uuidString + ".new"
    let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw failure(temporary) }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    do {
        try makePrivate(descriptor, temporary)
        try file.write(contentsOf: data)
        guard fsync(descriptor) == 0, rename(temporary, path) == 0 else { throw failure(path) }
    } catch {
        unlink(temporary)
        throw error
    }
}

/// Mode 600 and an empty access control list: mode alone is not owner-only when an ACL, set or inherited,
/// grants others access.
func makePrivate(_ descriptor: Int32, _ path: String) throws {
    guard let empty = acl_init(0) else { throw failure(path) }
    defer { acl_free(UnsafeMutableRawPointer(empty)) }
    guard acl_set_fd_np(descriptor, empty, ACL_TYPE_EXTENDED) == 0, fchmod(descriptor, 0o600) == 0 else {
        throw failure(path)
    }
}

/// An open folder must be this user's, with none of the `forbidden` mode bits, and without an access control list
/// entry that lets anyone in; else the error says which rule and how to fix it.
func checkFolder(_ descriptor: Int32, _ directory: String, _ noun: String, forbidden: mode_t, only: String, fix: String) throws {
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_mode & forbidden == 0 else {
        throw IrisError("\(noun) \(directory) must be yours and \(only): \(fix) \"\(directory)\"")
    }
    if try aclAllows(descriptor, directory) {
        throw IrisError("\(noun) \(directory) has an access control list that lets others in; remove it: chmod -N \"\(directory)\"")
    }
}

/// True when the access control list on this descriptor has an entry that allows anything. A deny entry,
/// like the one macOS puts on home folders, takes nothing from the owner-only rule.
private func aclAllows(_ descriptor: Int32, _ path: String) throws -> Bool {
    errno = 0
    guard let acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else {
        if errno == ENOENT { return false }
        throw failure(path)
    }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    var entry: acl_entry_t?
    var which = ACL_FIRST_ENTRY.rawValue
    while acl_get_entry(acl, which, &entry) == 0, let current = entry {
        var tag = ACL_UNDEFINED_TAG
        if acl_get_tag_type(current, &tag) == 0 && tag == ACL_EXTENDED_ALLOW { return true }
        which = ACL_NEXT_ENTRY.rawValue
    }
    return false
}

private func failure(_ path: String) -> IrisError {
    IrisError("\(path): \(String(cString: strerror(errno)))")
}
