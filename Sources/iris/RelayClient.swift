import Foundation

// The bundled zero-knowledge TLS-passthrough relay client (`iris-relay-client`), supervised beside `RemoteServer`.
// Runs only while Iris Relay is on and the switch's own server is on, serving the relay's address; stops otherwise or
// when Iris quits. No AppKit here.

let defaultRelayLog = "~/Library/Logs/iris-relay.log"
let defaultRelayStateDir = "~/Library/Application Support/Iris/relay"
let defaultRelayServer = "control.r.igdrasil.app:443"
let defaultRelayControl = "control.r.igdrasil.app"
let defaultRelayDomain = "r.igdrasil.app"

/// Whether an origin is an Iris Relay address, `https://<label>.r.igdrasil.app`.
func isRelayOrigin(_ origin: String, domain: String = defaultRelayDomain) -> Bool {
    guard let host = URL(string: origin)?.host else { return false }
    return host.hasSuffix("." + domain) && !host.dropLast(domain.count + 1).contains(".")
}

/// Path to the bundled `iris-relay-client` beside the `iris` executable.
func relayExecutable(beside executable: String) -> String {
    (executable as NSString).deletingLastPathComponent + "/iris-relay-client"
}

/// Loads or creates the Mac's relay key via `iris-relay-client --print-url` and returns its permanent https:// origin.
/// Makes no network request; run off the main thread.
func relayPublicURL(executable: String, stateDir: String = defaultRelayStateDir,
                    domain: String = defaultRelayDomain) throws -> String {
    let dir = (stateDir as NSString).expandingTildeInPath
    guard FileManager.default.isExecutableFile(atPath: executable) else {
        throw IrisError("Relay helper not found at \(executable).")
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = ["--print-url", "--state-dir", dir, "--domain", domain]
    process.currentDirectoryURL = URL(fileURLWithPath: "/")
    process.standardInput = FileHandle.nullDevice
    let output = Pipe()
    let errors = Pipe()
    process.standardOutput = output
    process.standardError = errors
    do {
        try process.run()
    } catch {
        throw IrisError("Cannot run \(executable): \(error.localizedDescription)")
    }
    let outData = output.fileHandleForReading.readDataToEndOfFile()
    let errData = errors.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        let err = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw IrisError(err.isEmpty ? "Relay helper exited with status \(process.terminationStatus)." : err)
    }
    let raw = String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return try publicOrigin(raw)
}

struct RelayTiming {
    var restart: [Double] = [1, 2, 5, 30]
    var retry: Double = 30
    var stopGrace: Double = 5
    var stable: Double = 60
}

/// Where the relay forwards and the address it must serve: the switch's own server's port, while it is on, and the
/// public address that server was started with.
struct RelayTarget: Equatable {
    var port: Int
    var origin: String
}

enum RelayPhase: Equatable {
    case off
    case connecting
    case connected(String)
    case failed(String)
}

/// Starts, watches and stops the bundled `iris-relay-client` process while both Remote access and Iris Relay are on.
/// Like `RemoteServer`, stops any leftover process recorded in an earlier run whose parent is now launchd before starting,
/// and any other helper using its state folder whose parent is now launchd.
@MainActor
final class RelayClient {
    private let executable: String
    private let stateDir: String
    private let log: String
    private let serverAddr: String
    private let controlHost: String
    private let domain: String
    private let defaults: UserDefaults
    private let lookup: (pid_t) -> (started: Double, parent: pid_t)?
    private let strays: () -> [ServerIdentity]
    private let timing: RelayTiming
    private let changed: (RelayPhase) -> Void

    private(set) var phase = RelayPhase.off {
        didSet { if phase != oldValue { changed(phase) } }
    }
    private(set) var starts = 0
    private var desired: RelayTarget?
    private var child: RelayChild?
    private var leftover: (identity: ServerIdentity, deadline: DispatchTime)?
    private var next: DispatchWorkItem?
    private var crashes = 0
    private var quitting = false

