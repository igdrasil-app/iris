# iris

Apple Calendar, Notes, Reminders and Contacts for the agents you already run: Claude Code, Cursor, Codex, OpenClaw.
One signed app that holds the permissions, a CLI and an MCP server.

Calendar: read and write. Notes: read, and create new notes; an existing note is never changed. Reminders: read, add, change, complete and delete. Contacts: read, add a contact, and add emails, phones and addresses to one; nothing is ever replaced or deleted. On the command line, over stdio, and over HTTP when the scope file shares them.

## Why

Agents can already script Apple apps with osascript: hundreds of tokens of AppleScript per call, seconds per query, a different script every time, and the permission goes to the terminal that ran it, so from Cursor or Claude Desktop there is no prompt at all. Iris is one signed app that owns its grants, one command per task, JSON out.

## Install

    brew install --cask igdrasil-app/tap/iris
    brew upgrade --cask igdrasil-app/tap/iris

Then open Iris once with the `open` line brew prints (`open /Applications/Iris.app` unless you set another appdir), so it sits in the menu bar and macOS asks about the download while you are at the terminal rather than inside an agent's first `iris mcp`. Run `iris calendar calendars`, where macOS asks once for Calendar access, and `iris notes folders`, where it asks once to let Iris control Notes, and add iris to your agent: `claude mcp add --scope user iris -- iris mcp` for Claude Code, `iris help mcp` or [Hosts](#hosts) for the rest.

Always tap-qualified: Homebrew's own `iris` is an unrelated app that a bare `brew upgrade --cask iris` would install instead; a plain `brew upgrade` is fine. `iris doctor` says which version is installed and prints the upgrade command when a newer release exists.

