import Foundation

/// What the menu, the CLI, the URL scheme, Shortcuts and the HTTP API can ask for.
public enum Command: Equatable, Sendable {
    /// A mode or a scene by name.
    case switchTo(String)
    case toggle
    case unpark
    case status
    /// One word: the current mode (for the menu bar icon).
    case mode
    case diag

    public var name: String {
        switch self {
        case let .switchTo(n): return n
        case .toggle: return "toggle"
        case .unpark: return "unpark"
        case .status: return "status"
        case .mode: return "mode"
        case .diag: return "diag"
        }
    }

    /// Changes the monitor or the screens (needs the lock).
    public var isSwitch: Bool {
        switch self {
        case .switchTo, .toggle, .unpark: return true
        default: return false
        }
    }

    /// `g95nc://switch/work`, `g95nc://work`, `g95nc://toggle`, `g95nc://unpark`, `g95nc://status`,
    /// `g95nc://switch?to=work`.
    public static func parse(url: URL) -> Command? {
        guard url.scheme?.lowercased() == "g95nc" else { return nil }
        let host = (url.host ?? "").lowercased()
        let parts = url.pathComponents.filter { $0 != "/" }.map { $0.removingPercentEncoding ?? $0 }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        switch host {
        case "switch", "scene":
            if let n = parts.first ?? query.first(where: { $0.name == "to" || $0.name == "name" })?.value, !n.isEmpty {
                return .switchTo(n)
            }
            return nil
        case "": return parts.first.flatMap { parse(words: [$0]) }
        default: return parse(words: [host] + parts)
        }
    }

    /// CLI words: `work`, `switch work`, `toggle`, `unpark`, `status`, `mode`, `diag`.
    public static func parse(words: [String]) -> Command? {
        guard let first = words.first?.lowercased() else { return nil }
        switch first {
        case "switch", "scene": return words.count > 1 ? .switchTo(words[1]) : nil
        case "toggle": return .toggle
        case "unpark": return .unpark
        case "status": return .status
        case "mode": return .mode
        case "diag": return .diag
        default: return first.isEmpty ? nil : .switchTo(words[0])
        }
    }
}

/// Machine-readable state for `status --json`, the URL scheme, the HTTP API and webhooks.
public struct StatusReport: Codable, Equatable {
    public struct Layout: Codable, Equatable { public var raw: String; public var split: Bool; public var name: String }
    public struct Panes: Codable, Equatable { public var left: String; public var right: String }
    public struct Parked: Codable, Equatable { public var method: String; public var mode: String; public var inputs: Int }

    /// work / personal / mixed / another mode name / unknown.
    public var mode: String
    /// "monitor" (read over DDC) or "park-record" (the Mac's inputs are parked, DDC is off).
    public var source: String
    public var input: String?
    public var inputLabel: String?
    public var layout: Layout?
    public var panes: Panes?
    public var parked: Parked?
    public var connection: String?
    public var profile: String
    public var transport: String
    public var parking: String
    public var modes: [String]
    public var scenes: [String]
    public var ok: Bool
    public var message: String?

    public func json(pretty: Bool = true) -> String {
        let e = JSONEncoder()
        e.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return String(data: (try? e.encode(self)) ?? Data(), encoding: .utf8) ?? "{}"
    }

    /// The human version, like `g95nc.sh status`.
    public var text: String {
        var l: [String] = []
        if let p = parked { l.append("parked:     \(p.method) \(p.mode) — \(p.inputs) Mac input(s) handed back on the next switch") }
        if let c = connection { l.append("connection: \(c)") }
        if source == "monitor" {
            l.append("input:      \(inputLabel ?? "no reply")")
            if let lay = layout { l.append("layout:     \(lay.split ? "split" : "single") (\(lay.raw), \(lay.name))") }
            else { l.append("layout:     no reply") }
            if let p = panes, layout?.split == true { l.append("panes:      left \(p.left), right \(p.right)") }
        }
        l.append("mode:       \(mode)\(source == "park-record" ? " (from the park record; DDC is off while parked)" : "")")
        l.append("profile:    \(profile)")
        l.append("transport:  \(transport)")
        l.append("parking:    \(parking)")
        if let m = message { l.append("note:       \(m)") }
        return l.joined(separator: "\n")
    }
}

/// What a command did.
public struct Outcome {
    public enum Result: Equatable { case ok, failed, busy }
    public var result: Result
    public var message: String
    public var mode: String?
    public var status: StatusReport?
    public var output: String?

    public init(result: Result, message: String, mode: String? = nil, status: StatusReport? = nil, output: String? = nil) {
        self.result = result; self.message = message; self.mode = mode; self.status = status; self.output = output
    }

    public var exitCode: Int32 { result == .failed ? 1 : 0 }
}
