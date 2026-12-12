import Foundation

// MARK: - Safety

/// Wraps a transport and refuses writes the profile forbids (F1/E7/E1 glitch the G95NC), and writes that
/// need confirmation (E2=0x10, PIP) unless confirmed. Every write the app makes goes through this.
public final class SafeTransport: DDCTransport {
    public let inner: DDCTransport
    public let safety: Profile.Safety
    /// Writes allowed once although listed in confirmWrite (e.g. `g9 set 0xE2 0x10 --confirm`).
    public var confirmed: Set<String> = []

    public init(_ inner: DDCTransport, safety: Profile.Safety) { self.inner = inner; self.safety = safety }

    public var name: String { inner.name }
    public func prepare(log: (String) -> Void) throws { try inner.prepare(log: log) }
    public func connections() -> [MonitorConnection] { inner.connections() }
    public func read(vcp: Int, on c: MonitorConnection) -> Int? { inner.read(vcp: vcp, on: c) }
    public func reinitialize(_ c: MonitorConnection) -> Bool { inner.reinitialize(c) }

    /// nil if allowed, else why not.
    public func refusal(vcp: Int, value: Int) -> String? {
        if safety.neverWrite.contains(where: { $0.value == vcp }) {
            return "refusing to write \(hex2(vcp)): the profile marks it never-write (it glitches this monitor)"
        }
        if let c = safety.confirmWrite.first(where: { $0.vcp.value == vcp && $0.value.value == value }),
           !confirmed.contains("\(vcp)=\(value)") {
            return "refusing \(hex2(vcp))=\(hex2(value)) without confirmation: \(c.why)"
        }
        return nil
    }

    public func write(vcp: Int, value: Int, on c: MonitorConnection) -> (ok: Bool, reply: String) {
        if let why = refusal(vcp: vcp, value: value) { return (false, why) }
        return inner.write(vcp: vcp, value: value, on: c)
    }
}

// MARK: - One switch at a time

/// A directory with the owner's pid, the same lock mac/g95nc.sh takes, so the script and the app never
/// switch at once. A lock whose owner is gone is taken over.
public final class SwitchLock {
    public let path: String
    public let pid: Int32
    public init(path: String, pid: Int32 = getpid()) { self.path = path; self.pid = pid }

    public enum Result: Equatable { case taken, busy(owner: Int32) }

    public func take(clock: Clock) -> Result {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        for _ in 1...3 {
            if (try? fm.createDirectory(atPath: path, withIntermediateDirectories: false)) != nil {
                try? "\(pid)\n".write(toFile: path + "/pid", atomically: true, encoding: .utf8)
                return .taken
            }
            let ownerText = (try? String(contentsOfFile: path + "/pid", encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let owner = Int32(ownerText) else { clock.sleep(0.2); continue }   // just created
            if owner == pid { return .taken }
            if kill(owner, 0) == 0 || errno == EPERM { return .busy(owner: owner) }
            try? fm.removeItem(atPath: path)                                       // left by a killed switch
        }
        try? fm.removeItem(atPath: path)
        try? fm.createDirectory(atPath: path, withIntermediateDirectories: false)
        try? "\(pid)\n".write(toFile: path + "/pid", atomically: true, encoding: .utf8)
        return .taken
    }

    public func release() {
        let owner = (try? String(contentsOfFile: path + "/pid", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if owner == "\(pid)" { try? FileManager.default.removeItem(atPath: path) }
    }
}

// MARK: - Park record

/// ~/Library/Application Support/G95NC/parked, same format as g95nc.sh: line 1 "<method> <mode>", then one
/// UUID per line. While parked, DDC can't reach the monitor, so this is what answers "which mode".
public struct ParkRecord: Equatable {
    public var method: ParkMethod
    public var mode: String
    public var uuids: [String]

    public init(method: ParkMethod, mode: String, uuids: [String]) { self.method = method; self.mode = mode; self.uuids = uuids }

    public static func load(_ path: String) -> ParkRecord? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ").map(String.init)
        guard parts.count >= 2, let m = ParkMethod(rawValue: parts[0]) else { return nil }
        return ParkRecord(method: m, mode: parts[1], uuids: Array(lines.dropFirst()))
    }

    public func save(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        let text = (["\(method.rawValue) \(mode)"] + uuids).joined(separator: "\n") + "\n"
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }
}

// MARK: - Polling waits (fallback when display-change callbacks aren't available)

public enum DisplayWaits {
    public static func quiet(_ quiet: Double, max: Double, clock: Clock, snapshot: () -> String,
                             changed: () -> Date? = { nil }, step: Double = 0.1) -> Bool {
        let start = clock.now()
        var snap = snapshot()
        var last = start
        while clock.now().timeIntervalSince(last) < quiet && clock.now().timeIntervalSince(start) < max {
            clock.sleep(step)
            let s = snapshot()
            if s != snap { snap = s; last = clock.now() }
            if let c = changed(), c > last { last = c }
        }
        return clock.now().timeIntervalSince(last) >= quiet
    }

    public static func change(from before: String, dropWithin: Double, quiet: Double, backWithin: Double,
                              clock: Clock, snapshot: () -> String, step: Double = 0.1,
                              probe: ((Double) -> Bool)? = nil) -> String? {
        let count = before.split(separator: " ").count
        let start = clock.now()
        var snap = snapshot()
        var changed = snap != before
        var dropAt: Double?
        var last = start
        func elapsed() -> Double { clock.now().timeIntervalSince(start) }
        while elapsed() < (changed ? backWithin : dropWithin) {
            let n = snap.split(separator: " ").count
            if changed && n >= count && clock.now().timeIntervalSince(last) >= quiet { break }
            if !changed, let p = probe, p(elapsed()) {
                return String(format: "monitor answered after %.1fs, no display change", elapsed())
            }
            clock.sleep(step)
            let s = snapshot()
            if s != snap { snap = s; last = clock.now(); if s != before { if !changed { dropAt = elapsed() }; changed = true } }
        }
        let took = String(format: "%.1f", elapsed())
        let drop = dropAt.map { String(format: " (change began at +%.1fs)", $0) } ?? ""
        return changed ? "monitor re-added after \(took)s\(drop): \(snap)" : "no display change in \(took)s"
    }
}
