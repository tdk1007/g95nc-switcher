import XCTest
@testable import G9Core
import G9Mock

/// Other people's setups: nothing may be written to a monitor the profile doesn't describe, or before the
/// user has said what's plugged in where.
final class SafetyTests: XCTestCase {
    func testNothingIsSentToAnotherMakersMonitor() throws {
        let rig = try Fixtures.rig(.work, parking: "disconnect")
        rig.monitor.vendor = 4268
        for name in ["personal", "mixed", "work"] {
            let out = rig.switcher.run(.switchTo(name))
            XCTAssertEqual(out.result, .failed)
            XCTAssertTrue(out.message.contains("isn't the monitor this profile is for"), out.message)
        }
        XCTAssertEqual(rig.switcher.rawSet(0x10, 50, confirm: false).result, .failed)
        XCTAssertEqual(rig.monitor.writes, [])
        XCTAssertFalse(rig.monitor.journal.contains { $0.hasPrefix("disconnect") })
    }

    func testTwoOfTheseMonitorsAreRefused() throws {
        let rig = try Fixtures.rig(.work, parking: "disconnect")
        rig.monitor.otherMonitors = [.init(id: "99", uuid: "OTHER", name: "Odyssey G95NC", vendor: 19501, serial: "MOCK-2")]
        let out = rig.switcher.run(.switchTo("personal"))
        XCTAssertTrue(out.message.hasPrefix("Two of these monitors"), out.message)
        XCTAssertEqual(rig.monitor.writes, [])
        XCTAssertFalse(rig.monitor.journal.contains { $0.hasPrefix("disconnect") })
    }

    func testAMonitorThatReportsNoSerialIsFine() throws {
        let rig = try Fixtures.rig(.work)
        rig.monitor.otherMonitors = [.init(id: "99", uuid: "OTHER", name: "Odyssey G95NC", vendor: nil, serial: "0")]
        XCTAssertEqual(rig.switcher.run(.switchTo("personal")).result, .ok)
    }

    func testNoMonitorWritesNothing() throws {
        let rig = try Fixtures.rig(.work, parking: "disconnect")
        for i in rig.monitor.conns.indices { rig.monitor.conns[i].online = false }
        let out = rig.switcher.run(.switchTo("personal"))
        XCTAssertEqual(out.result, .failed)
        XCTAssertEqual(rig.monitor.writes, [])
        XCTAssertNil(ParkRecord.load(rig.switcher.stateDir + "/parked"))
    }

    func testOldFirmwareWithTheNewProfileNeverGetsASplitWrite() throws {
        // The default profile is 1009.2; someone on 1008.2 gets a message, not a half-done switch.
        var b = MockBehavior(); b.firmware = "1008.2"
        let rig = try Fixtures.rig(.personal, behavior: b)
        let out = rig.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .failed)
        XCTAssertTrue(out.message.contains("1008.2"), out.message)
        XCTAssertEqual(rig.monitor.writes, [])
    }

    func testNoSwitchBeforeTheWiringIsKnown() throws {
        let rig = MockRig(setup: try Setup(profile: Fixtures.profile(), config: Config()), state: .work, stateDir: Fixtures.tempDir())
        rig.switcher.requireWiring = true
        for cmd in [Command.switchTo("personal"), .toggle] {
            let out = rig.switcher.run(cmd)
            XCTAssertEqual(out.result, .failed)
            XCTAssertTrue(out.message.contains("Settings > Monitor"), out.message)
        }
        XCTAssertEqual(rig.monitor.journal, [])
        XCTAssertEqual(rig.switcher.run(.status).result, .ok, "looking is fine")

        var c = Config()
        c.wiring = .init(direct: "hdmi2", dock: "hdmi1", pc: "dp")
        c.parking = .init(method: "off")
        let rig2 = MockRig(setup: try Setup(profile: Fixtures.profile(), config: c), state: .work, stateDir: Fixtures.tempDir())
        rig2.switcher.requireWiring = true
        XCTAssertEqual(rig2.switcher.run(.switchTo("personal")).result, .ok)
    }

    func testWiringMistakesAreErrorsNotCrashes() {
        func make(_ w: Config.Wiring) throws -> Setup {
            var c = Config(); c.wiring = w
            return try Setup(profile: Fixtures.profile(), config: c)
        }
        XCTAssertThrowsError(try make(.init(direct: "")))
        XCTAssertThrowsError(try make(.init(pc: "")))
        XCTAssertThrowsError(try make(.init(direct: "dp", pc: "dp")))
        XCTAssertThrowsError(try make(.init(direct: "hdmi1", dock: "hdmi1")))
        XCTAssertNoThrow(try make(.init(direct: "hdmi1", dock: "", pc: "hdmi2")))
        var c = Config(); c.links = "maybe"
        XCTAssertThrowsError(try Setup(profile: Fixtures.profile(), config: c))
    }

    func testLinksAreOffUnlessTurnedOn() throws {
        XCTAssertFalse(try Setup(profile: Fixtures.profile(), config: Config()).linksOn)
        var c = Config(); c.links = "on"
        XCTAssertTrue(try Setup(profile: Fixtures.profile(), config: c).linksOn)
    }

    /// Live, 2026-12-11: the split came on and macOS re-added the Mac's screens switched off, with no record.
    func testScreensReaddedSwitchedOffAreSwitchedBackOn() throws {
        var b = MockBehavior()
        b.readdSwitchedOff = true
        let rig = try Fixtures.rig(.personal, parking: "disconnect", behavior: b)
        let out = rig.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .ok, out.message)
        XCTAssertEqual(rig.displays.externals().count, 2)
        XCTAssertEqual(rig.monitor.state, .work)
    }

    func testScreensThatWontComeBackGetAUsefulMessage() throws {
        var b = MockBehavior()
        b.readdSwitchedOff = true; b.reconnectFails = true
        let rig = try Fixtures.rig(.personal, parking: "disconnect", behavior: b)
        let out = rig.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .failed)
        XCTAssertTrue(out.message.contains("plug them back in"), out.message)
        XCTAssertTrue(rig.monitor.journal.contains("connect all"))
    }

    func testRedaction() {
        let raw = """
        "SerialNumber"=810000111,"AlphanumericSerialNumber"="HNTX900001","ProductName"="Odyssey G95NC"
          "alphanumericSerial" : "HNTX900001",
          "UUID" : "0A1B2C3D-1234-4E27-8899-AABBCCDDEEFF",
                  Display Serial Number: HNTX900001
                  UID: 0x3D6A1B2C
        2026-12-11 18:27:41.518 scene action: shell lights --room office: exit 0
        webhook http://ha.local:8123/api/webhook/abc123 failed
        profile /Users/someone/Library/x on Someone's Mac for someone
        """
        let t = Redact.text(raw, home: "/Users/someone", user: "someone", computer: "Someone's Mac")
        for gone in ["810000111", "HNTX900001", "1234-4E27", "3D6A1B2C", "office", "abc123", "someone", "Someone's Mac"] {
            XCTAssertFalse(t.contains(gone), "\(gone) still in: \(t)")
        }
        for kept in ["Odyssey G95NC", "0A1B2C3D", "18:27:41.518", "~/Library/x"] {
            XCTAssertTrue(t.contains(kept), "\(kept) lost: \(t)")
        }
    }
}
