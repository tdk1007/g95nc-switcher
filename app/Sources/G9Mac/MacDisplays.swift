import ColorSync
import CoreGraphics
import Foundation
import G9Core
import IOKit.pwr_mgt

/// Display helpers shared by screens, windows and mirroring (ported from g95nc-displays.swift).
enum CG {
    static func online() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var n: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &n) == .success else { return [] }
        return Array(ids.prefix(Int(n)))
    }

    static func uuid(_ id: CGDirectDisplayID) -> String? {
        guard let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, u) as String
    }

    static func id(uuid want: String) -> CGDirectDisplayID? { online().first { uuid($0) == want } }
    static func builtin() -> CGDirectDisplayID? { online().first { CGDisplayIsBuiltin($0) != 0 } }
    static func isMirror(_ id: CGDirectDisplayID) -> Bool { CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay }
    static func externalIDs() -> [CGDirectDisplayID] { online().filter { CGDisplayIsBuiltin($0) == 0 } }

    static func describe(_ id: CGDirectDisplayID) -> String {
        let b = CGDisplayBounds(id)
        var parts = ["\(id)", uuid(id) ?? "?", "\(Int(b.width))x\(Int(b.height)) at \(Int(b.minX)),\(Int(b.minY))"]
        if CGDisplayIsBuiltin(id) != 0 { parts.append("built-in") }
        if CGDisplayIsMain(id) != 0 { parts.append("main") }
        if CGDisplayIsActive(id) == 0 { parts.append("inactive") }
        let m = CGDisplayMirrorsDisplay(id)
        if m != kCGNullDirectDisplay { parts.append("mirrors \(m)") }
        return parts.joined(separator: "  ")
    }

    /// The external displays as sorted "uuid8:WxH" words.
    static func externalSnapshot() -> String {
        externalIDs().map { id in
            let b = CGDisplayBounds(id)
            return "\(String((uuid(id) ?? "?").prefix(8))):\(Int(b.width))x\(Int(b.height))"
        }.sorted().joined(separator: " ")
    }

    static func fullSnapshot() -> String {
        online().map { id in
            "\(id):\(uuid(id) ?? "?"):\(CGDisplayBounds(id)):\(CGDisplayIsActive(id)):\(CGDisplayMirrorsDisplay(id))"
        }.joined(separator: "|")
    }

    /// One configuration transaction, permanent so sleep/wake and replugging keep it.
    @discardableResult
    static func configure(_ body: (CGDisplayConfigRef) -> Void) -> Bool {
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let c = cfg else { return false }
        body(c)
        return CGCompleteDisplayConfiguration(c, .permanently) == .success
    }
}

/// Display changes, event-driven. In an app with a run loop, CoreGraphics calls back on every change; the
/// command-line helper never got these callbacks, which is why it polled. Waits here wake on a callback and
/// also poll a snapshot every 100 ms, so they work either way; `callbacks` shows whether events arrive.
public final class DisplayWatcher {
    public static let shared = DisplayWatcher()
    private let cond = NSCondition()
    private var registered = false
    public private(set) var lastChange = Date.distantPast
    public private(set) var callbacks = 0
    private var observers: [(Date) -> Void] = []

    public func start() {
        cond.lock(); defer { cond.unlock() }
        if registered { return }
        registered = true
        CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
            if !flags.contains(.beginConfigurationFlag) { DisplayWatcher.shared.changed() }
        }, nil)
    }

    /// Called on every completed change (main thread in the app).
    public func onChange(_ f: @escaping (Date) -> Void) { cond.lock(); observers.append(f); cond.unlock() }

    func changed() {
        cond.lock()
        lastChange = Date(); callbacks += 1
        let obs = observers
        cond.broadcast()
        cond.unlock()
        obs.forEach { $0(Date()) }
    }

    /// Set by the menu bar app: the main run loop is running, so CoreGraphics keeps its display list
    /// current there. A CLI's main thread runs the switch itself and pumps the run loop in `pause`.
    public static var appRunLoop = false

    /// Sleep up to `seconds`, waking early on a display change. On the main thread (the CLI) this runs the
    /// run loop, like the script's helper, so CoreGraphics hears about display changes.
    func pause(_ seconds: Double) {
        if Thread.isMainThread {
            RunLoop.current.run(until: Date().addingTimeInterval(seconds))
            return
        }
        cond.lock()
        _ = cond.wait(until: Date().addingTimeInterval(seconds))
        cond.unlock()
    }

    /// Read display state where CoreGraphics keeps it current: on the main thread in the app (the switch runs
    /// on a background queue, and the main thread is never blocked on it), directly otherwise.
    static func onMain<T>(_ f: () -> T) -> T {
        if !Thread.isMainThread && appRunLoop { return DispatchQueue.main.sync(execute: f) }
        return f()
    }
}

public final class MacDisplays: Displays {
    let watcher = DisplayWatcher.shared
    public init() { watcher.start() }

