import ArgumentParser
import EventKit
import Foundation

@main
struct Entry {
    static func main() async {
        if launchedAsApp() { runMenuBar() }
        becomeResponsible()
        // Iris.main(), with the marker a write over HTTP is asked for when it changed nothing.
        do {
            var command = try await Iris.asyncParseAsRoot()
            if var asyncCommand = command as? AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                try command.run()
            }
        } catch {
            if let line = unchangedMark(error, nonce: ProcessInfo.processInfo.environment[unchangedMarkVariable]) {
                try? FileHandle.standardError.write(contentsOf: Data((line + "\n").utf8))
            }
            Iris.exit(withError: error)
        }
    }
}

/// The line that says a command changed nothing: for an `IrisError` marked unchanged, when the server gave a nonce.
func unchangedMark(_ error: Error, nonce: String?) -> String? {
    guard (error as? IrisError)?.unchanged == true, let nonce, !nonce.isEmpty, !nonce.contains(where: \.isNewline)
    else { return nil }
    return unchangedLine(nonce)
}

struct Iris: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "iris",
        abstract: "Apple Calendar, Notes, Reminders and Contacts for the agents you run. JSON on stdout, errors on stderr.",
        discussion: "Opened as an app without arguments (Finder, open -a Iris, login), Iris shows a menu bar icon instead, with whether iris mcp --http is running, what it allows in Calendar, Reminders, Notes and Contacts, and any permission Iris lacks. Its Remote access switch runs iris mcp --http itself, with the default files, on port 8765 or the one set with defaults write app.igdrasil.iris remoteAccessPort -int <port>, logging to ~/Library/Logs/iris-http.log; turned on with no token file or no scope file, it creates them, the scope sharing nothing. It starts none while another iris mcp --http runs. Settings › Public Address… sets the public URL it passes for OAuth; with one set and the switch on, the menu lists the assistants signed in, each with Disconnect…, and Connect an Assistant…, which opens a pairing window as iris remote connect does.",
        subcommands: [Status.self, Doctor.self, CalendarCommand.self, NotesCommand.self, RemindersCommand.self, ContactsCommand.self, MCP.self, RemoteCommand.self]
    )
}

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show the Calendar, Notes, Reminders and Contacts permission state. Never prompts.")

    func run() throws {
        try emit(StatusInfo(responsible: responsibleDescription(),
                            calendars: describe(EKEventStore.authorizationStatus(for: .event)),
                            notes: notesPermission(),
                            reminders: describe(EKEventStore.authorizationStatus(for: .reminder)),
                            contacts: contactsPermission()))
    }
}

struct StatusInfo: Encodable {
    let responsible: String
    let calendars: String
    let notes: String
    let reminders: String
    let contacts: String
}

func describe(_ status: EKAuthorizationStatus) -> String {
    switch status {
    case .notDetermined: return "not determined"
    case .restricted: return "restricted"
    case .denied: return "denied"
    case .fullAccess: return "full access"
    case .writeOnly: return "write only"
    @unknown default: return "unknown (\(status.rawValue))"
    }
}