    init(executable: String, stateDir: String = defaultRelayStateDir, log: String = defaultRelayLog,
         serverAddr: String = defaultRelayServer, controlHost: String = defaultRelayControl,
         domain: String = defaultRelayDomain, defaults: UserDefaults,
         lookup: @escaping (pid_t) -> (started: Double, parent: pid_t)? = processStart,
         strays: (() -> [ServerIdentity])? = nil,
         timing: RelayTiming = RelayTiming(), changed: @escaping (RelayPhase) -> Void = { _ in }) {
        self.executable = executable
        self.stateDir = (stateDir as NSString).expandingTildeInPath
        self.log = (log as NSString).expandingTildeInPath
        self.serverAddr = serverAddr
        self.controlHost = controlHost
        self.domain = domain
        self.defaults = defaults
        self.lookup = lookup
        let folder = self.stateDir
        self.strays = strays ?? { orphanedRelayHelpers(stateDir: folder) }
        self.timing = timing
        self.changed = changed
    }

    var isOn: Bool { defaults.bool(forKey: RemoteAccessKey.relayOn) }

    /// At launch: stops a leftover from an earlier run, then reconciles with the current target.
    func start(target: RelayTarget?) {
        desired = target
        reconcile()
    }

    /// Updates where the relay forwards and what it serves; nil, when the switch's own server is not on with a public
    /// address, stops it.
    func sync(target: RelayTarget?) {
        let wasActive = desired != nil
        desired = target
        if target == nil || !isOn || !wasActive {
            next?.cancel()
            next = nil
            crashes = 0
        }
        reconcile()
    }

    /// Persists the owner's Iris Relay toggle and reconciles immediately.
    func turn(on: Bool) {
        defaults.set(on, forKey: RemoteAccessKey.relayOn)
        next?.cancel()
        next = nil
        crashes = 0
        reconcile()
    }

    /// At quit: finishes stopping a leftover and stops the running helper, within the grace period, then SIGKILL.
    func quit() {
        quitting = true
        next?.cancel()
        if let leftover {
            let identity = leftover.identity
            while stillLeftover(identity) && DispatchTime.now() < leftover.deadline { usleep(10_000) }
            if stillLeftover(identity) { kill(identity.pid, SIGKILL) }
            let killed = DispatchTime.now() + 1
            while stillLeftover(identity) && DispatchTime.now() < killed { usleep(10_000) }
        }
        guard let child, child.process.isRunning else { return }
        child.process.terminate()
        let deadline = DispatchTime.now() + timing.stopGrace
        while child.process.isRunning && DispatchTime.now() < deadline { usleep(10_000) }
        send(SIGKILL, to: child)
        let killed = DispatchTime.now() + 1
        while child.process.isRunning && DispatchTime.now() < killed { usleep(10_000) }
    }

    private var shouldRun: Bool { isOn && desired != nil }

    private func send(_ signal: Int32, to child: RelayChild) {
        let pid = child.process.processIdentifier
        guard child.process.isRunning, let identity = child.identity, let now = lookup(pid),
              identity.names(pid: pid, started: now.started) else { return }
        kill(pid, signal)
    }

    private func reconcile() {
        guard !quitting, leftover == nil else { return }
        if let child {
            if (!shouldRun || child.target != desired) && !child.stopping { stop(child) }
            if child.stopping && !child.unidentified && child.refused == nil { phase = shouldRun ? .connecting : .off }
            return
        }
        if let record, stillLeftover(record) {
            stopLeftover(record)
            return
        }
        // One left unrecorded by an Iris that ended holds the key, whatever the switches say: it could publish its
        // old port, and the relay would refuse a new helper as in use while it runs.
        if let stray = strays().first(where: stillLeftover) {
            stopLeftover(stray)
            return
        }
        guard shouldRun else {
            next?.cancel()
            next = nil
            phase = .off
            return
        }
        guard next == nil, let desired else { return }
        launch(desired)
    }

    private var record: ServerIdentity? {
        guard let pid = defaults.object(forKey: RemoteAccessKey.relayChildPid) as? Int,
              let started = defaults.object(forKey: RemoteAccessKey.relayChildStarted) as? Double else { return nil }
        return ServerIdentity(pid: pid_t(clamping: pid), started: started)
    }

    private func remember(_ identity: ServerIdentity) {
        defaults.set(Int(identity.pid), forKey: RemoteAccessKey.relayChildPid)
        defaults.set(identity.started, forKey: RemoteAccessKey.relayChildStarted)
    }