    public func externals() -> [String] { CG.externalIDs().compactMap(CG.uuid) }
    public func snapshot() -> String { DisplayWatcher.onMain { CG.externalSnapshot() } }
    public func hasBuiltin() -> Bool { CG.builtin() != nil }
    public func asleep() -> Bool { CG.builtin().map { CGDisplayIsActive($0) == 0 } ?? false }

    /// Declare user activity every 2 s: the lock screen turns the screens off again after ~25 s whatever a
    /// power assertion says, so a switch started remotely keeps them on this way.
    public func keepAwake() -> () -> Void {
        let stop = Atomic(false)
        Thread.detachNewThread {
            var id: IOPMAssertionID = 0
            while !stop.value {
                IOPMAssertionDeclareUserActivity("G95NC switch" as CFString, kIOPMUserActiveLocal, &id)
                Thread.sleep(forTimeInterval: 2)
            }
        }
        return { stop.value = true }
    }

    public func waitQuiet(_ quiet: Double, max: Double) -> Bool {
        let start = Date()
        var snap = DisplayWatcher.onMain { CG.fullSnapshot() }
        var last = start
        while Date().timeIntervalSince(last) < quiet && Date().timeIntervalSince(start) < max {
            watcher.pause(0.1)
            let s = DisplayWatcher.onMain { CG.fullSnapshot() }
            if s != snap { snap = s; last = Date() }
            if watcher.lastChange > last { last = watcher.lastChange }
        }
        return Date().timeIntervalSince(last) >= quiet
    }

    public func waitForChange(from before: String, dropWithin: Double, quiet: Double, backWithin: Double,
                              probe: ((Double) -> Bool)?) -> String? {
        let count = before.split(separator: " ").count
        let start = Date()
        let callbacksBefore = watcher.callbacks
        var snap = DisplayWatcher.onMain { CG.externalSnapshot() }
        var changed = snap != before
        var dropAt: Double?
        var last = start
        while Date().timeIntervalSince(start) < (changed ? backWithin : dropWithin) {
            if changed && snap.split(separator: " ").count >= count && Date().timeIntervalSince(last) >= quiet { break }
            // Finish early only while macOS hasn't started changing anything (no snapshot change, no CG event).
            if !changed, watcher.callbacks == callbacksBefore, let p = probe, p(Date().timeIntervalSince(start)) {
                return String(format: "monitor answered after %.1fs, no display change (0 display events)",
                              Date().timeIntervalSince(start))
            }
            watcher.pause(0.1)
            let s = DisplayWatcher.onMain { CG.externalSnapshot() }
            if s != snap {
                snap = s; last = Date()
                if s != before { if !changed { dropAt = Date().timeIntervalSince(start) }; changed = true }
            }
            if watcher.lastChange > last && changed { last = watcher.lastChange }
        }
        let took = String(format: "%.1f", Date().timeIntervalSince(start))
        let events = watcher.callbacks - callbacksBefore
        // Report the event count either way: "no change" with events > 0 means the snapshot missed them.
        let drop = dropAt.map { String(format: ", change began at +%.1fs", $0) } ?? ""
        return changed ? "monitor re-added after \(took)s (\(events) display events\(drop)): \(snap)"
                       : "no display change in \(took)s (\(events) display events)"
    }

    public func screens(edid: Profile.EDID?) -> (lines: [String], low: Bool) {
        var low = false
        var lines: [String] = []
        for id in CG.externalIDs() {
            let b = CGDisplayBounds(id)
            let v = Int(CGDisplayVendorNumber(id)), m = CGDisplayModelNumber(id)
            // Another brand's screen is simply another monitor. "Bad" is this maker's screen at a low
            // resolution, or a screen with no identity of its own (how a dock without the EDID shows up).
            let nameless = v == 0 || (v == 20270 && m == 12288)
            let ours = edid?.vendor.map { v == $0 } ?? false
            let bad = nameless || (ours && (edid?.minWidth.map { Int(b.width) < $0 } ?? false))
            if bad { low = true }
            lines.append("\(String((CG.uuid(id) ?? "?").prefix(8))) \(Int(b.width))x\(Int(b.height)) " +
                         "px=\(CGDisplayPixelsWide(id))x\(CGDisplayPixelsHigh(id)) vendor=\(v) model=\(m) \(bad ? "LOW" : ours ? "OK" : "other")")
        }
        return (lines, low)
    }

    /// Exactly these displays mirror the built-in screen ([] = turn off every mirror of the built-in screen).
    public func mirror(_ displayIDs: [UInt32]) -> Bool {
        guard let main = CG.builtin() else { return false }
        let want = Set(displayIDs.filter { CG.online().contains($0) && $0 != main })
        let current = Set(CG.online().filter { CGDisplayMirrorsDisplay($0) == main })
        if want == current { return true }
        return CG.configure { c in
            for id in current.subtracting(want) { CGConfigureDisplayMirrorOfDisplay(c, id, kCGNullDirectDisplay) }
            for id in want.subtracting(current) { CGConfigureDisplayMirrorOfDisplay(c, id, main) }
        }
    }

    public func list() -> [String] { CG.online().map(CG.describe) }
}

final class Atomic<T> {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}
