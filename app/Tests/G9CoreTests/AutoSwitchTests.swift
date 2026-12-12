import XCTest
@testable import G9Core
import G9Mock

/// Automatic switching on boot/wake triggers: rules as data, every guard, the countdown, the log.
final class AutoSwitchTests: XCTestCase {
    func rig(_ state: MockMonitor.State, rules: [AutoRule], tweak: (inout AutoConfig) -> Void = { _ in },
             idle: Double? = 600, call: Bool? = false, allow: Bool = true) throws -> (MockRig, AutoRunner, MockCountdown, MockSensors) {
        var c = Config()
        c.parking = .init(method: "off")
        var a = AutoConfig()
        a.enabled = true
        a.rules = rules
        tweak(&a)
        c.auto = a
        let r = MockRig(setup: try Setup(profile: Fixtures.profile(), config: c), state: state, stateDir: Fixtures.tempDir())
        r.switcher.pid = Int32.random(in: 100_000...200_000)
        let cd = MockCountdown(allow: allow)
        let sensors = MockSensors(idle: idle, call: call)
        return (r, AutoRunner(switcher: r.switcher, sensors: sensors, countdown: cd), cd, sensors)
    }

    let pcWake = AutoRule(trigger: "pc.wake", action: "switch personal")
    let macWake = AutoRule(trigger: "mac.wake", action: "work")

    func testPCWakeSwitchesToPersonalAfterCountdown() throws {
        let (r, auto, cd, _) = try rig(.work, rules: [pcWake])
        let out = auto.handle("pc.wake")
        XCTAssertEqual(out.mode, "personal", out.message)
        XCTAssertEqual(cd.asked, ["pc.wake: switching to Personal in 5 s"])
        XCTAssertEqual(r.sink.events.first?.origin, .auto)
        XCTAssertTrue(r.log.tail(50).contains { $0.contains("auto: pc.wake: rule 1: switch to personal after a 5 s countdown") })
        XCTAssertNil(AutoState.load(auto.statePath).lastManual, "an automatic switch doesn't start the manual cooldown")
    }

    func testOffByDefault() throws {
        let r = MockRig(setup: try Setup(profile: Fixtures.profile(), config: Config()), state: .work, stateDir: Fixtures.tempDir())
        let auto = AutoRunner(switcher: r.switcher, sensors: MockSensors(), countdown: MockCountdown())
        XCTAssertEqual(auto.handle("pc.wake").message, "Not switching: automatic switching is off (auto.enabled)")
        XCTAssertTrue(r.monitor.writes.isEmpty)
    }

    func testCancelledCountdownDoesNothing() throws {
        let (r, auto, _, _) = try rig(.work, rules: [pcWake], allow: false)
        XCTAssertEqual(auto.handle("pc.wake").message, "Cancelled")
        XCTAssertTrue(r.monitor.writes.isEmpty)
    }

    func testDontLeaveAMacInUse() throws {
        let (r, auto, _, _) = try rig(.work, rules: [pcWake], idle: 12)
        XCTAssertEqual(auto.decide("pc.wake"), .skip("rule 1: the Mac is in use (last input 12 s ago)"))
        _ = auto.handle("pc.wake")
        XCTAssertTrue(r.monitor.writes.isEmpty)
    }

    func testDontLeaveAMacInACall() throws {
        let (_, auto, _, _) = try rig(.work, rules: [pcWake], call: true)
        XCTAssertEqual(auto.decide("pc.wake"), .skip("rule 1: the Mac is in a call (microphone in use)"))
    }

    func testForceSkipsTheCourtesyGuards() throws {
        var forced = pcWake; forced.force = true
        let (_, auto, _, _) = try rig(.work, rules: [forced], idle: 1, call: true)
        if case .run = auto.decide("pc.wake") {} else { XCTFail("force should run") }
    }

    func testComingBackToTheMacIgnoresInUse() throws {
        let (_, auto, _, _) = try rig(.personal, rules: [macWake], idle: 0)
        XCTAssertEqual(auto.decide("mac.wake"), .run(.switchTo("work"), target: "work", countdown: 5, rule: 0))
    }

    func testManualSwitchStartsACooldown() throws {
        let (r, auto, _, _) = try rig(.work, rules: [pcWake])
        _ = r.switcher.run(.switchTo("mixed"))   // by hand
        let d = auto.decide("pc.wake")
        guard case let .skip(why) = d else { return XCTFail("\(d)") }
        XCTAssertTrue(why.contains("switched by hand 0 min ago (cooldown 10 min)"), why)
        r.clock.sleep(11 * 60)
        if case .run = auto.decide("pc.wake") {} else { XCTFail("after the cooldown it runs") }
    }

    func testDebounceRepeatedWakes() throws {
        let (r, auto, _, _) = try rig(.personal, rules: [macWake])
        XCTAssertEqual(auto.handle("mac.wake").mode, "work")
        _ = r.switcher.run(.switchTo("personal"), origin: .auto)
        guard case let .skip(why) = auto.decide("mac.wake") else { return XCTFail("debounced") }
        XCTAssertTrue(why.hasPrefix("mac.wake already fired") && why.hasSuffix("(debounce 60 s)"), why)
    }

