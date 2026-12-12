import XCTest
@testable import G9Core
import G9Mock

/// The layout probe: while waiting for macOS after a layout write, read the layout and finish early when the
/// monitor already shows the new layout and macOS hasn't started changing anything.
final class LayoutProbeTests: XCTestCase {
    func rig(_ state: MockMonitor.State, finish: Bool?, drops: Bool) throws -> MockRig {
        var p = Fixtures.profile()
        p.timing.layoutProbe = finish.map { .init(after: 1, every: 1, matches: 2, finish: $0) }
        var c = LegacyConfig.parse("", env: [:])
        c.parking = Config.Parking(method: "off")
        var b = MockBehavior()
        b.layoutDropsDisplays = drops
        let r = MockRig(setup: try Setup(profile: p, config: c), state: state, behavior: b, stateDir: Fixtures.tempDir())
        r.switcher.pid = Int32.random(in: 100_000...200_000)
        return r
    }

    func log(_ r: MockRig) -> String { r.switcher.log.tail(200).joined(separator: "\n") }

    func testNoDropFinishesEarlyWithTheSameWrites() throws {
        let slow = try rig(.personal, finish: nil, drops: false)
        XCTAssertEqual(slow.switcher.run(.switchTo("work")).result, .ok)
        let fast = try rig(.personal, finish: true, drops: false)
        let out = fast.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .ok, out.message)
        XCTAssertEqual(fast.monitor.writes, slow.monitor.writes)
        XCTAssertEqual(fast.monitor.state.short, slow.monitor.state.short)
        XCTAssertLessThan(fast.monitor.clock.t, slow.monitor.clock.t - 10, "the 15 s split-on wait ends after ~2 s")
        XCTAssertTrue(log(fast).contains("monitor answered after 2.0s, no display change"), log(fast))
    }

    func testLogOnlyKeepsTheFullWaitButRecordsTheTiming() throws {
        let r = try rig(.personal, finish: false, drops: false)
        let out = r.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .ok, out.message)
        XCTAssertTrue(log(r).contains("layout reads 0x3901 at +1.0s"), log(r))
        XCTAssertTrue(log(r).contains("no display change in 15.0s"), log(r))
    }

    func testSplitOffFinishesEarly() throws {
        let r = try rig(.work, finish: true, drops: false)
        let out = r.switcher.run(.switchTo("personal"))
        XCTAssertEqual(out.result, .ok, out.message)
        XCTAssertEqual(r.monitor.writes, ["set 0xE2=0x0000", "set 0x60=0x000F"])
        XCTAssertTrue(log(r).contains("monitor answered after 2.0s"), log(r))
    }

    /// The risky case: the monitor already reads the new layout, then macOS drops and re-adds it (new ids)
    /// after the wait ended. The pane read-back and retry must still get it right.
    func testLateDropAfterAnEarlyFinishStillCompletes() throws {
        let r = try rig(.personal, finish: true, drops: true)
        let out = r.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .ok, out.message + "\n" + log(r))
        XCTAssertEqual(r.monitor.state.short, "0x3901 0 0 1")
    }

    /// Once macOS has started changing displays, the probe isn't consulted: the wait follows macOS.
    func testDropBeforeTheProbeMatchesKeepsTheDisplayWait() throws {
        let r = try rig(.work, finish: true, drops: true)   // split off drops at 1.5 s, before 2 matching reads
        let out = r.switcher.run(.switchTo("personal"))
        XCTAssertEqual(out.result, .ok, out.message)
        XCTAssertTrue(log(r).contains("monitor re-added after"), log(r))
    }

    func testShippedProfileFinishesEarlyAfterTheSplit() {
        let p = Fixtures.profile(probe: true)
        XCTAssertEqual(p.timing.layoutProbe?.finish, true)
        XCTAssertEqual(p.timing.layoutProbe?.matches, 2)
    }
}
