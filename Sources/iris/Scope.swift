import ArgumentParser
import Foundation

// What a caller of `iris mcp --http` may see: the calendars, note folders and reminder lists the owner
// names in the scope file. The server pins them to ids at start and passes them to every tool call as
// --allowed-calendars, --allowed-folders or --allowed-lists; the commands treat everything else as not existing.
// Contacts are shared whole or not at all, so they have no ids to pin.

let defaultScopeFile = "~/Library/Application Support/Iris/http-scope"

/// What a tool reaches, and so the part of the scope that limits it.
enum ScopeKind {
    case calendars, folders, lists, contacts

    /// The option a tool's command takes to be limited to the scope; none for contacts, shared whole or not at all.
    var option: String? {
        switch self {
        case .calendars: "--allowed-calendars"
        case .folders: "--allowed-folders"
        case .lists: "--allowed-lists"
        case .contacts: nil
        }
    }

    /// Its key in the scope file.
    var key: String {
        switch self {
        case .calendars: "calendars"
        case .folders: "folders"
        case .lists: "lists"
        case .contacts: "contacts"
        }
    }

    init?(key: String) {
        guard let kind = [ScopeKind.calendars, .folders, .lists].first(where: { $0.key == key }) else { return nil }
        self = kind
    }
}

/// The scope file as written: names or ids per kind, nil where it says "all", and no lists where it has
/// no lists key; whether callers may create, change and delete events in the calendars it names; whether
/// they may also change and delete events that have other people on them; whether they may add,
/// change, complete and delete reminders in the lists it names; whether they may create notes in the folders it
/// names; whether they may read every contact; and whether they may add contacts and add values to them.
struct ScopeFile: Equatable {
    var calendars: [String]?
    var folders: [String]?
    var lists: [String]? = []
    var writes = false
    var sharedEvents = false
    var reminderWrites = false
    var noteWrites = false
    var contacts = false
    var contactWrites = false

    /// Contacts read as "all" (nil) when shared and [] when not; set, anything but "all" turns them off.
    subscript(kind: ScopeKind) -> [String]? {
        get {
            switch kind {
            case .calendars: calendars
            case .folders: folders
            case .lists: lists
            case .contacts: contacts ? nil : []
            }
        }
        set {
            switch kind {
            case .calendars: calendars = newValue
            case .folders: folders = newValue
            case .lists: lists = newValue
            case .contacts:
                contacts = newValue == nil
                if !contacts { contactWrites = false }
            }
        }
    }
}

/// The scope as pinned at start: ids per kind, nil where the file says "all".
struct HTTPScope {
    let calendars: Set<String>?
    let folders: Set<String>?
    var lists: Set<String>? = []
    var writes = false
    var sharedEvents = false
    var reminderWrites = false
    var noteWrites = false
    var contacts = false
    var contactWrites = false

    /// Contacts, shared whole, read as "all" (nil) when shared and none when not.
    func ids(_ kind: ScopeKind) -> Set<String>? {
        switch kind {
        case .calendars: calendars
        case .folders: folders
        case .lists: lists
        case .contacts: contacts ? nil : []
        }
    }
}

let scopeExample = #"{"calendars": ["Work"], "folders": "all"}"#
private let scopeShape = #"each key holds a list of names or ids, [] for none, or "all" for every one; "#
    + #"an optional "lists" key names reminder lists the same way, none without it; "#
    + #"an optional "writes": true lets callers change events in those calendars, and with it an optional "#
    + #""sharedEvents": true lets them change and delete events that have other people on them; "#
    + #"an optional "reminderWrites": true, with lists named, lets them change reminders in those lists; "#
    + #"an optional "noteWrites": true, with folders named, lets them create notes in those folders; "#
    + #"an optional "contacts": "all" lets them read every contact, and [] or no key none; "#
    + #"an optional "contactWrites": true, with contacts "all", lets them add contacts and add to them"#

