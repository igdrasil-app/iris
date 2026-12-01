import ArgumentParser
import Foundation

struct NotesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "notes",
        abstract: "Read Apple Notes, and create new ones.",
        discussion: """
            Existing notes are never changed, added to or deleted: Notes' scripting rewrites a note's whole body \
            on any change, and drops its images and turns its checklists into plain bullets.
            """,
        subcommands: [NoteFolders.self, NoteList.self, NoteSearch.self, NoteShow.self, NoteAdd.self]
    )
}

struct NoteFolders: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "folders",
        abstract: "List Notes folders: id, name, account, parent, noteCount.",
        discussion: """
            Every folder of every account, subfolders included. Names can repeat; \
            the id tells folders apart. parent is the id of the folder it sits in, or null at the top of \
            its account or when the folder it sits in is outside --allowed-folders. noteCount is what the \
            folder shows: a note shown in several folders, as a smart folder does, counts in each. The first run asks to let Iris control Notes; a denial is changed \
            under System Settings › Privacy & Security › Automation. Notes gets 30 seconds to answer each request.
            """
    )

    @Option(help: allowedHelp(.folders))
    var allowedFolders: String?

    func validate() throws {
        _ = try allowedIds(allowedFolders, "--allowed-folders")
    }

    func run() async throws {
        let allowed = try allowedIds(allowedFolders, "--allowed-folders")
        let folders = try await MainActor.run { try readFolders(allowed: allowed) }
        try emit(folders)
    }
}

struct FolderInfo: Encodable {
    let id: String
    let name: String
    let account: String
    let parent: String?
    let noteCount: Int

    enum CodingKeys: CodingKey { case id, name, account, parent, noteCount }

    // Written out so a top-level folder carries "parent": null instead of dropping the key.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(account, forKey: .account)
        try container.encode(parent, forKey: .parent)
        try container.encode(noteCount, forKey: .noteCount)
    }
}

// One Apple Event per property, each covering every folder: one event per folder costs ~46 ms.
// The lists line up by index while `every folder` keeps its order; the ids asked for again last
// show that it did (see `unshifted`).
// Without the timeout a stalled Notes holds the call for the default 120 seconds. The timeout is per
// event, so a stalled Notes fails on the first one at 30 s.
private let foldersScript = """
    tell application "Notes"
        with timeout of 30 seconds
            {id of every folder, name of every folder, id of every note of every folder, ¬
                id of container of every folder, ¬
                name of every account, id of every account, id of every folder of every account, ¬
                id of every folder}
        end timeout
    end tell
    """

/// Every folder, or only the allowed ones; a folder whose parent is not allowed then shows parent null.
/// An empty allowed set answers without asking Notes.
@MainActor
private func readFolders(allowed: Set<String>?) throws -> [FolderInfo] {
    if allowed?.isEmpty == true { return [] }
    let parts = items(try runNotesScript(foldersScript))
    guard parts.count == 8 else { throw IrisError("Notes returned \(parts.count) lists for folders, expected 8") }
    let ids = strings(parts[0])
    let names = strings(parts[1])
    let noteLists = items(parts[2])
    let containers = strings(parts[3])
    let accounts = strings(parts[4])
    let accountIds = Set(strings(parts[5]))
    let accountFolders = items(parts[6])
    guard unshifted(ids, strings(parts[7])),
          names.count == ids.count, noteLists.count == ids.count, containers.count == ids.count,
          accountIds.count == accounts.count, accountFolders.count == accounts.count else {
        throw IrisError("Notes changed while folders were read; run again")
    }
    let folderIds = Set(ids)
    let accountOf = accountByFolder(accounts, accountFolders)

    var folders: [FolderInfo] = []
    // A folder outside the scope is skipped before it is checked, so it cannot turn the reply into an error.
    for index in ids.indices where allowed?.contains(ids[index]) ?? true {
        // A folder sits in another folder or, at the top, in its account.
        let container = containers[index]
        guard let account = accountOf[ids[index]],
              folderIds.contains(container) || accountIds.contains(container) else {
            throw IrisError("Notes changed while folders were read; run again")
        }
        folders.append(FolderInfo(id: ids[index], name: names[index], account: account,
                                  parent: folderIds.contains(container) && (allowed?.contains(container) ?? true) ? container : nil,
                                  noteCount: noteLists[index].numberOfItems))
    }
    return folders
}

/// Whether the lists a script read between its first and its last request still line up. Equal counts do
/// not show it: a note added and another removed between two requests keeps every count. So each script
/// asks for the ids again as its last item, and the two must be the same, element for element.
func unshifted(_ first: [String], _ last: [String]) -> Bool {
    first == last
}

/// Folders join their account by id: names repeat across accounts and parents.
private func accountByFolder(_ accounts: [String], _ accountFolders: [NSAppleEventDescriptor]) -> [String: String] {
    var accountOf: [String: String] = [:]
    for (account, folders) in zip(accounts, accountFolders) {
        for id in strings(folders) { accountOf[id] = account }
    }
    return accountOf
}

