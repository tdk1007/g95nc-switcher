import XCTest
@testable import G9Core
import G9Mock

final class ConfigTests: XCTestCase {
    func testBothProfilesLoad() throws {
        let ids = ProfileStore.list(paths: [ProfileStore.sourceProfiles])
        XCTAssertEqual(ids, ["samsung-g95nc-1008.2", "samsung-g95nc-1009.2"])
        let p = Fixtures.profile()
        XCTAssertTrue(p.supportsSplit)
        XCTAssertEqual(p.input(forRead: 0x11), "hdmi1")
        XCTAssertEqual(p.input(forRead: 0x05), "hdmi1")
        XCTAssertEqual(p.input(forRead: 0x12), "hdmi2")
        XCTAssertEqual(p.input(forRead: 0x0F), "dp")
        XCTAssertTrue(p.validLayoutRead(0x3901))
        XCTAssertFalse(p.validLayoutRead(0x0A), "a brightness echo isn't a layout")
        XCTAssertTrue(p.isSplit(0x3901))
        XCTAssertFalse(p.isSplit(0x390E))
        XCTAssertFalse(p.isSplit(0x390F), "PIP isn't the split")
        XCTAssertTrue(p.isPIP(0x390F))
        XCTAssertTrue(p.validPanesRead(0x0001))
        XCTAssertFalse(p.validPanesRead(0x3901))
        let old = Fixtures.profile("samsung-g95nc-1008.2")
        XCTAssertFalse(old.supportsSplit)
        XCTAssertNil(old.input(forRead: 0x11))
    }

