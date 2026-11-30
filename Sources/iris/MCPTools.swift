import Foundation

// Each tool is one calendar, notes, reminders or contacts command. The table below is the only place a tool's parameters
// live: it produces the JSON schema the host reads and the command line the call runs, so
// a new command option needs a new row here to reach MCP.

struct Tool {
    let name: String
    let description: String
    let command: [String]
    /// Which part of the scope limits the command; nil for none, and then the tool cannot be offered over HTTP,
    /// write_budget aside, which is no command.
    let scope: ScopeKind?
    let parameters: [Parameter]

    var definition: [String: Any] {
        var schema: [String: Any] = ["type": "object", "additionalProperties": false]
        if !parameters.isEmpty {
            schema["properties"] = Dictionary(uniqueKeysWithValues: parameters.map { ($0.name, $0.schema) })
        }
        let required = parameters.filter(\.required).map(\.name)
        if !required.isEmpty { schema["required"] = required }
        return ["name": name, "description": description, "inputSchema": schema]
    }

    func argv(_ arguments: [String: Any]) throws -> [String] {
        if let unknown = arguments.keys.first(where: { key in !parameters.contains { $0.name == key } }) {
            throw IrisError("unknown parameter \(unknown); \(name) takes \(parameters.map(\.name).joined(separator: ", "))")
        }
        var options: [String] = []
        var positionals: [String] = []
        for parameter in parameters {
            guard let value = arguments[parameter.name], !(value is NSNull) else {
                if parameter.required { throw IrisError("\(parameter.name) is required") }
                continue
            }
            if parameter.kind == .positional {
                positionals += try parameter.arguments(for: value)
            } else {
                options += try parameter.arguments(for: value)
            }
        }
        // After "--" every word is a value, so an id of "--help" is looked up, not obeyed.
        return command + options + (positionals.isEmpty ? [] : ["--"] + positionals)
    }
}

struct Parameter {
    enum Kind {
        case string, integer, strings, integers
        case flag           // true adds --flag
        case toggle         // true adds --flag, false adds --no-flag
        case positional     // a bare argument, no option name
    }

    let name: String
    let kind: Kind
    let description: String
    /// The option name when it differs from `name`, as in calendars → --calendar.
    var flag: String? = nil
    var required = false
    var choices: [String]? = nil

    var schema: [String: Any] {
        var schema: [String: Any] = ["description": description]
        switch kind {
        case .string, .positional: schema["type"] = "string"
        case .integer: schema["type"] = "integer"
        case .flag, .toggle: schema["type"] = "boolean"
        case .strings: schema["type"] = "array"; schema["items"] = ["type": "string"]
        case .integers: schema["type"] = "array"; schema["items"] = ["type": "integer"]
        }
        if let choices { schema["enum"] = choices }
        return schema
    }

    func arguments(for value: Any) throws -> [String] {
        let option = "--\(flag ?? name)"
        switch kind {
        case .positional: return [try string(value)]
        case .string: return join(option, try string(value))
        case .integer: return join(option, try integer(value))
        case .strings: return try list(value).flatMap { join(option, try string($0)) }
        case .integers: return try list(value).flatMap { join(option, try integer($0)) }
        case .flag: return try bool(value) ? [option] : []
        case .toggle: return try bool(value) ? [option] : ["--no-\(flag ?? name)"]
        }
    }

    /// Text starting with "-" rides on `--option=value` so ArgumentParser reads it as a value. Anything else
    /// is its own word: a leading combining mark would fuse with the "=" into one character and hide it.
    private func join(_ option: String, _ value: String) -> [String] {
        value.unicodeScalars.first == "-" ? ["\(option)=\(value)"] : [option, value]
    }

    private func string(_ value: Any) throws -> String {
        guard let string = value as? String else { throw IrisError("\(name) must be a string") }
        // A command-line word cannot carry NUL; Process would raise an exception Swift cannot catch.
        // Checked on the bytes: a NUL followed by a combining mark is one character that is not "\0".
        guard !string.utf8.contains(0) else { throw IrisError("\(name) must not contain NUL") }
        return string
    }

