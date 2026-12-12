import Foundation

// Automatic switching: trigger -> rule -> action. Everything is off unless the config turns it on.
//
// Triggers are plain names, so any source can send them:
//   mac.launch, mac.wake          the app starts (at login) / the Mac wakes          (app, built in)
//   pc.online, pc.offline         the PC answers / stops answering on the network    (presence watcher)
//   pc.boot, pc.wake              the PC says so: g9 event, g95nc://event/pc-wake, HTTP /event/pc-wake,
//                                 Home Assistant; a future HDMI 3 controller can send the same names
//   anything else                 `g9 event <name>`
// A rule says which action a trigger runs and when it may (time of day, weekdays, current mode). Guards
// that apply to every rule: debounce, a cooldown after a manual switch, don't leave the Mac while it's in
// use or in a call, one switch at a time, a countdown with Cancel. Every decision is logged with its reason.

public struct AutoConfig: Codable, Equatable {
    /// Master switch. Default off.
    public var enabled: Bool?
    /// Seconds of countdown (with Cancel) before an automatic switch. Default 5; 0 = none.
    public var countdown: Double?
    /// Minutes after a manual switch during which nothing switches automatically. Default 10.
    public var manualCooldown: Double?
    /// Seconds during which the same trigger fires only once. Default 60.
    public var debounce: Double?
    /// Don't switch away from the Mac if it had keyboard/mouse input within this many seconds. Default 60.
    public var macInUseSeconds: Double?
    /// Don't switch away from the Mac while the microphone (or camera, where detectable) is in use. Default true.
    public var skipDuringCalls: Bool?
    public var rules: [AutoRule]?
    /// Network presence watchers; each emits "<name>.online" / "<name>.offline".
    public var presence: [Presence]?

    public init() {}

    public var isOn: Bool { enabled == true }
    public var countdownSeconds: Double { countdown ?? 5 }
    public var cooldownSeconds: Double { (manualCooldown ?? 10) * 60 }
    public var debounceSeconds: Double { debounce ?? 60 }
    public var inUseSeconds: Double { macInUseSeconds ?? 60 }
    public var skipCalls: Bool { skipDuringCalls ?? true }
}

public struct AutoRule: Codable, Equatable {
    public var trigger: String
    /// "switch <mode|scene>", "toggle", "unpark", or just a mode/scene name.
    public var action: String
    /// Default true (the master switch still has to be on).
    public var enabled: Bool?
    /// Local time window ["HH:MM", "HH:MM"]; may wrap midnight.
    public var between: [String]?
    /// 1 = Monday ... 7 = Sunday.
    public var weekdays: [Int]?
    /// Only when the monitor currently shows one of these modes.
    public var onlyFrom: [String]?
    /// Overrides the global countdown.
    public var countdown: Double?
    /// Skip the in-use, in-call and manual-cooldown guards (not debounce or the lock).
    public var force: Bool?

    public init(trigger: String, action: String, enabled: Bool? = nil, between: [String]? = nil, weekdays: [Int]? = nil,
                onlyFrom: [String]? = nil, countdown: Double? = nil, force: Bool? = nil) {
        self.trigger = trigger; self.action = action; self.enabled = enabled; self.between = between
        self.weekdays = weekdays; self.onlyFrom = onlyFrom; self.countdown = countdown; self.force = force
    }

    public var command: Command? {
        let words = action.split(separator: " ").map(String.init)
        guard let c = Command.parse(words: words) else { return nil }
        switch c { case .switchTo, .toggle, .unpark: return c; default: return nil }
    }
}

public struct Presence: Codable, Equatable {
    /// Trigger prefix, e.g. "pc" -> pc.online / pc.offline.
    public var name: String
    /// Host name or IP to ping (e.g. the PC's LAN address or Tailscale name).
    public var host: String
    /// Seconds between checks. Default 10.
    public var interval: Double?
    /// Consecutive answers before "online" (default 2) / misses before "offline" (default 3).
    public var upAfter: Int?
    public var downAfter: Int?
    public init(name: String, host: String, interval: Double? = nil, upAfter: Int? = nil, downAfter: Int? = nil) {
        self.name = name; self.host = host; self.interval = interval; self.upAfter = upAfter; self.downAfter = downAfter
    }
}

/// Remembered across processes (the app and `g9` share it): ~/Library/Application Support/G95NC/auto.json.
public struct AutoState: Codable, Equatable {
    public var lastManual: Date?
    public var lastFired: [String: Date] = [:]
    public init() {}

    public static func load(_ path: String) -> AutoState {
        guard let d = FileManager.default.contents(atPath: path) else { return AutoState() }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode(AutoState.self, from: d)) ?? AutoState()
    }

    public func save(_ path: String) {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(self) { try? d.write(to: URL(fileURLWithPath: path), options: .atomic) }
    }
}