Open Iris.app for a menu bar icon: the bot head, with a dot while Iris lacks full Calendar access or Notes access is denied, and a dot under it, as under a running app in the Dock, until a few seconds after the last request to the server the switch runs. Its menu starts with whether remote access (`iris mcp --http`) is on, and whether a server must be restarted to take a change of the scope file; it shows no port. While the switch's server runs and its settings need nothing, the line says who used it in the last 10 minutes and when (Hark · active just now, Hark and Claude · active 3 min ago, 4 assistants when the names do not fit, An assistant for one that gave no name), else when it was last used (On · last used 25 min ago) or On · no activity yet. Then a row for Calendar, Reminders, Notes and Contacts says in grey at the right what the scope file lets a remote assistant do there (Off, Read Only, Read & Write, the words its submenu uses), also while remote access is off. Each row's submenu changes it: Off, Read Only and Read & Write (for Notes, creating new notes; never changing one); Contacts is shared whole, every contact or none, so its submenu has Off, Read Only and Read & Write (adding contacts and adding to them; never replacing or deleting) and no line of items, and either after Off shares every contact again; while Iris was never asked for Contacts, Read Only and Read & Write ask first, there in the menu, and shares nothing unless you allow it. While Contacts are shared and Iris lacks access, the row says Needs Access and its submenu offers Off and Allow Contacts Access… (Open Privacy Settings… once denied; where this Mac's administrator restricts Contacts, an explanation). Then, for the others, while the app shares something, a line that says which (All Calendars, or 3 of 7 Calendars; Lists, Folders) opens All Calendars and each calendar, list or folder, ticked while shared, with its account after its name where two share a name. A choice or tick writes the scope file at once, naming what it shares by id, and restarts the server the switch runs so it takes the change; a server run outside Iris needs a restart, and the menu says so. Off remembers what the app shared, in a file beside the scope file (`http-scope.shared-before`), and Read Only or Read & Write shares that again, without what was deleted since. When nothing of it is left, the app stays off and says so; it never turns into everything. While an app is off with something remembered, Choose Calendars (Lists, Folders) offers the items to pick from. With nothing remembered, as the first time, it shares everything. Unticking the last calendar, list or folder turns the app off, and remembers that one; an app that shares something again forgets what it remembered. A calendar, list or folder the file names that no longer exists shows as Missing, ticked, until you untick it. A tick while All is on leaves every other one shared. Before one calendar, list or folder is ticked or unticked, a Missing one removed, or an app turned on again with what it shared before, Iris lists that app again; if it cannot within 15 seconds, nothing changes and the menu says so. Quit waits up to five seconds for a tick still being applied; one not saved by then is dropped, and the file is left as the last tick that was. Changes need something shared: an app turned off loses them too. A scope file Iris cannot read is never written over: the submenu offers to reset it, keeping the old one beside it. Listing Notes folders needs Notes running, so while it is not, the folders submenu offers to open it, and turning Notes on again with folders remembered asks you to open it first. When Iris lacks what it needs for an app (Calendar short of full access, Reminders denied or write only, Notes denied, Contacts denied) the row says Needs access, and a click opens its pane in Privacy & Security, or asks for Calendar access if that was never answered; while Notes is open, a click on its row asks to control Notes if that was never answered. With a public address set and the switch on, the assistants connected with OAuth follow the apps (below), and Connect an Assistant…. Settings holds the version, Check for Updates…, Open at Login, Iris Relay (below), Public Address… (below), and Let Assistants Change Events With Other People, which can be ticked only while Calendar is Read & Write and goes off with it.

The switch at the top of the menu runs remote access for you: on, Iris starts `iris mcp --http` itself, with the default token, scope and state files, keeps it running (started again if it stops) and logs its requests to `~/Library/Logs/iris-http.log`; off, it stops it. Iris remembers the choice and starts it again at launch. The first time, with no token file or no scope file, it creates them, owner-only, the scope sharing nothing (`{"calendars": [], "folders": []}`) until you name what to share; it never replaces a file that is there. The port is 8765 unless you set another and reopen Iris: `defaults write app.igdrasil.iris remoteAccessPort -int 8788`. While another `iris mcp --http` runs (a launchd job, a terminal) the switch shows it on and cannot be used, and Iris starts none; if one cannot start, the menu says so and Why It Couldn't Start… gives the server's reason. `brew upgrade` quits the menu bar and reopens the new version: `iris mcp` servers started outside Iris are left alone; remote access switched on in the menu stops and starts with the app. The names in the menu are the ones assistants give themselves when they connect, cut to ASCII letters, digits, spaces, `.`, `-` and `_`, at most 32 characters; the server hands them to the app beside the log, and the app keeps them in memory only, never in the log or any file, and forgets them when the switch is turned off. A server reports them only with `IRIS_REPORT_ACTIVITY=1` in its environment, which the menu sets for the server it starts.

While it runs, the menu bar app updates Iris itself: it checks once a day, offers a new version, and has Check for Updates… next to the version, under Settings. The update replaces Iris.app in place with the same signature, so the Calendar grant, `/opt/homebrew/bin/iris` and `iris mcp` servers started outside Iris carry on (remote access switched on in the menu stops and starts with the app), and the next `iris` starts without a Gatekeeper dialog. A plain `brew upgrade` skips Iris once the app is current; the tap-qualified upgrade reinstalls it, because brew still records the version it installed.

## What Iris sends

Iris reads your calendars, notes, reminders and contacts on this Mac and never uploads them; only an assistant you connect gets what it asks for. Your accounts' own syncing (iCloud and others) carries on as before. Iris itself makes only the requests below. None carries an account or anything from your calendars, notes, reminders or contacts, and none but Iris Relay, which you turn on yourself, carries an install id. Like any request, each one reveals your IP address to the server, and macOS adds your preferred languages (`Accept-Language`).

- **The menu bar app's update check**, once a day and on Check for Updates…. It asks `https://updates.igdrasil.app/iris/appcast.xml` for the latest version, identified as `User-Agent: Iris/<version> Sparkle/<version>`, with no system profile. To know how many copies are in use, that server adds 1 to the day's count for the version and the country Cloudflare derives from the connection. It stores nothing else: no IP address, no request log. Its code is public, in [homebrew-tap/stats](https://github.com/igdrasil-app/homebrew-tap/tree/main/stats).
- **An update** is downloaded from the tap's GitHub releases, like `brew install`, with the same `User-Agent: Iris/<version> Sparkle/<version>`. That happens when you accept it, or by itself if you chose to download and install updates automatically.
- **`iris doctor`** asks GitHub's API for the latest release, as `User-Agent: iris`.
- **Iris Relay (opt-in, off by default).** Only if you turn on Settings › Iris Relay and the Remote access switch is on, the bundled `iris-relay-client` helper opens a TLS control connection to `control.r.igdrasil.app:443` using a local Ed25519 key (`~/Library/Application Support/Iris/relay/key.json`) and obtains a Let's Encrypt certificate directly on this Mac via TLS-ALPN-01 (connecting to Let's Encrypt's ACME servers) for its derived `https://<16-char>.r.igdrasil.app` hostname. Incoming assistant traffic is forwarded as raw encrypted TLS bytes (SNI passthrough) and decrypted only on this Mac: as built, the relay never holds your TLS private key, OAuth tokens, or calendar/notes/reminders/contacts data. That rests on trusting its operator: whoever runs the relay, or controls `r.igdrasil.app`'s DNS, could obtain a certificate for your address and read the traffic, as Tailscale could for a Funnel address. The relay sees your Mac's IP address and, on every connection, its hostname, which stays the same as long as the key does; the hostname is also listed in public Certificate Transparency logs once its certificate is issued. The helper runs only while the switch's own server is on and serving the relay's address, never while it starts or after it failed, so it cannot forward to another program on that port. Turning Iris Relay or Remote access off stops the helper; turning Iris Relay off also gives back the public address it replaced.

## Use

    iris --help
    iris status                                                     # Calendar, Notes, Reminders and Contacts permission state, never prompts
    iris doctor                                                     # version, path, permission state, newer release if any
    iris calendar calendars                                         # id, title, writable, source
    iris calendar events                                            # next 7 days, every calendar
    iris calendar events --from 2026-10-13 --to 2026-10-20 --calendar Work
    iris calendar events --title "bus pickup"                       # title contains the text, ignoring case
    iris calendar add --calendar Work --title "Standup" --start 2026-10-19T09:30 --repeat weekly --on mo,we --count 8
    iris calendar update <id> --occurrence 2026-10-21T09:30 --start 2026-10-21T10:00   # one occurrence; it gets its own id and detached: true
    iris calendar delete <id>                                       # --occurrence <date> for one, --span future for the rest
    iris notes folders                                              # id, name, account, parent, noteCount
    iris notes list --folder Work --since 2026-10-01 --limit 10    # newest modified first, 50 by default
    iris notes search "dentist invoice" --limit 5                   # every word in title or text; snippet of the text
    iris notes show <id>                                            # one note with its text; --html adds the HTML body
    iris notes add --folder Work --title "Groceries" --body "Milk"  # a new note from plain text, kept as typed; never edits one
    iris reminders lists                                            # id, title, writable, source, open (not completed)
    iris reminders list --list Errands --due-to 2026-10-20          # open by default; --status completed or all
    iris reminders add --list Errands --title "Buy milk" --due 2026-10-14   # a bare date is date only; no alarm is set
    iris reminders add --list Errands --title Call --due 2026-10-14T09:00 --alarm 10 --alarm 0   # minutes before; needs a time; without one it does not notify
    iris reminders add --list Errands --title Bins --due 2026-10-14 --repeat weekly --until 2026-12-31   # repeats; needs --due
    iris reminders update <id> --due 2026-10-15 --notes ""          # only what you name changes; "" clears
    iris reminders update <id> --due 2026-10-15T10:00 --alarm 5     # replaces timed alarms; without --alarm they move with --due
    iris reminders complete <id>                                    # --undo opens it again; a repeat once more changes nothing
    iris reminders complete <id> --occurrence 2026-10-14            # a repeating one: its current due date; it moves to the next
    iris reminders delete <id>                                      # a repeating reminder is deleted whole; --not-repeating refuses it unless it has ended
    iris contacts search "Ann Lee" --limit 10                       # by name; with @ by email, digits by phone; id, name, emails, phones
    iris contacts show <id>                                         # one contact: addresses, birthday, job title, nickname; never its note
    iris contacts add --given Ann --family Lee --email ann@example.com   # a new contact in the default account
    iris contacts append <id> --phone "+1 713 555 0100"            # add values to one; never replaces or deletes
    iris mcp                                                        # MCP server over stdio; hosts start it, see below
    iris mcp --http                                                 # over HTTP on 127.0.0.1:8765, behind a token: reads, writes if turned on

Dates in are `2026-10-13`, `2026-10-13T09:00` (local time) or ISO 8601 with an offset or `Z`, seconds and fractions optional; a bare date given as an end (`--to`, `--end`, `--until`) includes that whole day. Dates out are ISO 8601 in the Mac's zone. A reminder's `due` is the exception: its `date` and `time` are as kept in the reminder, not converted, and its `at` is that moment in the Mac's zone.

`iris reminders add --repeat` takes the repeat options of `iris calendar add` and needs `--due`, its first occurrence, which counts toward `--count` even off the days of `--on`. Monthly from the 29th to 31st and yearly from 29 February fall on the last day of a shorter month, as in Reminders. A date-only occurrence counts as due at the start of its day, so `--until` with a bare date still allows an occurrence due that day.

`iris reminders update` changes only the fields named and never whether it is completed. Timed alarms move with `--due`, keeping their time before it; `--alarm` replaces them and `--no-alarms` removes them. Each is written as the moment it fires, so it notifies on the Mac, iPhone and Watch; an alarm at a place is never touched. On a reminder that repeats it refuses `--due` (change that in Reminders) and takes one `--alarm` at most, counted from the occurrence due now, since Reminders keeps only the earliest when it moves on; it refuses a `--due` with no time on a reminder with timed alarms unless `--no-alarms` comes with it.

`iris reminders complete` completes a repeating reminder one occurrence at a time, as Reminders does: `--occurrence` names its current due date, and the reminder keeps its id, stays open and moves to its next occurrence, while the occurrence completed becomes a separate completed reminder, printed as `completedOccurrence`. The same call sent twice is refused the second time, since the date no longer matches. The last occurrence of a series that ends completes the reminder itself.

## Hosts

`iris mcp` serves the calendar, notes, reminders and contacts commands as MCP tools over stdio: `calendars`, `events`, `add_event`, `update_event`, `delete_event`, `note_folders`, `notes`, `search_notes`, `show_note`, `add_note`, `reminder_lists`, `reminders`, `add_reminder`, `update_reminder`, `complete_reminder`, `delete_reminder`, `contacts`, `show_contact`, `add_contact`, `append_contact`, with the fields of the commands. `add_note` creates a new note; no tool changes or deletes one. `add_contact` adds a contact and `append_contact` adds emails, phones and addresses to one; no tool replaces, removes or deletes anything in Contacts. Contacts are offered over HTTP only when the scope file shares them (below). A call still running after 60 seconds is stopped and returns an error, so the server keeps answering. Any host that starts local MCP servers can use it. Claude Code, Codex and Grok CLI:

    claude mcp add --scope user iris -- iris mcp
    codex mcp add iris -- iris mcp
    grok mcp add iris -- iris mcp

OpenClaw's Gateway has its own PATH, so it gets the binary inside the app:

    openclaw mcp add iris --command /Applications/Iris.app/Contents/MacOS/iris --arg mcp

Cursor (`~/.cursor/mcp.json`) and Claude Desktop (`~/Library/Application Support/Claude/claude_desktop_config.json`) are apps without Homebrew on their PATH, so they get the binary inside the app:

    { "mcpServers": { "iris": { "command": "/Applications/Iris.app/Contents/MacOS/iris", "args": ["mcp"] } } }

Hermes (`~/.hermes/config.yaml`):

    mcp_servers:
      iris:
        command: iris
        args: [mcp]

Muse Code (`~/.config/muse/settings.json`):

    { "schema_version": 1, "mcpServers": { "iris": { "command": "iris", "args": ["mcp"] } } }

### Over HTTP

Over HTTP the reminder tools are offered only when the scope file names reminder lists (below): `reminder_lists` and `reminders`, and `add_reminder`, `update_reminder`, `complete_reminder` and `delete_reminder` only when it also turns reminder writes on.

`iris mcp --http` serves the read tools (`calendars`, `events`, `note_folders`, `notes`, `search_notes`, `show_note`, `reminder_lists` and `reminders` when the scope names lists, and `contacts` and `show_contact` when it shares contacts), and the calendar, reminder, note and contact writes only if you turn them on (below), at `http://127.0.0.1:8765/mcp` (a request gets one JSON reply and a notification an empty 202), for a host that cannot start a process on this Mac. It listens on 127.0.0.1 and nowhere else, and every request needs `Authorization: Bearer <token>`, with the token read at start from `~/Library/Application Support/Iris/http-token` (or `--token-file`; `--port` changes the port). The server never creates the token file; the menu bar's switch does (below), and so does this:

    mkdir -p ~/Library/Application\ Support/Iris
    (umask 077; openssl rand -base64 32 > ~/Library/Application\ Support/Iris/http-token)

To give a client the token, read it from that file, for example with `pbcopy < ~/Library/Application\ Support/Iris/http-token`. The client also needs an address it can reach: `http://127.0.0.1:8765/mcp` on this Mac, or the public address of a tunnel you run to it.

A caller sees only the calendars, note folders and reminder lists named in `~/Library/Application Support/Iris/http-scope` (or `--scope-file`), and without that file the server does not start. It is JSON with the keys `calendars` and `folders`, and optionally `lists` for reminder lists; each holds names or ids, `"all"`, or `[]` for none:

    (umask 077; echo '{"calendars": ["Work"], "folders": "all"}' \
      > ~/Library/Application\ Support/Iris/http-scope)

Anything else does not exist for the caller: naming it gets the same error as a name that matches nothing, and a note is there only when an allowed folder shows it, smart folders included. Names are matched to ids at start, so restart the server after changing the file; a calendar, folder or list created later is not included, even under an allowed name, unless the key says `"all"`.

Contacts are shared whole or not at all: `"contacts": "all"` offers `contacts` and `show_contact` over every contact, read only unless contact writes are on (below); `[]` or no key offers neither, and any other value stops the start. A call over HTTP never shows the Contacts permission dialog: while Iris was never asked, it answers an error that says to choose Read Only, Read & Write or Allow Contacts Access… under Contacts in the menu.

Without `lists`, or with `[]`, no reminder tool is offered and Reminders is not asked at start. With names or `"all"`, `reminder_lists` and `reminders` are offered, read only unless reminder writes are on (below), and the server does not start without Reminders access:

    (umask 077; echo '{"calendars": ["Work"], "folders": "all", "lists": ["Errands"]}' \
      > ~/Library/Application\ Support/Iris/http-scope)

Calendar writes are off unless the scope file also says `"writes": true`:

    (umask 077; echo \
      '{"calendars": ["Work"], "folders": "all", "writes": true}' \
      > ~/Library/Application\ Support/Iris/http-scope)

Then `add_event`, `update_event` and `delete_event` are offered too, in the scope's calendars only: any other calendar, and any event in one, answers as one that does not exist, and nothing is changed. Notes and reminders stay read only unless their writes are on (below). The guards are for a mistaken or misled assistant: one write at a time; at most 20 write calls an hour, calendar, reminder, note and contact writes counted together, counted across restarts in `http-write-times`: a call counts once it reached Calendar, Reminders, Notes or Contacts or when its outcome is not known, and one the command refuses before any change (invalid arguments, not found or out of scope, read only, a duplicate) is given back, but those refusals are capped at 60 an hour, and at the cap no write is allowed until it lifts, which `writesLeft` 0 and `writesResetAt` show (the cap is kept in memory, so restarting the server resets it); every response to a write tool call, once the server has started, carrying the budget, `{"writesLeft", "writesPerHour", "writesResetAt"}`, as a text part after a tool result or as the error's `data`, and the tool `write_budget` giving the same without being counted, so an assistant can see the budget before a bulk change, and a refusal at the limit saying when the next write is possible; and `delete_event` never deletes a whole series (`span future` is refused; do that on the Mac). `add_event` with `repeat` still creates a whole series in one call; changing a whole series with `update_event` and `span future` needs `"sharedEvents": true`. Every write that reached its command is recorded in `http-writes.log` with the text iris returned, the changed event, reminder, note or contact for a success, so a wrong change can be undone by hand; that file holds calendar, reminder, note and contact content and is trimmed to its newest lines when it passes 4 MB, the newest entry always kept whole. Both files are owner-only (mode 600, no access control list), in `~/Library/Application Support/Iris` or `--state-dir`. That folder must be yours and writable by you only, and one server with any writes on uses it at a time; otherwise the server does not start.

`update_event` and `delete_event` over HTTP refuse an event that has anyone on it but you (an attendee, or an organizer who is not you), with nothing changed: changing or deleting it can notify them or cancel their meeting. A change to all future occurrences of a repeating event (`span future`) is refused too, since the people on later occurrences cannot be checked. Every such call carries `--only-mine`, which the caller cannot remove. To allow those events too, add `"sharedEvents": true` (it needs `"writes": true`):

    (umask 077; echo '{"calendars": ["Work"], "folders": "all",
      "writes": true, "sharedEvents": true}' \
      > ~/Library/Application\ Support/Iris/http-scope)

On the CLI and over stdio nothing is refused for this unless you pass `--only-mine` (`onlyMine` in the tools).

Reminder writes are off unless the scope file says `"reminderWrites": true`, which needs reminder lists named in `lists`; `"writes": true` does not turn them on:

    (umask 077; echo '{"calendars": ["Work"], "folders": "all",
      "lists": ["Errands"], "reminderWrites": true}' \
      > ~/Library/Application\ Support/Iris/http-scope)

Then `add_reminder`, `update_reminder`, `complete_reminder` and `delete_reminder` are offered too, in the scope's lists only: any other list, and any reminder in one, answers as one that does not exist, and nothing is changed. They pass the same guards as the calendar writes, with one count and one record for both. `delete_reminder` refuses a repeating reminder, which would be deleted whole: every call carries `--not-repeating`, which the caller cannot remove; delete it on the Mac, or complete its occurrences one at a time. A series that has ended, its last occurrence completed, has nothing left to lose and is deleted.

Note writes are off unless the scope file says `"noteWrites": true`, which needs folders named in `folders` or `"all"`; no other key turns them on:

    (umask 077; echo '{"calendars": ["Work"], "folders": ["Inbox"], "noteWrites": true}' \
      > ~/Library/Application\ Support/Iris/http-scope)

Then `add_note` is offered too, in the scope's folders only: any other folder answers as one that does not exist, and nothing is made. It creates a new note from plain text and passes the same guards, in the same count and record. It refuses, with nothing created, Recently Deleted, a smart folder (Notes itself refuses one), a folder of an account other than iCloud or On My Mac, and a folder shared with other people: every call carries `--not-shared`, which the caller cannot remove; add to a shared folder on the Mac. Nothing changes, adds to or deletes an existing note, over HTTP or anywhere: Notes' scripting rewrites a note's whole body on any change, which drops its images and turns its checklists into plain bullets.

Contact writes are off unless the scope file says `"contactWrites": true`, which needs `"contacts": "all"`; no other key turns them on:

    (umask 077; echo '{"calendars": [], "folders": [], "contacts": "all", "contactWrites": true}' \
      > ~/Library/Application\ Support/Iris/http-scope)

Then `add_contact` and `append_contact` are offered too, and pass the same guards, in the same count and record. `add_contact` adds a contact in the default account; `append_contact` adds emails, phone numbers and postal addresses to one, after those it has, with no label, an address kept as one line in its street. `append_contact` refuses, with nothing written, a value the contact already has (an email ignoring case, a phone number by its digits, with or without a country code of 1 to 3 digits or one trunk 0 or 8 (at least 8 digits matching)) or one given twice; and a person whose cards in several accounts are linked, since the change would reach every card; Contacts itself refuses a contact that has a note, with nothing written: add those on the Mac. Nothing in Contacts is replaced, removed or deleted, over HTTP or anywhere.

`iris remote status` (with `--scope-file` and `--token-file` as the server takes them) shows, as one JSON object, what a server started now would allow: per app, none, read, or read and write, with the calendars, folders and lists in scope by their current names, and contacts `"all"` or none; the tools it would offer; whether the scope file and token file would do, and if not, the message the server would stop with; and every `iris mcp --http` running as you, with its port and whether it started after the scope file last changed or needs a restart to take a change. It changes nothing, never shows the token, never shows a permission dialog, and is not offered as a tool, over stdio or HTTP.

The server the menu bar's switch runs can also accept OAuth access tokens, once you either turn on **Settings › Iris Relay** (which derives a permanent `https://<id>.r.igdrasil.app` zero-knowledge TLS-passthrough address and runs the bundled `iris-relay-client` helper while Remote access is on) or give it the public https origin your own proxy serves it at, such as one Tailscale Funnel gives this Mac: in the menu, Settings › Public Address…, which takes only an address the server would start with and restarts the switch's server; empty turns it off. Or `defaults write app.igdrasil.iris remoteAccessPublicURL https://mac.example.ts.net`, then turn the switch off and on. It then accepts, besides the token, an access token from `http-oauth-tokens` in the state folder issued for exactly `https://mac.example.ts.net/mcp`, not expired and not revoked, with the same scope, limits and log; that file keeps the secret part of every token only as a SHA-256 digest (a grant's id, in plain text, is part of its refresh token). It is read only for a POST to `/mcp` with no Origin header; when it cannot be read, such a request with a token shaped like an access token gets 503, never taken for a bad token (one of any other shape is refused as invalid without a read), and another method on `/mcp` gets 405, as with the token. `GET /.well-known/oauth-protected-resource/mcp` answers without a token with the RFC 9728 metadata, and a 401 points to it in `WWW-Authenticate`. The origin is only the one you set, never one read from a request.

With the public URL set, the server is also its own OAuth authorization server for public clients with PKCE: `GET /.well-known/oauth-authorization-server` gives the RFC 8414 metadata, `POST /register` registers a client, only while a pairing window is open (redirect URIs https, or http to the client's own loopback address, localhost, 127.0.0.1 or [::1], on any port, each host plain (lower-case letters, digits, dots and dashes, xn-- for an international name, no percent escape), and never the name a client gives itself; kept in `http-oauth-clients` in the state folder; at most 10 registrations a minute and 32 clients, and one with no sign-in in use or under way is removed an hour after it registered, never within 15 minutes), and `POST /token` exchanges an authorization code for an access token good for an hour and a refresh token good for 30 days, and refreshes them, replacing both each time; a refresh token presented again after it was replaced ends that sign-in, except one retry within 30 seconds after a lost reply, and so does a code used twice within 10 minutes. A sign-in is removed from the file only a day after it could last be used. These answer without a token, never to a browser (a request with an Origin header), with bodies of at most 4 KiB. Codes come only from the sign-in page at `/authorize`, and only for your pairing code. `iris mcp --http --public-url` started any other way than by the switch does not start: a guard against a mistake, not a security boundary. `iris remote status` says when the URL set, or the state folder, would stop the switch's server.

To connect an assistant that signs in with OAuth (a custom connector in Claude, for one):

1. Set the public address as above and turn the switch on. With Tailscale Funnel, `tailscale funnel status` shows it: on the line `https://mac.example.ts.net (Funnel on)`, the address alone, up to the space.
2. Before you add the connector, choose Connect an Assistant… in the menu, or at the Mac run `iris remote connect`: an assistant that tries to register while no window is open is refused, and Claude then says only that it could not reach Iris, and may not try again for a while. Either shows a pairing code of 12 characters, like `7KQ4-M2XD-9RJA` (dashes, spaces and capitals do not matter when you type it), and opens a window of 10 minutes in which one assistant can register and sign in. Outside it, `/register` answers 403 and the sign-in page says no window is open.
3. In the assistant, add the connector with `https://mac.example.ts.net/mcp`. In Claude, choose to register automatically (dynamic client registration); Iris does not fetch a published client identity. Its browser opens the sign-in page, which says that the assistant will use Iris on your Mac with the access you set in Iris, shows where the sign-in returns to (the host of the address the assistant registered, such as `claude.ai`), and asks for the code. It warns that a link someone else sent you can look exactly the same: enter the code only if you just opened the window yourself, and otherwise choose Cancel, which only shows that the assistant was not connected. A request with anything wrong in it gets a page that says so; the page never sends you anywhere but back to the assistant with its code, after the right code.
4. Enter the code. The assistant gets its tokens, and the window closes: one window signs in one assistant. A wrong code changes nothing, so a stranger who finds the page cannot close your window by guessing: the code has 60 bits: a flood of a million guesses in the window's 10 minutes has about one chance in a trillion. Stop in the code's window, or `iris remote connect --close`, closes it (Stop only while the window is still that code's; changing the public address does the same); closing the code's window alone leaves it open. Someone who can reach your public URL can still register assistants of their own while a window is open, up to the registration limits, and so crowd it; if yours cannot register, open a new window and try again: registrations made before it give way to new ones. `iris remote connect` warns when no public URL a server would start with is set. Connect an Assistant… or `iris remote connect` again replaces the window and its code.

The menu then lists each assistant connected, by the host its sign-in returned to (the one the sign-in page named, such as `claude.ai`, never a name it gives itself; a client can register only plain host names, lower-case letters, digits, dots and dashes, so the two cannot differ) and when it connected, with the time when two share a host. Its Disconnect… removes that sign-in: its tokens stop working at the next request, and it has to sign in again with a new code. Sign-ins made under a public address you set before are listed too, so you can remove them; they do not work while another address is set. The list shows only while the switch's server runs with a public address. The menu never shows a token or an id.

The pairing window is `http-oauth-pairing` in the state folder, holding the code only as a SHA-256 digest, with when the window closes. The page runs no script, cannot be shown in a frame, is never cached, and takes the code only from its own form (a POST whose Origin is your public URL). `iris remote status` says whether a window is open and until when, never the code.

The token stops a web page in your browser (which is also refused for sending an Origin header, all but the sign-in page's own form), another user of this Mac, and anything arriving through a proxy of yours; with a public URL set, the OAuth endpoints and the sign-in page answer without it, and an access token is issued only for the code of a pairing window you opened. It does not stop a process running as you on this Mac, which can read the file or run iris itself. `iris help mcp` has the rest.

Assistants that run in a vendor's cloud, such as Grok Bot, the Meta Muse app and Hark Pro, cannot start a process on this Mac. They can be served only if you put a proxy of your own in front of `iris mcp --http`, which makes the calendars, notes, reminders and contacts in its scope reachable from the internet behind that one token (and, with a public URL set, the OAuth access tokens in the token store); Iris does not do that for you.

## Build and release

    make app                     # universal swift build, bundle as build/Iris.app, codesign; needs a Developer ID certificate
    build/Iris.app/Contents/MacOS/iris status
    swift test                   # the HTTP gate (token, Origin, path, method, body framing), OAuth (public URL, metadata, access tokens, the token store, client registration, codes with PKCE, refresh rotation, the pairing window, the sign-in page and its headers, a whole sign-in, the public address Settings takes, the assistants the menu lists and the one Disconnect removes), scope (who sees what), write guards, events with other people on them, alarm minutes, availability, attendees, the Reminders prompt time limit, how a reminder's due and priority read and are written, the start date that follows an update's due, how alarms move with the due, the due filter and the order of reminders, what complete does with a reminder and which reminder is the occurrence it completed, the repeat options add takes and the rule they make, what remote status reads from a scope file and a server's arguments, what the menu's ticks write to the scope file, and how a contact query is read and a contact printed
    ./release.sh                 # the version in Info.plist: notarize, tar, GitHub release, bump the cask and the Sparkle appcast
                                 # bump CFBundleVersion with the version; Sparkle compares only that, and release.sh refuses a repeat
                                 # over SSH or from an agent, where the keychain cannot prompt: NOTARY_KEY=<p8> NOTARY_KEY_ID=<id> NOTARY_ISSUER=<uuid> SPARKLE_KEY=<file> ./release.sh

Copyright © 2026 Jandos Meirkhan. MIT License, see LICENSE.
