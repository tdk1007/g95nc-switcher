import XCTest
@testable import G9Core
import G9Mock

/// The monitor's bad habits from HANDOFF.md, simulated: stale reads, ignored writes, screens re-added late
/// or never, IDs that do or don't change, a lock held by another switch, sleeping screens.
final class FlakyMonitorTests: XCTestCase {
    func testStaleReadOfAnotherCodeIsRetried() throws {
        var b = MockBehavior()
        b.staleReads = [3]   // read 1: dock (no answer), 2: 0x60 on the direct cable, 3: E2 echoes 0x60's 0x0F
        let rig = try Fixtures.rig(.personal, behavior: b)
        let out = rig.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .ok, out.message)
        XCTAssertEqual(rig.monitor.writes, ["set 0xE2=0x0001", "set 0xE3=0x0000"])
    }

    func testStaleReadDuringInputPollIsIgnored() throws {
        var b = MockBehavior()
        // Reads 1-4: dock, 0x60, E2, E3. After the 0x60 write, reads 5-8 echo E3's last reply (0x0100).
        b.staleReads = [5, 6, 7, 8]
        let rig = try Fixtures.rig(.singleHDMI2, env: ["G95NC_WORK_MODE": "single"], behavior: b)
        let out = rig.switcher.run(.switchTo("personal"))
        XCTAssertEqual(out.result, .ok, out.message)
        XCTAssertEqual(rig.monitor.writes, ["set 0x60=0x000F"], "no rewrite: the echoes were rejected, then it read DP")
        XCTAssertEqual(rig.monitor.state.main, 16)
    }

    func testIgnoredPaneWriteIsRetried() throws {
        var b = MockBehavior()
        b.ignorePaneWrites = 1
        let rig = try Fixtures.rig(.mixed, behavior: b)
        let out = rig.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .ok, out.message)
        XCTAssertEqual(rig.monitor.writes, ["set 0xE3=0x0101", "set 0xE3=0x0000", "set 0xE3=0x0101", "set 0xE3=0x0000"])
        XCTAssertEqual(rig.monitor.state, .work)
    }

    func testPaneWritesTooCloseTogetherFail() throws {
        // Why paneSettle exists: the monitor ignores a pane write that comes less than ~4 s after the last one.
        var c = LegacyConfig.parse("", env: ["G95NC_SETTLE": "1"])
        c.parking = .init(method: "off")
        let rig = MockRig(setup: try Setup(profile: Fixtures.profile(), config: c), state: .mixed, stateDir: Fixtures.tempDir())
        let out = rig.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .failed)
        XCTAssertTrue(out.message.hasPrefix("Work: panes read"), out.message)
    }

    func testIgnoredInputWriteIsRewrittenOnce() throws {
        var b = MockBehavior()
        b.ignoreInputWrites = 1
        let rig = try Fixtures.rig(.work, behavior: b)
        let out = rig.switcher.run(.switchTo("personal"))
        XCTAssertEqual(out.result, .ok, out.message)
        XCTAssertEqual(rig.monitor.writes, ["set 0xE2=0x0000", "set 0x60=0x000F", "set 0x60=0x000F"])
    }

    func testInputThatNeverSwitchesFails() throws {
        var b = MockBehavior()
        b.ignoreInputWrites = 2
        let rig = try Fixtures.rig(.work, behavior: b)
        let out = rig.switcher.run(.switchTo("personal"))
        XCTAssertEqual(out.message, "Personal: monitor didn't switch (see log)")
        XCTAssertEqual(rig.notifier.messages.last, "Personal: monitor didn't switch (see log)")
    }

    func testDockComesBackLate() throws {
        var b = MockBehavior()
        b.dockLate = 11          // back 23 s after the split write, as seen on 2026-11-20
        let rig = try Fixtures.rig(.personal, behavior: b)
        let out = rig.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .ok, out.message)
        XCTAssertFalse(rig.notifier.messages.contains { $0.hasPrefix("Only") })
    }

    func testDockNeverComesBackIsReported() throws {
        var b = MockBehavior()
        b.dockNeverReturns = true
        let rig = try Fixtures.rig(.personal, behavior: b)
        let out = rig.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .ok, out.message)   // the monitor itself is right
        XCTAssertTrue(rig.notifier.messages.contains {
            $0 == "Only 1 of 2 monitor inputs came back. Unplug and replug the dock (HDMI 1), then try again."
        }, "\(rig.notifier.messages)")
    }

    func testIDsThatDontChange() throws {
        var b = MockBehavior()
        b.newIDsOnReadd = false
        b.readdOnlyDock = true   // the afternoon behavior: only HDMI 1 re-added, HDMI 2 kept its tag
        let rig = try Fixtures.rig(.personal, behavior: b)
        XCTAssertEqual(rig.switcher.run(.switchTo("work")).result, .ok)
        XCTAssertEqual(rig.monitor.state, .work)
    }

    func testMonitorThatNeverAnswersFails() throws {
        let rig = try Fixtures.rig(.personal)
        for i in rig.monitor.conns.indices { rig.monitor.conns[i].answersDDC = false }
        let out = rig.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .failed)
        XCTAssertTrue(out.message.hasPrefix("No G95NC connection answers DDC"), out.message)
        XCTAssertTrue(out.message.hasSuffix("Is the direct HDMI 2 cable plugged in?"))
    }

    func testBusyLockIgnoresSecondSwitch() throws {
        let rig = try Fixtures.rig(.personal)
        let lock = rig.switcher.stateDir + "/switch.lock"
        try FileManager.default.createDirectory(atPath: lock, withIntermediateDirectories: true)
        try "\(getpid())\n".write(toFile: lock + "/pid", atomically: true, encoding: .utf8)   // a live owner
        let out = rig.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .busy)
        XCTAssertTrue(rig.monitor.writes.isEmpty)
        XCTAssertEqual(rig.notifier.messages, ["Still switching, try again in a few seconds"])
        XCTAssertEqual(rig.sink.events.map(\.kind), [.busy])
        XCTAssertTrue(FileManager.default.fileExists(atPath: lock), "someone else's lock stays")
    }

    func testStaleLockIsTakenOver() throws {
        let rig = try Fixtures.rig(.personal)
        let lock = rig.switcher.stateDir + "/switch.lock"
        try FileManager.default.createDirectory(atPath: lock, withIntermediateDirectories: true)
        try "99999999\n".write(toFile: lock + "/pid", atomically: true, encoding: .utf8)   // a dead owner
        XCTAssertEqual(rig.switcher.run(.switchTo("work")).result, .ok)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lock), "released after the switch")
    }

    func testSleepingScreensAreWokenFirst() throws {
        var b = MockBehavior()
        b.asleep = true
        let rig = try Fixtures.rig(.personal, behavior: b)
        XCTAssertEqual(rig.switcher.run(.switchTo("work")).result, .ok)
        XCTAssertEqual(rig.monitor.journal.first, "wake")
        XCTAssertEqual(rig.monitor.journal.last, "awake released")
    }

    func testReinitializeAfterWorkSplitOnly() throws {
        let rig = try Fixtures.rig(.personal)
        _ = rig.switcher.run(.switchTo("work"))
        XCTAssertEqual(rig.monitor.reinitialized, 1)
        let rig2 = try Fixtures.rig(.personal)
        _ = rig2.switcher.run(.switchTo("mixed"))
        XCTAssertEqual(rig2.monitor.reinitialized, 0, "Mixed doesn't show the direct cable")
    }

    func testEventsForHomeAssistant() throws {
        let rig = try Fixtures.rig(.work)
        _ = rig.switcher.run(.switchTo("personal"))
        XCTAssertEqual(rig.sink.events.map(\.kind), [.started, .finished])
        XCTAssertEqual(rig.sink.events.last?.mode, "personal")
        let rig2 = try Fixtures.rig(.remembersPIP)
        _ = rig2.switcher.run(.switchTo("work"))
        XCTAssertEqual(rig2.sink.events.map(\.kind), [.started, .failed])
    }
}

final class LayoutReadRetryTests: XCTestCase {
    /// Live 2026-12-01: right after unparking, the input read answered but four layout reads didn't, and Work
    /// gave up with "doesn't answer split-screen reads". It now keeps asking.
    func testLayoutReadsThatFailRightAfterFindingTheMonitorAreRetried() throws {
        var b = MockBehavior()
        b.staleReads = Set(2...8)   // the layout tries echo the input reply, which fails the range check
        let rig = try Fixtures.rig(.personal, behavior: b)
        let out = rig.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .ok, out.message)
        XCTAssertEqual(rig.monitor.state.short, "0x3901 0 0 1")
        XCTAssertTrue(rig.switcher.log.tail(100).contains { $0.contains("layout read got no answer") },
                      rig.switcher.log.tail(100).joined(separator: "\n") + "\nreads: \(rig.monitor.reads)")
    }
}
