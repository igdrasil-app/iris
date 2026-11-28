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

    func testAChildNotLookedUpAtLaunchIsLookedUpWhenTheSignalIsDue() throws {
        let (process, exited) = try sleeper()
        signalChild(process, nil, SIGTERM)
        XCTAssertEqual(exited.wait(timeout: .now() + 5), .success)
    }

    func testCollectLeavesAChildItCannotSignalInsteadOfWaitingForever() throws {
        let (process, exited) = try sleeper()
        let identity = try XCTUnwrap(identifyChild(process))
        defer { signalChild(process, identity, SIGKILL) }
        let output = Pipe()
        let errors = Pipe()
        let started = Date()
        // Another start time, as for a pid given away: neither signal reaches it, and collect must still answer.
        let stranger = ServerIdentity(pid: identity.pid, started: identity.started - 1)
        XCTAssertNil(collect(process, stranger, output, errors, exited: exited, within: 1))
        XCTAssertLessThan(Date().timeIntervalSince(started), 8)
        XCTAssertTrue(process.isRunning)
    }
}
