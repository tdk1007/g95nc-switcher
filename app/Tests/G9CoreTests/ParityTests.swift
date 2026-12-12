import XCTest
@testable import G9Core
import G9Mock

/// The 23 cases of tests/run.sh (g95nc.sh against tests/mock-betterdisplaycli), against the Swift engine and
/// the Swift mock. Same DDC writes, same end state, same failures.
final class ParityTests: XCTestCase {
    struct Case {
        let name: String
        let state: MockMonitor.State
        var env: [String: String] = [:]
        let command: Command
        let writes: [String]
        let end: MockMonitor.State?
        var fails: String? = nil
    }

    let P = MockMonitor.State.personal, W = MockMonitor.State.work, M = MockMonitor.State.mixed

    var cases: [Case] { [
        Case(name: "personal->work", state: P, command: .switchTo("work"),
             writes: ["set 0xE2=0x0001", "set 0xE3=0x0000"], end: .init(layout: 0x3901, main: 0, left: 0, right: 1)),
        Case(name: "personal->toggle", state: P, command: .toggle,
             writes: ["set 0xE2=0x0001", "set 0xE3=0x0000"], end: .init(layout: 0x3901, main: 0, left: 0, right: 1)),
        Case(name: "personal->mixed", state: P, command: .switchTo("mixed"),
             writes: ["set 0xE2=0x0001", "set 0xE3=0x0100"], end: .init(layout: 0x3901, main: 16, left: 16, right: 0)),
        Case(name: "work->personal", state: W, command: .switchTo("personal"),
             writes: ["set 0xE2=0x0000", "set 0x60=0x000F"], end: .init(layout: 0x3900, main: 16, left: 16, right: 1)),
        Case(name: "work->toggle", state: W, command: .toggle,
             writes: ["set 0xE2=0x0000", "set 0x60=0x000F"], end: .init(layout: 0x3900, main: 16, left: 16, right: 1)),
        Case(name: "work->mixed", state: W, command: .switchTo("mixed"),
             writes: ["set 0xE3=0x0010", "set 0xE3=0x0100"], end: .init(layout: 0x3901, main: 16, left: 16, right: 0)),
        Case(name: "work->work", state: W, command: .switchTo("work"), writes: [], end: W),
        Case(name: "mixed->work (right pane first)", state: M, command: .switchTo("work"),
             writes: ["set 0xE3=0x0101", "set 0xE3=0x0000"], end: .init(layout: 0x3901, main: 0, left: 0, right: 1)),
        Case(name: "mixed->personal", state: M, command: .switchTo("personal"),
             writes: ["set 0xE2=0x0000"], end: .init(layout: 0x3900, main: 16, left: 16, right: 0)),
        Case(name: "mixed->toggle", state: M, command: .toggle,
             writes: ["set 0xE2=0x0000"], end: .init(layout: 0x3900, main: 16, left: 16, right: 0)),
        Case(name: "single: personal->work", state: P, env: ["G95NC_WORK_MODE": "single"], command: .switchTo("work"),
             writes: ["set 0x60=0x0006"], end: .init(layout: 0x3900, main: 1, left: 1, right: 1)),
        Case(name: "single: hdmi2->personal", state: .singleHDMI2, env: ["G95NC_WORK_MODE": "single"],
             command: .switchTo("personal"), writes: ["set 0x60=0x000F"], end: .init(layout: 0x3900, main: 16, left: 16, right: 0)),
        Case(name: "remembers PIP->work", state: .remembersPIP, command: .switchTo("work"),
             writes: ["set 0xE2=0x0001", "set 0xE2=0x0000"],
             end: .init(layout: 0x390E, main: 16, left: 16, right: 1, lastPIP: true),
             fails: "Monitor remembered PIP. Turn on PBP (side by side) once with the joystick, then retry Work."),
        Case(name: "custom panes hdmi2 left, hdmi1 right", state: P,
             env: ["G95NC_WORK_LEFT": "hdmi2", "G95NC_WORK_RIGHT": "hdmi1"], command: .switchTo("work"),
             writes: ["set 0xE2=0x0001", "set 0xE3=0x0100", "set 0xE3=0x0001"], end: .init(layout: 0x3901, main: 1, left: 1, right: 0)),
        Case(name: "raw E3 values still accepted", state: P,
             env: ["G95NC_WORK_LEFT": "0x0001", "G95NC_WORK_RIGHT": "0x0100"], command: .switchTo("work"),
             writes: ["set 0xE2=0x0001", "set 0xE3=0x0100", "set 0xE3=0x0001"], end: .init(layout: 0x3901, main: 1, left: 1, right: 0)),
        Case(name: "no dock: work is the direct cable full screen", state: P, env: ["G95NC_DOCK": ""],
             command: .switchTo("work"), writes: ["set 0x60=0x0006"], end: .init(layout: 0x3900, main: 1, left: 1, right: 1)),
        Case(name: "rewired: direct hdmi1, dock hdmi2", state: P,
             env: ["G95NC_DIRECT": "hdmi1", "G95NC_DOCK": "hdmi2"], command: .switchTo("work"),
             writes: ["set 0xE2=0x0001", "set 0xE3=0x0100", "set 0xE3=0x0001"], end: .init(layout: 0x3901, main: 1, left: 1, right: 0)),
        Case(name: "hdmi3 full screen needs a raw code", state: P, env: ["G95NC_PERSONAL_INPUT": "hdmi3"],
             command: .switchTo("personal"), writes: [], end: P,
             fails: "Personal: the full-screen code for hdmi3 isn't known; set a raw 0x60 value (modes.personal.input)"),
    ] }