struct NoteList: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List notes, newest first: id, title, folder, folderId, account, created, modified, locked, shared.",
        discussion: """
            Filters apply first, then notes are sorted by modified, newest first (equal dates by id), then \
            --limit keeps the first ones (default 50). A note shown in several folders is listed once. folder is \
            the folder the note is kept in; --folder lists the notes a folder shows, so a folder that only shows \
            notes kept elsewhere, as a smart folder does, lists them with their own folder. folder, folderId and \
            account are null when Notes names no listed folder for the note, or that folder is outside \
            --allowed-folders. locked: the note is password protected; its title still shows. No note text \
            is listed. The first run asks to let Iris control Notes; a denial is changed under System Settings › \
            Privacy & Security › Automation. Notes gets 30 seconds to answer each request.
            """
    )

    @Option(name: .customLong("folder"), help: "Folder id or name, from `iris notes folders`; repeat for several. A name in several accounts includes each; one that matches nothing is an error. Default: every folder.")
    var folders: [String] = []

    @Option(help: "Only notes modified at or after this time: 2026-10-13 (local midnight), 2026-10-13T09:00 (local time), or ISO 8601 with an offset or Z. Default: any time.")
    var since: String?

    @Option(help: "Only notes whose title contains this text, ignoring case. Default: every note.")
    var title: String?

    @Option(help: "At most this many notes.")
    var limit = 50

    @Option(help: allowedHelp(.folders))
    var allowedFolders: String?

    func validate() throws {
        _ = try since.map(parseDate)
        if title == "" { throw ValidationError("--title must not be empty") }
        if limit < 1 { throw ValidationError("--limit must be at least 1") }
        _ = try allowedIds(allowedFolders, "--allowed-folders")
    }

    func run() async throws {
        let allowed = try allowedIds(allowedFolders, "--allowed-folders")
        let (notes, shown) = try await MainActor.run { try readNotes(withText: false, allowed: allowed) }
        let scope = try resolveFolders(folders, in: shown, allowed: allowed)
        let start = try since.map(parseDate)
        let listed = notes
            .filter { note in
                (scope?.contains(note.id) ?? true)
                    && (start.map { note.modifiedDate >= $0 } ?? true)
                    && (title.map { note.title.range(of: $0, options: .caseInsensitive) != nil } ?? true)
            }
            // Equal dates fall back to the id, so --limit keeps the same notes run to run.
            .sorted { ($0.modifiedDate, $0.id) > ($1.modifiedDate, $1.id) }
            .prefix(limit)
        try emit(Array(listed))
    }
}

struct NoteInfo: Encodable {
    let id: String
    let title: String
    let folder: String?
    let folderId: String?
    let account: String?
    let modifiedDate: Date
    let created: String
    let locked: Bool
    let shared: Bool
    /// The plain text, read only for search and never for a locked note; not part of the output.
    var text: String? = nil

    enum CodingKeys: CodingKey { case id, title, folder, folderId, account, created, modified, locked, shared }

    // Written out so a note no folder shows carries "folder": null instead of dropping the key.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(folder, forKey: .folder)
        try container.encode(folderId, forKey: .folderId)
        try container.encode(account, forKey: .account)
        try container.encode(created, forKey: .created)
        try container.encode(iso(modifiedDate), forKey: .modified)
        try container.encode(locked, forKey: .locked)
        try container.encode(shared, forKey: .shared)
    }
}

/// A folder and the ids of the notes it shows, smart folders included.
struct ShownFolder {
    let id: String
    let name: String
    let noteIds: [String]
}

// The note properties come from app-level `every note`, whose lists line up by index; a note shown in
// several folders appears there once per folder. `id of container` answers missing value, but `container`
// is a reference whose key is the id of the folder the note is kept in. The nested `every note of every
// folder` order differs from the app-level order, so it is only used for membership, never by index.
// The text of every note is the costly list, so only search asks for it; list gets missing value there.
// AppleScript sends the requests in the order written. Which folders show which notes, what the scope is
// decided by, comes after the text and the properties it lets through, so it is never older than them;
// the folder ids, then the note ids, are asked for again last (see `unshifted`). This is not an atomic
// snapshot: a note that leaves the allowed folders and comes back between two requests goes unseen.
private func notesScript(withText: Bool) -> String {
    """
    tell application "Notes"
        with timeout of 30 seconds
            {id of every note, name of every note, creation date of every note, ¬
                modification date of every note, password protected of every note, shared of every note, ¬
                container of every note, \(withText ? "plaintext of every note" : "missing value"), ¬
                name of every account, id of every folder of every account, ¬
                id of every folder, name of every folder, id of every note of every folder, ¬
                id of every folder, id of every note}
        end timeout
    end tell
    """
}

