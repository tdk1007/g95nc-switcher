// g95nc-displays: park the monitor's Mac inputs while the monitor shows something else.
//
// "Parking" a display = making it mirror the built-in screen (public CoreGraphics mirroring, no
// BetterDisplay Pro needed). macOS then treats the laptop screen as the only desktop: windows move onto
// it and the cursor can't wander onto a screen nobody can see. Unparking turns mirroring off again, and
// `arrange` puts the displays back where they were saved, so windows go back to the monitor.
//
//   g95nc-displays list                 every online display (id, uuid, size, origin, mirror state)
//   g95nc-displays save                 remember the current arrangement (skipped while anything is parked)
//   g95nc-displays park [id ...]        make the parked set exactly these displays (none = unpark all)
//   g95nc-displays parked               print the parked display ids; exit 1 if none
//   g95nc-displays arrange [seconds]    wait for the saved displays, then restore their positions
//   g95nc-displays windows-save         remember the windows that sit on external screens
//   g95nc-displays windows-restore [--keep]  move those windows back (the list is cleared unless --keep)
//   g95nc-displays restore [--marker FILE]   arrange + windows-restore the moment the saved screens are
//                                       back, then put back windows macOS moves until FILE is removed
//   g95nc-displays quiet [secs] [max]   wait until the displays haven't changed for secs (max: give up)
//   g95nc-displays snapshot             the external displays, for wait-change
//   g95nc-displays wait-change <snapshot> [timeout] [quiet] [after-drop]  wait for macOS to drop and re-add the monitor
//   g95nc-displays externals            UUIDs of the online external displays, one per line
//   g95nc-displays screens              external displays with size and EDID vendor; exit 4 if one is LOW
//   g95nc-displays trusted [--prompt]   exit 0 if this process may move windows (Accessibility)
//
// Why windows-save: the monitor's inputs get a new display identity whenever its layout changes (split vs
// full screen), so macOS can't tell that the screen coming back in Work is the one the windows left, and
// leaves them on the laptop. Moving other apps' windows needs Accessibility permission for the app that
// runs this (SwiftBar, G9 Toggle, Terminal).
//
// State: ~/Library/Application Support/G95NC/displays.json (G95NC_DISPLAYS_STATE overrides).
// Build: swiftc -O -o ../bin/g95nc-displays g95nc-displays.swift (g95nc.sh does this on demand).

import AppKit
import ApplicationServices
import ColorSync
import CoreGraphics
import Foundation

struct Saved: Codable {
    var x: Double, y: Double, w: Double, h: Double
}

struct State: Codable {
    var arrangement: [String: Saved] = [:]   // uuid -> position and size when last saved
    var parked: [String] = []                // uuids we made mirror the built-in screen
    var windows: [Win]? = nil                // windows on external screens, saved by windows-save
}

struct Win: Codable {
    var bundle: String, pid: Int32, title: String, index: Int
    var x: Double, y: Double, w: Double, h: Double
}

let statePath: String = {
    if let p = ProcessInfo.processInfo.environment["G95NC_DISPLAYS_STATE"], !p.isEmpty { return p }
    return NSHomeDirectory() + "/Library/Application Support/G95NC/displays.json"
}()

func loadState() -> State {
    guard let data = FileManager.default.contents(atPath: statePath),
          let s = try? JSONDecoder().decode(State.self, from: data) else { return State() }
    return s
}

func saveState(_ s: State) {
    let url = URL(fileURLWithPath: statePath)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(s) { try? data.write(to: url, options: .atomic) }
}

func err(_ msg: String) { FileHandle.standardError.write((msg + "\n").data(using: .utf8)!) }

func online() -> [CGDirectDisplayID] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 32)
    var n: UInt32 = 0
    guard CGGetOnlineDisplayList(32, &ids, &n) == .success else { return [] }
    return Array(ids.prefix(Int(n)))
}

func uuid(_ id: CGDirectDisplayID) -> String? {
    guard let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
    return CFUUIDCreateString(nil, u) as String
}

