import ArgumentParser
import Contacts
import EventKit
import XCTest
@testable import iris

final class MCPHTTPWritesTests: XCTestCase {
    func testDeleteReachesOneOccurrenceAtMost() throws {
        for passes: Any? in [nil, NSNull(), "this"] {
            var arguments: [String: Any] = ["id": "e1"]
            arguments["span"] = passes
            XCTAssertFalse(deletesPastOne(arguments), "\(String(describing: passes))")
        }
        let refused: [Any] = ["future", "Future", "FUTURE", " future", "future ", "this ", "This", "", "thi\u{0455}",
                              "this\u{0301}", "futur\u{0435}", ["future"], ["this"], 1, 0, true, false, ["span": "this"]]
        for value in refused {
            XCTAssertTrue(deletesPastOne(["id": "e1", "span": value]), "\(value)")
        }
        // Whatever passes is the default or "this", and the command reads only "future" as more than one.
        XCTAssertEqual(try DeleteEvent.parse(["e1"]).span, "this")
        for spelling in ["Future", " future", "future\n", "fu\u{0074}ure\u{200B}", "this "] {
            XCTAssertThrowsError(try parseSpan(spelling), spelling)
        }
    }

    func testSeeding() {
        let boot = "11111111-2222-3333-4444-555555555555"
        let now = 10_000.0
        func saved(_ lines: [String]) -> [Double] { savedWriteTimes(lines.joined(separator: "\n"), boot: boot, now: now) }
        // This boot: the times as they are, oldest first; one a window old or older is gone, one ahead is now.
        XCTAssertEqual(saved([boot, "\(now - 3600)", "\(now - 10)", "\(now - 3599)", "\(now + 5)"]),
                       [now - 3599, now - 10, now])
        XCTAssertEqual(saved([]), [])
        XCTAssertEqual(saved([boot]), [])
        XCTAssertEqual(saved((0..<30).map { "\(now - Double($0))" }), Array(repeating: now, count: 20), "no boot line")
        XCTAssertEqual(saved([boot] + (0..<30).map { "\(now - Double($0))" }), (0..<20).reversed().map { now - Double($0) })
        // Another boot, no boot line, or anything unreadable: every entry counts as just made.
        let justMade = [now, now]
        XCTAssertEqual(saved(["99999999-2222-3333-4444-555555555555", "\(now - 3000)", "\(now - 4000)"]), justMade)
        XCTAssertEqual(saved(["\(now - 3000)", "\(now - 4000)"]), justMade)
        XCTAssertEqual(saved(["junk", "\(now - 3000)"]), justMade)
        XCTAssertEqual(saved([boot, "\(now - 3000)", "nan"]), justMade)
        XCTAssertEqual(saved([boot, "\(now - 3000)", "x"]), justMade)
        // A blank line is a line that is not a time; the file's own last newline, also as CRLF, is not a line.
        XCTAssertEqual(saved([boot, "", "\(now - 3000)"]), justMade)
        XCTAssertEqual(saved(["", boot, "\(now - 3000)"]).count, 3)
        XCTAssertEqual(savedWriteTimes("\(boot)\r\n\(now - 10)\r\n", boot: boot, now: now), [now - 10])
    }

