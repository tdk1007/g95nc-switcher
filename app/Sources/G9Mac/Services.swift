import Foundation
import G9Core

/// macOS notifications (through osascript, which works from the CLI and the app alike).
public final class MacNotifier: Notifier {
    public init() {}
    public func notify(_ message: String) {
        let esc = message.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        DispatchQueue.global().async {
            Shell.run("/usr/bin/osascript", ["-e", "display notification \"\(esc)\" with title \"G95NC\""], timeout: 5)
        }
    }
}

/// Scene actions: a Shortcut by name, a shell command, or a URL to open.
public final class MacActionRunner: ActionRunner {
    public init() {}
    public func run(_ a: Scene.Action) -> String {
        let r: (status: Int32, out: String)
        if let s = a.shortcut { r = Shell.run("/usr/bin/shortcuts", ["run", s], timeout: 60) }
        else if let s = a.shell { r = Shell.run("/bin/zsh", ["-lc", s], timeout: 60) }
        else if let s = a.open { r = Shell.run("/usr/bin/open", [s], timeout: 10) }
        else { return "empty action" }
        let out = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(a.summary): exit \(r.status)\(out.isEmpty ? "" : " — \(out.prefix(200))")"
    }
}

/// POSTs every switch event as JSON (e.g. to a Home Assistant webhook), so automations can follow along.
public final class WebhookSink: EventSink {
    public let url: URL
    public init?(_ s: String?) { guard let s = s, let u = URL(string: s), u.scheme?.hasPrefix("http") == true else { return nil }; url = u }
    public func emit(_ e: SwitchEvent) {
        var req = URLRequest(url: url, timeoutInterval: 3)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(e)
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { _, _, _ in done.signal() }.resume()
        _ = done.wait(timeout: .now() + 3)
    }
}

/// Read-only troubleshooting snapshot (the low-resolution dock screen): screens, BetterDisplay's view,
/// the monitor's reads, system_profiler, EDID info from the I/O registry, Thunderbolt, the last log lines.
public final class MacDiagnostics: Diagnostics {
    let displays: MacDisplays
    let betterDisplay: BetterDisplayTransport?
    let edid: Profile.EDID?
    let dir: String

    public init(displays: MacDisplays, betterDisplay: BetterDisplayTransport?, edid: Profile.EDID?, dir: String = Paths.diagDir) {
        self.displays = displays; self.betterDisplay = betterDisplay; self.edid = edid; self.dir = dir
    }

    public func snapshot(label: String, connection: MonitorConnection?, monitorReads: [String], logTail: [String]) -> String? {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd_HHmmss"
        let path = "\(dir)/\(f.string(from: Date()))-\(label).txt"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var s = "# g95nc snapshot (\(label)) \(Date())\n"
        s += "\n## Screens\n" + displays.list().joined(separator: "\n") + "\n"
        s += displays.screens(edid: edid).lines.joined(separator: "\n") + "\n"
        if let b = betterDisplay { s += "\n## BetterDisplay\n" + b.report() + "\n" }
        else {
            // The native transport's view: registry connections, CoreGraphics screens, and how they paired.
            let reg = DisplayMatcher.registryDisplays(), scr = DisplayMatcher.screens()
            s += "\n## Native matching\n"
            s += reg.map { "registry \($0.dispext): vendor \($0.vendor) product \($0.product)" }.joined(separator: "\n") + "\n"
            s += scr.map { "screen \($0.displayID) \(($0.uuid ?? "?").prefix(8)): vendor \($0.vendor) model \($0.model)" }.joined(separator: "\n") + "\n"
            s += DisplayMatcher.match(reg, scr).sorted { $0.key < $1.key }
                .map { "\($0.key) -> screen \($0.value.displayID)" }.joined(separator: "\n") + "\n"
        }
        s += "\n## Monitor (read-only, connection \(connection?.id ?? "none"))\n" + monitorReads.joined(separator: "\n") + "\n"
        s += "\n## system_profiler displays\n" + Shell.run("/usr/sbin/system_profiler", ["SPDisplaysDataType"], timeout: 30).out
        let io = Shell.run("/usr/sbin/ioreg", ["-lw0", "-r", "-c", "AppleCLCD2"], timeout: 15).out
            .split(separator: "\n").filter { $0.contains("\"EDID UUID\"") || $0.contains("\"ProductName\"") || $0.contains("\"DisplayAttributes\"") }
            .map { String($0.prefix(400)) }
        s += "\n## EDID as macOS saw it (AppleCLCD2)\n" + io.joined(separator: "\n") + "\n"
        s += "\n## Thunderbolt\n" + Shell.run("/usr/sbin/system_profiler", ["SPThunderboltDataType"], timeout: 30).out
        s += "\n## Last log lines\n" + logTail.joined(separator: "\n") + "\n"
        // People attach these to bug reports.
        s = Redact.text(s, computer: Host.current().localizedName)
        do { try s.write(toFile: path, atomically: true, encoding: .utf8) } catch { return nil }
        return path
    }
}