func idFor(uuid want: String) -> CGDirectDisplayID? {
    online().first { uuid($0) == want }
}

func builtin() -> CGDirectDisplayID? {
    online().first { CGDisplayIsBuiltin($0) != 0 }
}

func isMirror(_ id: CGDirectDisplayID) -> Bool { CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay }

func describe(_ id: CGDirectDisplayID) -> String {
    let b = CGDisplayBounds(id)
    var parts = ["\(id)", uuid(id) ?? "?", "\(Int(b.width))x\(Int(b.height)) at \(Int(b.minX)),\(Int(b.minY))"]
    if CGDisplayIsBuiltin(id) != 0 { parts.append("built-in") }
    if CGDisplayIsMain(id) != 0 { parts.append("main") }
    if CGDisplayIsActive(id) == 0 { parts.append("inactive") }
    let m = CGDisplayMirrorsDisplay(id)
    if m != kCGNullDirectDisplay { parts.append("mirrors \(m)") }
    return parts.joined(separator: "  ")
}

// Apply one configuration transaction. Permanent, so sleep/wake and replugging keep the parked state.
func configure(_ body: (CGDisplayConfigRef) -> Void) -> Bool {
    var cfg: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&cfg) == .success, let c = cfg else { return false }
    body(c)
    let r = CGCompleteDisplayConfiguration(c, .permanently)
    if r != .success { err("display configuration failed (\(r.rawValue))") }
    return r == .success
}

// --- Windows (Accessibility) ---

func axGet<T>(_ el: AXUIElement, _ attr: String) -> T? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
    return v as? T
}

func axFrame(_ w: AXUIElement) -> CGRect? {
    guard let pv: AXValue = axGet(w, kAXPositionAttribute), let sv: AXValue = axGet(w, kAXSizeAttribute) else { return nil }
    var p = CGPoint.zero, sz = CGSize.zero
    AXValueGetValue(pv, .cgPoint, &p); AXValueGetValue(sv, .cgSize, &sz)
    return CGRect(origin: p, size: sz)
}

func axSetFrame(_ w: AXUIElement, _ r: CGRect) -> Bool {
    var p = r.origin, sz = r.size
    guard let pv = AXValueCreate(.cgPoint, &p), let sv = AXValueCreate(.cgSize, &sz) else { return false }
    // Position, size, position: a window moving to a bigger screen may only accept its size once it's there.
    let a = AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
    _ = AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
    let b = AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
    return a == .success || b == .success
}

// Standard, unminimized windows of an app, in the app's own order.
func appWindows(_ pid: pid_t) -> [AXUIElement] {
    let app = AXUIElementCreateApplication(pid)
    let ws: [AXUIElement] = axGet(app, kAXWindowsAttribute) ?? []
    return ws.filter { w in
        let sub: String? = axGet(w, kAXSubroleAttribute)
        let mini: Bool = axGet(w, kAXMinimizedAttribute) ?? false
        return sub == (kAXStandardWindowSubrole as String) && !mini
    }
}

func regularApps() -> [NSRunningApplication] {
    NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier > 0 }
}

// Find the live window for each saved one: same app (pid, else bundle id), then same title (unused), then
// the same position in the app's window list. Returns the matches and how many weren't found.
func matchWindows(_ list: [Win]) -> ([(AXUIElement, CGRect)], Int) {
    var found: [(AXUIElement, CGRect)] = []
    var missing = 0
    var used: [pid_t: Set<Int>] = [:]
    let apps = regularApps()
    for s in list {
        guard let app = apps.first(where: { $0.processIdentifier == s.pid }) ?? apps.first(where: { !s.bundle.isEmpty && $0.bundleIdentifier == s.bundle }) else { missing += 1; continue }
        let pid = app.processIdentifier
        let ws = appWindows(pid)
        var taken = used[pid] ?? []
        var pick = ws.indices.first { !taken.contains($0) && (axGet(ws[$0], kAXTitleAttribute) ?? "") == s.title && !s.title.isEmpty }
        if pick == nil, s.index < ws.count, !taken.contains(s.index) { pick = s.index }
        guard let i = pick else { missing += 1; continue }
        taken.insert(i); used[pid] = taken
        found.append((ws[i], CGRect(x: s.x, y: s.y, width: s.w, height: s.h)))
    }
    return (found, missing)
}

