import Foundation

// What the menu shows and changes of OAuth: the public address set in Settings, the assistants signed in, and
// Disconnect. No AppKit here. The menu shows a host and a date for each, never a token, digest, grant id or client id.

/// The public address as typed in Settings: nil for none, which turns OAuth off, else the origin as `publicOrigin`
/// takes it. Spaces around it, capitals and one trailing slash are forgiven; any other problem is said in plain words.
func publicAddress(_ typed: String) throws -> String? {
    var text = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if text.isEmpty { return nil }
    if text.hasSuffix("/") && text.count > "https://".count { text.removeLast() }
    do {
        return try publicOrigin(text)
    } catch {
        if !text.hasPrefix("https://") { throw IrisError("The address must start with https://.") }
        if text == "https://" { throw IrisError("Add this Mac's host name after https://.") }
        if text.hasSuffix(":443") { throw IrisError("Leave out :443.") }
        if text.hasSuffix("/mcp") { throw IrisError("Leave out /mcp: assistants are given it with /mcp added.") }
        throw IrisError("Enter only https:// and a host name, like https://your-mac.tailnet.ts.net, with no path.")
    }
}

/// One signed-in assistant as the menu shows it: the host its sign-in returned to, and when it connected.
struct AssistantRow: Equatable {
    let host: String?       // nil when it is not known for certain
    let connected: Date?    // nil when neither the grant nor its registration says
    let sharesHost: Bool    // another row has the same host: the time is shown too
    let key: String         // the grant's, for Disconnect; never shown
}

enum AssistantsAnswer: Equatable {
    case off                 // no public address a server would start with
    case rows([AssistantRow])
    case unreadable(String)  // a store that cannot be read, in its words
}

/// The grants that can still be used, by host and then by when they connected. The host is `signInHost` of the URI the
/// sign-in returned to, as the sign-in page showed it; for a grant made before that was kept, its client's, only when
/// all its redirect URIs share one; never a name the client gave itself. Grants for an address set before are listed
/// too, so they can be disconnected: the server refuses them while another is set, and takes them again if it is set back.
func assistantRows(_ grants: [OAuthGrant], _ clients: [OAuthClient], now: Date = Date()) -> [AssistantRow] {
    let seconds = Int(now.timeIntervalSince1970)
    let byId = Dictionary(clients.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let found = grants.filter { $0.isLive(at: seconds) }.map { grant -> (host: String?, connected: Date?, key: String) in
        let client = byId[grant.client]
        let kept = grant.redirectHost.flatMap { signInHost("https://" + $0) == $0 ? $0 : nil }
        let hosts = Set(client?.redirectURIs.map(signInHost) ?? [])
        let host = kept ?? (hosts.count == 1 ? hosts.first! : nil)
        let connected = (grant.connectedAt ?? client?.registeredAt).map { Date(timeIntervalSince1970: TimeInterval($0)) }
        return (host, connected, grant.key)
    }
    let counts = Dictionary(found.map { ($0.host, 1) }, uniquingKeysWith: +)
    return found.map { AssistantRow(host: $0.host, connected: $0.connected, sharesHost: counts[$0.host, default: 0] > 1, key: $0.key) }
        .sorted { ($0.host ?? "", $0.connected ?? .distantPast) < ($1.host ?? "", $1.connected ?? .distantPast) }
}

/// What the menu shows of the assistants: read without any lock, as each store is replaced whole.
func readAssistants(setting: Any?, stateDir: String = defaultStateDir, now: Date = Date()) -> AssistantsAnswer {
    guard publicURLProblem(setting, stateDir: stateDir) == nil, (try? publicURLSetting(setting)) ?? nil != nil else {
        return .off
    }
    let folder = (stateDir as NSString).expandingTildeInPath
    do {
        let grants = try readTokenStore(folder + "/" + tokenStoreName)
        let clients = try readClientStore(folder + "/" + clientStoreName)
        return .rows(assistantRows(grants, clients, now: now))
    } catch {
        return .unreadable("\(error)")
    }
}

/// Removes the one grant with this key, under the token store's lock; the server refuses its tokens from the next
/// request. Whether it was there.
@discardableResult
func disconnectAssistant(_ key: String, tokenStore: String) throws -> Bool {
    var removed = false
    try updateTokenStore(tokenStore) { grants in
        let before = grants.count
        grants.removeAll { $0.key == key }
        removed = grants.count < before
    }
    return removed
}

/// The row's words: its host, and at the right when it connected, with the time when another row has its host.
func assistantWords(_ row: AssistantRow) -> (title: String, detail: String?) {
    let formatter = DateFormatter()
    formatter.doesRelativeDateFormatting = true
    formatter.dateStyle = .medium
    formatter.timeStyle = row.sharesHost ? .short : .none
    return (row.host ?? "Unknown Assistant", row.connected.map(formatter.string(from:)))
}

/// Disconnect's question: with the date and time when another row has its host, so it names the one chosen.
func disconnectQuestion(_ row: AssistantRow) -> String {
    let words = assistantWords(row)
    guard row.sharesHost, let detail = words.detail else { return "Disconnect \(words.title)?" }
    return "Disconnect \(words.title) (connected \(detail))?"
}