/// Two keys, calendars and folders, each "all" or a list of strings; the optional lists, the same, and
/// none when it is not there; and the optional writes, sharedEvents, reminderWrites and noteWrites, each true or
/// false, sharedEvents true only with writes true, reminderWrites true only with lists named, noteWrites true only
/// with folders named; and the optional contacts, "all" or [], and contactWrites, true only with contacts "all".
/// Anything else is an error.
func parseScopeFile(_ data: Data) throws -> ScopeFile {
    guard let object = try? JSONSerialization.jsonObject(with: data), let keys = object as? [String: Any] else {
        throw IrisError("not a JSON object")
    }
    if let extra = keys.keys.sorted().first(where: { !["calendars", "folders", "lists", "writes", "sharedEvents", "reminderWrites", "noteWrites", "contacts", "contactWrites"].contains($0) }) {
        throw IrisError("unknown key \(extra)")
    }
    // JSON true and 1 both arrive as NSNumber, so the type is checked before the value.
    func flag(_ key: String) throws -> Bool {
        guard let value = keys[key] else { return false }
        guard CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID(), let flag = value as? Bool else {
            throw IrisError("\(key) must be true or false")
        }
        return flag
    }
    let writes = try flag("writes")
    let sharedEvents = try flag("sharedEvents")
    let reminderWrites = try flag("reminderWrites")
    let noteWrites = try flag("noteWrites")
    let contactWrites = try flag("contactWrites")
    if sharedEvents && !writes {
        throw IrisError(#""sharedEvents": true needs "writes": true; without writes it would mean nothing"#)
    }
    func entries(_ key: String) throws -> [String]? {
        guard let value = keys[key] else { throw IrisError("no \(key) key") }
        if value as? String == "all" { return nil }
        guard let list = value as? [Any], let names = list as? [String], list.allSatisfy({ $0 is String }) else {
            throw IrisError("\(key) must be a list of strings or \"all\"")
        }
        return names
    }
    // A file written before reminders came to HTTP has no lists key, and offers what it did then.
    let lists = keys["lists"] == nil ? [] : try entries("lists")
    if reminderWrites && lists?.isEmpty == true {
        throw IrisError(#""reminderWrites": true needs reminder lists in "lists"; without them it would mean nothing"#)
    }
    let folders = try entries("folders")
    if noteWrites && folders?.isEmpty == true {
        throw IrisError(#""noteWrites": true needs note folders in "folders"; without them it would mean nothing"#)
    }
    // Contacts have no groups to choose from: every one, or none.
    let contacts: Bool
    switch keys["contacts"] {
    case nil: contacts = false
    case let value as String where value == "all": contacts = true
    case let value as [Any] where value.isEmpty: contacts = false
    default: throw IrisError(#"contacts must be "all" or [], since contacts are shared whole or not at all"#)
    }
    if contactWrites && !contacts {
        throw IrisError(#""contactWrites": true needs "contacts": "all"; without it it would mean nothing"#)
    }
    return ScopeFile(calendars: try entries("calendars"), folders: folders, lists: lists, writes: writes,
                     sharedEvents: sharedEvents, reminderWrites: reminderWrites, noteWrites: noteWrites, contacts: contacts,
                     contactWrites: contactWrites)
}

/// The file as the menu bar writes it: every key that holds items, "lists" too, and each flag, and "contacts", only when on;
/// keys sorted and one entry to a line, so a person can still read and edit it.
func encodeScopeFile(_ file: ScopeFile) -> Data {
    var keys: [String: Any] = [:]
    for (key, kind) in [("calendars", ScopeKind.calendars), ("folders", .folders), ("lists", .lists)] {
        keys[key] = file[kind].map { $0 as Any } ?? "all"
    }
    for (key, on) in [("writes", file.writes), ("sharedEvents", file.sharedEvents), ("reminderWrites", file.reminderWrites),
                     ("noteWrites", file.noteWrites), ("contactWrites", file.contactWrites)] where on {
        keys[key] = true
    }
    if file.contacts { keys["contacts"] = "all" }
    // Nothing here can fail to encode: strings, lists of strings and booleans.
    let data = try! JSONSerialization.data(withJSONObject: keys, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    return data + Data("\n".utf8)
}

/// What a remote assistant may do in one app, as a row and its submenu show it.
enum ShareLevel {
    case off, readOnly, readWrite

    /// The menu's words for it, the same in a row and in its submenu.
    var title: String {
        switch self {
        case .off: "Off"
        case .readOnly: "Read Only"
        case .readWrite: "Read & Write"
        }
    }
}

/// One click in the menu bar: a row's submenu, its items submenu, or Settings.
enum ScopeTick: Equatable {
    case access(ScopeKind, ShareLevel)  // Off, Read Only or Read & Write
    case all(ScopeKind)                 // All Calendars, All Lists or All Folders
    case item(ScopeKind, String, Bool)  // one calendar, list or folder, by id, on or off
    case remove(ScopeKind, String)      // an entry of the file that names nothing now, as written
    case sharedEvents(Bool)

    var kind: ScopeKind {
        switch self {
        case .access(let kind, _), .all(let kind), .item(let kind, _, _), .remove(let kind, _): kind
        case .sharedEvents: .calendars
        }
    }

    /// Whether the tick needs the kind's items as they are now, with the file and what is remembered as they are:
    /// it changes which items are shared, by id, or turns an app that shares none on again with entries it shared
    /// before.
    func needsListing(_ file: ScopeFile, _ remembered: SharedBefore) -> Bool {
        if kind == .contacts { return false }
        switch self {
        case .item, .remove:
            return true
        case .access(let kind, let level):
            guard level != .off, file[kind] == [], case .entries(let entries) = remembered[kind] else { return false }
            return !entries.isEmpty
        default:
            return false
        }
    }
}

/// What an app shared when it was last turned off.
enum Remembered: Equatable {
    case all
    case entries([String])  // as the scope file had them; none when what was remembered cannot be read
}

/// What each app turned off shared before; an app not here has nothing remembered.
typealias SharedBefore = [ScopeKind: Remembered]

/// The scope file after one tick, `items` being the kind's calendars, lists or folders as they are now, and what
/// is remembered of the apps turned off.
///
/// Off shares none. Read Only and Read & Write leave what an app shares as it is, and set its writes (Calendar's,
/// Reminders' or Notes') off or on. An app that shares none is turned on with everything when nothing is remembered for it, or
/// "all" is; otherwise with the remembered entries that still name items (`restored`), and when none does, it stays
/// off: a remembered selection may shrink, never grow to everything. All is "all". An item ticked while the file
/// says "all" leaves every other item shared; otherwise it is added or taken out. All, or an item, from none turns the
/// app on Read Only. A key an item tick
/// or a removal changes is written by id: each entry that names items becomes their ids, and one that names nothing
/// stays as written, until it is removed on its own.
///
/// The file's rules hold after every tick, and changes need something shared: a tick of Calendar that leaves no
/// calendars turns writes and events with other people off, one of Reminders that leaves no lists turns reminder
/// writes off, one of Notes that leaves no folders note writes. A tick the rules do not allow changes nothing; one app's tick leaves the others' keys as written.
///
/// A tick that leaves an app sharing none (Off, its last item unticked, its last Missing entry removed) remembers its
/// key as it was. Nothing is remembered for an app that shares: what was is forgotten, for every app.
///
/// Contacts are shared whole: Off turns them and their writes off, Read Only on without writes, Read & Write on with
/// them, with nothing remembered; any other tick of Contacts changes nothing.
func applying(_ tick: ScopeTick, to file: ScopeFile, items: [Named],
              remembered: SharedBefore = [:]) -> (file: ScopeFile, remembered: SharedBefore) {
    let kind = tick.kind
    var remembered = remembered.filter { file[$0.key] == [] }
    if kind == .contacts {
        var changed = file
        switch tick {
        case .access(_, let level):
            changed.contacts = level != .off
            changed.contactWrites = level == .readWrite
        default: break
        }
        remembered[.contacts] = nil
        return (changed, remembered)
    }
    var changed = file
    switch tick {
    case .access(_, let level):
        if level == .off {
            changed[kind] = []
        } else if file[kind] == [] {
            switch remembered[kind] {
            case nil, .all:
                changed[kind] = nil
            case .entries(let entries):
                changed[kind] = restored(entries, items)
            }
        }
        switch kind {
        case .calendars: changed.writes = level == .readWrite
        case .lists: changed.reminderWrites = level == .readWrite
        case .folders: changed.noteWrites = level == .readWrite
        case .contacts: break
        }
    case .all:
        changed[kind] = nil
    case .item(_, let id, let on):
        var ids = asIds(file[kind] ?? items.map(\.id), items)
        ids.removeAll { $0 == id }
        if on { ids.append(id) }
        changed[kind] = ids
    case .remove(_, let entry):
        changed[kind] = file[kind].map { asIds($0.filter { $0 != entry }, items) }
    case .sharedEvents(let on):
        changed.sharedEvents = on
    }
    // An app turned on by its items is Read Only, whatever writes a file that shared none said.
    switch tick {
    case .all where file[kind] == [], .item where file[kind] == []:
        switch kind {
        case .calendars: changed.writes = false
        case .lists: changed.reminderWrites = false
        case .folders: changed.noteWrites = false
        case .contacts: break
        }
    default:
        break
    }
    switch kind {
    case .calendars:
        if changed.calendars == [] { changed.writes = false }
        if !changed.writes { changed.sharedEvents = false }
    case .lists:
        if changed.lists == [] { changed.reminderWrites = false }
    case .folders:
        if changed.folders == [] { changed.noteWrites = false }
    case .contacts:
        break
    }
    if changed[kind] != [] {
        remembered[kind] = nil
    } else if file[kind] != [] {
        remembered[kind] = file[kind].map(Remembered.entries) ?? .all
    }
    return (changed, remembered)
}

/// What an app turned on again shares: the remembered entries, read as the file would have been, as the ids of the
/// items they name now; dropped, those that name nothing now, and those `checkedApplying` would refuse as one item's
/// id and another's name. None when nothing is left.
private func restored(_ entries: [String], _ items: [Named]) -> [String] {
    let ids = Set(items.map(\.id))
    var shared = asIds(entries, items).filter(ids.contains)
    while let confusing = shared.first(where: { id in items.contains { $0.name == id && !shared.contains($0.id) } }) {
        shared.removeAll { $0 == confusing }
    }
    return shared
}

/// The entries as the ids of the items they name, each once; one that names nothing stays as written.
private func asIds(_ entries: [String], _ items: [Named]) -> [String] {
    var ids: [String] = []
    for entry in entries {
        let found = pick([entry], from: items, allowed: nil, id: \.id, name: \.name).found ?? []
        for id in found.isEmpty ? [entry] : found.map(\.id) where !ids.contains(id) { ids.append(id) }
    }
    return ids
}

/// `applying`, refused when the key it changes would not mean to a server what the menu showed, `items` being the
/// kind's items listed just now: an entry it adds that names nothing (an item deleted since the menu listed it), or
/// an entry that is one item's id and another's name while that other is not shared, which a server would take
/// for the other should the first be deleted; and an app turned on that stays off, as nothing it shared before can
/// be shared again. Refused, nothing is written and the error says why.
func checkedApplying(_ tick: ScopeTick, to file: ScopeFile, items: [Named],
                     remembered: SharedBefore = [:]) throws -> (file: ScopeFile, remembered: SharedBefore) {
    let changed = applying(tick, to: file, items: items, remembered: remembered)
    let kind = tick.kind
    // Shared whole: nothing named, nothing remembered, nothing to refuse.
    if kind == .contacts { return changed }
    let (noun, things, app) = switch kind {
    case .calendars: ("calendar", "Calendars", "Calendar")
    case .lists: ("reminder list", "Lists", "Reminders")
    case .folders: ("folder", "Folders", "Notes")
    case .contacts: ("contact", "Contacts", "Contacts")
    }
    if case .access(_, let level) = tick, level != .off, changed.file[kind] == [] {
        throw IrisError("None of the \(things.lowercased()) shared before can be shared again, so nothing was changed. "
            + "Choose which to share under Choose \(things).")
    }
    guard let entries = changed.file[kind], entries != file[kind] else { return changed }
    let ids = Set(items.map(\.id))
    let before = Set(file[kind] ?? [])
    if entries.contains(where: { !ids.contains($0) && !before.contains($0) }) {
        throw IrisError("That \(noun) no longer exists, so nothing was changed.")
    }
    let shared = Set(entries)
    if items.contains(where: { shared.contains($0.name) && ids.contains($0.name) && !shared.contains($0.id) }) {
        throw IrisError("One \(noun) is named exactly like another \(noun)'s internal id, so Iris cannot tell them apart "
            + "safely. Rename it in \(app) and try again; nothing was changed.")
    }
    return changed
}

/// Runs `body` holding an exclusive lock that every copy of Iris takes before it reads the scope file to change it,
/// so two changes never overwrite each other. The lock is on a file of its own beside the scope file (beside its
/// target, when the path is a link), <name>.lock, made owner-only and never written or removed: not the scope file,
/// which each write replaces, and not its folder, which a server with writes on holds locked as its state folder.
/// Waits at most `wait` seconds for another copy to finish; never call it on the main thread.
func withScopeLock<T>(_ path: String, wait: Double = 2, _ body: () throws -> T) throws -> T {
    let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    let directory = (target as NSString).deletingLastPathComponent
    do {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    } catch {
        throw IrisError("cannot create \(directory): \(error.localizedDescription)")
    }
    // Nothing is made in a folder others can write in, the lock file included.
    let folder = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard folder >= 0 else { throw IrisError("cannot open \(directory): \(String(cString: strerror(errno)))") }
    defer { close(folder) }
    try checkFolder(folder, directory, "the folder", forbidden: 0o022, only: "writable by you only", fix: "chmod go-w")
    let lockPath = target + ".lock"
    // Non-blocking: something that is not a file at that path is refused below, not waited on.
    let lock = open(lockPath, O_RDONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
    guard lock >= 0 else { throw IrisError("cannot open \(lockPath): \(String(cString: strerror(errno)))") }
    // Closing it releases the lock.
    defer { close(lock) }
    var info = stat()
    guard fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
        throw IrisError("\(lockPath) must be a file of yours")
    }
    let deadline = DispatchTime.now() + wait
    while flock(lock, LOCK_EX | LOCK_NB) != 0 {
        guard errno == EWOULDBLOCK, DispatchTime.now() < deadline else {
            throw IrisError("Another copy of Iris is changing what is shared; try again.")
        }
        usleep(10_000)
    }
    return try body()
}

/// The tick needs the kind's items listed, as it found the files under the lock; nothing was changed.
struct ScopeListingNeeded: Error {
    let kind: ScopeKind
}

/// The points between the writes of a change, where a test can stop it as a crash would.
enum ScopeWriteStep {
    case remembered, written
}

/// One tick to the scope file at `path`, under the lock: the file after it, and whether it was written. A missing
/// file starts from one that shares nothing; a file that cannot be read is never written over, and its problem is
/// the error. `items` are the kind's items as listed just now, nil when not listed: a tick that needs them, as the
/// files are under the lock, throws `ScopeListingNeeded` and changes nothing.
///
/// What the apps turned off shared is kept beside the scope file (`sharedBeforePath`), read and written under the
/// same lock: what a tick remembers is saved before the scope file is written, and what it forgets only after, so a
/// crash between leaves at most a memory for an app that shares, which the next change drops.
func changeScopeFile(_ path: String, _ tick: ScopeTick, items: [Named]?,
                     stop: (ScopeWriteStep) throws -> Void = { _ in }) throws -> (file: ScopeFile, written: Bool) {
    try withScopeLock(path) {
        let current: ScopeFile
        switch loadScopeFile(path) {
        case .missing: current = ScopeFile(calendars: [], folders: [])
        case .file(let file): current = file
        case .broken(let problem): throw IrisError(problem)
        }
        let memoryPath = sharedBeforePath(path)
        let saved = loadSharedBefore(memoryPath)
        let remembered = saved ?? unreadableSharedBefore
        if items == nil && tick.needsListing(current, remembered) { throw ScopeListingNeeded(kind: tick.kind) }
        let changed = try checkedApplying(tick, to: current, items: items ?? [], remembered: remembered)
        let kept = remembered.merging(changed.remembered) { $1 }
        if kept != saved { try writeSharedBefore(kept, to: memoryPath) }
        try stop(.remembered)
        if changed.file != current { try writeScopeFile(changed.file, to: path) }
        try stop(.written)
        // Best effort: what is left is for an app that shares, which the next change drops.
        if changed.remembered != kept { try? writeSharedBefore(changed.remembered, to: memoryPath) }
        return (changed.file, changed.file != current)
    }
}

/// The file beside the scope file's target that keeps what each app shared before it was turned off.
func sharedBeforePath(_ scopePath: String) -> String {
    URL(fileURLWithPath: scopePath).resolvingSymlinksInPath().path + ".shared-before"
}

/// What a memory that cannot be read stands for: something remembered for every app, of which nothing can be shared
/// again, so an app that is off stays off until its items are chosen, never turned on with everything.
let unreadableSharedBefore: SharedBefore = [.calendars: .entries([]), .lists: .entries([]), .folders: .entries([])]

/// What is remembered: nothing when there is no file, as on a first run; nil when the file cannot be read, is a
/// link, or is not one Iris writes. Read without the lock by the menu, which only shows it: each write replaces the file whole.
func loadSharedBefore(_ path: String) -> SharedBefore? {
    var info = stat()
    if lstat(path, &info) != 0 && errno == ENOENT { return [:] }
    guard let data = try? readPrivateFile(path, noun: "memory", recipe: "", limit: scopeFileLimit, followLinks: false),
          let keys = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    var remembered: SharedBefore = [:]
    for (key, value) in keys {
        guard let kind = ScopeKind(key: key) else { return nil }
        if value as? String == "all" {
            remembered[kind] = .all
        } else if let list = value as? [Any], let entries = list as? [String], list.allSatisfy({ $0 is String }) {
            remembered[kind] = .entries(entries)
        } else {
            return nil
        }
    }
    return remembered
}

/// Replaces the memory whole, owner-only, as the scope file is written; a link in its place is replaced itself, and
/// what it leads to left alone.
func writeSharedBefore(_ remembered: SharedBefore, to path: String) throws {
    var keys: [String: Any] = [:]
    for (kind, value) in remembered {
        switch value {
        case .all: keys[kind.key] = "all"
        case .entries(let entries): keys[kind.key] = entries
        }
    }
    let data = try JSONSerialization.data(withJSONObject: keys, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    guard data.count < scopeFileLimit else { throw IrisError("what Iris remembers would be too long to read back") }
    try replacePrivateFile(path, data + Data("\n".utf8), followLinks: false)
}

/// The scope file at a path as the menu bar finds it.
enum ScopeFileState: Equatable {
    case missing
    case file(ScopeFile)
    case broken(String)  // there, but not a scope file a server would read: why, in the server's words
}

func loadScopeFile(_ path: String) -> ScopeFileState {
    var info = stat()
    if lstat(path, &info) != 0 && errno == ENOENT { return .missing }
    do {
        return .file(try readScopeFile(path))
    } catch {
        return .broken("\(error)")
    }
}

/// Replaces the scope file with this one. A missing file is made, and its folder, open to this user only.
func writeScopeFile(_ file: ScopeFile, to path: String) throws {
    let data = encodeScopeFile(file)
    guard data.count <= scopeFileLimit else { throw IrisError("the scope file would be too long for a server to read") }
    try replacePrivateFile(path, data)
}

/// The most of a scope file a server reads.
private let scopeFileLimit = 65536

/// Replaces a scope file that cannot be read with one that shares nothing, after keeping the old one beside it
/// as <name>.broken-<date and time>; that path is returned.
func resetScopeFile(_ path: String, now: Date = Date()) throws -> String {
    let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.dateFormat = "yyyyMMdd-HHmmss"
    let copy = target + ".broken-" + format.string(from: now)
    // A second name for the old file, so the path is never without a file.
    guard link(target, copy) == 0 else {
        throw IrisError("cannot keep a copy of \(target) as \(copy): \(String(cString: strerror(errno)))")
    }
    try writeScopeFile(ScopeFile(calendars: [], folders: []), to: target)
    return copy
}

/// Writes the file whole beside its place, owner-only and without an access control list, then renames it over
/// the old one, so a reader sees the old file or the new, never a part. Links are followed: the file they lead to
/// is replaced. The folder must be this user's and writable by no one else, so no one can put another file in
/// its place; one made here is open to this user only.
private func replacePrivateFile(_ path: String, _ contents: Data, followLinks: Bool = true) throws {
    let target = followLinks ? URL(fileURLWithPath: path).resolvingSymlinksInPath().path : path
    let directory = (target as NSString).deletingLastPathComponent
    do {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    } catch {
        throw IrisError("cannot create \(directory): \(error.localizedDescription)")
    }
    let folder = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard folder >= 0 else { throw IrisError("cannot open \(directory): \(String(cString: strerror(errno)))") }
    defer { close(folder) }
    try checkFolder(folder, directory, "the folder", forbidden: 0o022, only: "writable by you only", fix: "chmod go-w")
    let temporary = target + "." + UUID().uuidString + ".new"
    let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw IrisError("cannot write \(target): \(String(cString: strerror(errno)))") }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var renamed = false
    defer { if !renamed { unlink(temporary) } }
    try makePrivate(descriptor, temporary)
    try file.write(contentsOf: contents)
    guard fsync(descriptor) == 0, rename(temporary, target) == 0 else {
        throw IrisError("cannot write \(target): \(String(cString: strerror(errno)))")
    }
    renamed = true
}

/// Reads the scope file and pins its names to the ids they match now. Only a kind given as a list is
/// looked up, by this binary's own `calendar calendars`, `notes folders` or `reminders lists`, so "all"
/// never asks Notes. Lists "all" asks Reminders once all the same, so missing Reminders access stops the
/// start rather than every call; no lists, or [], never asks Reminders.
func readScope(_ path: String) throws -> HTTPScope {
    try pinScope(try readScopeFile(path), path).http
}

/// The scope file with the items it names as they are now, by id and current name; nil where it says "all".
struct PinnedScope {
    let file: ScopeFile
    let calendars: [Named]?
    let folders: [Named]?
    let lists: [Named]?

    var http: HTTPScope {
        HTTPScope(calendars: calendars.map { Set($0.map(\.id)) }, folders: folders.map { Set($0.map(\.id)) },
                  lists: lists.map { Set($0.map(\.id)) }, writes: file.writes, sharedEvents: file.sharedEvents,
                  reminderWrites: file.reminderWrites, noteWrites: file.noteWrites, contacts: file.contacts,
                  contactWrites: file.contactWrites)
    }
}

/// The scope file as written, or the error the server stops on.
func readScopeFile(_ path: String) throws -> ScopeFile {
    let directory = (path as NSString).deletingLastPathComponent
    let recipe = "create one, for example: mkdir -p \"\(directory)\" && "
        + "(umask 077; echo '\(scopeExample)' > \"\(path)\"); \(scopeShape)"
    let data = try readPrivateFile(path, noun: "scope file", recipe: recipe, limit: scopeFileLimit)
    do {
        return try parseScopeFile(data)
    } catch {
        throw IrisError("\(path): \(error); a scope file looks like \(scopeExample): \(scopeShape)")
    }
}

/// The pinning of `readScope`, with the items' names kept; `listing` runs each lookup, this binary unless given.
func pinScope(_ file: ScopeFile, _ path: String, listing: ([String]) throws -> Data = runIris) throws -> PinnedScope {
    let lists: [Named]?
    if let names = file.lists {
        lists = try pin(names, listing: ["reminders", "lists"], nameKey: "title", noun: "reminder list", path, listing)
    } else {
        _ = try listing(["reminders", "lists"])
        lists = nil
    }
    return PinnedScope(
        file: file,
        calendars: try file.calendars.map { try pin($0, listing: ["calendar", "calendars"], nameKey: "title", noun: "calendar", path, listing) },
        folders: try file.folders.map { try pin($0, listing: ["notes", "folders"], nameKey: "name", noun: "folder", path, listing) },
        lists: lists)
}

struct Named {
    let id: String
    let name: String
}

/// The items named, each once, in the order first named.
private func pin(_ entries: [String], listing: [String], nameKey: String, noun: String, _ path: String,
                 _ run: ([String]) throws -> Data) throws -> [Named] {
    if entries.isEmpty { return [] }
    let output = try run(listing)
    guard let listed = try? JSONSerialization.jsonObject(with: output) as? [[String: Any]] else {
        throw IrisError("cannot read the output of iris \(listing.joined(separator: " "))")
    }
    let items = listed.compactMap { item in
        (item["id"] as? String).map { Named(id: $0, name: item[nameKey] as? String ?? "") }
    }
    let (found, missing) = pick(entries, from: items, allowed: nil, id: \.id, name: \.name)
    guard missing.isEmpty else {
        throw IrisError("\(path): no \(noun) named \(missing.joined(separator: ", ")); see `iris \(listing.joined(separator: " "))`")
    }
    var seen = Set<String>()
    return (found ?? []).filter { seen.insert($0.id).inserted }
}

/// How long the scope may take to pin: the listing waits on Calendar or Notes, and on a permission dialog
/// nobody answers it would wait for ever, with the server not yet listening.
private let scopeDeadline = 60

/// This binary with these arguments, its stdout, or an error with its stderr.
func runIris(_ arguments: [String]) throws -> Data {
    guard let path = executablePath() else { throw IrisError("cannot find the iris binary") }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    let output = Pipe()
    let errors = Pipe()
    process.standardOutput = output
    process.standardError = errors
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    try process.run()
    let identity = identifyChild(process)
    let command = "iris \(arguments.joined(separator: " "))"
    guard let finished = collect(process, identity, output, errors, exited: exited, within: scopeDeadline) else {
        let app = switch arguments.first {
        case "calendar": "Calendar"
        case "reminders": "Reminders"
        default: "Notes"
        }
        throw IrisError("\(command) did not finish within \(scopeDeadline) seconds and was stopped, so the scope file "
            + "could not be pinned and the server did not start. If a permission dialog for \(app) is open on this "
            + "Mac, answer it; if \(app) is not responding, open it; then start again.")
    }
    guard process.terminationStatus == 0 else {
        let message = String(decoding: finished.errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw IrisError("\(command) failed: \(message)")
    }
    return finished.output
}

/// The items a caller's --calendar or --folder values name, matched by id or name, in the order named; a
/// name several items share takes each. Only allowed items can be named: any other comes back in
/// `missing`, exactly as one that does not exist. No values name every allowed item, or nil (everything)
/// when there is no scope.
func pick<Item>(_ tokens: [String], from items: [Item], allowed: Set<String>?,
                id: KeyPath<Item, String>, name: KeyPath<Item, String>) -> (found: [Item]?, missing: [String]) {
    let visible = items.filter { allowed?.contains($0[keyPath: id]) ?? true }
    if tokens.isEmpty { return (allowed == nil ? nil : visible, []) }
    var found: [Item] = []
    var missing: [String] = []
    for token in tokens {
        // An id names that one item, also when another item has it as its name.
        let byId = visible.filter { $0[keyPath: id] == token }
        let hits = byId.isEmpty ? visible.filter { $0[keyPath: name] == token } : byId
        if hits.isEmpty { missing.append(token) } else { found += hits }
    }
    return (found, missing)
}

/// The value of --allowed-calendars, --allowed-folders or --allowed-lists: a JSON array of ids; nil when the
/// option is absent. Ids only, never names: a calendar, folder or list made later under an allowed name stays out.
func allowedIds(_ value: String?, _ option: String) throws -> Set<String>? {
    guard let value else { return nil }
    guard let list = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [Any],
          let ids = list as? [String], list.allSatisfy({ $0 is String }) else {
        throw ValidationError("\(option) takes a JSON array of ids, such as [] or [\"id1\", \"id2\"]")
    }
    return Set(ids)
}

func allowedHelp(_ kind: ScopeKind) -> ArgumentHelp {
    let (things, listing) = switch kind {
    case .calendars: ("calendars and their events", "iris calendar calendars")
    case .folders: ("folders and the notes they show", "iris notes folders")
    case .lists: ("lists and their reminders", "iris reminders lists")
    case .contacts: preconditionFailure("contacts are shared whole: their commands take no scope option")
    }
    return ArgumentHelp("A JSON array of ids from `\(listing)`, as `iris mcp --http` passes them: only these \(things) exist for this command, anything else gets the error for one that does not exist, and a name matches only among these. [] allows none. Default: no limit.",
                        valueName: "ids")
}

extension Tool {
    /// This tool with the scope's ids for its kind right after the command, none where the scope file says
    /// "all". A tool that takes onlyMine also gets --only-mine in its command, and loses the parameter, unless
    /// the scope file says "sharedEvents": true; one that takes notRepeating always gets --not-repeating, and one
    /// that takes notShared --not-shared, and loses the parameter. A tool whose command takes no scope option is refused, never offered unscoped, and so is
    /// one the scope limits that has no option to carry it: a contacts tool when the scope does not share contacts. One
    /// that takes neverAsk always gets --never-ask, and loses the parameter, so a remote call never shows the Contacts
    /// permission dialog.
    func limited(to scope: HTTPScope) throws -> Tool {
        guard let kind = self.scope else {
            throw IrisError("\(name) cannot be limited to the scope file, so it cannot be offered over HTTP")
        }
        var command = self.command
        var parameters = self.parameters
        if let ids = scope.ids(kind) {
            guard let option = kind.option else {
                throw IrisError("\(name) has no option to limit it to the scope file, so it cannot be offered over HTTP")
            }
            let json = String(decoding: try JSONSerialization.data(withJSONObject: ids.sorted(), options: .withoutEscapingSlashes),
                              as: UTF8.self)
            command += [option, json]
        }
        if parameters.contains(where: { $0.name == neverAskParameter.name }) {
            command.append("--never-ask")
            parameters.removeAll { $0.name == neverAskParameter.name }
        }
        if !scope.sharedEvents && parameters.contains(where: { $0.name == onlyMineParameter.name }) {
            command.append("--only-mine")
            parameters.removeAll { $0.name == onlyMineParameter.name }
        }
        if parameters.contains(where: { $0.name == notRepeatingParameter.name }) {
            command.append("--not-repeating")
            parameters.removeAll { $0.name == notRepeatingParameter.name }
        }
        if parameters.contains(where: { $0.name == notSharedParameter.name }) {
            command.append("--not-shared")
            parameters.removeAll { $0.name == notSharedParameter.name }
        }
        return Tool(name: name, description: description, command: command, scope: kind, parameters: parameters)
    }
}
