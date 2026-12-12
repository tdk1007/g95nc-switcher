import XCTest
@testable import G9Core
import G9Mock

/// Parking (soft-unplugging the Mac's inputs the monitor doesn't show) and window save/restore order.
final class ParkingTests: XCTestCase {
    func index(_ j: [String], _ prefix: String) -> Int {
        j.firstIndex { $0.hasPrefix(prefix) } ?? -1
    }

    func testWorkToPersonalParksBothAfterSavingWindows() throws {
        let rig = try Fixtures.rig(.work, parking: "disconnect")
        let out = rig.switcher.run(.switchTo("personal"))
        XCTAssertEqual(out.result, .ok, out.message)
        let j = rig.monitor.journal
        XCTAssertLessThan(index(j, "save arrangement"), index(j, "set 0xE2"))
        XCTAssertLessThan(index(j, "save windows"), index(j, "set 0xE2"))
        XCTAssertGreaterThan(index(j, "disconnect"), index(j, "set 0x60"))
        XCTAssertEqual(j.filter { $0.hasPrefix("disconnect") }.count, 2)
        let rec = try XCTUnwrap(ParkRecord.load(rig.switcher.stateDir + "/parked"))
        XCTAssertEqual(rec.method, .disconnect)
        XCTAssertEqual(rec.mode, "personal")
        XCTAssertEqual(rec.uuids.count, 2)

        // While parked, DDC is off: status answers from the park record.
        let st = rig.switcher.run(.status)
        XCTAssertEqual(st.status?.mode, "personal")
        XCTAssertEqual(st.status?.source, "park-record")
        XCTAssertEqual(rig.switcher.run(.mode).output, "personal")

        // Personal again: nothing to do.
        let writes = rig.monitor.writes.count
        XCTAssertEqual(rig.switcher.run(.switchTo("personal")).message, "Already Personal")
        XCTAssertEqual(rig.monitor.writes.count, writes)
    }

    func testPersonalToWorkUnparksFirstAndRestoresWindows() throws {
        let rig = try Fixtures.rig(.work, parking: "disconnect")
        _ = rig.switcher.run(.switchTo("personal"))
        rig.monitor.journal.removeAll()
        let out = rig.switcher.run(.toggle)   // parked for personal -> work
        XCTAssertEqual(out.result, .ok, out.message)
        XCTAssertEqual(out.mode, "work")
        let j = rig.monitor.journal
        XCTAssertEqual(j.prefix(2).allSatisfy { $0.hasPrefix("connect") }, true, "\(j)")
        XCTAssertLessThan(index(j, "connect"), index(j, "restore start"))
        XCTAssertLessThan(index(j, "restore start"), index(j, "set 0xE2"))
        XCTAssertLessThan(index(j, "reinitialize"), index(j, "restore switch done"))
        XCTAssertNil(ParkRecord.load(rig.switcher.stateDir + "/parked"))
        XCTAssertEqual(rig.monitor.state, .work)
    }

    func testMixedParksOnlyTheDirectCable() throws {
        let rig = try Fixtures.rig(.work, parking: "disconnect")
        XCTAssertEqual(rig.switcher.run(.switchTo("mixed")).result, .ok)
        let rec = try XCTUnwrap(ParkRecord.load(rig.switcher.stateDir + "/parked"))
        XCTAssertEqual(rec.mode, "mixed")
        XCTAssertEqual(rec.uuids.count, 1)
        XCTAssertTrue(rec.uuids[0].contains("HDMI2"), rec.uuids[0])
        // Toggle from parked Mixed goes to Personal: unpark, split off, PC full screen, park both.
        rig.monitor.journal.removeAll()
        let out = rig.switcher.run(.toggle)
        XCTAssertEqual(out.mode, "personal", out.message)
        XCTAssertEqual(ParkRecord.load(rig.switcher.stateDir + "/parked")?.uuids.count, 2)
        XCTAssertEqual(rig.monitor.journal.first.map { $0.hasPrefix("connect") }, true)
    }