/// What the Mac knows at the moment a trigger arrives.
public struct AutoContext {
    public var now: Date
    public var currentMode: String
    /// Seconds since the last keyboard/mouse input (nil: unknown).
    public var macIdle: Double?
    /// Microphone/camera in use (nil: unknown).
    public var inCall: Bool?
    public var busy: Bool
    public var calendar: Calendar
    public init(now: Date, currentMode: String, macIdle: Double? = nil, inCall: Bool? = nil, busy: Bool = false,
                calendar: Calendar = .current) {
        self.now = now; self.currentMode = currentMode; self.macIdle = macIdle; self.inCall = inCall; self.busy = busy
        self.calendar = calendar
    }
}

public enum AutoDecision: Equatable {
    case run(Command, target: String?, countdown: Double, rule: Int)
    case skip(String)

    public var reason: String {
        switch self {
        case let .run(c, t, cd, r):
            let verb: String
            switch c {
            case .toggle: verb = "toggle" + (t.map { " to \($0)" } ?? "")
            case .unpark: verb = "unpark"
            default: verb = c.name == t ? "switch to \(c.name)" : "scene \(c.name)" + (t.map { " (\($0))" } ?? "")
            }
            return "rule \(r + 1): \(verb)\(cd > 0 ? " after a \(Int(cd)) s countdown" : "")"
        case let .skip(why): return why
        }
    }
}

/// Pure decision logic: given a trigger, the config and what the Mac knows, switch or not (and why).
public struct AutoEngine {
    public let auto: AutoConfig
    public let setup: Setup
    public init(setup: Setup) { self.setup = setup; auto = setup.config.auto ?? AutoConfig() }

    /// The mode a command would end in, given the current one.
    public func target(of c: Command, from current: String) -> String? {
        switch c {
        case let .switchTo(n):
            if setup.modes[n] != nil { return n }
            return setup.scenes.first { $0.name.lowercased() == n.lowercased() }?.mode
        case .toggle: return current == setup.toggleB ? setup.toggleA : setup.toggleB
        default: return nil
        }
    }

    func showsMac(_ mode: String) -> Bool {
        guard let m = setup.modes[mode] else { return false }
        return setup.visible(m).contains { setup.isMac($0) }
    }

    static func minutes(_ s: String) -> Int? {
        let p = s.split(separator: ":").compactMap { Int($0) }
        guard p.count == 2, (0..<24).contains(p[0]), (0..<60).contains(p[1]) else { return nil }
        return p[0] * 60 + p[1]
    }

    public func decide(trigger: String, context ctx: AutoContext, state: AutoState) -> AutoDecision {
        guard auto.isOn else { return .skip("automatic switching is off (auto.enabled)") }
        let rules = (auto.rules ?? []).enumerated().filter { $0.element.trigger == trigger && $0.element.enabled != false }
        guard !rules.isEmpty else { return .skip("no rule for \(trigger)") }
        if ctx.busy { return .skip("a switch is already running") }
        if let last = state.lastFired[trigger], ctx.now.timeIntervalSince(last) < auto.debounceSeconds {
            return .skip("\(trigger) already fired \(Int(ctx.now.timeIntervalSince(last))) s ago (debounce \(Int(auto.debounceSeconds)) s)")
        }
        var why: [String] = []
        for (i, r) in rules {
            let tag = "rule \(i + 1)"
            guard let cmd = r.command else { why.append("\(tag): action \"\(r.action)\" isn't switch/toggle/unpark"); continue }
            if let w = r.between, w.count == 2, let a = Self.minutes(w[0]), let b = Self.minutes(w[1]) {
                let c = ctx.calendar.component(.hour, from: ctx.now) * 60 + ctx.calendar.component(.minute, from: ctx.now)
                let inside = a <= b ? (c >= a && c < b) : (c >= a || c < b)
                if !inside { why.append("\(tag): outside \(w[0])–\(w[1])"); continue }
            }
            if let days = r.weekdays {
                let wd = (ctx.calendar.component(.weekday, from: ctx.now) + 5) % 7 + 1   // Sunday=1 -> 7, Monday=2 -> 1
                if !days.contains(wd) { why.append("\(tag): not on weekday \(wd)"); continue }
            }
            if let from = r.onlyFrom, !from.contains(ctx.currentMode) {
                why.append("\(tag): monitor shows \(ctx.currentMode), rule only from \(from.joined(separator: "/"))"); continue
            }
            let target = target(of: cmd, from: ctx.currentMode)
            if case .switchTo = cmd, target == nil, setup.scenes.first(where: { $0.name.lowercased() == cmd.name.lowercased() }) == nil {
                why.append("\(tag): no mode or scene \(cmd.name)"); continue
            }
            if let t = target, t == ctx.currentMode, cmd != .unpark {
                why.append("\(tag): already \(t)"); continue
            }
            if r.force != true {
                if let m = state.lastManual, ctx.now.timeIntervalSince(m) < auto.cooldownSeconds {
                    why.append("\(tag): switched by hand \(Int(ctx.now.timeIntervalSince(m) / 60)) min ago (cooldown \(Int(auto.cooldownSeconds / 60)) min)")
                    continue
                }
                // Leaving the Mac = the target hides every Mac input while it's showing now (or we can't tell).
                var leavingMac = false
                if let t = target, !showsMac(t) { leavingMac = ctx.currentMode == "unknown" || showsMac(ctx.currentMode) }
                if leavingMac, let idle = ctx.macIdle, idle < auto.inUseSeconds {
                    why.append("\(tag): the Mac is in use (last input \(Int(idle)) s ago)"); continue
                }
                if leavingMac, auto.skipCalls, ctx.inCall == true {
                    why.append("\(tag): the Mac is in a call (microphone in use)"); continue
                }
            }
            return .run(cmd, target: target, countdown: r.countdown ?? auto.countdownSeconds, rule: i)
        }
        return .skip(why.joined(separator: "; "))
    }
}

