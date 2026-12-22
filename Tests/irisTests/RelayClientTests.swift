import XCTest
@testable import iris

/// The bundled relay helper's lifecycle with a stand-in script: connecting, stopping, port change, crash restart,
/// start failure, leftover cleanup, and `--print-url`.
final class RelayClientTests: XCTestCase {
    private var folder = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        folder = NSTemporaryDirectory() + "iris-relay-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: folder + "/defaults")
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: folder + "/defaults")
        try? FileManager.default.removeItem(atPath: folder)
    }

    private func script(_ body: String) throws -> String {
        let path = folder + "/relay-" + UUID().uuidString
        try ("#!/bin/sh\n" + body + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o700)
        return path
    }

    @MainActor
    private func relay(_ executable: String, timing: RelayTiming = RelayTiming(),
                       lookup: @escaping (pid_t) -> (started: Double, parent: pid_t)? = processStart,
                       strays: @escaping () -> [ServerIdentity] = { [] },
                       seen: @escaping (RelayPhase) -> Void = { _ in }) -> RelayClient {
        RelayClient(executable: executable, stateDir: folder + "/state", log: folder + "/logs/relay.log",
                    defaults: defaults, lookup: lookup, strays: strays, timing: timing, changed: seen)
    }

    @MainActor
    private func wait(_ seconds: Double, until done: () -> Bool) {
        let deadline = DispatchTime.now() + seconds
        while !done() && DispatchTime.now() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    private let origin = "https://pcm22fkgt6ddvnhl.r.igdrasil.app"

    func testRelayPublicURL() throws {
        let helper = try script("echo \(origin)")
        XCTAssertEqual(try relayPublicURL(executable: helper, stateDir: folder + "/state"), origin)
        XCTAssertThrowsError(try relayPublicURL(executable: folder + "/missing", stateDir: folder + "/state"))
        let failing = try script("echo bad key >&2; exit 1")
        XCTAssertThrowsError(try relayPublicURL(executable: failing, stateDir: folder + "/state"))
    }

    func testRelayOrigin() {
        XCTAssertTrue(isRelayOrigin(origin))
        XCTAssertFalse(isRelayOrigin("https://mac.example.ts.net"))
        XCTAssertFalse(isRelayOrigin("https://a.b.r.igdrasil.app"))
        XCTAssertFalse(isRelayOrigin("https://evilr.igdrasil.app"))
    }

    /// A helper that comes up at another address than the server serves is stopped, never left connected.
    @MainActor
    func testRefusesAnotherAddress() throws {
        let helper = try script("echo https://other0000000000.r.igdrasil.app; trap 'exit 0' TERM; while true; do sleep 1; done")
        let client = relay(helper, timing: RelayTiming(restart: [0.1], retry: 60, stopGrace: 1, stable: 60))
        defer { client.quit() }
        client.turn(on: true)
        client.start(target: RelayTarget(port: 8788, origin: origin))
        wait(3) {
            if case .failed = client.phase { return true }
            return false
        }
        guard case .failed(let reason) = client.phase else { return XCTFail("phase \(client.phase)") }
        XCTAssertTrue(reason.contains("not at the public address"))
    }

    @MainActor
    func testStartsStopsAndTracksServerActiveAndPort() throws {
        let argsFile = folder + "/args.txt"
        let helper = try script("""
            echo "$@" >> "\(argsFile)"
            echo "https://pcm22fkgt6ddvnhl.r.igdrasil.app"
            echo "connected log line" >&2
            trap 'exit 0' TERM
            while true; do sleep 1; done
            """)
        let client = relay(helper)
        defer { client.quit() }

        // Stays off with the toggle on but no target: the switch's own server not on.
        client.turn(on: true)
        client.start(target: nil)
        wait(0.3) { false }
        XCTAssertEqual(client.phase, .off)
        XCTAssertEqual(client.starts, 0)

        client.sync(target: RelayTarget(port: 8788, origin: origin))
        wait(2) { client.phase == .connected(origin) }
        XCTAssertEqual(client.phase, .connected(origin))
        XCTAssertEqual(client.starts, 1)

        // Port change restarts the helper with the new target.
        client.sync(target: RelayTarget(port: 8799, origin: origin))
        wait(2) { client.starts == 2 && client.phase == .connected(origin) }
        XCTAssertEqual(client.starts, 2)

        // The server stopping, starting again or failing stops the helper.
        client.sync(target: nil)
        wait(2) { client.phase == .off }
        XCTAssertEqual(client.phase, .off)

        let args = try String(contentsOfFile: argsFile, encoding: .utf8)
        XCTAssertTrue(args.contains("--target http://127.0.0.1:8788"))
        XCTAssertTrue(args.contains("--target http://127.0.0.1:8799"))
        XCTAssertTrue(args.contains("--expect-origin \(origin)"))
        let log = try String(contentsOfFile: folder + "/logs/relay.log", encoding: .utf8)
        XCTAssertTrue(log.contains("connected log line"))
    }

    @MainActor
    func testStartFailureAndCrashRestart() throws {
        let failing = try script("echo unauthorized >&2; exit 1")
        let failedClient = relay(failing, timing: RelayTiming(restart: [0.1], retry: 5, stopGrace: 1, stable: 60))
        defer { failedClient.quit() }
        failedClient.start(target: RelayTarget(port: 8788, origin: origin))
        failedClient.turn(on: true)
        wait(2) {
            if case .failed = failedClient.phase { return true }
            return false
        }
        XCTAssertEqual(failedClient.phase, .failed("unauthorized"))

        let crasher = try script("""
            echo "https://pcm22fkgt6ddvnhl.r.igdrasil.app"
            exit 1
            """)
        let crashClient = relay(crasher, timing: RelayTiming(restart: [0.1, 0.1], retry: 5, stopGrace: 1, stable: 60))
        defer { crashClient.quit() }
        crashClient.start(target: RelayTarget(port: 8788, origin: origin))
        crashClient.turn(on: true)
        wait(2) { crashClient.starts >= 2 }
        XCTAssertGreaterThanOrEqual(crashClient.starts, 2)
    }

    /// The phase follows the helper: recorded as soon as it starts, connecting again after a drop, connected again on
    /// the next address line, and failed with the relay's words when it refuses this Mac, even after a connect.
    @MainActor
    func testFollowsDropsAndRefusal() throws {
        let gate = folder + "/gate"
        let helper = try script("""
            echo "\(origin)"
            while [ ! -f "\(gate)-1" ]; do sleep 0.05; done
            echo disconnected
            while [ ! -f "\(gate)-2" ]; do sleep 0.05; done
            echo "\(origin)"
            while [ ! -f "\(gate)-3" ]; do sleep 0.05; done
            echo "rejected by the relay: in use by another connection with this key" >&2
            exit 3
            """)
        let client = relay(helper, timing: RelayTiming(restart: [0.1], retry: 60, stopGrace: 1, stable: 60))
        defer { client.quit() }
        client.turn(on: true)
        client.start(target: RelayTarget(port: 8788, origin: origin))
        XCTAssertNotNil(defaults.object(forKey: RemoteAccessKey.relayChildPid), "recorded at launch")

        wait(2) { client.phase == .connected(origin) }
        XCTAssertEqual(client.phase, .connected(origin))
        FileManager.default.createFile(atPath: gate + "-1", contents: nil)
        wait(2) { client.phase == .connecting }
        XCTAssertEqual(client.phase, .connecting)
        FileManager.default.createFile(atPath: gate + "-2", contents: nil)
        wait(2) { client.phase == .connected(origin) }
        XCTAssertEqual(client.phase, .connected(origin))
        FileManager.default.createFile(atPath: gate + "-3", contents: nil)
        wait(2) {
            if case .failed = client.phase { return true }
            return false
        }
        XCTAssertEqual(client.phase, .failed("rejected by the relay: in use by another connection with this key"))
        XCTAssertEqual(client.starts, 1, "a refusal is not restarted at once")
    }

    @MainActor
    func testStopsLeftoverOnStart() throws {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        defer { if sleeper.isRunning { kill(sleeper.processIdentifier, SIGKILL) } }
        let pid = sleeper.processIdentifier
        let realStart = try XCTUnwrap(processStart(pid)).started

        defaults.set(Int(pid), forKey: RemoteAccessKey.relayChildPid)
        defaults.set(realStart, forKey: RemoteAccessKey.relayChildStarted)

        let helper = try script("echo https://pcm22fkgt6ddvnhl.r.igdrasil.app; trap 'exit 0' TERM; while true; do sleep 1; done")
        // Report parent == 1 (launchd) for the sleeper to simulate an orphan from an earlier crash.
        let client = relay(helper, lookup: { other in
            guard let info = processStart(other) else { return nil }
            return (info.started, other == pid ? 1 : info.parent)
        })
        defer { client.quit() }
        client.start(target: nil)
        wait(2) { !sleeper.isRunning }
        XCTAssertFalse(sleeper.isRunning)
    }

    /// A helper an older Iris left unrecorded, its parent now launchd, is stopped before this one starts: it holds the
    /// key, and the relay would refuse every new one as in use while it runs. Nothing starts until it is gone.
    @MainActor
    func testStopsUnrecordedStrayBeforeLaunch() throws {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        defer { if sleeper.isRunning { kill(sleeper.processIdentifier, SIGKILL) } }
        let pid = sleeper.processIdentifier
        let stray = ServerIdentity(pid: pid, started: try XCTUnwrap(processStart(pid)).started)
        XCTAssertNil(defaults.object(forKey: RemoteAccessKey.relayChildPid))

        let helper = try script("echo \"\(origin)\"; trap 'exit 0' TERM; while true; do sleep 1; done")
        let client = relay(helper, lookup: { other in
            guard let info = processStart(other) else { return nil }
            return (info.started, other == pid ? 1 : info.parent)
        }, strays: { [stray] })
        defer { client.quit() }
        client.turn(on: true)
        client.start(target: RelayTarget(port: 8788, origin: origin))
        XCTAssertEqual(client.starts, 0, "not started while the stray runs")
        wait(2) { !sleeper.isRunning }
        XCTAssertFalse(sleeper.isRunning)
        wait(2) { client.phase == .connected(origin) }
        XCTAssertEqual(client.phase, .connected(origin))
        XCTAssertEqual(client.starts, 1)
    }

    /// A stray is stopped at launch with Iris Relay off too: left running it could publish its old port.
    @MainActor
    func testStopsStrayWhileOff() throws {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        defer { if sleeper.isRunning { kill(sleeper.processIdentifier, SIGKILL) } }
        let pid = sleeper.processIdentifier
        let stray = ServerIdentity(pid: pid, started: try XCTUnwrap(processStart(pid)).started)
        let client = relay(try script("exit 1"), lookup: { other in
            guard let info = processStart(other) else { return nil }
            return (info.started, other == pid ? 1 : info.parent)
        }, strays: { [stray] })
        defer { client.quit() }
        client.start(target: nil)
        wait(2) { !sleeper.isRunning }
        XCTAssertFalse(sleeper.isRunning)
        XCTAssertEqual(client.starts, 0)
    }

    /// A stray is a relay helper whose parent is launchd using this state folder, from wherever it ran, given its
    /// folder either way Go reads a flag; not one that is still some app's child, another program, or another key.
    func testOrphanedRelayHelperRule() {
        let state = folder + "/state"
        let helper = "/Applications/Iris.app/Contents/MacOS/iris-relay-client"
        let moved = NSHomeDirectory() + "/Downloads/Iris.app/Contents/MacOS/iris-relay-client"
        let args = { (spelling: [String]) in [helper] + spelling + ["--target", "http://127.0.0.1:8788"] }
        func stray(_ parent: pid_t, _ executable: String, _ arguments: [String]) -> Bool {
            isOrphanedRelayHelper(parent: parent, executable: executable, arguments: arguments, stateDir: state)
        }
        XCTAssertTrue(stray(1, helper, args(["--state-dir", state])))
        XCTAssertTrue(stray(1, moved, args(["-state-dir=" + state])))
        XCTAssertFalse(stray(4242, helper, args(["--state-dir", state])))
        XCTAssertFalse(stray(1, "/bin/sleep", args(["--state-dir", state])))
        XCTAssertFalse(stray(1, helper, args(["--state-dir", folder + "/other"])))
        XCTAssertFalse(stray(1, helper, args([])))
        XCTAssertTrue(orphanedRelayHelpers(stateDir: state).isEmpty)
    }
}
