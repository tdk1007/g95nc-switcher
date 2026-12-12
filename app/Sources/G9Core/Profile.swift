import Foundation

/// A number in a profile or config file, written as a JSON number (`96`) or a string (`"0x60"`, `"96"`).
public struct Hex: Codable, Hashable, CustomStringConvertible {
    public var value: Int
    public init(_ value: Int) { self.value = value }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let n = try? c.decode(Int.self) { value = n; return }
        let s = try c.decode(String.self)
        guard let n = Hex.parse(s) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not a number: \(s)")
        }
        value = n
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(String(format: value > 0xFF ? "0x%04X" : "0x%02X", value))
    }

    /// "0x1F", "0X1f", "31" -> 31.
    public static func parse(_ s: String) -> Int? {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.lowercased().hasPrefix("0x") { return Int(t.dropFirst(2), radix: 16) }
        return Int(t)
    }

    public var description: String { String(format: value > 0xFF ? "0x%04X" : "0x%02X", value) }
}

public func hex2(_ v: Int) -> String { String(format: "0x%02X", v) }
public func hex4(_ v: Int) -> String { String(format: "0x%04X", v) }

/// How one monitor model on one firmware behaves: its codes, read-back maps, ranges, quirks and timings.
/// One JSON file per model and firmware (app/profiles/). Nothing user-specific goes here.
public struct Profile: Codable {
    public var id: String
    public var name: String
    public var firmware: String
    public var match: Match
    public var edid: EDID?
    public var vcp: VCP
    public var inputs: [String: InputDef]
    public var layout: LayoutDef?
    public var panes: PanesDef?
    public var timing: Timing
    public var quirks: Quirks
    public var safety: Safety
    public var notes: [String]?

    public struct Match: Codable { public var nameContains: [String] }
    /// For the "did the dock hand macOS the real EDID" check: a screen that isn't this vendor, or narrower
    /// than minWidth, came back without it.
    public struct EDID: Codable { public var vendor: Int?; public var minWidth: Int? }
    public struct VCP: Codable { public var input: Hex; public var layout: Hex?; public var panes: Hex? }

    public struct InputDef: Codable {
        public var label: String
        /// 0x60 value that selects it full screen (nil: not known for this input).
        public var write: Hex?
        /// Every value 0x60 may read back for it (firmware 1009.2 reads 0x11 for HDMI 1, 1008.2 reads 0x05).
        public var reads: [Hex]
        /// Pane-source code for split writes/reads (nil: can't go in a pane).
        public var pane: Hex?
    }

    public struct LayoutDef: Codable {
        public var off: Hex
        /// The write that turns the split on. On the G95NC this recalls the last-used layout (quirk).
        public var split: Hex
        /// A believable layout read satisfies (value & readMask) == readExpect.
        public var readMask: Hex
        public var readExpect: Hex
        /// Low byte in this range = split on.
        public var splitRange: [Hex]
        /// Reads that mean picture-in-picture (the PIP trap).
        public var pip: [Hex]
        public var names: [String: String]?
    }

    public struct PanesDef: Codable {
        /// "samsung-e3": write (pane << 8) | source, read (left << 8) | right.
        public var encoding: String
        public var left: Int
        public var right: Int
    }

    public struct Timing: Codable {
        public struct Wait: Codable { public var dropWithin: Double; public var backWithin: Double }
        public struct Quiet: Codable { public var quiet: Double; public var max: Double }
        /// While waiting for macOS after a layout write, read the layout every `every` s from `after` s on.
        /// `matches` reads in a row showing the new layout, with no display change started, mean the monitor
        /// is back. With `finish` false it only logs when that happened (to learn the timing safely).
        public struct Probe: Codable {
            public var after: Double; public var every: Double; public var matches: Int; public var finish: Bool
            public init(after: Double, every: Double, matches: Int, finish: Bool) {
                self.after = after; self.every = every; self.matches = matches; self.finish = finish
            }
        }
        public var paneSettle: Double
        public var readTries: Int
        public var readRetryDelay: Double
        public var pollInterval: Double
        public var reacquireTimeout: Double
        public var inputPollTries: Int
        public var layoutOff: Wait
        public var layoutOn: Wait
        public var displayQuiet: Double
        public var unparkVerifyTries: Int
        public var afterReinitialize: Quiet
        public var layoutProbe: Probe?
    }

    public struct Quirks: Codable {
        /// The monitor/CLI sometimes returns the previous reply instead of failing: range-check and reject repeats.
        public var staleReads: Bool
        public var inputReadsLeftPaneInSplit: Bool
        public var splitKeepsMainOnLeft: Bool
        /// A source still showing in the other pane is refused, so set the right pane first when needed.
        public var refusesSourceShownInOtherPane: Bool
        public var splitRecallsLastLayout: Bool
        /// After the split write, a PIP read means the monitor remembered PIP: back out and ask for the joystick.
        public var pipBlocksSplit: Bool
        /// The direct cable's pane sometimes stays black after a split: reinitialize its link.
        public var reinitializeDirectAfterSplit: Bool
        public var layoutChangeReaddsDisplays: Bool
    }

    public struct Safety: Codable {
        public struct Confirm: Codable { public var vcp: Hex; public var value: Hex; public var why: String }
        /// Codes never written, whatever asks (they glitch the screen on this model).
        public var neverWrite: [Hex]
        /// Writes refused unless the caller explicitly confirms (e.g. E2=0x10, PIP).
        public var confirmWrite: [Confirm]
    }
}

// MARK: - Decoding helpers

extension Profile {
    public var supportsSplit: Bool { layout != nil && panes != nil && vcp.layout != nil && vcp.panes != nil }

    public func label(_ input: String) -> String { inputs[input]?.label ?? input }