    func testAlreadyThere() throws {
        let (_, auto, _, _) = try rig(.personal, rules: [pcWake])
        XCTAssertEqual(auto.decide("pc.wake"), .skip("rule 1: already personal"))
    }

    func testOnlyFromAndFallThroughToTheNextRule() throws {
        let rules = [AutoRule(trigger: "pc.online", action: "personal", onlyFrom: ["mixed"]),
                     AutoRule(trigger: "pc.online", action: "mixed", countdown: 0)]
        let (_, auto, cd, _) = try rig(.work, rules: rules)
        XCTAssertEqual(auto.decide("pc.online"), .run(.switchTo("mixed"), target: "mixed", countdown: 0, rule: 1))
        _ = auto.handle("pc.online")
        XCTAssertTrue(cd.asked.isEmpty, "countdown 0 = no countdown")
    }

    func testTimeWindowAndWeekdays() throws {
        let p = Fixtures.profile()
        var c = Config(); var a = AutoConfig(); a.enabled = true
        a.rules = [AutoRule(trigger: "pc.wake", action: "personal", between: ["18:00", "02:00"], weekdays: [5, 6, 7])]
        c.auto = a
        let engine = AutoEngine(setup: try Setup(profile: p, config: c))
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        func at(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }
        func d(_ s: String) -> AutoDecision {
            engine.decide(trigger: "pc.wake", context: AutoContext(now: at(s), currentMode: "work", macIdle: 999, inCall: false, calendar: cal), state: AutoState())
        }
        // 2026-11-27 is a Friday (5).
        if case .run = d("2026-11-27T20:00:00Z") {} else { XCTFail("Friday 20:00 is inside") }
        if case .run = d("2026-11-28T01:30:00Z") {} else { XCTFail("Saturday 01:30 is inside (wraps midnight)") }
        XCTAssertEqual(d("2026-11-27T12:00:00Z"), .skip("rule 1: outside 18:00–02:00"))
        XCTAssertEqual(d("2026-11-25T20:00:00Z"), .skip("rule 1: not on weekday 3"))
    }

    func testBusyAndLock() throws {
        let (r, auto, _, _) = try rig(.work, rules: [pcWake])
        let lock = r.switcher.stateDir + "/switch.lock"
        try FileManager.default.createDirectory(atPath: lock, withIntermediateDirectories: true)
        try "\(getpid())\n".write(toFile: lock + "/pid", atomically: true, encoding: .utf8)
        XCTAssertEqual(auto.handle("pc.wake").result, .busy, "the shared lock still applies")
        XCTAssertTrue(r.monitor.writes.isEmpty)
    }

    func testRulesAreCheckedWhenLoading() {
        func err(_ rules: [AutoRule]) -> String? {
            var c = Config(); var a = AutoConfig(); a.rules = rules; c.auto = a
            do { _ = try Setup(profile: Fixtures.profile(), config: c); return nil } catch { return "\(error)" }
        }
        XCTAssertEqual(err([AutoRule(trigger: "pc.wake", action: "status")]), "auto.rules[0].action=status: use switch <mode|scene>, toggle or unpark")
        XCTAssertEqual(err([AutoRule(trigger: "pc.wake", action: "switch gaming")]), "auto.rules[0]: no mode or scene gaming")
        XCTAssertEqual(err([AutoRule(trigger: "pc.wake", action: "personal", between: ["6pm", "2am"])]),
                       "auto.rules[0].between=[\"6pm\", \"2am\"]: use [\"HH:MM\", \"HH:MM\"]")
        XCTAssertNil(err([AutoRule(trigger: "pc.wake", action: "toggle")]))
    }

    func testEventURLs() {
        XCTAssertEqual(AutoRunner.parse(url: URL(string: "g95nc://event/pc-wake")!), "pc.wake")
        XCTAssertEqual(AutoRunner.parse(url: URL(string: "g95nc://event/pc.boot")!), "pc.boot")
        XCTAssertNil(AutoRunner.parse(url: URL(string: "g95nc://switch/work")!))
        XCTAssertNil(Command.parse(url: URL(string: "g95nc://event/pc-wake")!).flatMap { $0 == .switchTo("event") ? nil : $0 })
    }

    func testConfigJSON() throws {
        let json = """
        {"auto": {"enabled": true, "countdown": 8, "manualCooldown": 15, "macInUseSeconds": 120,
          "rules": [{"trigger": "pc.wake", "action": "switch personal", "between": ["17:00", "23:30"]},
                    {"trigger": "mac.wake", "action": "work", "onlyFrom": ["personal"]}],
          "presence": [{"name": "pc", "host": "gaming-pc.local", "interval": 15}]}}
        """
        let c = try JSONDecoder().decode(Config.self, from: json.data(using: .utf8)!)
        let s = try Setup(profile: Fixtures.profile(), config: c)
        XCTAssertEqual(s.config.auto?.countdownSeconds, 8)
        XCTAssertEqual(s.config.auto?.cooldownSeconds, 900)
        XCTAssertEqual(s.config.auto?.presence?.first?.host, "gaming-pc.local")
    }
}
