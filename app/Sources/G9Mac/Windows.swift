import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import G9Core

/// Saves the screen arrangement and the windows on the monitor, and puts them back (ported from
/// mac/displays/g95nc-displays.swift: save, windows-save, restore). Same state file and format, so windows
/// the script saved can be restored by the app and the other way round.
///
/// Why: the monitor's inputs get a new display identity whenever its layout changes, so macOS doesn't
/// recognize the returning screen and leaves windows on the laptop. Moving other apps' windows needs
/// Accessibility permission for this app.
public final class MacWindowKeeper: WindowKeeper {
    struct Saved: Codable { var x: Double, y: Double, w: Double, h: Double }
    struct Win: Codable {
        var bundle: String, pid: Int32, title: String, index: Int
        var x: Double, y: Double, w: Double, h: Double
    }
    struct State: Codable {
        var arrangement: [String: Saved] = [:]
        var parked: [String] = []
        var windows: [Win]? = nil
        /// The last list a restore used, kept for "Put Mac windows back in place".
        var lastWindows: [Win]? = nil
    }

    let statePath: String
    public init(stateDir: String = Paths.stateDir) {
        statePath = ProcessInfo.processInfo.environment["G95NC_DISPLAYS_STATE"] ?? stateDir + "/displays.json"
    }

    func load() -> State {
        guard let d = FileManager.default.contents(atPath: statePath), let s = try? JSONDecoder().decode(State.self, from: d) else { return State() }
        return s
    }

    func save(_ s: State) {
        let url = URL(fileURLWithPath: statePath)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let d = try? e.encode(s), (try? d.write(to: url, options: .atomic)) != nil else { return }
        // Window titles are in here.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: statePath)
    }

    public static var trusted: Bool { AXIsProcessTrusted() }

    public func requestTrust() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    public func saveArrangement() -> String {
        var s = load()
        if !s.parked.isEmpty { return "parked; keeping the arrangement saved earlier" }
        var arr: [String: Saved] = [:]
        for id in CG.online() where CGDisplayIsActive(id) != 0 && !CG.isMirror(id) {
            guard let u = CG.uuid(id) else { continue }
            let b = CGDisplayBounds(id)
            arr[u] = Saved(x: b.minX, y: b.minY, w: b.width, h: b.height)
        }
        s.arrangement = arr
        save(s)
        return "saved \(arr.count) displays"
    }

    public func saveWindows() -> (ok: Bool, message: String) {
        guard AXIsProcessTrusted() else { return (false, "no Accessibility permission; windows not saved") }
        var list: [Win] = []
        for app in Self.regularApps() {
            for (i, w) in Self.appWindows(app.processIdentifier).enumerated() {
                guard let r = Self.frame(w), Self.onExternal(r) else { continue }
                list.append(Win(bundle: app.bundleIdentifier ?? "", pid: app.processIdentifier,
                                title: Self.get(w, kAXTitleAttribute) ?? "", index: i,
                                x: r.minX, y: r.minY, w: r.width, h: r.height))
            }
        }
        var s = load(); s.windows = list; save(s)
        return (true, "saved \(list.count) windows on external screens")
    }

    /// Before a restore asked for from the menu: reuse the last positions if the switch already used them.
    public func prepareManualRestore() {
        var s = load()
        if s.windows == nil, let last = s.lastWindows { s.windows = last; save(s) }
    }

    /// Move every window that isn't on the built-in screen onto it, cascaded and shrunk to fit. For when the
    /// monitor shows the other computer and Mac windows sit on screens you can't see.
    public func gatherToBuiltin() -> (ok: Bool, message: String) {
        guard AXIsProcessTrusted() else { return (false, "no Accessibility permission; windows not moved") }
        guard let b = CG.builtin() else { return (false, "no built-in screen (lid closed?)") }
        let screen = CGDisplayBounds(b)
        let top: CGFloat = 40, margin: CGFloat = 20, step: CGFloat = 28
        var moved = 0
        for app in Self.regularApps() {
            for w in Self.appWindows(app.processIdentifier) {
                guard let r = Self.frame(w), !screen.contains(CGPoint(x: r.midX, y: r.midY)) else { continue }
                let width = min(r.width, screen.width - 2 * margin)
                let height = min(r.height, screen.height - top - margin)
                let off = CGFloat(moved % 8) * step
                let x = screen.minX + margin + off
                let y = screen.minY + top + off
                if Self.setFrame(w, CGRect(x: min(x, screen.maxX - width), y: min(y, screen.maxY - height),
                                           width: width, height: height)) { moved += 1 }
            }
        }
        return (true, moved == 0 ? "all Mac windows were already on the laptop screen"
                                 : "moved \(moved) window(s) to the laptop screen")
    }

    public func startRestore(log: @escaping (String) -> Void) -> RestoreSession {
        let r = Restore(keeper: self, log: log)
        r.begin()
        return r
    }

    // MARK: Accessibility helpers

    static func get<T>(_ el: AXUIElement, _ attr: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? T
    }