    /// Input id for a 0x60 read (or write) value; nil if unknown.
    public func input(forRead v: Int) -> String? {
        for (id, def) in inputs where def.reads.contains(where: { $0.value == v }) || def.write?.value == v { return id }
        return nil
    }

    /// Input id for a pane-source code.
    public func input(forPane s: Int) -> String? {
        inputs.first(where: { $0.value.pane?.value == s })?.key
    }

    public func validInputRead(_ v: Int) -> Bool {
        inputs.values.contains { $0.reads.contains(where: { $0.value == v }) }
    }

    public func validLayoutRead(_ v: Int) -> Bool {
        guard let l = layout else { return false }
        return (v & l.readMask.value) == l.readExpect.value
    }

    public func validPaneSource(_ s: Int) -> Bool { inputs.values.contains { $0.pane?.value == s } }

    public func validPanesRead(_ v: Int) -> Bool { validPaneSource(v >> 8) && validPaneSource(v & 0xFF) }

    public func isSplit(_ layoutRead: Int?) -> Bool {
        guard let v = layoutRead, let l = layout, l.splitRange.count == 2 else { return false }
        let low = v & 0xFF
        return low >= l.splitRange[0].value && low <= l.splitRange[1].value
    }

    public func isPIP(_ layoutRead: Int?) -> Bool {
        guard let v = layoutRead, let l = layout else { return false }
        return l.pip.contains { $0.value == v }
    }

    public func layoutName(_ v: Int) -> String {
        if let n = layout?.names?[hex4(v)] { return n }
        return isSplit(v) ? "split" : "full screen"
    }

    /// The E3-style write that puts `source` into `pane`.
    public func paneWrite(pane: Int, source: Int) -> Int { (pane << 8) | (source & 0xFF) }
    public func panesValue(left: Int, right: Int) -> Int { ((left & 0xFF) << 8) | (right & 0xFF) }

    public func check() throws {
        guard vcp.input.value > 0 else { throw ConfigError("profile \(id): no input code") }
        if (layout == nil) != (panes == nil) { throw ConfigError("profile \(id): layout and panes go together") }
        if let l = layout, l.splitRange.count != 2 { throw ConfigError("profile \(id): splitRange needs [min, max]") }
        if let p = panes, p.encoding != "samsung-e3" { throw ConfigError("profile \(id): unknown pane encoding \(p.encoding)") }
    }
}

public struct ConfigError: Error, CustomStringConvertible, Equatable {
    public var message: String
    public init(_ m: String) { message = m }
    public var description: String { message }
}

// MARK: - Loading

public enum ProfileStore {
    /// Folders searched for <id>.json, first match wins: $G95NC_PROFILES, the user's profiles folder,
    /// the app bundle's Resources/profiles (next to the executable, symlinks resolved), the source tree.
    public static func searchPaths(stateDir: String? = nil) -> [String] {
        var paths: [String] = []
        if let p = ProcessInfo.processInfo.environment["G95NC_PROFILES"], !p.isEmpty { paths.append(p) }
        paths.append((stateDir ?? Paths.stateDir) + "/profiles")
        let exe = URL(fileURLWithPath: CommandLine.arguments.first ?? "").resolvingSymlinksInPath()
        let dir = exe.deletingLastPathComponent()
        paths.append(dir.appendingPathComponent("../Resources/profiles").standardized.path)
        paths.append(dir.appendingPathComponent("profiles").path)
        #if DEBUG
        paths.append(sourceProfiles)
        #endif
        return paths
    }

    #if DEBUG
    /// app/profiles in the source tree (dev builds and tests; a release build would carry the builder's path).
    public static let sourceProfiles: String = {
        URL(fileURLWithPath: #filePath)            // app/Sources/G9Core/Profile.swift
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("profiles").path
    }()
    #endif

    public static func load(id: String, paths: [String]? = nil) throws -> Profile {
        for dir in paths ?? searchPaths() {
            let f = dir + "/" + id + ".json"
            if FileManager.default.fileExists(atPath: f) { return try load(file: f) }
        }
        throw ConfigError("profile \(id) not found (looked in \((paths ?? searchPaths()).joined(separator: ", ")))")
    }

    public static func load(file: String) throws -> Profile {
        guard let data = FileManager.default.contents(atPath: file) else { throw ConfigError("can't read \(file)") }
        do {
            let p = try JSONDecoder().decode(Profile.self, from: data)
            try p.check()
            return p
        } catch let e as ConfigError { throw e } catch {
            throw ConfigError("\(file): \(error)")
        }
    }

    public static func list(paths: [String]? = nil) -> [String] {
        var ids = Set<String>()
        for dir in paths ?? searchPaths() {
            for f in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where f.hasSuffix(".json") {
                ids.insert(String(f.dropLast(5)))
            }
        }
        return ids.sorted()
    }
}

public enum Paths {
    public static var home: String { ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory() }
    /// Shared with mac/g95nc.sh on purpose: the switch lock, the park record and the saved windows live here,
    /// so the script and the app never switch at once and each can undo the other's parking.
    public static var stateDir: String { home + "/Library/Application Support/G95NC" }
    public static var configFile: String {
        ProcessInfo.processInfo.environment["G95NC_APP_CONFIG"] ?? home + "/.config/g95nc/config.json"
    }
    public static var legacyConfigFile: String {
        ProcessInfo.processInfo.environment["G95NC_CONFIG"] ?? home + "/.config/g95nc.conf"
    }
    public static var logFile: String { home + "/Library/Logs/g95nc-app.log" }
    public static var diagDir: String { home + "/Library/Logs/g95nc-diag" }

    public static func expand(_ p: String) -> String {
        p.hasPrefix("~/") ? home + p.dropFirst(1) : p
    }
}
