import Foundation

/// The user's wiring and preferences (~/.config/g95nc/config.json). Everything optional; defaults match
/// the common setup: direct cable HDMI 2, dock HDMI 1, PC on DisplayPort.
public struct Config: Codable, Equatable {
    public var profile: String?
    /// betterdisplay (default), native (experimental IOAVService), mock (simulated monitor).
    public var transport: String?
    public var wiring: Wiring?
    /// Mode name -> definition. Missing modes are built from the wiring (work, personal, mixed).
    public var modes: [String: ModeDef]?
    /// [a, b]: toggle goes to a when b is showing, otherwise to b. Default ["work", "personal"].
    public var toggle: [String]?
    public var parking: Parking?
    public var scenes: [Scene]?
    public var notifications: Bool?
    public var log: String?
    /// Seconds between two pane writes (profile default otherwise).
    public var paneSettle: Double?
    public var betterdisplay: BetterDisplay?
    public var api: API?
    public var events: Events?
    /// "on": g95nc:// links may switch the monitor. Off by default, because any web page can open one.
    public var links: String?
    /// Automatic switching on boot/wake triggers. Off unless auto.enabled is true.
    public var auto: AutoConfig?

    public init() {}

    public struct Wiring: Codable, Equatable {
        /// The Mac's direct cable; all DDC goes over it.
        public var direct: String?
        /// The Mac's second connection (e.g. a dock, which usually blocks DDC). "" = none.
        public var dock: String?
        /// The other computer.
        public var pc: String?
        public init(direct: String? = nil, dock: String? = nil, pc: String? = nil) {
            self.direct = direct; self.dock = dock; self.pc = pc
        }
    }

    public struct ModeDef: Codable, Equatable {
        public var label: String?
        /// "split" or "single".
        public var layout: String
        public var left: String?
        public var right: String?
        /// single: an input id, or a raw 0x60 value ("0x0F").
        public var input: String?
        public init(label: String? = nil, layout: String, left: String? = nil, right: String? = nil, input: String? = nil) {
            self.label = label; self.layout = layout; self.left = left; self.right = right; self.input = input
        }
    }

    public struct Parking: Codable, Equatable {
        /// disconnect (BetterDisplay Pro soft-unplug, default), mirror (public macOS API), off.
        public var method: String?
        /// Park once the displays have been still this long (seconds).
        public var quiet: Double?
        public init(method: String? = nil, quiet: Double? = nil) { self.method = method; self.quiet = quiet }
    }

    public struct BetterDisplay: Codable, Equatable {
        public var path: String?
        /// ddc or ddcAlt.
        public var feature: String?
        public init(path: String? = nil, feature: String? = nil) { self.path = path; self.feature = feature }
    }

    public struct API: Codable, Equatable {
        public var http: HTTP?
        public struct HTTP: Codable, Equatable {
            /// Off unless set. Localhost only unless allowLAN; LAN access needs the token from the Keychain.
            public var enabled: Bool?
            public var port: Int?
            public var allowLAN: Bool?
        }
    }

    public struct Events: Codable, Equatable {
        /// POST a JSON event here on every switch start/finish/failure (e.g. a Home Assistant webhook).
        public var webhook: String?
        public init(webhook: String? = nil) { self.webhook = webhook }
    }
}

/// A named bundle: a monitor mode plus optional actions (a Shortcut, a shell command, a URL).
public struct Scene: Codable, Equatable {
    public var name: String
    public var label: String?
    public var mode: String?
    public var actions: [Action]?

    public init(name: String, label: String? = nil, mode: String? = nil, actions: [Action]? = nil) {
        self.name = name; self.label = label; self.mode = mode; self.actions = actions
    }

    public struct Action: Codable, Equatable {
        public var shortcut: String?
        public var shell: String?
        public var open: String?
        /// "before" or "after" (default) the monitor switch. After-actions don't run if the switch fails.
        public var when: String?
        public init(shortcut: String? = nil, shell: String? = nil, open: String? = nil, when: String? = nil) {
            self.shortcut = shortcut; self.shell = shell; self.open = open; self.when = when
        }
        public var runsBefore: Bool { when == "before" }
        public var summary: String {
            if let s = shortcut { return "shortcut \"\(s)\"" }
            if let s = shell { return "shell \(s)" }
            if let s = open { return "open \(s)" }
            return "nothing"
        }
    }
}