// Snapshot of the display configuration, to notice changes without relying only on callbacks.
func displaySnapshot() -> String {
    online().map { id in
        let b = CGDisplayBounds(id)
        return "\(id):\(uuid(id) ?? "?"):\(b):\(CGDisplayIsActive(id)):\(CGDisplayMirrorsDisplay(id))"
    }.joined(separator: "|")
}

// External displays only, as sorted "uuid-prefix:WxH" words.
func externalSnapshot() -> String {
    online().filter { CGDisplayIsBuiltin($0) == 0 }.map { id in
        let b = CGDisplayBounds(id)
        return "\(String((uuid(id) ?? "?").prefix(8))):\(Int(b.width))x\(Int(b.height))"
    }.sorted().joined(separator: " ")
}

// Last time the display configuration changed (callback or snapshot difference).
var lastDisplayChange = Date()
let reconfigured: CGDisplayReconfigurationCallBack = { _, flags, _ in
    if !flags.contains(.beginConfigurationFlag) { lastDisplayChange = Date() }
}

// Why the saved arrangement can't be applied yet (empty = every saved display is back, active, unmirrored
// and the same size as saved), plus the displays to position.
func arrangementReady(_ arr: [String: Saved]) -> (String, [(CGDirectDisplayID, Saved)]) {
    var ready: [(CGDirectDisplayID, Saved)] = []
    var missing: [(String, Saved)] = []
    for (u, s) in arr {
        guard let id = idFor(uuid: u) else { missing.append((u, s)); continue }
        if CGDisplayIsActive(id) == 0 || isMirror(id) { return ("\(id) inactive or mirrored", []) }
        let b = CGDisplayBounds(id)
        if b.width != s.w || b.height != s.h { return ("\(id) is \(Int(b.width))x\(Int(b.height)), saved \(Int(s.w))x\(Int(s.h))", []) }
        ready.append((id, s))
    }
    if !missing.isEmpty {
        // An input can come back under another UUID than when saved (HDMI 1 is 1D60... or CE54... in the
        // split, varies). If exactly one saved screen and one online external screen are left over and they
        // are the same size, they're the same input.
        let taken = Set(ready.map { $0.0 })
        let spare = online().filter { CGDisplayIsBuiltin($0) == 0 && !taken.contains($0) && CGDisplayIsActive($0) != 0 && !isMirror($0) }
        guard missing.count == 1, spare.count == 1 else { return ("\(missing[0].0) not online", []) }
        let (u, s) = missing[0]; let b = CGDisplayBounds(spare[0])
        guard b.width == s.w && b.height == s.h else { return ("\(u) not online (\(spare[0]) is \(Int(b.width))x\(Int(b.height)))", []) }
        ready.append((spare[0], s))
    }
    return ("", ready)
}

func onExternal(_ r: CGRect) -> Bool {
    let c = CGPoint(x: r.midX, y: r.midY)
    for id in online() where CGDisplayIsActive(id) != 0 && !isMirror(id) {
        if CGDisplayBounds(id).contains(c) { return CGDisplayIsBuiltin(id) == 0 }
    }
    return false
}

let args = Array(CommandLine.arguments.dropFirst())
var state = loadState()