    // JSON true and 1 both arrive as NSNumber, so the type is checked before the value.
    private func integer(_ value: Any) throws -> String {
        guard !isBoolean(value), let number = value as? Int else { throw IrisError("\(name) must be a whole number") }
        return String(number)
    }

    private func bool(_ value: Any) throws -> Bool {
        guard isBoolean(value), let bool = value as? Bool else { throw IrisError("\(name) must be true or false") }
        return bool
    }

    private func isBoolean(_ value: Any) -> Bool {
        CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
    }

    private func list(_ value: Any) throws -> [Any] {
        guard let list = value as? [Any] else { throw IrisError("\(name) must be a list") }
        return list
    }
}

private let dateFormats = "2026-10-13, 2026-10-13T09:00 (local time), or ISO 8601 with an offset or Z"

private let eventId = Parameter(name: "id", kind: .positional, description: "Event id, from events.", required: true)

private let occurrence = Parameter(
    name: "occurrence", kind: .string,
    description: "For a recurring event: the day of the occurrence to target; add a time if there are several that day: the one nearest it is taken, and a tie is refused.")

private let span = Parameter(
    name: "span", kind: .string,
    description: "this: only the targeted occurrence. future: the targeted occurrence and all after it; without occurrence, the whole series. Default: this.",
    choices: ["this", "future"])

/// Over HTTP this parameter is dropped and --only-mine pinned in its place, unless the scope file allows
/// shared events (`Tool.limited(to:)`).
let onlyMineParameter = Parameter(
    name: "onlyMine", kind: .flag,
    description: "Refuse, with nothing changed, an event that has anyone on it besides the Mac's owner: an attendee or an organizer who is not the owner; and span future on a repeating event, since the people on later occurrences cannot be checked. Default: off.",
    flag: "only-mine")

/// Over HTTP this parameter is dropped and --never-ask always pinned in its place (`Tool.limited(to:)`).
let neverAskParameter = Parameter(
    name: "neverAsk", kind: .flag,
    description: "Never show the Contacts permission dialog: when Iris has not been given Contacts access yet, fail instead. Default: off, and the first call asks.",
    flag: "never-ask")

/// Over HTTP this parameter is dropped and --not-repeating always pinned in its place (`Tool.limited(to:)`).
let notRepeatingParameter = Parameter(
    name: "notRepeating", kind: .flag,
    description: "Refuse, with nothing deleted, a reminder that repeats, since deleting it deletes every occurrence; a series that has ended, its last occurrence completed, is deleted. Default: off.",
    flag: "not-repeating")

/// Over HTTP this parameter is dropped and --not-shared always pinned in its place (`Tool.limited(to:)`).
let notSharedParameter = Parameter(
    name: "notShared", kind: .flag,
    description: "Refuse, with nothing created, a folder shared with other people. Default: off.",
    flag: "not-shared")

private let sharedNote = " An event with other people on it can be refused, with nothing changed, where changing such events is not allowed."