    private func schedule(_ seconds: Double) {
        next?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.next = nil
                self?.reconcile()
            }
        }
        next = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func fail(_ reason: String) {
        phase = .failed(reason)
        schedule(timing.retry)
    }

    private func launch(_ target: RelayTarget) {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            fail("Relay helper not found at \(executable).")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        var args = [
            "--server", serverAddr,
            "--control", controlHost,
            "--domain", domain,
            "--target", "http://127.0.0.1:\(target.port)",
            "--state-dir", stateDir,
            "--expect-origin", target.origin,
            "--exit-on-stdin-eof",
        ]
        let tokenPath = stateDir + "/enroll-token"
        if FileManager.default.fileExists(atPath: tokenPath) {
            args += ["--token-file", tokenPath]
        }
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        // Its stdin is a pipe only this app writes to: when the app ends, however it ends, the helper reads its end
        // and exits, so it is never left running behind it.
        let input = Pipe()
        process.standardInput = input
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors

        let child = RelayChild(process: process, target: target, input: input.fileHandleForWriting)
        child.done.enter()
        process.terminationHandler = { [done = child.done] _ in done.leave() }
        do {
            try process.run()
        } catch {
            child.done.leave()
            for handle in [input.fileHandleForReading, input.fileHandleForWriting,
                           output.fileHandleForReading, output.fileHandleForWriting,
                           errors.fileHandleForReading, errors.fileHandleForWriting] {
                try? handle.close()
            }
            fail("cannot start \(executable): \(error.localizedDescription)")
            return
        }
        try? input.fileHandleForReading.close()
        starts += 1
        child.identity = identify(process.processIdentifier)
        // Recorded now, not once it connects: one that never connects is still stopped at the next launch.
        if let identity = child.identity { remember(identity) }
        self.child = child
        phase = .connecting

        DispatchQueue.global().async(group: child.done) { [weak self] in
            let handle = output.fileHandleForReading
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer += chunk
                while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    let line = String(decoding: buffer[..<newline], as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    buffer.removeSubrange(...newline)
                    // The helper's status: its address on every connect, "disconnected" on every drop.
                    if line.hasPrefix("https://") {
                        child.markReady()
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.ready(child, url: line) } }
                    } else if line == "disconnected" {
                        DispatchQueue.main.async { MainActor.assumeIsolated { self?.dropped(child) } }
                    }
                }
            }
        }
        DispatchQueue.global().async(group: child.done) { [log] in
            let logFile = try? openLog(log)
            defer { try? logFile?.close() }
            let handle = errors.fileHandleForReading
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                try? logFile?.write(contentsOf: chunk)
                child.keep(chunk)
            }
        }
        child.done.notify(queue: .main) { [weak self] in
            MainActor.assumeIsolated { self?.exited(child) }
        }
    }

    private func identify(_ pid: pid_t) -> ServerIdentity? {
        guard let now = lookup(pid), now.parent == getpid() else { return nil }
        return ServerIdentity(pid: pid, started: now.started)
    }

    private func ready(_ child: RelayChild, url: String) {
        guard child === self.child, !child.stopping else { return }
        if child.identity == nil, child.process.isRunning, let identity = identify(child.process.processIdentifier) {
            child.identity = identity
        }
        guard let identity = child.identity else {
            child.unidentified = true
            child.process.terminate()
            phase = .failed(unidentifiedRelay)
            return
        }
        // The helper refuses to start for another address; this is the second check, should it not.
        guard (try? publicOrigin(url)) == child.target.origin else {
            child.refused = "the relay came up at \(url), not at the public address \(child.target.origin)"
            stop(child)
            return
        }
        if child.readyAt == nil { child.readyAt = .now() }
        remember(identity)
        phase = .connected(url)
    }

    /// The tunnel dropped and the helper is connecting again.
    private func dropped(_ child: RelayChild) {
        guard child === self.child, !child.stopping, child.refused == nil, case .connected = phase else { return }
        phase = .connecting
    }

    private func stop(_ child: RelayChild) {
        child.stopping = true
        child.process.terminate()
        DispatchQueue.main.asyncAfter(deadline: .now() + timing.stopGrace) { [weak self] in
            MainActor.assumeIsolated { self?.send(SIGKILL, to: child) }
        }
    }

    private func exited(_ child: RelayChild) {
        guard child === self.child else { return }
        self.child = nil
        let process = child.process
        if let reason = child.refused, shouldRun, child.target == desired, !quitting {
            fail(reason)
        } else if child.unidentified && shouldRun && !quitting {
            fail(unidentifiedRelay)
        } else if quitting || child.stopping || child.unidentified {
            reconcile()
        } else if process.terminationReason == .exit, process.terminationStatus == relayRefusedStatus {
            // The relay refused this Mac, connected before or not: say why, and try again only after a while.
            fail(child.lastLine ?? "the relay refused this Mac")
        } else if let readyAt = child.readyAt {
            if DispatchTime.now() >= readyAt + timing.stable { crashes = 0 }
            let delay = timing.restart[min(crashes, timing.restart.count - 1)]
            crashes += 1
            phase = .connecting
            schedule(delay)
        } else {
            fail(relayStartFailure(child.early, status: process.terminationStatus,
                                   signalled: process.terminationReason == .uncaughtSignal))
        }
    }

    private func stillLeftover(_ identity: ServerIdentity) -> Bool {
        isLeftover(pid: identity.pid, now: lookup(identity.pid), record: identity)
    }

    private func stopLeftover(_ identity: ServerIdentity) {
        guard stillLeftover(identity) else {
            reconcile()
            return
        }
        kill(identity.pid, SIGTERM)
        leftover = (identity, .now() + timing.stopGrace)
        phase = shouldRun ? .connecting : .off
        pollLeftover(identity)
    }

    private func pollLeftover(_ identity: ServerIdentity) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.quitting, let leftover = self.leftover else { return }
                if self.stillLeftover(identity) {
                    if DispatchTime.now() > leftover.deadline + 2 {
                        // Not even SIGKILL ends it (stuck in the kernel): said, and tried again after a while.
                        self.leftover = nil
                        self.fail("an earlier relay helper (process \(identity.pid)) could not be stopped")
                        return
                    }
                    if DispatchTime.now() > leftover.deadline { kill(identity.pid, SIGKILL) }
                    self.pollLeftover(identity)
                    return
                }
                self.leftover = nil
                self.reconcile()
            }
        }
    }
}