    // WriteGuard itself, in a folder of its own, with a stand-in for the command: no Calendar.
    private func guarded() throws -> (WriteGuard, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("iris-test-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let guarding = try WriteGuard(stateDir: folder.path)
        guarding.seed()
        return (guarding, folder)
    }

    private func counted(_ folder: URL) throws -> Int {
        let text = try String(contentsOf: folder.appendingPathComponent("http-write-times"), encoding: .utf8)
        return text.split(separator: "\n").count - 1        // the first line is the boot session
    }

    private func tool(_ name: String) throws -> Tool { try XCTUnwrap(tools.first { $0.name == name }) }

    func testCountIsSavedBeforeTheCommandRuns() throws {
        let (guarding, folder) = try guarded()
        var marks: [String] = []
        var ran = false
        _ = try guarding.call(try tool("add_event"), [:], {
            ran = true
            XCTAssertEqual(try self.counted(folder), 1)
            return ToolCall(result: toolResult("{}"), started: true)
        }, marks: &marks)
        XCTAssertTrue(ran)
    }

    func testRefusalsNeverRunTheCommand() throws {
        let (guarding, folder) = try guarded()
        var marks: [String] = []
        let never: () throws -> ToolCall = { XCTFail("the command ran"); return ToolCall(result: [:]) }
        let result = try guarding.call(try tool("delete_event"), ["id": "e1", "span": "future"], never, marks: &marks)
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertEqual(try counted(folder), 0, "a refused span is not counted")
        for _ in 0..<writesPerHour {
            _ = try guarding.call(try tool("update_event"), [:], { ToolCall(result: toolResult("no", isError: true), started: true) },
                                  marks: &marks)
        }
        let limited = try guarding.call(try tool("add_event"), [:], never, marks: &marks)
        XCTAssertTrue(recordedText(limited).text.contains("limit of \(writesPerHour)"))
        XCTAssertNotNil(recordedText(limited).text.range(of: #"about 60 minutes, at \d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(Z|[+-]\d\d:\d\d)\."#,
                                                         options: .regularExpression))
        XCTAssertTrue(recordedText(limited).text.contains("\"writesLeft\":0"))
        XCTAssertEqual(marks, ["span-refused", "write-limit"])
    }

    func testReminderWritesShareTheCount() throws {
        let (guarding, folder) = try guarded()
        var marks: [String] = []
        let names = (httpWriteToolNames + httpReminderWriteToolNames).shuffled()
        for index in 0..<writesPerHour {
            _ = try guarding.call(try tool(names[index % names.count]), [:],
                                  { ToolCall(result: toolResult("no", isError: true), started: true) }, marks: &marks)
        }
        XCTAssertEqual(try counted(folder), writesPerHour)
        let records = try String(contentsOf: folder.appendingPathComponent("http-writes.log"), encoding: .utf8)
        XCTAssertEqual(records.split(separator: "\n").count, writesPerHour)
        // Past the limit a write of either kind is refused and never runs.
        let never: () throws -> ToolCall = { XCTFail("the command ran"); return ToolCall(result: [:]) }
        for name in httpReminderWriteToolNames + httpWriteToolNames {
            let result = try guarding.call(try tool(name), ["id": "r1"], never, marks: &marks)
            XCTAssertTrue(recordedText(result).text.contains("limit of \(writesPerHour)"), name)
        }
        XCTAssertEqual(try counted(folder), writesPerHour)
    }

    func testFailedSaveRefusesWithoutCounting() throws {
        let (guarding, folder) = try guarded()
        let times = folder.appendingPathComponent("http-write-times")
        try FileManager.default.removeItem(at: times)
        try FileManager.default.createDirectory(at: times.appendingPathComponent("full"), withIntermediateDirectories: true)
        var marks: [String] = []
        let result = try guarding.call(try tool("add_event"), [:], { XCTFail("the command ran"); return ToolCall(result: [:]) },
                                       marks: &marks)
        XCTAssertTrue(recordedText(result).text.contains("could not be counted"))
        XCTAssertEqual(marks, ["times-failed"])
        // Nothing left behind: the temporary file is removed when the save fails.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["http-write-times"])
        XCTAssertEqual(guarding.budget()?.left, writesPerHour, "never counted, not even for a moment")
        XCTAssertTrue(recordedText(result).text.contains("\"writesLeft\":\(writesPerHour)"))
        // Not counted: once the file can be saved again, the next write is the first one.
        try FileManager.default.removeItem(at: times)
        var ran = false
        _ = try guarding.call(try tool("add_event"), [:], {
            ran = true
            XCTAssertEqual(try self.counted(folder), 1)
            return ToolCall(result: toolResult("{}"), started: true)
        }, marks: &marks)
        XCTAssertTrue(ran)
    }

    func testOneGuardPerFolder() throws {
        let (guarding, folder) = try guarded()
        XCTAssertThrowsError(try WriteGuard(stateDir: folder.path)) { error in
            XCTAssertTrue("\(error)".contains("in use by another"))
        }
        withExtendedLifetime(guarding) {}
    }

    func testUnexpectedResultIsRecordedWhole() throws {
        let (guarding, folder) = try guarded()
        var marks: [String] = []
        let odd: [String: Any] = ["content": [["type": "image", "data": "x"]], "extra": [1, 2]]
        _ = try guarding.call(try tool("add_event"), [:], { ToolCall(result: odd, started: true) }, marks: &marks)
        let line = try String(contentsOf: folder.appendingPathComponent("http-writes.log"), encoding: .utf8)
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(record["error"] as? Bool, true)
        let text = try XCTUnwrap(record["text"] as? String)
        XCTAssertTrue(text.hasPrefix("unexpected result: "))
        let kept = try JSONSerialization.jsonObject(with: Data(text.dropFirst("unexpected result: ".count).utf8))
        XCTAssertEqual(kept as? NSDictionary, odd as NSDictionary)
    }

    func testUntilNextWrite() {
        let full = Array(repeating: 1000.0, count: 20)
        XCTAssertNil(secondsUntilNextWrite(Array(full.dropFirst()), now: 1000))
        XCTAssertEqual(secondsUntilNextWrite(full, now: 1000), 3600)
        XCTAssertEqual(secondsUntilNextWrite(full, now: 1000 + 3540), 60)
        XCTAssertNil(secondsUntilNextWrite(full, now: 1000 + 3600))
        // The write that has to age out is the 20th newest, not the oldest.
        XCTAssertEqual(secondsUntilNextWrite([0] + full.map { $0 + 10 }, now: 1010), 3600)
        XCTAssertEqual(wholeMinutes(3600), 60)
        XCTAssertEqual(wholeMinutes(60), 1)                                   // exactly a minute left
        XCTAssertEqual(wholeMinutes(60.1), 2)
        XCTAssertEqual(wholeMinutes(0.1), 1)                                  // never zero
    }

    func testWriteBudget() throws {
        let wall = Date(timeIntervalSinceReferenceDate: 800_000_000)
        // None counted: all left, no reset time.
        XCTAssertEqual(writeBudget([], now: 1000, wallNow: wall), WriteBudget(left: 20, perHour: 20, resetAt: nil))
        // Only the last window counts; all are free again a window after the newest, on the wall clock.
        XCTAssertEqual(writeBudget([0, 500, 900], now: 4000, wallNow: wall),
                       WriteBudget(left: 18, perHour: 20, resetAt: wall.addingTimeInterval(900 + 3600 - 4000)))
        // A full hour: none left, never below 0.
        let full = (0..<25).map { 1000 + Double($0) }
        XCTAssertEqual(writeBudget(full, now: 1100, wallNow: wall),
                       WriteBudget(left: 0, perHour: 20, resetAt: wall.addingTimeInterval(1024 + 3600 - 1100)))
        XCTAssertEqual(writeBudget(full, now: 1024 + 3600, wallNow: wall).resetAt, nil)
        // The refusal cap: below it the writes decide; at it none is left until the oldest refusal ages out.
        let refused = (0..<refusalsPerHour).map { 500 + Double($0) }
        XCTAssertEqual(writeBudget([900], refused: Array(refused.dropFirst()), now: 1000, wallNow: wall),
                       writeBudget([900], now: 1000, wallNow: wall))
        // At the cap the reset is the later of the cap lifting (500 + 3600) and the counted write being free (900 + 3600).
        XCTAssertEqual(writeBudget([900], refused: refused, now: 1000.5, wallNow: wall),
                       WriteBudget(left: 0, perHour: 20, resetAt: wall.addingTimeInterval(3500)))
        XCTAssertEqual(writeBudget([], refused: refused, now: 1000.5, wallNow: wall),
                       WriteBudget(left: 0, perHour: 20, resetAt: wall.addingTimeInterval(3100)))
        XCTAssertEqual(writeBudget([], refused: refused, now: 500 + 3600, wallNow: wall).left, 20)
        // Never early: a reset at .1 or .9 of a second is the next whole second, a whole second stays.
        XCTAssertEqual(writeBudget([900.1], now: 1000, wallNow: wall).resetAt, wall.addingTimeInterval(3501))
        XCTAssertEqual(writeBudget([900.9], now: 1000, wallNow: wall).resetAt, wall.addingTimeInterval(3501))
        XCTAssertEqual(writeBudget([900], now: 1000, wallNow: wall).resetAt, wall.addingTimeInterval(3500))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(writeBudget([], now: 0, wallNow: wall).json.utf8))
            as? [String: Any])
        XCTAssertEqual(json["writesLeft"] as? Int, 20)
        XCTAssertTrue(json["writesResetAt"] is NSNull)
    }

    func testEveryWriteResultEndsWithTheBudget() throws {
        let (guarding, folder) = try guarded()
        var marks: [String] = []
        func budget(_ result: [String: Any]) throws -> [String: Any] {
            let parts = try XCTUnwrap(result["content"] as? [[String: Any]])
            XCTAssertEqual(parts.count, 2)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data((parts[1]["text"] as? String ?? "").utf8)) as? [String: Any])
        }
        let added = try guarding.call(try tool("add_event"), [:], { ToolCall(result: toolResult("{\"id\":\"e1\"}"), started: true) },
                                      marks: &marks)
        XCTAssertEqual((added["content"] as? [[String: Any]])?.first?["text"] as? String, "{\"id\":\"e1\"}")
        XCTAssertEqual(try budget(added)["writesLeft"] as? Int, writesPerHour - 1)
        XCTAssertTrue(try budget(added)["writesResetAt"] is String)
        // The record keeps the result without it.
        let record = try String(contentsOf: folder.appendingPathComponent("http-writes.log"), encoding: .utf8)
        XCTAssertFalse(record.contains("writesLeft"))
        // A refusal carries it too; write_budget reads it without counting.
        let refused = try guarding.call(try tool("delete_event"), ["id": "e1", "span": "future"], { ToolCall(result: [:]) },
                                        marks: &marks)
        XCTAssertEqual(try budget(refused)["writesLeft"] as? Int, writesPerHour - 1)
        let read = try guarding.call(writeBudgetTool, [:], { XCTFail("a command ran"); return ToolCall(result: [:]) }, marks: &marks)
        let readParts = try XCTUnwrap(read["content"] as? [[String: Any]])
        XCTAssertEqual(readParts.count, 1)
        XCTAssertNil(read["isError"])
        let told = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((readParts[0]["text"] as? String ?? "").utf8))
            as? [String: Any])
        XCTAssertEqual(told["writesLeft"] as? Int, writesPerHour - 1)
        XCTAssertEqual(told["writesPerHour"] as? Int, writesPerHour)
        XCTAssertEqual(told["writesResetAt"] as? String, try budget(added)["writesResetAt"] as? String)
        XCTAssertEqual(try counted(folder), 1)
        XCTAssertEqual(try guarding.call(writeBudgetTool, ["x": 1], { ToolCall(result: [:]) }, marks: &marks)["isError"] as? Bool, true)

        XCTAssertEqual(try counted(folder), 1)
    }

    // Every JSON-RPC error answering a write call gets the budget as its data, as the HTTP server sends it.
    func testWithBudgetAddsTheBudgetToWriteErrors() throws {
        let (guarding, folder) = try guarded()
        let offering = [try tool("add_event")]
        func asked(_ arguments: String, _ run: @escaping () throws -> ToolCall) -> [String: Any] {
            var marks: [String] = []
            let line = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"add_event","arguments":"# + arguments + "}}"
            let response = respond(to: line, offering: offering, guarded: { tool, arguments, _ in
                try guarding.call(tool, arguments, run, marks: &marks)
            })
            return withBudget(response ?? [:], guarding.budget())
        }
        func data(_ response: [String: Any]) -> [String: Any]? {
            (response["error"] as? [String: Any])?["data"] as? [String: Any]
        }
        // Arguments that are not an object: refused before the guard, not counted.
        let invalid = asked("1", { XCTFail("the command ran"); return ToolCall(result: [:]) })
        XCTAssertEqual((invalid["error"] as? [String: Any])?["code"] as? Int, -32602)
        XCTAssertEqual(data(invalid)?["writesLeft"] as? Int, writesPerHour)
        XCTAssertTrue(data(invalid)?["writesResetAt"] is NSNull)
        // Thrown before any process launched (the server stopping): given back, and the budget says so.
        let stopping = asked("{}", { throw RPCError(code: -32603, message: "the server is stopping") })
        XCTAssertEqual((stopping["error"] as? [String: Any])?["message"] as? String, "the server is stopping")
        XCTAssertEqual(data(stopping)?["writesLeft"] as? Int, writesPerHour)
        XCTAssertEqual(try counted(folder), 0)
        _ = asked("{}", { ToolCall(result: toolResult("{}"), started: true) })
        // Data already there: an object keeps its keys and gains the budget's; anything else is left as it is.
        let version: [String: Any] = ["error": ["code": -32022, "message": "m", "data": ["supported": ["x"], "requested": "y"]]]
        let merged = try XCTUnwrap(data(withBudget(version, guarding.budget())))
        XCTAssertEqual(merged["requested"] as? String, "y")
        XCTAssertEqual(merged["writesLeft"] as? Int, writesPerHour - 1)
        let kept: [String: Any] = ["error": ["code": 1, "message": "m", "data": "x"]]
        XCTAssertEqual(withBudget(kept, guarding.budget()) as NSDictionary, kept as NSDictionary)
        let result: [String: Any] = ["result": ["content": []]]
        XCTAssertEqual(withBudget(result, guarding.budget()) as NSDictionary, result as NSDictionary)
        XCTAssertNil(data(withBudget(["error": ["code": 1, "message": "m"]], nil)))
    }

    func testToolWithoutCommandIsRefused() throws {
        let line = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"write_budget","arguments":{}}}"#
        let error = try XCTUnwrap(respond(to: line, offering: [writeBudgetTool])?["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? Int, -32603)
        XCTAssertEqual(error["message"] as? String, "write_budget is not a command")
    }

    func testNoBudgetBeforeSeed() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("iris-test-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let guarding = try WriteGuard(stateDir: folder.path)
        var marks: [String] = []
        let early = try guarding.call(writeBudgetTool, [:], { ToolCall(result: [:]) }, marks: &marks)
        XCTAssertEqual(early["isError"] as? Bool, true)
        XCTAssertTrue(recordedText(early).text.contains("the server is starting"))
        guarding.seed()
        XCTAssertEqual(guarding.budget(), WriteBudget(left: writesPerHour, perHour: writesPerHour, resetAt: nil))
    }

    func testRecordedText() {
        XCTAssertTrue(recordedText(toolResult("{\"id\": \"e1\"}")) == (false, "{\"id\": \"e1\"}"))
        XCTAssertTrue(recordedText(toolResult("no event with id e1", isError: true)) == (true, "no event with id e1"))
        // Anything else is kept whole and marked an error.
        let odd: [[String: Any]] = [
            [:], ["content": "text"], ["content": [[:]]], ["content": [["type": "image", "data": "x"]]],
            ["content": [["type": "text", "text": 1]]], ["content": [["type": "text", "text": "x"]], "isError": "no"],
            ["content": [["type": "text", "text": "x"]], "isError": 0],
        ]
        for result in odd {
            let (error, text) = recordedText(result)
            XCTAssertTrue(error && text.hasPrefix("unexpected result: "), "\(result)")
        }
    }

    // A call the command refused before any change is given back; one that may have changed something is not.
    func testRefundDecision() {
        XCTAssertTrue(endedUnchanged(.exit, 64, marked: false), "a usage error")
        XCTAssertTrue(endedUnchanged(.exit, 1, marked: true), "the marker")
        XCTAssertFalse(endedUnchanged(.exit, 1, marked: false), "an error without the marker")
        XCTAssertFalse(endedUnchanged(.uncaughtSignal, 15, marked: true), "stopped by a signal, marker or not")
        XCTAssertFalse(endedUnchanged(.uncaughtSignal, 64, marked: false))
        XCTAssertFalse(endedUnchanged(.exit, 0, marked: true), "a success")
    }

    // The marker line is the nonce's alone, taken out whole; text a caller put in an error is never taken for it.
    func testUnchangedMarkIsTakenOut() {
        let nonce = "N1"
        let errors = "@unchanged N1\nError: no event with id @unchanged x\n@unchanged N2\n"
        let (text, marked) = takingUnchangedMark(errors, nonce: nonce)
        XCTAssertTrue(marked)
        XCTAssertEqual(text, "Error: no event with id @unchanged x\n@unchanged N2\n")
        XCTAssertFalse(takingUnchangedMark("Error: x\n@unchanged N2\n", nonce: nonce).marked)
        XCTAssertTrue(takingUnchangedMark(errors, nonce: nil) == (errors, false), "not asked for, left alone")
        // What the command prints: only for a refusal before any change, and only when given a nonce.
        XCTAssertEqual(unchangedMark(IrisError.refusal("no event with id x"), nonce: nonce), "@unchanged N1")
        XCTAssertNil(unchangedMark(IrisError("save failed: x"), nonce: nonce))
        XCTAssertNil(unchangedMark(IrisError.refusal("x"), nonce: nil))
        XCTAssertNil(unchangedMark(IrisError.refusal("x"), nonce: "a\nb"))
        XCTAssertNil(unchangedMark(ValidationError("x"), nonce: nonce))
    }

    func testRefusedCallIsGivenBack() throws {
        let (guarding, folder) = try guarded()
        var marks: [String] = []
        let refused = try guarding.call(try tool("update_event"), [:], {
            XCTAssertEqual(try self.counted(folder), 1, "counted before it runs")
            return ToolCall(result: toolResult("Error: no event with id x", isError: true), started: true, unchanged: true)
        }, marks: &marks)
        XCTAssertEqual(try counted(folder), 0)
        XCTAssertEqual(guarding.budget()?.left, writesPerHour)
        XCTAssertTrue(recordedText(refused).text.hasSuffix("\"writesLeft\":\(writesPerHour),\"writesPerHour\":\(writesPerHour),\"writesResetAt\":null}"))
        // Still recorded, as the command said it.
        let record = try String(contentsOf: folder.appendingPathComponent("http-writes.log"), encoding: .utf8)
        XCTAssertTrue(record.contains("no event with id x"))
        // Arguments that make no command line never start it, and are given back too.
        _ = try guarding.call(try tool("add_event"), [:], { ToolCall(result: toolResult("bad", isError: true)) }, marks: &marks)
        XCTAssertEqual(try counted(folder), 0)
        // An error that may have come after a change stays counted.
        _ = try guarding.call(try tool("add_event"), [:], { ToolCall(result: toolResult("save failed", isError: true), started: true) },
                              marks: &marks)
        XCTAssertEqual(try counted(folder), 1)
        XCTAssertEqual(marks, ["refunded", "refunded"])
    }

    func testRefusedCallsHaveTheirOwnLimit() throws {
        let (guarding, folder) = try guarded()
        var marks: [String] = []
        let refusing: () throws -> ToolCall = { ToolCall(result: toolResult("no", isError: true), started: true, unchanged: true) }
        for _ in 0..<refusalsPerHour {
            _ = try guarding.call(try tool("update_event"), [:], refusing, marks: &marks)
        }
        let never: () throws -> ToolCall = { XCTFail("the command ran"); return ToolCall(result: [:]) }
        let limited = try guarding.call(try tool("add_event"), [:], never, marks: &marks)
        let text = recordedText(limited).text
        XCTAssertTrue(text.hasPrefix("Too many refused write calls this hour: \(refusalsPerHour) calendar write calls"), text)
        XCTAssertNotNil(text.range(of: #"about 60 minutes, at \d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(Z|[+-]\d\d:\d\d)\."#,
                                   options: .regularExpression))
        // Not counted; while the cap holds the budget says no write is allowed, until the oldest refusal is an hour old.
        XCTAssertEqual(try counted(folder), 0)
        let budget = try XCTUnwrap(guarding.budget())
        XCTAssertEqual(budget.left, 0)
        XCTAssertTrue(text.contains("\"writesLeft\":0,"), text)
        let reset = try XCTUnwrap(budget.resetAt).timeIntervalSinceNow
        XCTAssertTrue(reset > writeWindow - 120 && reset <= writeWindow + 1, "\(reset)")
        let told = try guarding.call(writeBudgetTool, [:], never, marks: &marks)
        XCTAssertTrue(recordedText(told).text.contains("\"writesLeft\":0,"))
        XCTAssertEqual(marks.last, "refusal-limit")
        XCTAssertEqual(marks.filter { $0 == "refunded" }.count, refusalsPerHour)
        // A refusal by the limit is not itself counted as refused, and the record has none of them.
        let records = try String(contentsOf: folder.appendingPathComponent("http-writes.log"), encoding: .utf8)
        XCTAssertEqual(records.split(separator: "\n").count, refusalsPerHour)
    }

    // Each write command refuses before any change with an error marked unchanged, and fails after one without it.
    func testWriteCommandsMarkOnlyRefusalsBeforeAnyChange() throws {
        // Calendar: a calendar not found (add), only-mine, a placeholder id; a failed save or remove.
        XCTAssertThrowsError(try resolveCalendars(["x"], among: [], allowed: nil)) {
            XCTAssertEqual(($0 as? IrisError)?.unchanged, true)
        }
        XCTAssertThrowsError(try refuseShared(organizer: nil, attendees: [Attendee(name: "Bo", email: "bo@example.com",
            status: "accepted", role: "required", type: "person", isCurrentUser: false)], changing: "changing", "changed")) {
            XCTAssertEqual(($0 as? IrisError)?.unchanged, true)
        }
        XCTAssertThrowsError(try findEvent("x:NativeStorePersistentID:1", occurrence: nil, span: .thisEvent, in: EKEventStore(),
                                           allowed: nil)) { XCTAssertEqual(($0 as? IrisError)?.unchanged, true) }
        XCTAssertFalse(storeFailure("save", NSError(domain: "x", code: 1)).unchanged)
        XCTAssertFalse(storeFailure("delete", NSError(domain: "x", code: 1)).unchanged)
        // Reminders: an id or list out of scope; the same failed save or remove.
        XCTAssertThrowsError(try findReminder("x", in: EKEventStore(), allowed: [])) {
            XCTAssertEqual(($0 as? IrisError)?.unchanged, true)
        }
        XCTAssertThrowsError(try writableList("x", in: EKEventStore(), allowed: [])) {
            XCTAssertEqual(($0 as? IrisError)?.unchanged, true)
        }
        // Notes: a folder not found; a note sent to Notes, or made and not read back.
        XCTAssertTrue(noSuchFolder("x").unchanged)
        XCTAssertFalse(unconfirmedNote(folder: "f", reason: "r").unchanged)
        XCTAssertThrowsError(try readBack("n1", in: AddFolder(id: "f1", name: "f", topLevel: false), scoped: false) { _ in
            throw IrisError.refusal("no note")
        }) { XCTAssertEqual(($0 as? IrisError)?.unchanged, false) }
        // Contacts: a card with a note and a request refused as made wrote nothing; another save error, or a read back
        // after the save, may have.
        let note = NSError(domain: NSCocoaErrorDomain, code: 134092)
        XCTAssertTrue(saveFailure(note, name: "Ann", id: "C1").unchanged)
        XCTAssertTrue(saveFailure(NSError(domain: CNErrorDomain, code: CNError.Code.recordNotWritable.rawValue), name: nil, id: nil).unchanged)
        XCTAssertFalse(saveFailure(NSError(domain: NSCocoaErrorDomain, code: 4097), name: "Ann", id: "C1").unchanged)
        XCTAssertThrowsError(try contactReadBack("C1", added: true) { _ in throw IrisError.refusal("x") }) {
            XCTAssertEqual(($0 as? IrisError)?.unchanged, false)
        }
    }

    // A refund on exit 64 is safe only while no write command gives a usage error after a change. This checks the
    // helpers that run after a change; a ValidationError thrown directly in a command's run() after its save is not
    // caught here: AGENTS.md states the rule.
    func testAfterAChangeNeverAUsageError() {
        let post: [() throws -> Void] = [
            { throw storeFailure("save", NSError(domain: "x", code: 1)) },
            { throw unconfirmedNote(folder: "f", reason: "r") },
            { _ = try readBack("n1", in: AddFolder(id: "f1", name: "f", topLevel: false), scoped: false) { _ in throw ValidationError("x") } },
            { throw saveFailure(NSError(domain: NSCocoaErrorDomain, code: 4097), name: nil, id: nil) },
            { try contactReadBack("C1", added: true) { _ in throw ValidationError("x") } },
        ]
        for failure in post {
            XCTAssertThrowsError(try failure()) { XCTAssertTrue($0 is IrisError && !($0 as! IrisError).unchanged, "\($0)") }
        }
    }

    func testNewestLines() {
        let lines = Data("aaaa\nbbbb\ncccc\n".utf8)
        XCTAssertEqual(newestLines(lines, within: 10), Data("bbbb\ncccc\n".utf8))
        XCTAssertEqual(newestLines(lines, within: 100), lines)
        // The newest is kept whole even when it alone is larger.
        XCTAssertEqual(newestLines(Data("a\n0123456789\n".utf8), within: 4), Data("0123456789\n".utf8))
    }
}