let tools: [Tool] = [
    Tool(name: "calendars", description: "List calendars: id, title, writable, source.",
         command: ["calendar", "calendars"], scope: .calendars, parameters: []),

    Tool(name: "events", description: "List events in a date range, earliest first; a tie by end, then title, calendar id and id. location, notes and url: there only when the event has one. alarms: one entry per timed alarm, whole minutes before that event's start; negative is after it. availability: \"not supported\" when the event's calendar has none. organizer (or null) and attendees: who is invited, each with name, email (both can be null) and isCurrentUser; attendees add status, role and type.",
         command: ["calendar", "events"], scope: .calendars, parameters: [
        Parameter(name: "from", kind: .string, description: "Range start: \(dateFormats). Default: start of today."),
        Parameter(name: "to", kind: .string, description: "Range end, same formats; a bare date includes that whole day. Default: 7 days after from."),
        Parameter(name: "calendars", kind: .strings, description: "Calendar ids or titles. Default: every calendar.", flag: "calendar"),
        Parameter(name: "title", kind: .string, description: "Only events whose title contains this text, ignoring case. Default: every event."),
    ]),

    Tool(name: "add_event", description: "Create an event. Returns the created event.",
         command: ["calendar", "add"], scope: .calendars, parameters: [
        Parameter(name: "calendar", kind: .string, description: "Calendar id or title to create the event in. Must be writable (see calendars).", required: true),
        Parameter(name: "title", kind: .string, description: "Event title.", required: true),
        Parameter(name: "start", kind: .string, description: "Start: \(dateFormats). With allDay only the day counts.", required: true),
        Parameter(name: "end", kind: .string, description: "End, same formats; a bare date includes that whole day. Default: one hour after start, or the start day with allDay."),
        Parameter(name: "allDay", kind: .flag, description: "Make it an all-day event. Default: a timed event.", flag: "all-day"),
        Parameter(name: "location", kind: .string, description: "Location. Default: none."),
        Parameter(name: "notes", kind: .string, description: "Notes. Default: none."),
        Parameter(name: "url", kind: .string, description: "URL, with a scheme. Default: none."),
        Parameter(name: "availability", kind: .string, description: "An error if the calendar does not support that value. Default: Calendar's own, busy where the calendar has availability; elsewhere the event reads \"not supported\".", choices: ["busy", "free", "tentative", "unavailable"]),
        Parameter(name: "alarms", kind: .integers, description: "Minutes before the start, one entry per alarm. Default: no alarms.", flag: "alarm"),
        Parameter(name: "repeat", kind: .string, description: "Default: does not repeat. Without until or count it repeats forever.", choices: ["daily", "weekly", "monthly", "yearly"]),
        Parameter(name: "every", kind: .integer, description: "With repeat: repeat every n days, weeks, months or years. Default: 1."),
        Parameter(name: "on", kind: .string, description: "With repeat weekly: comma-separated days from su,mo,tu,we,th,fr,sa. Default: the weekday of start."),
        Parameter(name: "until", kind: .string, description: "With repeat: no occurrence starts after this date (same formats as start; a bare date includes that whole day). Not with count. Default: no end."),
        Parameter(name: "count", kind: .integer, description: "With repeat: stop after this many occurrences. Not with until. Default: no limit."),
    ]),

    Tool(name: "update_event", description: "Change an event. Only the fields you name change. Returns the updated event. span future on a repeating event can be refused, with nothing changed, where that is not allowed: then change one occurrence at a time, or the series on the Mac." + sharedNote,
         command: ["calendar", "update"], scope: .calendars, parameters: [
        eventId,
        Parameter(name: "title", kind: .string, description: "New title."),
        Parameter(name: "start", kind: .string, description: "New start: \(dateFormats). The end moves with it, keeping the duration, unless you pass end."),
        Parameter(name: "end", kind: .string, description: "New end, same formats; a bare date includes that whole day."),
        Parameter(name: "allDay", kind: .toggle, description: "true makes it an all-day event; false makes it timed and needs start and end. Default: unchanged.", flag: "all-day"),
        Parameter(name: "calendar", kind: .string, description: "Move the event to this calendar (id or title). Must be writable. Default: unchanged."),
        Parameter(name: "location", kind: .string, description: "New location. An empty string clears it."),
        Parameter(name: "notes", kind: .string, description: "New notes. An empty string clears them."),
        Parameter(name: "url", kind: .string, description: "New URL, with a scheme. An empty string clears it."),
        Parameter(name: "availability", kind: .string, description: "New availability; an error if the calendar (with calendar, the new one) does not support that value. Default: unchanged, as far as the calendar supports it.", choices: ["busy", "free", "tentative", "unavailable"]),
        Parameter(name: "alarms", kind: .integers, description: "Minutes before the start, one entry per alarm. Replaces all existing alarms. Default: alarms unchanged.", flag: "alarm"),
        Parameter(name: "noAlarms", kind: .flag, description: "Remove all alarms. Default: alarms unchanged.", flag: "no-alarms"),
        occurrence,
        span,
        onlyMineParameter,
    ]),

    Tool(name: "delete_event", description: "Delete an event. Returns {deleted, title, start, span}. span future, a whole series from an occurrence on, can be refused, with nothing deleted, where that is not allowed: then delete it on the Mac, or one occurrence at a time." + sharedNote,
         command: ["calendar", "delete"], scope: .calendars, parameters: [eventId, occurrence, span, onlyMineParameter]),

    Tool(name: "note_folders",
         description: "List Apple Notes folders: id, name, account, parent (folder id, null at the top), noteCount. Subfolders included; names can repeat, ids cannot.",
         command: ["notes", "folders"], scope: .folders, parameters: []),

    Tool(name: "notes",
         description: "List Apple Notes, newest modified first: id, title, folder, folderId, account, created, modified, locked, shared. No note text. Filters apply first, then the sort, then limit. A note shown in several folders is listed once, with the folder it is kept in.",
         command: ["notes", "list"], scope: .folders, parameters: [
        Parameter(name: "folders", kind: .strings, description: "Folder ids or names, from note_folders: the notes those folders show, smart folders included. A name that matches nothing is an error. Default: every folder.", flag: "folder"),
        Parameter(name: "since", kind: .string, description: "Only notes modified at or after this time: \(dateFormats). Default: any time."),
        Parameter(name: "title", kind: .string, description: "Only notes whose title contains this text, ignoring case. Default: every note."),
        Parameter(name: "limit", kind: .integer, description: "At most this many notes. Default: 50."),
    ]),

    Tool(name: "search_notes",
         description: "Find Apple Notes whose title or text contains every word of text, ignoring case and diacritics: id, title, folder, folderId, modified, snippet. No ranking: newest modified first, then limit. snippet is 160 characters of the text, whitespace collapsed, from 60 before the first word found there; null when the words are only in the title. A locked note is matched on its title only. Reads every note's text on each call.",
         command: ["notes", "search"], scope: .folders, parameters: [
        Parameter(name: "text", kind: .positional, description: "The words to find, separated by spaces; every one must occur.", required: true),
        Parameter(name: "folders", kind: .strings, description: "Folder ids or names, from note_folders: the notes those folders show, smart folders included. A name that matches nothing is an error. Default: every folder.", flag: "folder"),
        Parameter(name: "limit", kind: .integer, description: "At most this many notes. Default: 20."),
    ]),

    Tool(name: "show_note",
         description: "Show one Apple Note: id, title, folder, folderId, account, created, modified, locked, shared, body (plain text, can run to megabytes), attachments (names; null for an unnamed one). A locked note gives locked true and null body and attachments.",
         command: ["notes", "show"], scope: .folders, parameters: [
        // --html stays CLI-only: HTML bodies embed images as data URIs and run to tens of megabytes.
        Parameter(name: "id", kind: .positional, description: "Note id, from notes.", required: true),
    ]),

    Tool(name: "add_note",
         description: "Create a new Apple Note from plain text. Returns it as show_note shows it. title is its first line, which Notes takes as its name; body follows, one line of the note per line of the text. The text is stored as written: HTML or markup in it shows as typed, never as formatting; a tab becomes four spaces. Recently Deleted, smart folders and folders of accounts other than iCloud or On My Mac are refused, with nothing created, and so can a folder shared with other people. An error that says the note may have been created means: check the folder's notes before adding it again. Iris cannot change, add to or delete an existing note.",
         command: ["notes", "add"], scope: .folders, parameters: [
        Parameter(name: "folder", kind: .string, description: "Folder id or name, from note_folders. Must name one folder.", required: true),
        Parameter(name: "title", kind: .string, description: "Title: one line, not empty.", required: true),
        Parameter(name: "body", kind: .string, description: "The text after the title. Default: none."),
        notSharedParameter,
    ]),

    Tool(name: "reminder_lists",
         description: "List Apple Reminders lists: id, title, writable, source, open (how many reminders in the list are not completed).",
         command: ["reminders", "lists"], scope: .lists, parameters: []),

    Tool(name: "reminders",
         description: "List Apple Reminders, open ones by default: id, title, list, listId, notes, due, priority (none, high, medium, low), completed, completedAt, created, modified, recurring, alarms; every key always there, null when empty. due is null or {date, time, timeZone, at}: date and time as kept in the reminder; time, timeZone and at null for a date-only due; timeZone null for a floating time, whose at is that clock time on this Mac. alarms: [] or one entry per timed alarm, whole minutes before due.at, largest first; negative is after it; an alarm at a set time is left out when at is null. Dated reminders first by day (date only before timed), then by at; then undated, newest created first. Subtasks, tags, flags and sections are not visible; a subtask reads as an ordinary reminder.",
         command: ["reminders", "list"], scope: .lists, parameters: [
        Parameter(name: "lists", kind: .strings, description: "List ids or titles, from reminder_lists. A name that matches nothing is an error. Default: every list.", flag: "list"),
        Parameter(name: "status", kind: .string, description: "open (not completed), completed or all. Default: open.", choices: ["open", "completed", "all"]),
        Parameter(name: "dueFrom", kind: .string, description: "Only reminders due at or after this: \(dateFormats). With dueFrom or dueTo, reminders without a due date are left out; a date-only due goes by its day. Default: no lower bound.", flag: "due-from"),
        Parameter(name: "dueTo", kind: .string, description: "Only reminders due at or before this, same formats; a bare date includes that whole day. Default: no upper bound.", flag: "due-to"),
    ]),

    Tool(name: "add_reminder",
         description: "Create a reminder. Returns it as reminders lists it. A reminder with a time but no alarm does not notify: alarms [0] notifies at the due time. With repeat it repeats, recurring true, and is completed one occurrence at a time: its first occurrence is due itself, also off the days of on, and counts toward count; monthly from the 29th to 31st and yearly from 29 February fall on the last day of a shorter month; with count 1, or until on the due day, completing that one occurrence completes the reminder.",
         command: ["reminders", "add"], scope: .lists, parameters: [
        Parameter(name: "list", kind: .string, description: "List id or title, from reminder_lists. Must name one writable list.", required: true),
        Parameter(name: "title", kind: .string, description: "Title, not empty.", required: true),
        Parameter(name: "notes", kind: .string, description: "Notes. Default: none."),
        Parameter(name: "due", kind: .string, description: "2026-10-13 is due that day at no set time; 2026-10-13T09:00 is that time on this Mac; with an offset or Z, that moment, kept as this Mac's clock time. Default: no due date."),
        Parameter(name: "priority", kind: .string, description: "Default: none.", choices: ["none", "low", "medium", "high"]),
        Parameter(name: "repeat", kind: .string, description: "Needs due. Default: does not repeat. Without until or count it repeats forever.", choices: ["daily", "weekly", "monthly", "yearly"]),
        Parameter(name: "every", kind: .integer, description: "With repeat: repeat every n days, weeks, months or years. Default: 1."),
        Parameter(name: "on", kind: .string, description: "With repeat weekly: comma-separated days from su,mo,tu,we,th,fr,sa. Default: the weekday of due."),
        Parameter(name: "until", kind: .string, description: "With repeat: no occurrence is due after this (a date, a date and time, or ISO 8601 with an offset or Z; a bare date includes that whole day; a date-only occurrence counts as due at the start of its day). Not before due. Not with count. Default: no end."),
        Parameter(name: "count", kind: .integer, description: "With repeat: stop after this many occurrences, the first included. Not with until. Default: no limit."),
        Parameter(name: "alarms", kind: .integers, description: "Minutes before the due time, one entry per alarm; 0 is at the due time. Needs a due with a time. With repeat, one at most: it moves on to each next occurrence as one is completed, and Reminders keeps only the earliest. Default: no alarms, and no notification.", flag: "alarm"),
    ]),

    Tool(name: "update_reminder",
         description: "Change a reminder. Only the fields you name, at least one, change; the id stays. Returns it as reminders lists it. due is refused, with nothing changed, whatever its value, when the reminder repeats. Timed alarms move with due, keeping their time before it; refused, with nothing changed, when the new due is empty or date only, or an alarm at a set time cannot be counted from the current due, unless alarms replaces them or noAlarms removes them. Alarms are written as fixed moments, so they notify on every device; an alarm at a place is never touched. On a repeating reminder one alarm at most, counted from the occurrence due now. completed is never changed.",
         command: ["reminders", "update"], scope: .lists, parameters: [
        Parameter(name: "id", kind: .positional, description: "Reminder id, from reminders.", required: true),
        Parameter(name: "title", kind: .string, description: "New title, not empty."),
        Parameter(name: "notes", kind: .string, description: "New notes. An empty string clears them."),
        Parameter(name: "due", kind: .string, description: "New due date, in the forms of add_reminder. An empty string clears it. The start date Reminders keeps follows it."),
        Parameter(name: "priority", kind: .string, description: "New priority.", choices: ["none", "low", "medium", "high"]),
        Parameter(name: "list", kind: .string, description: "Move the reminder to this list: id or title, from reminder_lists. Must name one writable list."),
        Parameter(name: "alarms", kind: .integers, description: "Minutes before the due time, one entry per alarm; 0 is at the due time. Replaces every timed alarm. Counted from due, else the current due, which needs a time. Default: alarms unchanged, or moved with due.", flag: "alarm"),
        Parameter(name: "noAlarms", kind: .flag, description: "Remove every timed alarm. Default: alarms unchanged, or moved with due.", flag: "no-alarms"),
    ]),

    Tool(name: "complete_reminder",
         description: "Mark a reminder completed, or not completed with undo. Returns it as reminders lists it, read back after the call, plus completedOccurrence. Already in the state asked for: nothing changes. A repeating reminder needs occurrence, its current due date; it then stays open (completed false) and repeating, due on its next occurrence, and the occurrence done becomes a separate completed reminder with its own id: completedOccurrence, null if it cannot be told apart. The last occurrence of a series that ends completes the reminder itself. undo on an open repeating reminder is refused: undo a completed occurrence by its own id. Alarms are never touched.",
         command: ["reminders", "complete"], scope: .lists, parameters: [
        Parameter(name: "id", kind: .positional, description: "Reminder id, from reminders.", required: true),
        Parameter(name: "undo", kind: .flag, description: "Mark it not completed instead. Not with occurrence. Default: off."),
        Parameter(name: "occurrence", kind: .string, description: "Required to complete an open repeating reminder: its current due date (due.date), YYYY-MM-DD. Another date is refused, with the date it is due now. Ignored when a repeating reminder is already completed. Refused for a reminder that does not repeat, and with undo."),
    ]),

    Tool(name: "delete_reminder",
         description: "Delete a reminder. Returns {deleted, title, list, listId}. A repeating reminder is deleted whole; where that is not allowed it is refused, with nothing deleted, unless its series has ended and its last occurrence is completed.",
         command: ["reminders", "delete"], scope: .lists, parameters: [
        Parameter(name: "id", kind: .positional, description: "Reminder id, from reminders.", required: true),
        notRepeatingParameter,
    ]),

    // Over HTTP only when the scope file says "contacts": "all"; contacts are shared whole, so no ids are passed.
    Tool(name: "contacts",
         description: "Find Apple Contacts: id, name, givenName, familyName, organization, emails, phones; every key always there, null when empty. name is the full name as Contacts shows it, for a company card the company, else the first email or phone. emails and phones: [] or [{label, value}], label home, work, mobile and so on, or null. A query with @ matches a whole email address, ignoring case (not part of one); digits, spaces and + - ( ) . with at least 3 digits match a phone number, best given with + and its country code (+1 713 555 0100), as numbers are usually kept that way; anything else matches a name, which can hold several words. Sorted by name ignoring case, then id.",
         command: ["contacts", "search"], scope: .contacts, parameters: [
        Parameter(name: "query", kind: .positional, description: "A name, an email address or a phone number. Not empty.", required: true),
        Parameter(name: "limit", kind: .integer, description: "At most this many contacts, 1 to 200. Default: 25."),
        neverAskParameter,
    ]),

    Tool(name: "show_contact",
         description: "Show one Apple Contact: the keys of contacts, and jobTitle, nickname, addresses ([] or [{label, street, city, state, postalCode, country}]) and birthday (YYYY-MM-DD, or --MM-DD when the year is not set); every key always there, null when empty. A contact's note and image are never read.",
         command: ["contacts", "show"], scope: .contacts, parameters: [
        Parameter(name: "id", kind: .positional, description: "Contact id, from contacts.", required: true),
        neverAskParameter,
    ]),

    // Over HTTP only when the scope file also says "contactWrites": true.
    Tool(name: "add_contact",
         description: "Add an Apple Contact, in the default account. Returns it as show_contact shows it. At least one of given, family and organization. A value given twice is refused (an email ignoring case, a phone number by its digits, with or without a country code of 1 to 3 digits or one trunk 0 or 8 (at least 8 digits matching)). Emails, phones and addresses get no label; an address is one line of text, kept as the street. An error that says the contact was added means: check with contacts before adding it again. Iris never replaces, removes or deletes anything in Contacts.",
         command: ["contacts", "add"], scope: .contacts, parameters: [
        Parameter(name: "given", kind: .string, description: "Given (first) name."),
        Parameter(name: "family", kind: .string, description: "Family (last) name."),
        Parameter(name: "organization", kind: .string, description: "Company or organization; a card with only this is a company card."),
        Parameter(name: "emails", kind: .strings, description: "Email addresses. Default: none.", flag: "email"),
        Parameter(name: "phones", kind: .strings, description: "Phone numbers, best with + and the country code. Default: none.", flag: "phone"),
        Parameter(name: "addresses", kind: .strings, description: "Postal addresses, each one line of text, kept as the street. Default: none.", flag: "address"),
        Parameter(name: "birthday", kind: .string, description: "YYYY-MM-DD, or --MM-DD without a year. Default: none."),
        neverAskParameter,
    ]),

    Tool(name: "append_contact",
         description: "Add emails, phone numbers or postal addresses to an Apple Contact, after the ones it has; at least one value. Returns it as show_contact shows it. Refused, with nothing written: a value it already has (an email ignoring case, a phone number by its digits, with or without a country code of 1 to 3 digits or one trunk 0 or 8 (at least 8 digits matching), an address by its text) or one given twice, named in the error; a person whose cards in several accounts are linked. Contacts itself refuses a contact that has a note, with nothing written; the error says so. An error that says the values were added means: check with show_contact before adding them again. Iris never replaces, removes or deletes anything in Contacts.",
         command: ["contacts", "append"], scope: .contacts, parameters: [
        Parameter(name: "id", kind: .positional, description: "Contact id, from contacts.", required: true),
        Parameter(name: "emails", kind: .strings, description: "Email addresses to add.", flag: "email"),
        Parameter(name: "phones", kind: .strings, description: "Phone numbers to add, best with + and the country code.", flag: "phone"),
        Parameter(name: "addresses", kind: .strings, description: "Postal addresses to add, each one line of text, kept as the street.", flag: "address"),
        neverAskParameter,
    ]),
]