switch args.first ?? "" {
case "list":
    for id in online() { print(describe(id)) }

case "save":
    if !state.parked.isEmpty { print("parked; keeping the arrangement saved earlier"); break }
    var arr: [String: Saved] = [:]
    for id in online() where CGDisplayIsActive(id) != 0 && !isMirror(id) {
        guard let u = uuid(id) else { continue }
        let b = CGDisplayBounds(id)
        arr[u] = Saved(x: b.minX, y: b.minY, w: b.width, h: b.height)
    }
    state.arrangement = arr
    saveState(state)
    print("saved \(arr.count) displays")

case "park":
    guard let main = builtin() else { err("no built-in display (lid closed?); not parking"); exit(1) }
    var want: [String] = []
    for a in args.dropFirst() {
        guard let n = UInt32(a), let u = uuid(n), online().contains(n), n != main else {
            err("skipping \(a): not an online external display"); continue
        }
        want.append(u)
    }
    let drop = state.parked.filter { !want.contains($0) }
    let add = want.filter { u in !(idFor(uuid: u).map { CGDisplayMirrorsDisplay($0) == main } ?? false) }
    if drop.isEmpty && add.isEmpty { state.parked = want; saveState(state); print("parked: \(want.count) (no change)"); break }
    let ok = configure { c in
        for u in drop { if let id = idFor(uuid: u) { CGConfigureDisplayMirrorOfDisplay(c, id, kCGNullDirectDisplay) } }
        for u in add { if let id = idFor(uuid: u) { CGConfigureDisplayMirrorOfDisplay(c, id, main) } }
    }
    if !ok { exit(1) }
    state.parked = want
    saveState(state)
    print("parked: \(want.count) (unparked \(drop.count), parked \(add.count))")

case "parked":
    let ids = state.parked.compactMap { idFor(uuid: $0) }
    if state.parked.isEmpty { exit(1) }
    print(ids.map(String.init).joined(separator: " "))

case "arrange":
    // Only when every saved display is back, active, unmirrored and the same size as when saved;
    // otherwise leave the arrangement to macOS rather than risk overlapping screens.
    let timeout = Double(args.dropFirst().first ?? "") ?? 20
    let deadline = Date().addingTimeInterval(timeout)
    guard !state.arrangement.isEmpty else { print("nothing saved"); break }
    var ready: [(CGDirectDisplayID, Saved)] = []
    var why = ""
    repeat {
        (why, ready) = arrangementReady(state.arrangement)
        if why.isEmpty { break }
        Thread.sleep(forTimeInterval: 1)
    } while Date() < deadline
    if !why.isEmpty { print("not arranging: \(why)"); break }
    let moved = ready.filter { (id, s) in let b = CGDisplayBounds(id); return b.minX != s.x || b.minY != s.y }
    if moved.isEmpty { print("arrangement already matches"); break }
    let ok = configure { c in
        for (id, s) in ready { CGConfigureDisplayOrigin(c, id, Int32(s.x), Int32(s.y)) }
    }
    if !ok { exit(1) }
    print("restored \(ready.count) display positions")

case "trusted":
    let prompt = args.contains("--prompt")
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
    exit(AXIsProcessTrustedWithOptions(opts) ? 0 : 1)

case "windows-save":
    guard AXIsProcessTrusted() else { err("no Accessibility permission; windows not saved"); exit(3) }
    var list: [Win] = []
    for app in regularApps() {
        for (i, w) in appWindows(app.processIdentifier).enumerated() {
            guard let r = axFrame(w), onExternal(r) else { continue }
            list.append(Win(bundle: app.bundleIdentifier ?? "", pid: app.processIdentifier,
                            title: axGet(w, kAXTitleAttribute) ?? "", index: i,
                            x: r.minX, y: r.minY, w: r.width, h: r.height))
        }
    }
    state.windows = list
    saveState(state)
    print("saved \(list.count) windows on external screens")

case "windows-restore":
    guard let list = state.windows, !list.isEmpty else { print("no saved windows"); break }
    guard AXIsProcessTrusted() else { err("no Accessibility permission; windows not restored"); exit(3) }
    var moved = 0, missing = 0, inPlace = 0
    var used: [pid_t: Set<Int>] = [:]
    let apps = regularApps()
    for s in list {
        guard let app = apps.first(where: { $0.processIdentifier == s.pid }) ?? apps.first(where: { !s.bundle.isEmpty && $0.bundleIdentifier == s.bundle }) else { missing += 1; continue }
        let pid = app.processIdentifier
        let ws = appWindows(pid)
        var taken = used[pid] ?? []
        // Same title first (unused), then the same position in the app's window list.
        var pick = ws.indices.first { !taken.contains($0) && (axGet(ws[$0], kAXTitleAttribute) ?? "") == s.title && !s.title.isEmpty }
        if pick == nil, s.index < ws.count, !taken.contains(s.index) { pick = s.index }
        guard let i = pick else { missing += 1; continue }
        taken.insert(i); used[pid] = taken
        let want = CGRect(x: s.x, y: s.y, width: s.w, height: s.h)
        if axFrame(ws[i]) == want { inPlace += 1; continue }
        if axSetFrame(ws[i], want) { moved += 1 } else { missing += 1 }
    }
    // --keep: macOS sometimes moves windows again a few seconds after screens come back, so the script
    // restores twice and only the last pass clears the list.
    if !args.contains("--keep") { state.windows = nil; saveState(state) }
    print("moved \(moved), already in place \(inPlace)\(missing > 0 ? ", \(missing) not found" : "")")

case "quiet":
    // quiet [seconds] [max]: wait until the display configuration hasn't changed for `seconds` (default 1),
    // at most `max` seconds (default 6). Replaces fixed sleeps after a reconnect or input switch.
    let need = Double(args.dropFirst().first ?? "") ?? 1
    let cap = Double(args.dropFirst(2).first ?? "") ?? 6
    let start = Date()
    CGDisplayRegisterReconfigurationCallback(reconfigured, nil)
    var snap = displaySnapshot()
    lastDisplayChange = start
    while Date().timeIntervalSince(lastDisplayChange) < need && Date().timeIntervalSince(start) < cap {
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        let s = displaySnapshot()
        if s != snap { snap = s; lastDisplayChange = Date() }
    }
    let took = String(format: "%.1f", Date().timeIntervalSince(start))
    if Date().timeIntervalSince(lastDisplayChange) < need { print("displays still changing after \(took)s") }

case "screens":
    // One line per external display: uuid, size (points and pixels), EDID vendor/model, and OK or LOW. LOW =
    // not a Samsung EDID (19501) or smaller than 1920 wide: macOS didn't get the monitor's EDID through the
    // dock (BetterDisplay shows "Non-PnP", 1024x768). Exit 4 if any is LOW.
    var low = false
    for id in online() where CGDisplayIsBuiltin(id) == 0 {
        let b = CGDisplayBounds(id)
        let v = CGDisplayVendorNumber(id), m = CGDisplayModelNumber(id)
        let bad = v != 19501 || b.width < 1920
        if bad { low = true }
        print("\(uuid(id) ?? "?") \(Int(b.width))x\(Int(b.height)) px=\(CGDisplayPixelsWide(id))x\(CGDisplayPixelsHigh(id)) vendor=\(v) model=\(m) \(bad ? "LOW" : "OK")")
    }
    if low { exit(4) }

case "externals":
    for id in online() where CGDisplayIsBuiltin(id) == 0 { if let u = uuid(id) { print(u) } }

case "snapshot":
    // The external displays as "uuid:WxH" (sorted, one line), for wait-change.
    print(externalSnapshot())

case "wait-change":
    // wait-change <snapshot> [timeout] [quiet]: after a layout change (E2), wait until macOS has dropped and
    // re-added the monitor: the external displays differ from <snapshot>, at least as many are back as
    // there were, and nothing has changed for `quiet` s (default 1). Exit 1 if nothing changed within
    // `timeout` s (default 25). Which inputs get re-added (and whether BetterDisplay keeps their tagIDs)
    // varies, so this watches macOS rather than BetterDisplay's tag list.
    let before = args.dropFirst().first ?? ""
    let timeout = Double(args.dropFirst(2).first ?? "") ?? 25
    let need = Double(args.dropFirst(3).first ?? "") ?? 1
    let afterDrop = Double(args.dropFirst(4).first ?? "") ?? 45
    let count = before.split(separator: " ").count
    let start = Date()
    var snap = externalSnapshot()
    var changed = snap != before
    lastDisplayChange = start
    // Once the drop has started, wait up to `afterDrop` s (5th argument, default 45) for every input to come
    // back. Split off: HDMI 1 is back in 4-6 s or only once HDMI 2 is parked (as a nameless 1024x768
    // screen), so g95nc.sh passes 10 there and parks stragglers afterwards.
    while Date().timeIntervalSince(start) < (changed ? afterDrop : timeout) {
        let n = snap.split(separator: " ").count
        if changed && n >= count && Date().timeIntervalSince(lastDisplayChange) >= need { break }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        let s = externalSnapshot()
        if s != snap { snap = s; lastDisplayChange = Date(); if s != before { changed = true } }
    }
    let took = String(format: "%.1f", Date().timeIntervalSince(start))
    if !changed { print("no display change in \(took)s"); exit(1) }
    print("monitor re-added after \(took)s: \(snap)")

case "restore":
    // restore [--marker FILE]: Work's "screens and windows back". g95nc.sh starts it in the background as
    // soon as the inputs are plugged back in, while it's still talking to the monitor. It
    //   1. waits for every saved display to be back at its saved size and the configuration to be still
    //      for 0.5 s, then restores the saved arrangement (as `arrange` does);
    //   2. moves the saved windows back right then (as `windows-restore` does);
    //   3. keeps watching: after any later display change it does steps 1-2 again, and every 250 ms it puts
    //      back a window that moved by itself (macOS sometimes does that a few seconds after the screens
    //      come back). It stops 3 s after the switch is done (FILE removed; no FILE = done) at the earliest,
    //      once the displays have been still for 3 s and nothing needed putting back for 3 s; at most 15 s
    //      after the switch is done.
    // If the saved displays never all come back (a cable unplugged, say), step 1 gives up once the switch is
    // done and the displays have been still for 3 s, and the windows go where their coordinates say.
    let opts = Array(args.dropFirst())
    let marker: String? = opts.firstIndex(of: "--marker").flatMap { $0 + 1 < opts.count ? opts[$0 + 1] : nil }
    let start = Date()
    func t() -> String { String(format: "+%.1fs", Date().timeIntervalSince(start)) }
    func out(_ s: String) { FileHandle.standardOutput.write((s + "\n").data(using: .utf8)!) }
    func switchDone() -> Bool { marker.map { !FileManager.default.fileExists(atPath: $0) } ?? true }
    func quietFor() -> Double { Date().timeIntervalSince(lastDisplayChange) }
    func ready() -> String { state.arrangement.isEmpty ? "nothing saved" : arrangementReady(state.arrangement).0 }
    let cap = start.addingTimeInterval(90)
    var doneAt: Date? = nil
    CGDisplayRegisterReconfigurationCallback(reconfigured, nil)
    var snap = displaySnapshot()
    lastDisplayChange = start
    func tick() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        let s = displaySnapshot()
        if s != snap { snap = s; lastDisplayChange = Date() }
        if doneAt == nil && switchDone() { doneAt = Date() }
    }
    // Put saved displays back where they were; true if anything moved (a reconfiguration of its own).
    func arrange() -> Bool {
        let (_, disp) = arrangementReady(state.arrangement)
        let off = disp.filter { (id, s) in let b = CGDisplayBounds(id); return b.minX != s.x || b.minY != s.y }
        if off.isEmpty { return false }
        let ok = configure { c in for (id, s) in disp { CGConfigureDisplayOrigin(c, id, Int32(s.x), Int32(s.y)) } }
        out("\(t()) restored \(disp.count) display positions\(ok ? "" : " (failed)")")
        lastDisplayChange = Date()
        return ok
    }
    func settle() { while quietFor() < 0.5 && Date() < cap { tick() } }

    // 1. Screens.
    while Date() < cap {
        if ready().isEmpty && quietFor() >= 0.5 { if arrange() { settle() }; out("\(t()) screens ready"); break }
        if let d = doneAt, quietFor() >= 3, Date().timeIntervalSince(d) >= 2 || Date().timeIntervalSince(start) >= 5 {
            out("\(t()) not arranging: \(ready())"); break
        }
        tick()
    }

    // 2. Windows.
    let list = state.windows ?? []
    let trusted = AXIsProcessTrusted()
    if list.isEmpty { out("no saved windows") }
    else if !trusted { out("no Accessibility permission; windows not restored") }
    var targets: [(AXUIElement, CGRect)] = []
    var lastSeen: [CGRect?] = []
    var fixes: [Int] = []
    var putBack = 0
    // Move every window that isn't where it was saved; returns how many moved.
    func placeAll() -> Int {
        var moved = 0
        for i in targets.indices {
            let (w, want) = targets[i]
            if axFrame(w) != want && axSetFrame(w, want) { moved += 1 }
            lastSeen[i] = axFrame(w)
        }
        return moved
    }
    if !list.isEmpty && trusted {
        let (found, missing) = matchWindows(list)
        targets = found
        lastSeen = Array(repeating: nil, count: found.count)
        fixes = Array(repeating: 0, count: found.count)
        let moved = placeAll()
        out("\(t()) windows back: moved \(moved), already in place \(found.count - moved)\(missing > 0 ? ", \(missing) not found" : "")")
    }

    // 3. Watch.
    // Re-place windows whenever as many external screens are online as when they were first placed. Not
    // "every saved screen is back": an input can return under a different UUID than when the arrangement
    // was saved (HDMI 1 as 1D60 vs CE54), and then macOS moves windows during the re-add and nobody puts
    // them back (seen 2026-11-20 11:11).
    func externals() -> Int { externalSnapshot().split(separator: " ").count }
    let placedWith = externals()
    var passAt = Date()
    var lastFix = Date()
    while Date() < cap {
        if let d = doneAt, Date().timeIntervalSince(d) >= 3, quietFor() >= 3, Date().timeIntervalSince(lastFix) >= 3 { break }
        if let d = doneAt, Date().timeIntervalSince(d) >= 15 { break }   // don't fight the user for long
        tick()
        let allBack = externals() >= placedWith
        if lastDisplayChange > passAt && quietFor() >= 0.5 && allBack {
            // The displays changed since the last pass (re-added, moved): arrange (if every saved screen is
            // back) and place everything again.
            if ready().isEmpty && arrange() { settle() }
            passAt = Date()
            let moved = placeAll()
            if moved > 0 { putBack += moved; lastFix = Date(); out("\(t()) displays changed; moved \(moved) window(s) back") }
            continue
        }
        for i in targets.indices {
            let (w, want) = targets[i]
            let now = axFrame(w)
            // Only a window that moved since we placed it, only while all screens are there (else
            // macOS would just clamp it again), and at most 5 times each (a window that can't take the exact
            // frame, e.g. a minimum size, isn't retried forever).
            guard allBack, let n = now, n != lastSeen[i], n != want, fixes[i] < 5 else { lastSeen[i] = now; continue }
            _ = axSetFrame(w, want)
            lastSeen[i] = axFrame(w)
            fixes[i] += 1; putBack += 1; lastFix = Date()
            out("\(t()) put back a window macOS moved")
        }
    }
    if putBack > 0 { out("\(t()) put back \(putBack) window move(s) in all") }
    if !list.isEmpty && trusted { state.windows = nil; saveState(state) }
    out("\(t()) done")

default:
    err("usage: g95nc-displays list | save | park [id ...] | parked | arrange [seconds] | windows-save | windows-restore [--keep] | restore [--marker FILE] | quiet [seconds] [max] | snapshot | externals | screens | wait-change <snapshot> [timeout] [quiet] [after-drop] | trusted [--prompt]")
    exit(2)
}