/// Every note, or only those an allowed folder shows, with the folder it is kept in only when that folder
/// is allowed. An empty allowed set answers without asking Notes.
@MainActor
private func readNotes(withText: Bool, allowed: Set<String>?) throws -> ([NoteInfo], [ShownFolder]) {
    if allowed?.isEmpty == true { return ([], []) }
    let parts = items(try runNotesScript(notesScript(withText: withText)))
    guard parts.count == 15 else { throw IrisError("Notes returned \(parts.count) lists for notes, expected 15") }
    let ids = strings(parts[0])
    let names = strings(parts[1])
    let created = items(parts[2])
    let modified = items(parts[3])
    let locked = items(parts[4])
    let shared = items(parts[5])
    let containers = items(parts[6])
    let texts = withText ? items(parts[7]) : []
    let accounts = strings(parts[8])
    let accountFolders = items(parts[9])
    let folderIds = strings(parts[10])
    let folderNames = strings(parts[11])
    let noteLists = items(parts[12])
    guard unshifted(folderIds, strings(parts[13])), unshifted(ids, strings(parts[14])),
          [names.count, created.count, modified.count, locked.count, shared.count, containers.count]
            .allSatisfy({ $0 == ids.count }),
          !withText || texts.count == ids.count,
          folderNames.count == folderIds.count, noteLists.count == folderIds.count,
          accountFolders.count == accounts.count else {
        throw IrisError("Notes changed while notes were read; run again")
    }

    let folders = folderIds.indices.map {
        ShownFolder(id: folderIds[$0], name: folderNames[$0], noteIds: strings(noteLists[$0]))
    }
    let folderName = Dictionary(folders.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    let accountOf = accountByFolder(accounts, accountFolders)
    let inScope = try resolveFolders([], in: folders, allowed: allowed)

    var notes: [NoteInfo] = []
    var seen: Set<String> = []
    // A note outside the scope is skipped before it is checked, so it cannot turn the reply into an error.
    for index in ids.indices where (inScope?.contains(ids[index]) ?? true) && seen.insert(ids[index]).inserted {
        guard let createdDate = created[index].dateValue, let modifiedDate = modified[index].dateValue else {
            throw IrisError("Notes returned a note without a date; run again")
        }
        // The folder the note is kept in, or nil when Notes names no listed folder. Any folder showing the
        // note would be a guess, and possibly a smart one.
        let home = containers[index].forKeyword(AEKeyword(keyAEKeyData))?.stringValue
        let folderId = homeFolder(home, among: folderName, allowed: allowed)
        let isLocked = locked[index].booleanValue
        notes.append(NoteInfo(id: ids[index], title: names[index],
                              folder: folderId.flatMap { folderName[$0] }, folderId: folderId,
                              account: folderId.flatMap { accountOf[$0] },
                              modifiedDate: modifiedDate, created: iso(createdDate),
                              locked: isLocked, shared: shared[index].booleanValue,
                              // Decided here, not by what Notes returns, as in `notes show`.
                              text: withText && !isLocked ? texts[index].stringValue : nil))
    }
    return (notes, folders)
}

/// The ids of the notes the named folders show; nil for every note. Match by id or name: a name in several
/// accounts takes each folder, and a name that matches nothing is an error, never every folder.
/// Under a scope only allowed folders can be named, and no names means every allowed folder: so with no
/// names this is the one rule for which notes are in scope, for list, search and show alike.
func resolveFolders(_ tokens: [String], in folders: [ShownFolder], allowed: Set<String>?) throws -> Set<String>? {
    let (found, missing) = pick(tokens, from: folders, allowed: allowed, id: \.id, name: \.name)
    guard missing.isEmpty else {
        throw IrisError("no folder named \(missing.joined(separator: ", ")); see `iris notes folders`")
    }
    return found.map { Set($0.flatMap(\.noteIds)) }
}

/// The id of the folder a note is kept in, or nil when Notes names no listed folder or it is not allowed.
private func homeFolder(_ home: String?, among folderName: [String: String], allowed: Set<String>?) -> String? {
    home.flatMap { folderName[$0] == nil || !(allowed?.contains($0) ?? true) ? nil : $0 }
}

struct NoteSearch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "search",
        abstract: "Find notes whose title or text contains every given word: id, title, folder, folderId, modified, snippet.",
        discussion: """
            The text is split on whitespace into words; a note matches when every word occurs in its title or \
            its text, anywhere and in any order, as part of a longer word too. Case and diacritics are ignored: \
            cafe finds café and café finds cafe. There is no ranking: matches are sorted by modified, newest \
            first (equal dates by id), then --limit keeps the first ones (default 20). A note shown in several \
            folders is listed once; folder, folderId and --folder mean what they mean in `iris notes list`. \
            snippet is the note's text with every run of whitespace, newlines included, turned into one space: \
            160 characters starting 60 before the first occurrence of the first word, in the order given, that \
            occurs in the text, fewer at the start or end of the text, with no space at either end. snippet is \
            null when the words occur only in the title. A locked note (password protected) is matched on its \
            title only and its snippet is null. Each run reads the text of every note, so it takes longer than \
            `iris notes list`. Text starting with - goes after --: iris notes search -- -word. The first run \
            asks to let Iris control Notes; a denial is changed under System Settings › Privacy & Security › \
            Automation. Notes gets 30 seconds to answer each request.
            """
    )

    @Argument(help: "The words to find, in one argument: quote several words.")
    var text: String

    @Option(name: .customLong("folder"), help: "Folder id or name, from `iris notes folders`; repeat for several. A name in several accounts includes each; one that matches nothing is an error. Default: every folder.")
    var folders: [String] = []

    @Option(help: "At most this many notes.")
    var limit = 20

    @Option(help: allowedHelp(.folders))
    var allowedFolders: String?

    func validate() throws {
        // No words would match every note.
        if words.isEmpty { throw ValidationError("the search text must contain a word") }
        if limit < 1 { throw ValidationError("--limit must be at least 1") }
        _ = try allowedIds(allowedFolders, "--allowed-folders")
    }

    private var words: [String] { text.split(whereSeparator: \.isWhitespace).map(String.init) }

    func run() async throws {
        let allowed = try allowedIds(allowedFolders, "--allowed-folders")
        let (notes, shown) = try await MainActor.run { try readNotes(withText: true, allowed: allowed) }
        let scope = try resolveFolders(folders, in: shown, allowed: allowed)
        let found = notes
            .filter { note in
                (scope?.contains(note.id) ?? true)
                    && words.allSatisfy { word in
                        note.title.range(of: word, options: searchOptions) != nil
                            || note.text?.range(of: word, options: searchOptions) != nil
                    }
            }
            .sorted { ($0.modifiedDate, $0.id) > ($1.modifiedDate, $1.id) }
            .prefix(limit)
        try emit(found.map { NoteMatch(note: $0, snippet: snippet(of: $0.text, around: words)) })
    }
}

private let searchOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

/// The text with whitespace runs collapsed, cut to 160 characters starting 60 before the first word, in query
/// order, that occurs in it, then trimmed. A word holds no whitespace, so collapsing moves none of its occurrences.
private func snippet(of text: String?, around words: [String]) -> String? {
    guard let text else { return nil }
    let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard let hit = words.lazy.compactMap({ flat.range(of: $0, options: searchOptions) }).first else { return nil }
    let start = flat.index(hit.lowerBound, offsetBy: -60, limitedBy: flat.startIndex) ?? flat.startIndex
    let end = flat.index(start, offsetBy: 160, limitedBy: flat.endIndex) ?? flat.endIndex
    // Only the spaces the collapse put in: `.whitespaces` would also strip a zero-width space a word may hold.
    return flat[start..<end].trimmingCharacters(in: CharacterSet(charactersIn: " "))
}