    func testNoPersonalDataInProfiles() throws {
        for id in ProfileStore.list(paths: [ProfileStore.sourceProfiles]) {
            let text = try String(contentsOfFile: ProfileStore.sourceProfiles + "/\(id).json", encoding: .utf8)
            XCTAssertFalse(text.lowercased().contains("serial"), "no monitor serials in profiles")
            XCTAssertNil(text.range(of: #"[0-9A-F]{8}-[0-9A-F]{4}-"#, options: .regularExpression), "no display UUIDs")
        }
    }

    func testDefaultSetup() throws {
        let s = try Setup(profile: Fixtures.profile(), config: Config())
        XCTAssertEqual(s.direct, "hdmi2"); XCTAssertEqual(s.dock, "hdmi1"); XCTAssertEqual(s.pc, "dp")
        XCTAssertEqual(s.modeOrder, ["work", "personal", "mixed"])
        XCTAssertEqual(s.modes["work"]?.layout, .split(left: 0x00, right: 0x01))
        XCTAssertEqual(s.modes["mixed"]?.layout, .split(left: 0x10, right: 0x00))
        XCTAssertEqual(s.menuLabel("work"), "Mac split (HDMI 1 + HDMI 2)")
        XCTAssertEqual(s.menuLabel("personal"), "PC (DisplayPort)")
        XCTAssertEqual(s.menuLabel("mixed"), "PC left + Mac (HDMI 1) right")
        XCTAssertEqual(s.parking, .disconnect)
        XCTAssertEqual(s.paneSettle, 4)
    }

    func testOldFirmwareDefaultsToFullScreenWork() throws {
        let s = try Setup(profile: Fixtures.profile("samsung-g95nc-1008.2"), config: Config())
        XCTAssertEqual(s.modeOrder, ["work", "personal"])
        XCTAssertEqual(s.modes["work"]?.layout, .single(input: "hdmi2", write: 0x06, setting: "hdmi2"))
        var c = Config()
        c.modes = ["work": .init(layout: "split")]
        XCTAssertThrowsError(try Setup(profile: Fixtures.profile("samsung-g95nc-1008.2"), config: c))

        var b = MockBehavior(); b.firmware = "1008.2"
        let rig = try Fixtures.rig(.personal, behavior: b, profile: "samsung-g95nc-1008.2")
        let out = rig.switcher.run(.switchTo("work"))
        XCTAssertEqual(out.result, .ok, out.message)
        XCTAssertEqual(rig.monitor.writes, ["set 0x60=0x0006"])
        XCTAssertEqual(rig.switcher.run(.status).status?.mode, "work")
    }

    func testLegacyConfigFileImports() throws {
        let example = try String(contentsOfFile: ProfileStore.sourceProfiles + "/../../mac/g95nc.conf.example", encoding: .utf8)
        let c = LegacyConfig.parse(example)
        XCTAssertEqual(c.wiring, Config.Wiring(direct: "hdmi2", dock: "hdmi1", pc: "dp"))
        XCTAssertNil(c.modes, "the example only has commented-out mode lines")
        let s = try Setup(profile: Fixtures.profile(), config: c)
        XCTAssertEqual(s.modes["work"]?.layout, .split(left: 0, right: 1))

        let custom = LegacyConfig.parse("""
        G95NC_DIRECT=hdmi1   # comment
        export G95NC_DOCK=""
        G95NC_PARK=mirror
        G95NC_PARK_QUIET=2
        G95NC_SETTLE=5
        G95NC_NOTIFY=0
        G95NC_PERSONAL_INPUT=0x0F
        """)
        XCTAssertEqual(custom.wiring?.direct, "hdmi1")
        XCTAssertEqual(custom.wiring?.dock, "")
        XCTAssertEqual(custom.parking, Config.Parking(method: "mirror", quiet: 2))
        XCTAssertEqual(custom.paneSettle, 5)
        XCTAssertEqual(custom.notifications, false)
        let s2 = try Setup(profile: Fixtures.profile(), config: custom)
        XCTAssertNil(s2.dock)
        XCTAssertEqual(s2.modes["work"]?.layout, .single(input: "hdmi1", write: 0x05, setting: "hdmi1"))
        XCTAssertEqual(s2.modes["personal"]?.layout, .single(input: "dp", write: 0x0F, setting: "0x0F"))
    }

    func testJSONConfig() throws {
        let json = """
        {
          "wiring": { "direct": "hdmi2", "dock": "hdmi1", "pc": "dp" },
          "modes": { "console": { "layout": "single", "input": "hdmi3" }, "pcright": { "layout": "split", "left": "hdmi1", "right": "dp", "label": "Mac + PC" } },
          "scenes": [ { "name": "game", "mode": "personal", "actions": [ { "shortcut": "Game lights" } ] } ],
          "parking": { "method": "off" },
          "api": { "http": { "enabled": false } }
        }
        """
        let c = try JSONDecoder().decode(Config.self, from: json.data(using: .utf8)!)
        let s = try Setup(profile: Fixtures.profile(), config: c)
        XCTAssertEqual(s.modeOrder, ["work", "personal", "mixed", "console", "pcright"])
        XCTAssertEqual(s.menuLabel("pcright"), "Mac + PC")
        XCTAssertEqual(s.modes["console"]?.layout, .single(input: "hdmi3", write: nil, setting: "hdmi3"))
        XCTAssertEqual(s.scenes.map(\.name), ["game"])
        // Round trip
        let again = try JSONDecoder().decode(Config.self, from: ConfigStore.encode(c).data(using: .utf8)!)
        XCTAssertEqual(again, c)
    }

    func testConfigErrors() {
        func err(_ json: String) -> String? {
            do {
                let c = try JSONDecoder().decode(Config.self, from: json.data(using: .utf8)!)
                _ = try Setup(profile: Fixtures.profile(), config: c)
                return nil
            } catch { return "\(error)" }
        }
        XCTAssertEqual(err(#"{"toggle": ["work"]}"#), "toggle=[\"work\"]: needs two mode names")
        XCTAssertEqual(err(#"{"scenes": [{"name": "x", "mode": "nope"}]}"#), "scene x: no mode nope")
        XCTAssertEqual(err(#"{"parking": {"method": "yes"}}"#), "parking.method=yes: use disconnect, mirror or off")
        XCTAssertEqual(err(#"{"modes": {"m": {"layout": "split", "left": "vga", "right": "dp"}}}"#),
                       "modes.m.left=vga isn't an input that can go in a pane (use dp, hdmi1, hdmi2, hdmi3)")
    }
}

final class SettingsFileTests: XCTestCase {
    /// What the Settings window writes: a custom mode, a scene, a toggle pair, a rule and a PC address.
    func testASettingsWindowConfigSavesAndChecksOut() throws {
        var c = Config()
        c.wiring = Config.Wiring(direct: "hdmi2", dock: "hdmi1", pc: "dp")
        c.modes = ["game-night": Config.ModeDef(label: "Game night", layout: "single", input: "dp"),
                   "work": Config.ModeDef(label: "Desk", layout: "split", left: "hdmi1", right: "hdmi2")]
        c.toggle = ["work", "game-night"]
        c.scenes = [Scene(name: "game-time", label: "Game time", mode: "game-night",
                          actions: [.init(shortcut: "Desk lights: game", when: "before"), .init(open: "Steam")])]
        var a = AutoConfig()
        a.enabled = true
        a.rules = [AutoRule(trigger: "pc.online", action: "switch game-time", between: ["17:00", "02:00"], weekdays: [5, 6, 7])]
        a.presence = [Presence(name: "pc", host: "my-pc.local")]
        c.auto = a
        c.events = Config.Events(webhook: "http://homeassistant.local:8123/api/webhook/g9")

        let text = ConfigStore.encode(c)
        let back = try JSONDecoder().decode(Config.self, from: Data(text.utf8))
        XCTAssertEqual(back, c)
        let s = try Setup(profile: Fixtures.profile(), config: back)
        XCTAssertEqual(s.toggleB, "game-night")
        XCTAssertEqual(s.menuLabel("work"), "Desk")
        XCTAssertTrue(s.modeOrder.contains("game-night"))
        XCTAssertFalse(text.contains("null"), "unset fields are left out, not written as null")
    }
}