// MARK: - Running decisions

/// Facts about the Mac for the guards.
public protocol AutoSensors: AnyObject {
    func macIdleSeconds() -> Double?
    func inCall() -> Bool?
}

/// Shows "switching to X in N s" with a Cancel; returns false if cancelled.
public protocol AutoCountdown: AnyObject {
    func confirm(_ message: String, seconds: Double) -> Bool
}

/// Something that emits triggers (the Mac waking, the PC appearing on the network, ...).
public protocol TriggerSource: AnyObject {
    func start(_ emit: @escaping (String) -> Void)
    func stop()
}

/// Receives triggers, decides, counts down, switches, logs every decision.
public final class AutoRunner {
    public let switcher: Switcher
    public let sensors: AutoSensors?
    public let countdown: AutoCountdown?
    public var statePath: String { switcher.stateDir + "/auto.json" }
    private let lock = NSLock()

    public init(switcher: Switcher, sensors: AutoSensors?, countdown: AutoCountdown?) {
        self.switcher = switcher; self.sensors = sensors; self.countdown = countdown
    }

    public var enabled: Bool { switcher.setup.config.auto?.isOn == true }

    /// The decision only (for `g9 event --dry-run` and tests).
    public func decide(_ trigger: String) -> AutoDecision {
        let engine = AutoEngine(setup: switcher.setup)
        guard engine.auto.isOn else { return .skip("automatic switching is off (auto.enabled)") }
        let busy = switcher.isRunning
        let mode = busy ? "unknown" : (switcher.run(.mode).mode ?? "unknown")
        let ctx = AutoContext(now: switcher.clock.now(), currentMode: mode, macIdle: sensors?.macIdleSeconds(),
                              inCall: sensors?.inCall(), busy: busy)
        return engine.decide(trigger: trigger, context: ctx, state: AutoState.load(statePath))
    }

    /// Handle a trigger end to end. Returns what happened (also logged).
    @discardableResult
    public func handle(_ trigger: String) -> Outcome {
        lock.lock(); defer { lock.unlock() }
        let d = decide(trigger)
        switcher.log.log("auto: \(trigger): \(d.reason)")
        guard case let .run(cmd, target, seconds, _) = d else { return Outcome(result: .ok, message: "Not switching: \(d.reason)") }
        var state = AutoState.load(statePath)
        state.lastFired[trigger] = switcher.clock.now()
        state.save(statePath)
        let what = target.map { switcher.setup.title($0) } ?? cmd.name
        if seconds > 0, let c = countdown, !c.confirm("\(trigger): switching to \(what) in \(Int(seconds)) s", seconds: seconds) {
            switcher.log.log("auto: \(trigger): cancelled during the countdown")
            return Outcome(result: .ok, message: "Cancelled")
        }
        return switcher.run(cmd, origin: .auto)
    }

    public static func parse(url: URL) -> String? {
        guard url.scheme?.lowercased() == "g95nc", url.host?.lowercased() == "event" else { return nil }
        guard let n = url.pathComponents.filter({ $0 != "/" }).first?.removingPercentEncoding, !n.isEmpty else { return nil }
        return normalize(n)
    }

    /// "pc-wake" and "pc.wake" are the same trigger (URLs and shells like dashes).
    public static func normalize(_ t: String) -> String { t.lowercased().replacingOccurrences(of: "-", with: ".") }
}