struct NoteMatch: Encodable {
    let note: NoteInfo
    let snippet: String?

    enum CodingKeys: CodingKey { case id, title, folder, folderId, modified, snippet }

    // Written out so null fields keep their keys.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(note.id, forKey: .id)
        try container.encode(note.title, forKey: .title)
        try container.encode(note.folder, forKey: .folder)
        try container.encode(note.folderId, forKey: .folderId)
        try container.encode(iso(note.modifiedDate), forKey: .modified)
        try container.encode(snippet, forKey: .snippet)
    }
}

struct NoteShow: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Show one note: id, title, folder, folderId, account, created, modified, locked, shared, body, attachments.",
        discussion: """
            The id comes from `iris notes list`. body is the note's plain text. attachments are the names of \
            its attachments, null for one Notes gives no name. folder, folderId and account are null when \
            Notes names no listed folder for the note, or that folder is outside --allowed-folders. A locked \
            note (password protected) prints locked: true and null for body, html and attachments, even when it is unlocked in Notes. --html adds html, the \
            note's HTML body, which can be large. An id that is not a note id is a usage error; a note id \
            that matches no note is an error. The first run asks to let Iris control Notes; a denial is \
            changed under System Settings › Privacy & Security › Automation. Notes gets 30 seconds to answer \
            each request.
            """
    )

    @Argument(help: "Note id, from `iris notes list`.")
    var id: String

    @Flag(help: "Add html, the note's HTML body.")
    var html = false

    @Option(help: allowedHelp(.folders))
    var allowedFolders: String?

    func validate() throws {
        guard isNoteId(id) else { throw ValidationError("not a note id; note ids come from `iris notes list`") }
        _ = try allowedIds(allowedFolders, "--allowed-folders")
    }

    func run() async throws {
        let allowed = try allowedIds(allowedFolders, "--allowed-folders")
        let note = try await MainActor.run { () throws -> NoteDetail in
            guard let allowed else { return try readNote(id, html: html, allowed: nil) }
            // A note no allowed folder shows is not looked at: it fails as a note that does not exist.
            guard try shownNotes(allowed).contains(id) else { throw noSuchNote(id) }
            let read = Result { try readNote(id, html: html, allowed: allowed) }
            // Asked again once the note is read, so a note moved out while it was read is not shown either,
            // nor its read error. Not an atomic snapshot: one that leaves and comes back in between goes unseen.
            guard try shownNotes(allowed).contains(id) else { throw noSuchNote(id) }
            return try read.get()
        }
        try emit(note)
    }
}

private func noSuchNote(_ id: String) -> IrisError {
    IrisError("no note with id \(id); see `iris notes list`")
}

// Which notes each folder shows, for a limited `notes show`. A fixed script: no caller text goes in.
private let shownFoldersScript = """
    tell application "Notes"
        with timeout of 30 seconds
            {id of every folder, name of every folder, id of every note of every folder, id of every folder}
        end timeout
    end tell
    """

/// The ids of the notes the allowed folders show. An empty allowed set answers without asking Notes.
@MainActor
private func shownNotes(_ allowed: Set<String>) throws -> Set<String> {
    if allowed.isEmpty { return [] }
    let parts = items(try runNotesScript(shownFoldersScript))
    guard parts.count == 4 else { throw IrisError("Notes returned \(parts.count) lists for folders, expected 4") }
    let ids = strings(parts[0])
    let names = strings(parts[1])
    let noteLists = items(parts[2])
    guard unshifted(ids, strings(parts[3])), names.count == ids.count, noteLists.count == ids.count else {
        throw IrisError("Notes changed while folders were read; run again")
    }
    let folders = ids.indices.map { ShownFolder(id: ids[$0], name: names[$0], noteIds: strings(noteLists[$0])) }
    return try resolveFolders([], in: folders, allowed: allowed) ?? []
}

/// The id is pasted into the script, so it must be exactly the form Notes prints, nothing more.
private func isNoteId(_ id: String) -> Bool {
    id.wholeMatch(of: #/x-coredata://[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}/ICNote/p[0-9]+/#) != nil
}

struct NoteDetail: Encodable {
    let id: String
    let title: String
    let folder: String?
    let folderId: String?
    let account: String?
    let created: String
    let modified: String
    let locked: Bool
    let shared: Bool
    let body: String?
    let showsHtml: Bool
    let html: String?
    let attachments: [String?]?

    enum CodingKeys: CodingKey { case id, title, folder, folderId, account, created, modified, locked, shared, body, html, attachments }

    // Written out so empty fields carry null instead of dropping the key; html is left out unless asked for.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(folder, forKey: .folder)
        try container.encode(folderId, forKey: .folderId)
        try container.encode(account, forKey: .account)
        try container.encode(created, forKey: .created)
        try container.encode(modified, forKey: .modified)
        try container.encode(locked, forKey: .locked)
        try container.encode(shared, forKey: .shared)
        try container.encode(body, forKey: .body)
        if showsHtml { try container.encode(html, forKey: .html) }
        try container.encode(attachments, forKey: .attachments)
    }
}