// MARK: - Loading

public enum ConfigStore {
    /// The JSON config if present, else the old shell-style ~/.config/g95nc.conf, else defaults.
    public static func load(path: String? = nil, legacyPath: String? = nil) throws -> (Config, String) {
        let p = path ?? Paths.configFile
        if FileManager.default.fileExists(atPath: p) {
            guard let data = FileManager.default.contents(atPath: p) else { throw ConfigError("can't read \(p)") }
            do { return (try JSONDecoder().decode(Config.self, from: data), p) } catch {
                throw ConfigError("\(p): \(error)")
            }
        }
        let l = legacyPath ?? Paths.legacyConfigFile
        if let text = try? String(contentsOfFile: l, encoding: .utf8) {
            return (LegacyConfig.parse(text), l + " (imported from the g95nc.sh settings)")
        }
        return (Config(), "defaults (no \(p))")
    }

    public static func encode(_ c: Config) -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return String(data: (try? e.encode(c)) ?? Data(), encoding: .utf8) ?? "{}"
    }
}

/// Reads mac/g95nc.sh's `G95NC_NAME=value` settings so the app picks up an existing setup.
public enum LegacyConfig {
    public static func parse(_ text: String, env: [String: String] = [:]) -> Config {
        var v: [String: String] = [:]
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("export ") { line = String(line.dropFirst(7)) }
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            guard key.hasPrefix("G95NC_") else { continue }
            var val = String(line[line.index(after: eq)...])
            if let hash = val.range(of: " #") { val = String(val[..<hash.lowerBound]) }
            val = val.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            v[String(key.dropFirst(6))] = val
        }
        for (k, val) in env where k.hasPrefix("G95NC_") { v[String(k.dropFirst(6))] = val }

        var c = Config()
        c.wiring = Config.Wiring(direct: v["DIRECT"], dock: v["DOCK"], pc: v["PC"])
        var modes: [String: Config.ModeDef] = [:]
        let workMode = v["WORK_MODE"]
        if workMode == "single" {
            modes["work"] = Config.ModeDef(layout: "single", input: v["WORK_INPUT"])
        } else if workMode == "pbp" || v["WORK_LEFT"] != nil || v["WORK_RIGHT"] != nil {
            modes["work"] = Config.ModeDef(layout: "split", left: v["WORK_LEFT"], right: v["WORK_RIGHT"])
        }
        if let p = v["PERSONAL_INPUT"] { modes["personal"] = Config.ModeDef(layout: "single", input: p) }
        if v["MIXED_LEFT"] != nil || v["MIXED_RIGHT"] != nil {
            modes["mixed"] = Config.ModeDef(layout: "split", left: v["MIXED_LEFT"], right: v["MIXED_RIGHT"])
        }
        if !modes.isEmpty { c.modes = modes }
        if v["PARK"] != nil || v["PARK_QUIET"] != nil {
            c.parking = Config.Parking(method: v["PARK"], quiet: v["PARK_QUIET"].flatMap(Double.init))
        }
        if let s = v["SETTLE"].flatMap(Double.init) { c.paneSettle = s }
        if v["FEATURE"] != nil { c.betterdisplay = Config.BetterDisplay(feature: v["FEATURE"]) }
        if v["NOTIFY"] == "0" { c.notifications = false }
        return c
    }
}

// MARK: - Resolved setup (profile + config, checked)

public enum Role: String, Codable { case direct, dock, pc }

public struct ResolvedMode: Equatable {
    public enum Layout: Equatable {
        /// Pane sources (profile pane codes) and the input ids they stand for.
        case split(left: Int, right: Int)
        /// write = the 0x60 value (nil: not known for that input, fails when used); setting = what the user wrote.
        case single(input: String?, write: Int?, setting: String)
    }
    public var name: String
    public var layout: Layout
    public var customLabel: String?
}

public enum ParkMethod: String, Codable { case disconnect, mirror, off }