    func testSwitchCases() throws {
        for c in cases {
            let rig = try Fixtures.rig(c.state, env: c.env)
            let out = rig.switcher.run(c.command)
            XCTAssertEqual(rig.monitor.writes, c.writes, c.name)
            if let e = c.end { XCTAssertEqual(rig.monitor.state, e, c.name) }
            if let f = c.fails {
                XCTAssertEqual(out.result, .failed, c.name)
                XCTAssertEqual(out.message, f, c.name)
            } else {
                XCTAssertEqual(out.result, .ok, "\(c.name): \(out.message)")
            }
        }
    }

    func testBadSettingStopsBeforeAnyWrite() {
        XCTAssertThrowsError(try Fixtures.setup(["G95NC_PC": "vga"])) { e in
            XCTAssertEqual((e as? ConfigError)?.message, "wiring.pc=vga isn't an input (use dp, hdmi1, hdmi2, hdmi3)")
        }
    }

    func testStatus() throws {
        let expect: [(MockMonitor.State, String, String?, String?)] = [
            (P, "personal", "DisplayPort (PC)", nil),
            (W, "work", "HDMI 1 (dock)", "hdmi1|hdmi2"),
            (M, "mixed", "DisplayPort (PC)", "dp|hdmi1"),
        ]
        for (state, mode, input, panes) in expect {
            let rig = try Fixtures.rig(state)
            let out = rig.switcher.run(.status)
            XCTAssertEqual(out.result, .ok)
            let s = try XCTUnwrap(out.status)
            XCTAssertEqual(s.mode, mode)
            XCTAssertEqual(s.inputLabel, input)
            XCTAssertEqual(s.panes.map { "\($0.left)|\($0.right)" }, panes)
            XCTAssertEqual(s.source, "monitor")
            XCTAssertTrue(rig.monitor.writes.isEmpty, "status never writes")
            // JSON round trip
            let back = try JSONDecoder().decode(StatusReport.self, from: s.json().data(using: .utf8)!)
            XCTAssertEqual(back, s)
        }
    }

    func testModeCommand() throws {
        let rig = try Fixtures.rig(M)
        XCTAssertEqual(rig.switcher.run(.mode).output, "mixed")
    }
}