private let unidentifiedRelay = "could not confirm the relay process, so it was asked to stop"

/// `iris-relay-client`'s exit status when the relay refused this Mac (its `exitRejected`).
let relayRefusedStatus: Int32 = 3

private final class RelayChild: @unchecked Sendable {
    let process: Process
    let target: RelayTarget
    let done = DispatchGroup()
    var identity: ServerIdentity?
    var unidentified = false
    var refused: String?  // why it was stopped after it connected
    var stopping = false
    var readyAt: DispatchTime?
    let input: FileHandle  // the app's end of the helper's stdin, open while the child is
    private let lock = NSLock()
    private var readyLine = false
    private var errorsBeforeReady = Data()
    private var errorsTail = Data()

    init(process: Process, target: RelayTarget, input: FileHandle) {
        self.process = process
        self.target = target
        self.input = input
    }

    var early: String { lock.withLock { String(decoding: errorsBeforeReady, as: UTF8.self) } }

    /// The last line it wrote to stderr, which on a refusal is the refusal.
    var lastLine: String? {
        let text = lock.withLock { String(decoding: errorsTail, as: UTF8.self) }
        // The refusal's words come from the relay: shown, but never more than a line's worth.
        let line = text.split(whereSeparator: \.isNewline).last.map { String($0.trimmingCharacters(in: .whitespaces).prefix(200)) }
        return line?.isEmpty == false ? line : nil
    }

    func markReady() {
        lock.withLock { readyLine = true }
    }

    func keep(_ chunk: Data) {
        lock.withLock {
            if !readyLine && errorsBeforeReady.count < 65536 { errorsBeforeReady += chunk }
            errorsTail = (errorsTail + chunk).suffix(4096)
        }
    }
}

func relayStartFailure(_ errors: String, status: Int32, signalled: Bool) -> String {
    let reason = errors.trimmingCharacters(in: .whitespacesAndNewlines)
    if !reason.isEmpty { return reason }
    return signalled ? "the relay was ended by signal \(status) before it connected"
        : "the relay stopped before it connected, with exit status \(status)"
}