public struct Setup {
    public let profile: Profile
    public let config: Config
    public let direct: String
    public let dock: String?
    public let pc: String
    public let modes: [String: ResolvedMode]
    public let modeOrder: [String]
    public let toggleA: String
    public let toggleB: String
    public let parking: ParkMethod
    public let parkQuiet: Double
    public let paneSettle: Double
    public let scenes: [Scene]

    public init(profile: Profile, config: Config) throws {
        self.profile = profile
        self.config = config
        let names = profile.inputs.keys.sorted().joined(separator: ", ")
        func input(_ field: String, _ v: String?) throws -> String? {
            guard let raw = v else { return nil }
            let s = raw.lowercased() == "displayport" ? "dp" : raw.lowercased()
            if s.isEmpty { return nil }
            guard profile.inputs[s] != nil else { throw ConfigError("\(field)=\(raw) isn't an input (use \(names))") }
            return s
        }
        let w = config.wiring ?? Config.Wiring()
        guard let directInput = try input("wiring.direct", w.direct ?? "hdmi2") else {
            throw ConfigError("choose which monitor input this Mac's own cable is in")
        }
        guard let pcInput = try input("wiring.pc", w.pc ?? "dp") else {
            throw ConfigError("choose which monitor input the other computer is in")
        }
        direct = directInput
        dock = try input("wiring.dock", w.dock ?? "hdmi1")
        pc = pcInput
        guard direct != pc, direct != dock, pc != dock else {
            throw ConfigError("two computers can't be on the same monitor input")
        }
        if let l = config.links, !["on", "off"].contains(l) { throw ConfigError("links=\(l): use on or off") }

        // Pane setting: an input id, or a raw split write whose low byte is the source (as g95nc.sh accepted).
        func pane(_ field: String, _ v: String) throws -> Int {
            let low = v.lowercased() == "displayport" ? "dp" : v.lowercased()
            if let s = profile.inputs[low]?.pane?.value { return s }
            if profile.inputs[low] == nil, let n = Hex.parse(v), profile.validPaneSource(n & 0xFF) { return n & 0xFF }
            throw ConfigError("\(field)=\(v) isn't an input that can go in a pane (use \(names))")
        }
        func single(_ field: String, _ v: String) throws -> ResolvedMode.Layout {
            let low = v.lowercased() == "displayport" ? "dp" : v.lowercased()
            if let def = profile.inputs[low] { return .single(input: low, write: def.write?.value, setting: v) }
            if let n = Hex.parse(v) { return .single(input: profile.input(forRead: n), write: n, setting: v) }
            throw ConfigError("\(field)=\(v) isn't an input (use \(names))")
        }

        let split = profile.supportsSplit
        var defs: [String: Config.ModeDef] = [:]
        if split && dock != nil {
            defs["work"] = .init(layout: "split", left: dock!, right: direct)
        } else {
            defs["work"] = .init(layout: "single", input: direct)
        }
        defs["personal"] = .init(layout: "single", input: pc)
        if split { defs["mixed"] = .init(layout: "split", left: pc, right: dock ?? direct) }
        for (name, d) in config.modes ?? [:] {
            var m = d
            // A split mode given only one side keeps the default for the other.
            if m.layout == "split", let base = defs[name], base.layout == "split" {
                m.left = m.left ?? base.left; m.right = m.right ?? base.right
            }
            if m.layout == "split" && m.left == nil && m.right == nil && name == "work" {
                m.left = dock ?? direct; m.right = direct
            }
            if m.layout == "single" && m.input == nil {
                m.input = name == "personal" ? pc : direct
            }
            defs[name] = m
        }

        var modes: [String: ResolvedMode] = [:]
        for (name, d) in defs {
            switch d.layout {
            case "split":
                guard split else { throw ConfigError("modes.\(name): profile \(profile.id) has no split screen (firmware?)") }
                guard let l = d.left, let r = d.right else { throw ConfigError("modes.\(name): a split needs left and right") }
                modes[name] = ResolvedMode(name: name, layout: .split(left: try pane("modes.\(name).left", l),
                                                                       right: try pane("modes.\(name).right", r)),
                                           customLabel: d.label)
            case "single":
                modes[name] = ResolvedMode(name: name, layout: try single("modes.\(name).input", d.input ?? direct),
                                           customLabel: d.label)
            default:
                throw ConfigError("modes.\(name).layout=\(d.layout): use split or single")
            }
        }
        self.modes = modes
        let known = ["work", "personal", "mixed"]
        modeOrder = known.filter { modes[$0] != nil } + modes.keys.filter { !known.contains($0) }.sorted()

        let t = config.toggle ?? ["work", "personal"]
        guard t.count == 2, modes[t[0]] != nil, modes[t[1]] != nil else {
            throw ConfigError("toggle=\(t): needs two mode names")
        }
        toggleA = t[0]; toggleB = t[1]

        let pm = config.parking?.method ?? "disconnect"
        guard let method = ParkMethod(rawValue: pm) else { throw ConfigError("parking.method=\(pm): use disconnect, mirror or off") }
        parking = method
        parkQuiet = config.parking?.quiet ?? 1.5
        paneSettle = config.paneSettle ?? profile.timing.paneSettle
        scenes = config.scenes ?? []
        for s in scenes {
            if let m = s.mode, modes[m] == nil { throw ConfigError("scene \(s.name): no mode \(m)") }
            if modes[s.name] != nil { throw ConfigError("scene \(s.name): same name as a mode") }
        }
        for (i, r) in (config.auto?.rules ?? []).enumerated() {
            guard let c = r.command else { throw ConfigError("auto.rules[\(i)].action=\(r.action): use switch <mode|scene>, toggle or unpark") }
            if case let .switchTo(n) = c, modes[n] == nil, !scenes.contains(where: { $0.name.lowercased() == n.lowercased() }) {
                throw ConfigError("auto.rules[\(i)]: no mode or scene \(n)")
            }
            if let w = r.between, w.count != 2 || w.contains(where: { AutoEngine.minutes($0) == nil }) {
                throw ConfigError("auto.rules[\(i)].between=\(w): use [\"HH:MM\", \"HH:MM\"]")
            }
        }
        for p in config.auto?.presence ?? [] where p.host.isEmpty || p.name.isEmpty {
            throw ConfigError("auto.presence: each watcher needs a name and a host")
        }
    }