    func testUnparkThatDoesntTakeKeepsTheRecord() throws {
        let rig = try Fixtures.rig(.work, parking: "disconnect")
        _ = rig.switcher.run(.switchTo("personal"))
        rig.monitor.behavior.reconnectFails = true
        let out = rig.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .failed)
        XCTAssertTrue(out.message.hasPrefix("Couldn't plug the Mac's monitor inputs back in"))
        XCTAssertTrue(rig.monitor.journal.contains("connect all"))
        XCTAssertEqual(ParkRecord.load(rig.switcher.stateDir + "/parked")?.uuids.count, 2, "still parked, not forgotten")
    }

    func testUnparkCommand() throws {
        let rig = try Fixtures.rig(.work, parking: "disconnect")
        _ = rig.switcher.run(.switchTo("personal"))
        let writes = rig.monitor.writes.count
        let out = rig.switcher.run(.unpark)
        XCTAssertEqual(out.result, .ok)
        XCTAssertEqual(rig.monitor.writes.count, writes, "unpark doesn't touch the monitor")
        XCTAssertNil(ParkRecord.load(rig.switcher.stateDir + "/parked"))
        XCTAssertTrue(rig.monitor.journal.contains("restore done"))
    }

    func testAFailedReinitializeSaysSoAndUnparkBringsTheScreenBack() throws {
        var b = MockBehavior()
        b.reinitializeFails = true
        let rig = try Fixtures.rig(.mixed, parking: "disconnect", behavior: b)
        let out = rig.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .failed)
        XCTAssertTrue(out.message.contains("didn't come back on"), out.message)
        XCTAssertEqual(rig.displays.externals().count, 1)
        XCTAssertNil(ParkRecord.load(rig.switcher.stateDir + "/parked"), "no park record names it")
        let up = rig.switcher.run(.unpark)
        XCTAssertEqual(up.result, .ok, up.message)
        XCTAssertEqual(up.message, "Mac inputs plugged back in")
        XCTAssertEqual(rig.displays.externals().count, 2)
        XCTAssertEqual(rig.switcher.run(.unpark).message, "Nothing was parked")
    }

    func testTheNextSwitchAlsoBringsBackAScreenLeftOff() throws {
        var b = MockBehavior()
        b.reinitializeFails = true
        let rig = try Fixtures.rig(.mixed, parking: "disconnect", behavior: b)
        _ = rig.switcher.run(.switchTo("work"))
        rig.monitor.behavior.reinitializeFails = false
        XCTAssertEqual(rig.switcher.run(.switchTo("work")).result, .ok)
        XCTAssertEqual(rig.displays.externals().count, 2)
    }

    func testUnparkDoesntClaimSuccessWhenAScreenStaysDark() throws {
        // Parked by one transport, unparked by the other: this one doesn't know the screen.
        let rig = try Fixtures.rig(.work, parking: "disconnect")
        _ = rig.switcher.run(.switchTo("personal"))
        let p = rig.switcher.stateDir + "/parked"
        var rec = try XCTUnwrap(ParkRecord.load(p))
        rec.uuids[0] = "NOT-KNOWN-HERE"
        try rec.save(p)
        let out = rig.switcher.run(.unpark)
        XCTAssertEqual(out.result, .failed)
        XCTAssertTrue(out.message.hasPrefix("Not every Mac screen came back"), out.message)
    }

    func testNoAccessibilityAsksOnce() throws {
        let rig = try Fixtures.rig(.work, parking: "disconnect")
        rig.windows.trusted = false
        _ = rig.switcher.run(.switchTo("personal"))
        XCTAssertTrue(rig.monitor.journal.contains("ask for Accessibility"))
        XCTAssertTrue(rig.notifier.messages.contains { $0.contains("Privacy & Security > Accessibility") })
    }

    func testMirrorMethod() throws {
        let rig = try Fixtures.rig(.work, parking: "mirror")
        _ = rig.switcher.run(.switchTo("personal"))
        XCTAssertEqual(ParkRecord.load(rig.switcher.stateDir + "/parked")?.method, .mirror)
        XCTAssertEqual(rig.displays.mirrored.count, 2)
        _ = rig.switcher.run(.switchTo("work"))
        XCTAssertEqual(rig.displays.mirrored, [])
        XCTAssertTrue(rig.monitor.journal.contains("mirror off"))
    }

    func testLidClosedDoesntPark() throws {
        var b = MockBehavior()
        b.lidClosed = true
        let rig = try Fixtures.rig(.work, parking: "disconnect", behavior: b)
        _ = rig.switcher.run(.switchTo("personal"))
        XCTAssertNil(ParkRecord.load(rig.switcher.stateDir + "/parked"))
    }

    func testParkRecordFormatMatchesTheScript() throws {
        let p = Fixtures.tempDir() + "/parked"
        try "disconnect personal\nAAA\nBBB\n".write(toFile: p, atomically: true, encoding: .utf8)
        XCTAssertEqual(ParkRecord.load(p), ParkRecord(method: .disconnect, mode: "personal", uuids: ["AAA", "BBB"]))
        try ParkRecord(method: .mirror, mode: "mixed", uuids: ["C"]).save(p)
        XCTAssertEqual(try String(contentsOfFile: p, encoding: .utf8), "mirror mixed\nC\n")
    }

    func testScenesRunActionsAroundTheSwitch() throws {
        var c = Config()
        c.parking = .init(method: "off")
        c.scenes = [Scene(name: "game", mode: "personal", actions: [
            .init(shortcut: "Desk lights: game", when: "before"), .init(shell: "echo done")])]
        let rig = MockRig(setup: try Setup(profile: Fixtures.profile(), config: c), state: .work, stateDir: Fixtures.tempDir())
        let out = rig.switcher.run(.switchTo("game"))
        XCTAssertEqual(out.result, .ok, out.message)
        let j = rig.monitor.journal
        XCTAssertEqual(j.first, "action shortcut \"Desk lights: game\"")
        XCTAssertEqual(j.last, "action shell echo done")
        XCTAssertEqual(rig.monitor.state.main, 16)

        let rig2 = MockRig(setup: try Setup(profile: Fixtures.profile(), config: c), state: .remembersPIP, stateDir: Fixtures.tempDir())
        var c2 = c; c2.scenes = [Scene(name: "desk", mode: "work", actions: [.init(shell: "echo after")])]
        let rig3 = MockRig(setup: try Setup(profile: Fixtures.profile(), config: c2), state: .remembersPIP, stateDir: Fixtures.tempDir())
        XCTAssertEqual(rig3.switcher.run(.switchTo("desk")).result, .failed)
        XCTAssertFalse(rig3.monitor.journal.contains { $0.hasPrefix("action") }, "after-actions skip a failed switch")
        _ = rig2
    }

    func testUnknownName() throws {
        let rig = try Fixtures.rig(.work)
        let out = rig.switcher.run(.switchTo("nope"))
        XCTAssertEqual(out.message, "No mode or scene named \"nope\" (modes: work, personal, mixed)")
    }
}