// `note id` is resolved once; each property after it is one Apple Event. Only a lookup that finds no note
// answers missing value; any other error still fails. A locked note is never asked for its text or
// attachments. The folder lists join the note's container to a
// folder name and account, as `notes list` does; the folder ids are asked for again last (see `unshifted`).
private func noteScript(_ id: String, html: Bool) -> String {
    """
    tell application "Notes"
        with timeout of 30 seconds
            try
                set theNote to note id "\(id)"
            on error number -1728
                return missing value
            end try
            set isLocked to password protected of theNote
            set {theText, theHtml, theNames} to {missing value, missing value, missing value}
            if not isLocked then
                set {theText, theHtml, theNames} to {plaintext of theNote, ¬
                    \(html ? "body of theNote" : "missing value"), name of every attachment of theNote}
            end if
            {name of theNote, creation date of theNote, modification date of theNote, ¬
                isLocked, shared of theNote, container of theNote, theText, theHtml, theNames, ¬
                id of every folder, name of every folder, name of every account, id of every folder of every account, ¬
                id of every folder}
        end timeout
    end tell
    """
}

@MainActor
private func readNote(_ id: String, html: Bool, allowed: Set<String>?) throws -> NoteDetail {
    let result = try runNotesScript(noteScript(id, html: html))
    guard result.descriptorType == typeAEList else { throw noSuchNote(id) }
    let parts = items(result)
    guard parts.count == 14 else { throw IrisError("Notes returned \(parts.count) items for a note, expected 14") }
    let folderIds = strings(parts[9])
    let folderNames = strings(parts[10])
    let accounts = strings(parts[11])
    let accountFolders = items(parts[12])
    guard let created = parts[1].dateValue, let modified = parts[2].dateValue, unshifted(folderIds, strings(parts[13])),
          folderNames.count == folderIds.count, accountFolders.count == accounts.count else {
        throw IrisError("Notes changed while the note was read; run again")
    }
    let folderName = Dictionary(zip(folderIds, folderNames), uniquingKeysWith: { first, _ in first })
    let home = parts[5].forKeyword(AEKeyword(keyAEKeyData))?.stringValue
    let folderId = homeFolder(home, among: folderName, allowed: allowed)
    // Decided here, not by what Notes returns: once the note is unlocked in Notes, Notes hands out its text.
    let locked = parts[3].booleanValue
    return NoteDetail(id: id, title: parts[0].stringValue ?? "",
                      folder: folderId.flatMap { folderName[$0] }, folderId: folderId,
                      account: folderId.flatMap { accountByFolder(accounts, accountFolders)[$0] },
                      created: iso(created), modified: iso(modified),
                      locked: locked, shared: parts[4].booleanValue,
                      body: locked ? nil : parts[6].stringValue,
                      showsHtml: html, html: locked ? nil : parts[7].stringValue,
                      attachments: locked ? nil : items(parts[8]).map(\.stringValue))
}

/// NSAppleScript must run on the main thread: off it the reply never arrives and the call hangs with no timeout.
/// The source is a fixed string; the only caller text ever put in is a note id that passed `isNoteId`.
/// `notes add` passes its text as Apple Event parameters instead (`createNote`).
@MainActor
func runNotesScript(_ source: String) throws -> NSAppleEventDescriptor {
    guard let script = NSAppleScript(source: source) else { throw IrisError("the Notes script does not compile") }
    var error: NSDictionary?
    let result = script.executeAndReturnError(&error)
    if let error { throw notesError(error) }
    return result
}

struct NoteAdd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add",
        abstract: "Create a note from plain text. Prints it as `iris notes show` does.",
        discussion: """
            --title is the note's first line, which Notes takes as its name; --body follows it, one line of the \
            note per line of the text, an empty line kept, one line break at its end dropped. The text is stored \
            as written: Iris escapes it, so HTML or markup in it is shown as typed, never as formatting; a tab \
            becomes four spaces, as Notes keeps no tabs. --folder must name one folder: a name several folders \
            share is refused, so give the id from `iris notes folders`. Refused, with nothing created: Recently \
            Deleted, known by its name in any language Notes has at the top of an account, so a folder of yours \
            there with such a name is refused too, and every folder at the top of an account when Notes' names \
            for it cannot be read on this macOS (then choose a folder inside one); a smart folder (one that shows notes by Iris, an empty one by \
            Notes itself, whose error then reads as an unconfirmed note); a folder of an account other than \
            iCloud or On My Mac; and with --not-shared, a folder shared with other people, itself or through a \
            folder it is in. Existing notes are never changed, added to or deleted.

            Once the note is sent to Notes, an error says whether it may have been created: then check the \
            notes in that folder (`iris notes list --folder`) before adding it again, never add it again blindly.

            The first run asks to let Iris control Notes; a denial is changed under System Settings › Privacy & \
            Security › Automation. Each request to Notes has its own limit: 10 seconds for the folder list and 30 \
            for the folder check, both before anything is made, so a slow Notes fails with nothing made; 30 for \
            the make; and 30 for each request that reads the note back.
            """
    )

    @Option(help: "Folder id or name, from `iris notes folders`. Required. Must name one folder.")
    var folder: String

    @Option(help: "Title: the note's first line. Required; not empty or only whitespace, and one line.")
    var title: String

    @Option(help: "The text after the title, plain text; line breaks start new lines. An empty string means none. Default: none.")
    var body: String?

    @Flag(name: .customLong("not-shared"), help: "Refuse, with nothing created, a folder shared with other people. Default: off.")
    var notShared = false

    @Option(help: allowedHelp(.folders))
    var allowedFolders: String?

    func validate() throws {
        if title.allSatisfy(\.isWhitespace) { throw ValidationError("--title must not be empty or only whitespace") }
        if title.contains(where: \.isNewline) { throw ValidationError("--title must be one line; put the rest in --body") }
        _ = try allowedIds(allowedFolders, "--allowed-folders")
    }

    func run() async throws {
        let allowed = try allowedIds(allowedFolders, "--allowed-folders")
        let note = try await MainActor.run { () throws -> NoteDetail in
            let script = try addNoteScript()
            let folders = try addFolders(allowed: allowed)
            let (found, missing) = pick([folder], from: folders, allowed: allowed, id: \.id, name: \.name)
            guard missing.isEmpty, let found, let target = found.first else { throw noSuchFolder(folder) }
            guard found.count == 1 else {
                throw IrisError.refusal("\(found.count) folders are named \(folder); give the id of one, from `iris notes folders`")
            }
            // Another kind of account (IMAP) names its folders and notes otherwise, and a note made there could not be
            // read back by its id.
            guard isNoteFolderId(target.id) else {
                throw IrisError.refusal("notes can be added only to iCloud or On My Mac folders, and \(target.name) is in "
                    + "another kind of account; nothing was created")
            }
            // A folder deleted since it was listed answers as one that never was.
            guard let facts = try folderFacts(script, target.id) else { throw noSuchFolder(folder) }
            if let refusal = addRefusal(target, facts, notShared: notShared) { throw IrisError.refusal(refusal) }
            // From here on the note may exist: no error may invite creating it again.
            let id = try createNote(script, in: target.id, html: noteHTML(title: title, body: body), folder: target.name)
            return try readBack(id, in: target, scoped: allowed != nil) { try readNote($0, html: false, allowed: allowed) }
        }
        try emit(note)
    }
}

