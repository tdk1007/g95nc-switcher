import XCTest
@testable import G9Core
import G9Mock

final class CommandTests: XCTestCase {
    func testURLs() {
        func p(_ s: String) -> Command? { Command.parse(url: URL(string: s)!) }
        XCTAssertEqual(p("g95nc://switch/work"), .switchTo("work"))
        XCTAssertEqual(p("g95nc://switch?to=mixed"), .switchTo("mixed"))
        XCTAssertEqual(p("g95nc://scene/game%20night"), .switchTo("game night"))
        XCTAssertEqual(p("g95nc://work"), .switchTo("work"))
        XCTAssertEqual(p("G95NC://toggle"), .toggle)
        XCTAssertEqual(p("g95nc://unpark"), .unpark)
        XCTAssertEqual(p("g95nc://status"), .status)
        XCTAssertNil(p("g95nc://switch"))
        XCTAssertNil(p("https://switch/work"))
    }

    func testWords() {
        XCTAssertEqual(Command.parse(words: ["switch", "game"]), .switchTo("game"))
        XCTAssertEqual(Command.parse(words: ["personal"]), .switchTo("personal"))
        XCTAssertEqual(Command.parse(words: ["toggle"]), .toggle)
        XCTAssertNil(Command.parse(words: []))
        XCTAssertTrue(Command.toggle.isSwitch)
        XCTAssertFalse(Command.status.isSwitch)
    }

    func testSafetyRefusesGlitchCodes() throws {
        let p = Fixtures.profile()
        let rig = try Fixtures.rig(.work)
        let safe = SafeTransport(rig.monitor, safety: p.safety)
        let c = rig.monitor.connections().last!
        for vcp in [0xF1, 0xE7, 0xE1] {
            let r = safe.write(vcp: vcp, value: 1, on: c)
            XCTAssertFalse(r.ok)
            XCTAssertTrue(r.reply.hasPrefix("refusing"))
        }
        XCTAssertFalse(safe.write(vcp: 0xE2, value: 0x10, on: c).ok, "PIP needs confirmation")
        XCTAssertTrue(rig.monitor.writes.isEmpty)
        safe.confirmed.insert("\(0xE2)=\(0x10)")
        XCTAssertTrue(safe.write(vcp: 0xE2, value: 0x10, on: c).ok)
    }

    func testRawSetGoesThroughSafety() throws {
        let rig = try Fixtures.rig(.work)
        XCTAssertEqual(rig.switcher.rawSet(0xF1, 1, confirm: true).result, .failed, "never-write can't be confirmed")
        XCTAssertEqual(rig.switcher.rawSet(0xE2, 0x10, confirm: false).result, .failed)
        XCTAssertTrue(rig.monitor.writes.isEmpty)
        XCTAssertEqual(rig.switcher.rawSet(0x10, 40, confirm: false).result, .ok)
        XCTAssertEqual(rig.monitor.writes, ["set 0x10=0x0028"])
        XCTAssertEqual(rig.switcher.rawGet(0xE2).output, "\(0x3901)")
    }

    func testLockSharedWithScriptFormat() {
        let d = Fixtures.tempDir()
        let a = SwitchLock(path: d + "/switch.lock", pid: getpid())
        XCTAssertEqual(a.take(clock: SystemClock()), .taken)
        XCTAssertEqual(try String(contentsOfFile: d + "/switch.lock/pid", encoding: .utf8), "\(getpid())\n")
        let b = SwitchLock(path: d + "/switch.lock", pid: 99_999_999)
        XCTAssertEqual(b.take(clock: SystemClock()), .busy(owner: getpid()))
        a.release()
        XCTAssertEqual(b.take(clock: SystemClock()), .taken)
    }
}