    static func frame(_ w: AXUIElement) -> CGRect? {
        guard let pv: AXValue = get(w, kAXPositionAttribute), let sv: AXValue = get(w, kAXSizeAttribute) else { return nil }
        var p = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(pv, .cgPoint, &p); AXValueGetValue(sv, .cgSize, &sz)
        return CGRect(origin: p, size: sz)
    }

    /// Position, size, position: a window moving to a bigger screen may only accept its size once it's there.
    static func setFrame(_ w: AXUIElement, _ r: CGRect) -> Bool {
        var p = r.origin, sz = r.size
        guard let pv = AXValueCreate(.cgPoint, &p), let sv = AXValueCreate(.cgSize, &sz) else { return false }
        let a = AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
        _ = AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
        let b = AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
        return a == .success || b == .success
    }

    static func appWindows(_ pid: pid_t) -> [AXUIElement] {
        let ws: [AXUIElement] = get(AXUIElementCreateApplication(pid), kAXWindowsAttribute) ?? []
        return ws.filter { w in
            let sub: String? = get(w, kAXSubroleAttribute)
            let mini: Bool = get(w, kAXMinimizedAttribute) ?? false
            return sub == (kAXStandardWindowSubrole as String) && !mini
        }
    }

    static func regularApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier > 0 }
    }

    static func onExternal(_ r: CGRect) -> Bool {
        let c = CGPoint(x: r.midX, y: r.midY)
        for id in CG.online() where CGDisplayIsActive(id) != 0 && !CG.isMirror(id) {
            if CGDisplayBounds(id).contains(c) { return CGDisplayIsBuiltin(id) == 0 }
        }
        return false
    }

    /// Same app (pid, else bundle id), then same unused title, then the same index in the app's window list.
    static func match(_ list: [Win]) -> ([(AXUIElement, CGRect)], Int) {
        var found: [(AXUIElement, CGRect)] = []
        var missing = 0
        var used: [pid_t: Set<Int>] = [:]
        let apps = regularApps()
        for s in list {
            guard let app = apps.first(where: { $0.processIdentifier == s.pid })
                ?? apps.first(where: { !s.bundle.isEmpty && $0.bundleIdentifier == s.bundle }) else { missing += 1; continue }
            let pid = app.processIdentifier
            let ws = appWindows(pid)
            var taken = used[pid] ?? []
            var pick = ws.indices.first { !taken.contains($0) && !s.title.isEmpty && (get(ws[$0], kAXTitleAttribute) ?? "") == s.title }
            if pick == nil, s.index < ws.count, !taken.contains(s.index) { pick = s.index }
            guard let i = pick else { missing += 1; continue }
            taken.insert(i); used[pid] = taken
            found.append((ws[i], CGRect(x: s.x, y: s.y, width: s.w, height: s.h)))
        }
        return (found, missing)
    }

    /// Why the saved arrangement can't be applied yet ("" = ready), plus the displays to position. Falls back
    /// to size: one saved screen and one spare external screen of the same size left over are the same input.
    static func ready(_ arr: [String: Saved]) -> (String, [(CGDirectDisplayID, Saved)]) {
        var ready: [(CGDirectDisplayID, Saved)] = []
        var missing: [(String, Saved)] = []
        for (u, s) in arr {
            guard let id = CG.id(uuid: u) else { missing.append((u, s)); continue }
            if CGDisplayIsActive(id) == 0 || CG.isMirror(id) { return ("\(id) inactive or mirrored", []) }
            let b = CGDisplayBounds(id)
            if b.width != s.w || b.height != s.h { return ("\(id) is \(Int(b.width))x\(Int(b.height)), saved \(Int(s.w))x\(Int(s.h))", []) }
            ready.append((id, s))
        }
        if !missing.isEmpty {
            let taken = Set(ready.map { $0.0 })
            let spare = CG.externalIDs().filter { !taken.contains($0) && CGDisplayIsActive($0) != 0 && !CG.isMirror($0) }
            guard missing.count == 1, spare.count == 1 else { return ("\(missing[0].0) not online", []) }
            let (u, s) = missing[0]; let b = CGDisplayBounds(spare[0])
            guard b.width == s.w && b.height == s.h else { return ("\(u) not online (\(spare[0]) is \(Int(b.width))x\(Int(b.height)))", []) }
            ready.append((spare[0], s))
        }
        return ("", ready)
    }

    /// The background "screens and windows back" pass (g95nc-displays restore):
    ///   1. once every saved screen is back at its saved size and things are still for 0.5 s, restore the
    ///      arrangement; 2. move the saved windows back; 3. keep watching: after any display change arrange and
    ///      place again, and put back a window that moved by itself (max 5 times each). Stops 3 s after the
    ///      switch is done once things are quiet, at most 15 s after; gives up waiting for screens 2 s after done.
    final class Restore: RestoreSession {
        let keeper: MacWindowKeeper
        let log: (String) -> Void
        let done = Atomic<Date?>(nil)
        let finished = DispatchSemaphore(value: 0)
        let began = Date()
        var lastChange = Date()
        var snap = CG.fullSnapshot()

        init(keeper: MacWindowKeeper, log: @escaping (String) -> Void) { self.keeper = keeper; self.log = log }

        func switchDone() { if done.value == nil { done.value = Date() } }
        func wait() { finished.wait(); finished.signal() }
        func begin() { Thread.detachNewThread { [self] in run(); finished.signal() } }

        func t() -> String { String(format: "+%.1fs", Date().timeIntervalSince(began)) }
        func quietFor() -> Double { Date().timeIntervalSince(lastChange) }

        func tick() {
            DisplayWatcher.shared.pause(0.25)
            let s = CG.fullSnapshot()
            if s != snap { snap = s; lastChange = Date() }
            if DisplayWatcher.shared.lastChange > lastChange { lastChange = DisplayWatcher.shared.lastChange }
        }

        func run() {
            var state = keeper.load()
            let cap = began.addingTimeInterval(90)
            func readyWhy() -> String { state.arrangement.isEmpty ? "nothing saved" : MacWindowKeeper.ready(state.arrangement).0 }
            func arrange() -> Bool {
                let (_, disp) = MacWindowKeeper.ready(state.arrangement)
                let off = disp.filter { (id, s) in let b = CGDisplayBounds(id); return b.minX != s.x || b.minY != s.y }
                if off.isEmpty { return false }
                let ok = CG.configure { c in for (id, s) in disp { CGConfigureDisplayOrigin(c, id, Int32(s.x), Int32(s.y)) } }
                log("\(t()) restored \(disp.count) display positions\(ok ? "" : " (failed)")")
                lastChange = Date()
                return ok
            }
            func settle() { while quietFor() < 0.5 && Date() < cap { tick() } }

            // 1. Screens.
            while Date() < cap {
                if readyWhy().isEmpty && quietFor() >= 0.5 { if arrange() { settle() }; log("\(t()) screens ready"); break }
                if let d = done.value, quietFor() >= 3, Date().timeIntervalSince(d) >= 2 || Date().timeIntervalSince(began) >= 5 {
                    log("\(t()) not arranging: \(readyWhy())"); break
                }
                tick()
            }

            // 2. Windows.
            let list = state.windows ?? []
            let trusted = AXIsProcessTrusted()
            if list.isEmpty { log("no saved windows") } else if !trusted { log("no Accessibility permission; windows not restored") }
            var targets: [(AXUIElement, CGRect)] = []
            var lastSeen: [CGRect?] = []
            var fixes: [Int] = []
            var putBack = 0
            func placeAll() -> Int {
                var moved = 0
                for i in targets.indices {
                    let (w, want) = targets[i]
                    if MacWindowKeeper.frame(w) != want && MacWindowKeeper.setFrame(w, want) { moved += 1 }
                    lastSeen[i] = MacWindowKeeper.frame(w)
                }
                return moved
            }
            if !list.isEmpty && trusted {
                let (found, missing) = MacWindowKeeper.match(list)
                targets = found
                lastSeen = Array(repeating: nil, count: found.count)
                fixes = Array(repeating: 0, count: found.count)
                let moved = placeAll()
                log("\(t()) windows back: moved \(moved), already in place \(found.count - moved)\(missing > 0 ? ", \(missing) not found" : "")")
            }

            // 3. Watch.
            func externals() -> Int { CG.externalIDs().count }
            let placedWith = externals()
            var passAt = Date()
            var lastFix = Date()
            while Date() < cap {
                if let d = done.value, Date().timeIntervalSince(d) >= 3, quietFor() >= 3, Date().timeIntervalSince(lastFix) >= 3 { break }
                if let d = done.value, Date().timeIntervalSince(d) >= 15 { break }
                tick()
                let allBack = externals() >= placedWith
                if lastChange > passAt && quietFor() >= 0.5 && allBack {
                    if readyWhy().isEmpty && arrange() { settle() }
                    passAt = Date()
                    let moved = placeAll()
                    if moved > 0 { putBack += moved; lastFix = Date(); log("\(t()) displays changed; moved \(moved) window(s) back") }
                    continue
                }
                for i in targets.indices {
                    let (w, want) = targets[i]
                    let now = MacWindowKeeper.frame(w)
                    guard allBack, let n = now, n != lastSeen[i], n != want, fixes[i] < 5 else { lastSeen[i] = now; continue }
                    _ = MacWindowKeeper.setFrame(w, want)
                    lastSeen[i] = MacWindowKeeper.frame(w)
                    fixes[i] += 1; putBack += 1; lastFix = Date()
                    log("\(t()) put back a window macOS moved")
                }
            }
            if putBack > 0 { log("\(t()) put back \(putBack) window move(s) in all") }
            if !list.isEmpty && trusted {
                state = keeper.load(); state.lastWindows = state.windows ?? state.lastWindows; state.windows = nil
                keeper.save(state)
            }
            log("\(t()) done")
        }
    }
}