/// What a folder is, as `addRefusal` needs it: whether it or a folder it sits in is shared, and the folder each note
/// it shows is kept in, nil where Notes gave no key.
struct FolderFacts {
    let shared: Bool
    let homes: [String?]
}

/// Why a note may not be added to this folder, or nil: Recently Deleted, at the top of its account (`DeletedFolderNames`),
/// and every folder there when its names cannot be read; a smart folder, which shows notes kept elsewhere; one whose
/// notes cannot all be placed; and with `notShared`, one shared with other people, itself or through a folder it sits in.
func addRefusal(_ folder: AddFolder, _ facts: FolderFacts, notShared: Bool,
                deletedNames: DeletedFolderNames = recentlyDeletedNames) -> String? {
    if folder.topLevel && deletedNames == .unknown {
        return "Iris cannot tell Recently Deleted from other folders on this macOS, so adding to a folder at the top of "
            + "an account is refused; choose a folder inside one. Nothing was created."
    }
    if folder.topLevel && deletedNames.mayBe(folder.name) {
        return "\(folder.name) is where Notes keeps deleted notes, and a note added there would be deleted; nothing was created"
    }
    if facts.homes.contains(where: { $0 == nil }) {
        return "could not tell whether \(folder.name) is a smart folder; nothing was created"
    }
    if facts.homes.contains(where: { $0 != folder.id }) {
        return "\(folder.name) is a smart folder: it shows notes kept in other folders and cannot hold one of its own; "
            + "nothing was created"
    }
    if notShared && facts.shared {
        return "this folder is shared with other people; adding notes to a shared folder is not available here — "
            + "add it on the Mac. Nothing was created."
    }
    return nil
}

/// The note just created, read back with `read`; every error says it was created and not to create it again, and
/// none passes on the read's own words, which can ask for a run again. Under a scope a note kept outside the folder
/// asked for is not named: its id and folder may be outside the scope.
func readBack(_ id: String, in folder: AddFolder, scoped: Bool, read: (String) throws -> NoteDetail) throws -> NoteDetail {
    let note: NoteDetail
    do {
        note = try read(id)
    } catch {
        throw IrisError("the note \(id) was created but could not be read back; do not create it again: check the "
            + "notes before adding anything again")
    }
    guard note.folderId == folder.id else {
        if scoped {
            throw IrisError("a note was created, but Notes keeps it outside \(folder.name); do not create it again, "
                + "and check it on the Mac")
        }
        throw IrisError("the note \(id) was created, but Notes keeps it in \(note.folder ?? "no listed folder") "
            + "(\(note.folderId ?? "no id")), not in \(folder.name); do not create it again")
    }
    return note
}

