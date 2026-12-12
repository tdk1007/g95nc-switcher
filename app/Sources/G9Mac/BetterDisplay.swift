import AppKit
import Foundation
import G9Core

/// Run a program and capture its output (stdout and stderr together).
public enum Shell {
    @discardableResult
    public static func run(_ exe: String, _ args: [String], timeout: Double = 20) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        var data = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            data = pipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        do { try p.run() } catch { return (127, "\(error)") }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
        if p.isRunning { p.terminate(); return (124, "timed out") }
        group.wait()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    public static func which(_ name: String, extra: [String] = ["/usr/local/bin", "/opt/homebrew/bin"]) -> String? {
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in path + extra {
            let f = dir + "/" + name
            if FileManager.default.isExecutableFile(atPath: f) { return f }
        }
        return nil
    }
}

/// DDC and soft-unplug through BetterDisplay's command-line tool (the first working backend; the same
/// calls mac/g95nc.sh makes). Needs BetterDisplay.app running; parking needs BetterDisplay Pro.
public final class BetterDisplayTransport: DDCTransport, LinkControl {
    public let cli: String?
    public let feature: String
    public let match: [String]

    public init(config: Config.BetterDisplay?, match: [String]) {
        let env = ProcessInfo.processInfo.environment["BETTERDISPLAYCLI"]
        cli = config?.path.map(Paths.expand) ?? env ?? Shell.which("betterdisplaycli")
        feature = config?.feature ?? "ddc"
        self.match = match
    }

    public var name: String { "betterdisplay" }

    private func cliRun(_ args: [String]) -> (status: Int32, out: String) {
        guard let c = cli else { return (127, "betterdisplaycli not found") }
        return Shell.run(c, args)
    }

    public func prepare(log: (String) -> Void) throws {
        guard let c = cli, FileManager.default.isExecutableFile(atPath: c) else {
            throw ConfigError("betterdisplaycli not found. Install: brew install waydabber/betterdisplay/betterdisplaycli")
        }
        // The CLI only talks to a running BetterDisplay.app.
        let running = NSWorkspace.shared.runningApplications.contains {
            $0.localizedName == "BetterDisplay" || ($0.bundleIdentifier ?? "").lowercased().contains("betterdisplay")
        }
        if !running {
            log("starting BetterDisplay")
            Shell.run("/usr/bin/open", ["-g", "-a", "BetterDisplay"])
            Thread.sleep(forTimeInterval: 5)
        }
    }

    /// `get --identifiers` prints JSON objects separated by "},{" with no surrounding brackets.
    public static func parseIdentifiers(_ text: String) -> [[String: String]] {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return [] }
        if !t.hasPrefix("[") { t = "[" + t + "]" }
        guard let data = t.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return arr.map { d in d.reduce(into: [:]) { $0[$1.key] = "\($1.value)" } }
    }

    public func identifiers() -> [[String: String]] { Self.parseIdentifiers(cliRun(["get", "--identifiers"]).out) }

    public func connections() -> [MonitorConnection] {
        identifiers().filter { d in
            (d["deviceType"] ?? "Display") == "Display" &&
                match.contains { m in [d["name"], d["originalName"], d["productName"]].contains { ($0 ?? "").localizedCaseInsensitiveContains(m) } }
        }.compactMap { d in
            guard let tag = d["tagID"] else { return nil }
            return MonitorConnection(id: tag, uuid: d["UUID"], displayID: d["displayID"].flatMap { UInt32($0) },
                                     name: d["originalName"] ?? d["name"] ?? "?", registryLocation: d["registryLocation"],
                                     vendor: d["vendor"].flatMap { Int($0) }, serial: d["serial"])
        }
    }

    /// The value in the last line of a reply; nil for "Failed." and friends.
    public static func parseValue(_ out: String) -> Int? {
        guard let line = out.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }).last(where: { !$0.isEmpty })
        else { return nil }
        let l = line.lowercased()
        if l.contains("fail") || l.contains("error") || l.contains("timed out") { return nil }
        if let r = line.range(of: "0x[0-9a-fA-F]+", options: [.regularExpression, .backwards]) {
            return Int(line[r].dropFirst(2), radix: 16)
        }
        if let r = line.range(of: "[0-9]+", options: [.regularExpression, .backwards]) { return Int(line[r]) }
        return nil
    }

    public func read(vcp: Int, on c: MonitorConnection) -> Int? {
        Self.parseValue(cliRun(["get", "--tagID=\(c.id)", "--feature=\(feature)", "--vcp=\(hex2(vcp))"]).out)
    }

    public func write(vcp: Int, value: Int, on c: MonitorConnection) -> (ok: Bool, reply: String) {
        let r = cliRun(["set", "--tagID=\(c.id)", "--feature=\(feature)", "--vcp=\(hex2(vcp))", "--value=\(hex4(value))"])
        return (r.status == 0, r.out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public func reinitialize(_ c: MonitorConnection) -> Bool {
        cliRun(["perform", "--tagID=\(c.id)", "--reinitialize"]).status == 0
    }

    // MARK: LinkControl

    public func setConnected(uuid: String, _ on: Bool) -> Bool {
        cliRun(["set", "--UUID=\(uuid)", "--connected=\(on ? "on" : "off")"]).status == 0
    }

    public func isConnected(uuid: String) -> Bool? {
        let last = cliRun(["get", "--UUID=\(uuid)", "--connected"]).out
            .split(separator: "\n").last.map { $0.trimmingCharacters(in: .whitespaces) }
        switch last { case "on": return true; case "off": return false; default: return nil }
    }

    /// `perform`, not `set`: a command without a value fails as a `set` (seen live with BetterDisplay 5.3.3).
    public func connectAll() -> Bool { cliRun(["perform", "--connectAllDisplays"]).status == 0 }

    public func hasNonPnP() -> Bool { cliRun(["get", "--identifiers"]).out.localizedCaseInsensitiveContains("Non-PnP") }

    /// For diagnostics: identifiers plus connected/resolution/connection mode per display.
    public func report() -> String {
        var lines = [cliRun(["get", "--identifiers"]).out]
        for d in identifiers() {
            guard let t = d["tagID"], (d["deviceType"] ?? "") == "Display" else { continue }
            func last(_ a: [String]) -> String { cliRun(a).out.split(separator: "\n").last.map(String.init) ?? "" }
            lines.append("tag \(t): connected=\(last(["get", "--tagID=\(t)", "--connected"])) " +
                         "resolution=\(last(["get", "--tagID=\(t)", "--resolution"])) " +
                         "connectionMode=\(last(["get", "--tagID=\(t)", "--connectionMode"]))")
        }
        return lines.joined(separator: "\n")
    }
}