    /// The user has said what's plugged in where. Until then the wiring is a guess, and a switch could send the
    /// monitor to an input with nothing on it.
    public var wiringKnown: Bool { config.wiring != nil }
    public var linksOn: Bool { config.links == "on" }

    // MARK: Roles and labels

    public func role(_ input: String?) -> Role? {
        guard let i = input else { return nil }
        if i == direct { return .direct }
        if i == dock { return .dock }
        if i == pc { return .pc }
        return nil
    }

    public func isMac(_ input: String?) -> Bool { role(input) == .direct || role(input) == .dock }

    public func input(pane s: Int) -> String? { profile.input(forPane: s) }

    /// Input ids a mode puts on screen.
    public func visible(_ m: ResolvedMode) -> [String] {
        switch m.layout {
        case let .split(l, r): return [input(pane: l), input(pane: r)].compactMap { $0 }
        case let .single(i, _, _): return i.map { [$0] } ?? []
        }
    }

    public func labeled(_ input: String) -> String {
        let r = role(input).map { $0 == .pc ? "PC" : $0.rawValue }
        return profile.label(input) + (r.map { " (\($0))" } ?? "")
    }

    /// Menu text for a mode.
    public func menuLabel(_ name: String) -> String {
        guard let m = modes[name] else { return name }
        if let l = m.customLabel { return l }
        switch m.layout {
        case let .split(ls, rs):
            let l = input(pane: ls) ?? hex2(ls), r = input(pane: rs) ?? hex2(rs)
            if isMac(l) && isMac(r) { return "Mac split (\(profile.label(l)) + \(profile.label(r)))" }
            if role(l) == .pc && isMac(r) { return "PC left + Mac (\(profile.label(r))) right" }
            if isMac(l) && role(r) == .pc { return "Mac (\(profile.label(l))) left + PC right" }
            return "\(labeled(l)) left + \(labeled(r)) right"
        case let .single(i, _, setting):
            guard let i = i else { return setting }
            if isMac(i) { return "Mac (\(profile.label(i)))" }
            if role(i) == .pc { return "PC (\(profile.label(i)))" }
            return profile.label(i)
        }
    }

    public func title(_ name: String) -> String { name.prefix(1).uppercased() + name.dropFirst() }
}