/// A folder of an iCloud or On My Mac account, in the form Notes prints; another kind of account (IMAP) has others.
private func isNoteFolderId(_ id: String) -> Bool {
    id.wholeMatch(of: #/x-coredata://[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}/ICFolder/p[0-9]+/#) != nil
}

func noSuchFolder(_ token: String) -> IrisError {
    IrisError.refusal("no folder named \(token); see `iris notes folders`")
}

/// The note's HTML as Notes writes it: one div per line, the title first; an empty line a div with a line break.
func noteHTML(title: String, body: String?) -> String {
    // A line ends at a Character that is a line break: "\r\n" is one, and no other scalar joins one.
    // An empty body is none, not an empty line; a body that ends with a line break ends there, with no empty line after.
    var text = body ?? ""
    if text.last?.isNewline == true { text.removeLast() }
    let bodyLines = text.isEmpty ? [] : text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    return ([title] + bodyLines).map { line in
        line.isEmpty ? "<div><br></div>" : "<div>" + escapedLine(line) + "</div>"
    }.joined()
}

/// Every scalar HTML reads as markup escaped, one by one: a grapheme cluster can hold a "<" with a mark on it,
/// which a Character comparison would miss. A space HTML would collapse, at either end of the line or after a space or
/// tab, is a no-break space; a tab, which Notes turns into one space, is four.
private func escapedLine(_ line: String) -> String {
    let scalars = Array(line.unicodeScalars)
    var escaped = ""
    for (index, scalar) in scalars.enumerated() {
        switch scalar {
        case "&": escaped += "&amp;"
        case "<": escaped += "&lt;"
        case ">": escaped += "&gt;"
        case "\"": escaped += "&quot;"
        case "'": escaped += "&#39;"
        case "\t": escaped += "&nbsp;&nbsp;&nbsp;&nbsp;"
        case " " where index == 0 || index == scalars.count - 1 || scalars[index - 1] == " " || scalars[index - 1] == "\t":
            escaped += "&nbsp;"
        default: escaped.unicodeScalars.append(scalar)
        }
    }
    return escaped
}

/// A folder as `notes add` resolves it: whether it sits at the top of its account, where Recently Deleted is.
struct AddFolder {
    let id: String
    let name: String
    let topLevel: Bool
}

// What `notes add` needs to find the folder, without the notes of every folder that `notes folders` counts.
// A fixed script: no caller text goes in. The folder ids are asked for again last (see `unshifted`).
// 10 seconds: a slow Notes fails here, before anything is made, well inside a tool's 60.
private let addFoldersScript = """
    tell application "Notes"
        with timeout of 10 seconds
            {id of every folder, name of every folder, id of container of every folder, id of every account, ¬
                id of every folder}
        end timeout
    end tell
    """

@MainActor
private func addFolders(allowed: Set<String>?) throws -> [AddFolder] {
    if allowed?.isEmpty == true { return [] }
    let parts = items(try runNotesScript(addFoldersScript))
    guard parts.count == 5 else { throw IrisError("Notes returned \(parts.count) lists for folders, expected 5") }
    let ids = strings(parts[0])
    let names = strings(parts[1])
    let containers = strings(parts[2])
    let accounts = Set(strings(parts[3]))
    guard unshifted(ids, strings(parts[4])), names.count == ids.count, containers.count == ids.count else {
        throw IrisError("Notes changed while folders were read; run again")
    }
    return ids.indices.filter { allowed?.contains(ids[$0]) ?? true }
        .map { AddFolder(id: ids[$0], name: names[$0], topLevel: accounts.contains(containers[$0])) }
}

/// How Notes names its Recently Deleted folder, which its scripting tells from other folders by nothing else, in every
/// language, as Notes can run in one of its own. Unknown when either of Notes' tables cannot be read or names it
/// nowhere: then no folder at the top of an account can be told from it.
enum DeletedFolderNames: Equatable {
    case known(Set<String>)
    case unknown

    /// Whether a folder at the top of its account with this name may be Recently Deleted. A folder of yours with such
    /// a name is refused too, which is safe.
    func mayBe(_ name: String) -> Bool {
        guard case .known(let names) = self else { return true }
        return names.contains(name)
    }
}

/// The names from both of Notes' tables, each language to key to text. NotesShared's has the folder's name under the
/// key "Recently Deleted". Notes.app's has no such key, and words it otherwise in some languages ("Suppressions
/// récentes" beside "Suppr. récentes"): its names are taken from the sentences whose English names Recently Deleted
/// and that quote one thing only, the folder (a sentence that quotes two also quotes the Notes folder).
func deletedFolderNames(shared: [String: Any]?, app: [String: Any]?) -> DeletedFolderNames {
    guard let shared, let app, let english = app["en"] as? [String: Any] else { return .unknown }
    var fromShared: Set<String> = []
    for case let strings as [String: Any] in shared.values {
        if let name = strings["Recently Deleted"] as? String { fromShared.insert(name) }
    }
    let keys = english.filter { ($0.value as? String)?.contains("Recently Deleted") == true }.map(\.key)
    var fromApp: Set<String> = []
    for case let strings as [String: Any] in app.values {
        for case let sentence as String in keys.compactMap({ strings[$0] }) {
            let quoted = sentence.matches(of: #/[«„“"「『‘‚‹]([^«»„“”"「」『』‘’‚‹›]+)[»“”"」』’‘›]/#)
            if quoted.count == 1 { fromApp.insert(quoted[0].1.trimmingCharacters(in: .whitespaces)) }
        }
    }
    guard fromShared.contains("Recently Deleted"), !fromApp.isEmpty else { return .unknown }
    return .known(fromShared.union(fromApp))
}

let recentlyDeletedNames: DeletedFolderNames = {
    func table(_ path: String) -> [String: Any]? {
        FileManager.default.contents(atPath: path)
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
    }
    return deletedFolderNames(
        shared: table("/System/Library/PrivateFrameworks/NotesShared.framework/Versions/A/Resources/Localizable.loctable"),
        app: table("/System/Applications/Notes.app/Contents/Resources/Localizable.loctable"))
}()

// Compiled once per run; the folder id and the HTML arrive as Apple Event parameters of a handler, never as source.
// Only a folder Notes cannot find answers missing value, and only before anything is made.
private let addNoteSource = """
    on folderFacts(folderId)
        tell application "Notes"
            with timeout of 30 seconds
                try
                    set theFolder to folder id folderId
                    set isShared to shared of theFolder
                on error number -1728
                    return missing value
                end try
                -- A subfolder of a shared folder can say it is not shared itself: each folder up to the account counts.
                set current to theFolder
                repeat
                    set holder to container of current
                    if class of holder is not folder then exit repeat
                    if shared of holder then set isShared to true
                    set current to holder
                end repeat
                return {isShared, container of every note of theFolder}
            end timeout
        end tell
    end folderFacts

    on addNote(folderId, theHtml)
        tell application "Notes"
            with timeout of 30 seconds
                return id of (make new note at folder id folderId with properties {body:theHtml})
            end timeout
        end tell
    end addNote
    """

@MainActor
private func addNoteScript() throws -> NSAppleScript {
    var error: NSDictionary?
    guard let script = NSAppleScript(source: addNoteSource), script.compileAndReturnError(&error) else {
        throw error.map(notesError) ?? IrisError("the Notes script does not compile")
    }
    return script
}

/// A four-character code, as the Apple Event headers write them; the AppleScript ones are in Carbon, not imported.
private func fourCharCode(_ code: String) -> FourCharCode {
    code.utf8.reduce(0) { $0 << 8 | FourCharCode($1) }
}

private let appleScriptSuite = fourCharCode("ascr")      // kASAppleScriptSuite
private let subroutineEvent = fourCharCode("psbr")       // kASSubroutineEvent
private let subroutineName = fourCharCode("snam")        // keyASSubroutineName
private let missingValue = fourCharCode("msng")          // cMissingValue

/// Calls one handler of the compiled script, on the main thread as `runNotesScript` does and for the same reason:
/// the subroutine event, the handler's name in lower case, its parameters a list. The result, or the error as
/// Notes gave it.
@MainActor
private func callHandler(_ script: NSAppleScript, _ name: String, _ parameters: [String]) -> (NSAppleEventDescriptor, NSDictionary?) {
    let event = NSAppleEventDescriptor(eventClass: appleScriptSuite, eventID: subroutineEvent,
                                       targetDescriptor: .currentProcess(), returnID: AEReturnID(kAutoGenerateReturnID),
                                       transactionID: AETransactionID(kAnyTransactionID))
    event.setDescriptor(NSAppleEventDescriptor(string: name.lowercased()), forKeyword: subroutineName)
    let list = NSAppleEventDescriptor.list()
    for (index, parameter) in parameters.enumerated() {
        list.insert(NSAppleEventDescriptor(string: parameter), at: index + 1)
    }
    event.setParam(list, forKeyword: AEKeyword(keyDirectObject))
    var error: NSDictionary?
    return (script.executeAppleEvent(event, error: &error), error)
}

/// Whether the folder or one it sits in is shared, and the folders the notes it shows are kept in; nil when Notes
/// finds no folder.
@MainActor
private func folderFacts(_ script: NSAppleScript, _ folderId: String) throws -> FolderFacts? {
    let (result, error) = callHandler(script, "folderFacts", [folderId])
    if let error {
        if (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue == -1712 {
            throw IrisError.refusal("Notes was slow to answer while Iris checked the folder, and nothing was made; try again "
                + "once Notes responds")
        }
        throw notesError(error)
    }
    if result.descriptorType == typeType && result.typeCodeValue == missingValue { return nil }
    let parts = items(result)
    guard parts.count == 2 else { throw IrisError("Notes returned \(parts.count) items for a folder, expected 2") }
    return FolderFacts(shared: parts[0].booleanValue,
                       homes: items(parts[1]).map { $0.forKeyword(AEKeyword(keyAEKeyData))?.stringValue })
}

/// The new note's id. Once the event is sent the note may exist, so every error says so.
@MainActor
private func createNote(_ script: NSAppleScript, in folderId: String, html: String, folder: String) throws -> String {
    let (result, error) = callHandler(script, "addNote", [folderId, html])
    if let error { throw unconfirmedNote(folder: folder, reason: addFailure(error)) }
    // The id is pasted into the script that reads the note back, so it must be a note id and nothing more.
    guard let id = result.stringValue, isNoteId(id) else {
        throw unconfirmedNote(folder: folder, reason: "Notes did not return the new note's id")
    }
    return id
}

/// Why the make event failed, in Iris's own words and Notes' error number only: Notes' message could ask for a run again.
func addFailure(_ error: NSDictionary) -> String {
    let number = (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue
    switch number {
    case -1743: return "Iris may not control Notes; \(notesAutomationFix)"
    case -1712: return "Notes did not answer within 30 seconds"
    default: return "Notes reported error \(number.map(String.init) ?? "with no number")"
    }
}

/// The error for a note sent to Notes whose creation is not confirmed.
func unconfirmedNote(folder: String, reason: String) -> IrisError {
    IrisError("the note may have been created in \(folder), but Notes did not confirm it (\(reason)); check the notes "
        + "in \(folder) (iris notes list, or the notes or search_notes tool) before adding it again")
}

let notesAutomationFix = "turn on Notes under Iris in System Settings › Privacy & Security › Automation"

/// Whether Iris may control Notes. Without ask it never prompts and never launches Notes;
/// with ask it shows the dialog when there is none yet and blocks until the person answers.
func notesPermission(ask: Bool = false) -> String {
    let notes = NSAppleEventDescriptor(bundleIdentifier: "com.apple.Notes")
    let code = withExtendedLifetime(notes) {
        AEDeterminePermissionToAutomateTarget(notes.aeDesc, typeWildCard, typeWildCard, ask)
    }
    switch Int(code) {
    case Int(noErr): return "granted"
    case errAEEventNotPermitted: return "denied"
    case errAEEventWouldRequireUserConsent: return "not determined"
    case procNotFound: return "unknown (Notes not running)"
    default: return "unknown (\(code))"
    }
}

private func notesError(_ error: NSDictionary) -> IrisError {
    let number = (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue
    let message = error[NSAppleScript.errorMessage] as? String ?? ""
    switch number {
    case -1743:
        return IrisError.refusal("Iris may not control Notes; \(notesAutomationFix)")
    case -1712:
        return IrisError("Notes did not answer in time; if a permission dialog was open, answer it and run this again")
    default:
        let code = number.map(String.init) ?? "unknown"
        return IrisError("Notes error \(code): \(message.isEmpty ? "no message" : message)")
    }
}

/// The items of an Apple Event list, which counts from 1.
private func items(_ list: NSAppleEventDescriptor) -> [NSAppleEventDescriptor] {
    (0..<list.numberOfItems).compactMap { list.atIndex($0 + 1) }
}

private func strings(_ list: NSAppleEventDescriptor) -> [String] {
    items(list).map { $0.stringValue ?? "" }
}
