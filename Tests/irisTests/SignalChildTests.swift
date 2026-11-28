import Foundation
import XCTest
@testable import iris

final class SignalChildTests: XCTestCase {
    private func sleeper() throws -> (Process, DispatchSemaphore) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        return (process, exited)
    }

    func testOnlyTheChildItWasLaunchedAsIsSignalled() throws {
        let (process, exited) = try sleeper()
        let identity = try XCTUnwrap(identifyChild(process))
        defer { signalChild(process, identity, SIGKILL) }
        XCTAssertEqual(identity.pid, process.processIdentifier)

        // Another start time, as a pid given to another process would have: no signal.
        signalChild(process, ServerIdentity(pid: identity.pid, started: identity.started - 1), SIGKILL)
        XCTAssertEqual(exited.wait(timeout: .now() + 0.5), .timedOut)
        XCTAssertTrue(process.isRunning)

        signalChild(process, identity, SIGTERM)
        XCTAssertEqual(exited.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(process.terminationStatus, SIGTERM)
    }

    func testAChildWithNoIdentityIsStillStopped() throws {
        // A lookup refused at launch leaves no identity: the child is signalled as before, never left running.
        let (process, exited) = try sleeper()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }  // test cleanup only
        signalChild(process, nil, SIGTERM)
        XCTAssertEqual(exited.wait(timeout: .now() + 5), .success)
    }

    func testALiveChildIsAlwaysNamedAtLaunch() throws {
        // Where the lookup is allowed, as here, a live child gets the full check.
        for _ in 0..<20 {
            let (process, exited) = try sleeper()
            defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }  // test cleanup only
            let identity = try XCTUnwrap(identifyChild(process))
            signalChild(process, identity, SIGKILL)
            XCTAssertEqual(exited.wait(timeout: .now() + 5), .success)
        }
    }
}
