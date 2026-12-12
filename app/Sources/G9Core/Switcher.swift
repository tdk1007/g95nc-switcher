import Foundation

struct Failure: Error { let message: String; init(_ m: String) { message = m } }

/// The switch state machine, ported from mac/g95nc.sh. Same order of operations:
///   1. take the lock (one switch at a time), wake sleeping screens
///   2. plug parked Mac inputs back in (DDC can't reach an unplugged input)
///   3. start putting windows back in the background if the target shows the direct cable
///   4. find the connection that answers DDC
///   5. save screens and windows if we're leaving a Mac input
///   6. change the monitor: split on (PIP guard) + panes (right pane first when needed), or split off + input,
///      reading every change back and retrying once
///   7. reinitialize the direct cable after a split that shows it (black-pane fix)
///   8. park the Mac inputs the new mode doesn't show; check inputs and the dock's EDID
/// Every read is range-checked and a repeat of another code's last reply is rejected (stale reads).
public final class Switcher {
    public let setup: Setup
    public let transport: SafeTransport
    public let link: LinkControl?
    public let displays: Displays?
    public let windows: WindowKeeper?
    public let notifier: Notifier
    public let events: EventSink
    public let actions: ActionRunner?
    public let diagnostics: Diagnostics?
    public let log: Logger
    public let clock: Clock
    public let stateDir: String
    public var notificationsOn = true
    /// Refuse to switch until the user has said what's plugged in where (the real monitor; not the mock).
    public var requireWiring = false
    public var pid: Int32 = getpid()

    public var profile: Profile { setup.profile }
    var t: Profile.Timing { setup.profile.timing }
    var parkedPath: String { stateDir + "/parked" }
    var lockPath: String { stateDir + "/switch.lock" }

    // State of the current command (reset by run()).
    private(set) var active: MonitorConnection?
    private var cur: Int?
    private var layout: Int?
    private var panes: Int?
    private var lastV: Int?
    private var lastC: Int?
    private var justUnparked = false
    private var unparkedCount = 0
    private var restore: RestoreSession?
    private var prepared = false
    private var start = Date()

    private let runLock = NSLock()
    private var running = false

    public init(setup: Setup, transport: DDCTransport, link: LinkControl? = nil, displays: Displays? = nil,
                windows: WindowKeeper? = nil, notifier: Notifier = SilentNotifier(), events: EventSink = MultiSink(),
                actions: ActionRunner? = nil, diagnostics: Diagnostics? = nil, log: Logger, clock: Clock = SystemClock(),
                stateDir: String = Paths.stateDir) {
        self.setup = setup
        self.transport = transport as? SafeTransport ?? SafeTransport(transport, safety: setup.profile.safety)
        self.link = link; self.displays = displays; self.windows = windows
        self.notifier = notifier; self.events = events; self.actions = actions; self.diagnostics = diagnostics
        self.log = log; self.clock = clock; self.stateDir = stateDir
        notificationsOn = setup.config.notifications ?? true
    }

    /// Screens this app unplugged in software and hasn't plugged back in.
    public var hasParkedScreens: Bool { ParkRecord.load(parkedPath) != nil || !(link?.leftOff() ?? []).isEmpty }

    public var isRunning: Bool { runLock.lock(); defer { runLock.unlock() }; return running }

    // MARK: - Entry point

    public func run(_ cmd: Command, origin: SwitchEvent.Origin = .manual) -> Outcome {
        runLock.lock()
        if running && !cmd.isSwitch {
            // One Switcher runs one command at a time (its state is per command); status can wait.
            runLock.unlock()
            return Outcome(result: .busy, message: "Still switching")
        }
        if running && cmd.isSwitch {
            runLock.unlock()
            log.log("busy: a switch is still running; ignoring '\(cmd.name)'")
            notify("Still switching, try again in a few seconds")
            events.emit(SwitchEvent(kind: .busy, command: cmd.name, time: clock.now(), origin: origin))
            return Outcome(result: .busy, message: "Still switching")
        }
        running = true
        runLock.unlock()
        defer { runLock.lock(); running = false; runLock.unlock() }

        reset()
        var lock: SwitchLock?
        var stopAwake: (() -> Void)?
        if cmd.isSwitch {
            let l = SwitchLock(path: lockPath, pid: pid)
            if case let .busy(owner) = l.take(clock: clock) {
                log.log("busy: switch \(owner) is still running; ignoring '\(cmd.name)'")
                notify("Still switching, try again in a few seconds")
                events.emit(SwitchEvent(kind: .busy, command: cmd.name, time: clock.now(), origin: origin))
                return Outcome(result: .busy, message: "Still switching (pid \(owner))")
            }
            lock = l
            log.log("start \(cmd.name)\(origin == .auto ? " (automatic)" : "") (pid \(pid))")
            events.emit(SwitchEvent(kind: .started, command: cmd.name, time: clock.now(), origin: origin))
            stopAwake = wakeDisplays()
        }
        defer {
            finishRestore()
            stopAwake?()
            lock?.release()
        }

        do {
            var out: Outcome
            switch cmd {
            case let .switchTo(name): out = try switchTo(name)
            case .toggle: out = try toggle()
            case .unpark: out = try unparkCommand()
            case .status: out = statusCommand()
            case .mode: out = modeCommand()
            case .diag: out = try diagCommand()
            }
            if cmd.isSwitch && out.result == .ok {
                events.emit(SwitchEvent(kind: .finished, command: cmd.name, mode: out.mode, message: out.message,
                                        seconds: elapsed(), time: clock.now(), origin: origin))
            }
            if cmd.isSwitch && origin == .manual && out.result == .ok {
                // Automatic rules hold off for a while after a switch by hand.
                var st = AutoState.load(stateDir + "/auto.json")
                st.lastManual = clock.now()
                st.save(stateDir + "/auto.json")
            }
            return out
        } catch let f as Failure {
            log.log(f.message)
            if cmd.isSwitch { notify(f.message) }
            events.emit(SwitchEvent(kind: .failed, command: cmd.name, message: f.message, seconds: elapsed(), time: clock.now(), origin: origin))
            return Outcome(result: .failed, message: f.message)
        } catch {
            log.log("\(error)")
            return Outcome(result: .failed, message: "\(error)")
        }
    }

    private func reset() {
        active = nil; cur = nil; layout = nil; panes = nil; lastV = nil; lastC = nil
        justUnparked = false; unparkedCount = 0; restore = nil; prepared = false
        start = clock.now()
    }

    private func elapsed() -> Double { (clock.now().timeIntervalSince(start) * 10).rounded() / 10 }
    private func elapsedText() -> String { String(format: "%.1f", clock.now().timeIntervalSince(start)) }

    private func notify(_ m: String) { if notificationsOn { notifier.notify(m) } }

    // MARK: - Commands

    private func switchTo(_ name: String) throws -> Outcome {
        if setup.modes[name] != nil { return try switchMode(name) }
        guard let scene = setup.scenes.first(where: { $0.name.lowercased() == name.lowercased() }) else {
            throw Failure("No mode or scene named \"\(name)\" (modes: \(setup.modeOrder.joined(separator: ", ")))")
        }
        log.log("scene \(scene.name)")
        for a in scene.actions ?? [] where a.runsBefore { log.log("scene action: " + (actions?.run(a) ?? "no runner for \(a.summary)")) }
        var out = Outcome(result: .ok, message: "Scene \(scene.name)", mode: nil)
        if let m = scene.mode { out = try switchMode(m) }
        for a in scene.actions ?? [] where !a.runsBefore { log.log("scene action: " + (actions?.run(a) ?? "no runner for \(a.summary)")) }
        out.message = "Scene \(scene.label ?? scene.name)" + (scene.mode.map { " (\(setup.title($0)))" } ?? "")
        return out
    }

    private func toggle() throws -> Outcome {
        try checkWiring()
        try prepare()
        if let rec = ParkRecord.load(parkedPath) {
            return try switchMode(rec.mode == setup.toggleB ? setup.toggleA : setup.toggleB)
        }
        try ensureFound()
        return try switchMode(currentMode() == setup.toggleB ? setup.toggleA : setup.toggleB)
    }

    private func checkWiring() throws {
        if requireWiring && !setup.wiringKnown {
            throw Failure("First tell the app what's plugged into the monitor: G95NC menu > Settings > Monitor.")
        }
    }

    /// Only ever write to one monitor of the model this profile describes. Connections are already filtered by
    /// name; this also checks the maker, and refuses when two such monitors are connected, because which of
    /// them would switch is a guess. (One monitor on two cables reports the same serial on both.)
    private func checkMonitor() throws {
        let conns = transport.connections()
        if let want = profile.edid?.vendor, let odd = conns.first(where: { $0.vendor != nil && $0.vendor != want }) {
            throw Failure("\"\(odd.name)\" isn't the monitor this profile is for (\(profile.name)); nothing was sent to it.")
        }
        let serials = Set(conns.compactMap(\.serial).filter { !$0.isEmpty && $0 != "0" })
        if serials.count > 1 {
            throw Failure("Two of these monitors are connected, and the app can only handle one. Nothing was sent to either.")
        }
    }

    private func switchMode(_ name: String) throws -> Outcome {
        try checkWiring()
        guard let m = setup.modes[name] else { throw Failure("No mode \(name)") }
        let title = setup.title(name)
        let vis = setup.visible(m)
        let directShown = vis.contains(setup.direct)
        let dockShown = setup.dock.map { vis.contains($0) } ?? false
        let macShown = vis.contains { setup.isMac($0) }
        if case let .single(_, write, setting) = m.layout, write == nil {
            throw Failure("\(title): the full-screen code for \(setting) isn't known; set a raw 0x60 value (modes.\(name).input)")
        }
        if !macShown, let rec = ParkRecord.load(parkedPath), rec.mode == name {
            log.log("already \(title) (Mac inputs parked)")
            return Outcome(result: .ok, message: "Already \(title)", mode: name)
        }
        try prepare()
        try checkMonitor()
        try unpark()
        if directShown { startRestore() }   // windows go back as soon as the saved screens do
        try ensureFound()
        try checkMonitor()
        if !directShown { saveArrangement() }

        switch m.layout {
        case let .split(l, r):
            log.log("-> \(name.uppercased()) (split): left \(setup.labeled(setup.input(pane: l) ?? hex2(l))), right \(setup.labeled(setup.input(pane: r) ?? hex2(r)))")
            try splitPanes(left: l, right: r, what: title)
            if directShown && profile.quirks.reinitializeDirectAfterSplit, let a = active {
                // The direct cable's pane sometimes stays black although every read looks right; making the
                // link renegotiate fixed it every time. It can't be detected, so always do it.
                if transport.reinitialize(a) { log.log("reinitialized the direct cable's connection (\(a.id))") }
                else {
                    log.log("couldn't reinitialize the direct cable's connection (\(a.id))")
                    if let left = link?.leftOff(), !left.isEmpty {
                        throw Failure("\(profile.label(setup.direct)) was turned off to refresh its picture and didn't come back on. Switch to \(title) again; if it stays dark, log out and back in.")
                    }
                }
                settle(t.afterReinitialize.quiet, t.afterReinitialize.max)
            }
        case let .single(_, write, _):
            log.log("-> \(name.uppercased()): input \(hex2(write!))")
            pbpRead()
            if profile.isSplit(layout), let off = profile.layout?.off.value { try layoutSet(off) }
            guard try setInput(write!) else { throw Failure("\(title): monitor didn't switch (see log)") }
        }

        if restore != nil {
            log.log("monitor done (\(elapsedText())s); waiting for windows to settle")
            finishRestore()
        }
        if directShown, case .split = m.layout { checkInputs(vis.filter { setup.isMac($0) }.count) }
        if !directShown {
            if dockShown {
                // The direct cable (the one that answers DDC) isn't on screen in this layout.
                park(name, uuids: [active?.uuid].compactMap { $0 }, sweep: false)
            } else {
                park(name, uuids: transport.connections().compactMap(\.uuid), sweep: true)
            }
        }
        checkDock(name, macShown: macShown)
        log.log("done \(name) (\(elapsedText())s)")
        let msg = "\(title) mode (\(setup.menuLabel(name)))"
        notify(msg)
        return Outcome(result: .ok, message: msg, mode: name)
    }

    private func unparkCommand() throws -> Outcome {
        try prepare()
        try unpark()
        windows?.prepareManualRestore()
        startRestore()
        finishRestore()
        let allBack = unparkedCount == 0 || checkInputs(unparkedCount)
        checkDock("unpark")
        if !allBack {
            return Outcome(result: .failed, message: "Not every Mac screen came back. If its cable is plugged in, use BetterDisplay > Connect all displays, or log out and back in.")
        }
        return Outcome(result: .ok, message: unparkedCount > 0 ? "Mac inputs plugged back in" : "Nothing was parked")
    }

    private func statusCommand() -> Outcome {
        var report = baseReport()
        let rec = ParkRecord.load(parkedPath)
        if let r = rec {
            report.parked = .init(method: r.method.rawValue, mode: r.mode, inputs: r.uuids.count)
        }
        do {
            try prepare()
            if rec != nil {
                if !tryFind(tries: t.readTries) {
                    report.mode = rec!.mode; report.source = "park-record"; report.ok = true
                    return Outcome(result: .ok, message: report.mode, mode: report.mode, status: report, output: report.text)
                }
            } else {
                try ensureFound()
            }
        } catch let f as Failure {
            report.ok = false; report.message = f.message
            return Outcome(result: .failed, message: f.message, status: report, output: report.text)
        } catch {
            report.ok = false; report.message = "\(error)"
            return Outcome(result: .failed, message: "\(error)", status: report, output: report.text)
        }
        pbpRead()
        report.connection = active?.id
        report.source = "monitor"
        if let c = cur {
            let i = profile.input(forRead: c)
            report.input = i
            report.inputLabel = i.map { setup.labeled($0) } ?? "unknown (\(hex2(c)))"
        }
        if let l = layout { report.layout = .init(raw: hex4(l), split: profile.isSplit(l), name: profile.layoutName(l)) }
        if let p = panes, profile.isSplit(layout) {
            report.panes = .init(left: setup.input(pane: p >> 8) ?? hex2(p >> 8), right: setup.input(pane: p & 0xFF) ?? hex2(p & 0xFF))
        }
        report.mode = currentMode()
        report.ok = true
        return Outcome(result: .ok, message: report.mode, mode: report.mode, status: report, output: report.text)
    }

    private func baseReport() -> StatusReport {
        StatusReport(mode: "unknown", source: "none", input: nil, inputLabel: nil, layout: nil, panes: nil, parked: nil,
                     connection: nil, profile: profile.id, transport: transport.name, parking: setup.parking.rawValue,
                     modes: setup.modeOrder, scenes: setup.scenes.map(\.name), ok: false, message: nil)
    }

    private func modeCommand() -> Outcome {
        if let r = ParkRecord.load(parkedPath) { return Outcome(result: .ok, message: r.mode, mode: r.mode, output: r.mode) }
        do { try prepare() } catch { return Outcome(result: .ok, message: "unknown", mode: "unknown", output: "unknown") }
        _ = tryFind(tries: t.readTries)
        let m = currentMode()
        return Outcome(result: .ok, message: m, mode: m, output: m)
    }

    private func diagCommand() throws -> Outcome {
        try prepare()
        _ = tryFind(tries: 1)
        guard let path = snapshot("manual") else { throw Failure("no diagnostics available here") }
        return Outcome(result: .ok, message: path, output: path)
    }

    // MARK: - Raw access (CLI get/set)

    public func rawGet(_ vcp: Int) -> Outcome {
        reset()
        do { try prepare(); try ensureFound() } catch let f as Failure { return Outcome(result: .failed, message: f.message) }
        catch { return Outcome(result: .failed, message: "\(error)") }
        let v = transport.read(vcp: vcp, on: active!)
        return Outcome(result: v == nil ? .failed : .ok, message: v.map { "\(hex2(vcp)) = \(hex4($0)) (\($0))" } ?? "no reply",
                       output: v.map { "\($0)" })
    }

    public func rawSet(_ vcp: Int, _ value: Int, confirm: Bool) -> Outcome {
        if confirm { transport.confirmed.insert("\(vcp)=\(value)") }
        defer { transport.confirmed.remove("\(vcp)=\(value)") }
        if let why = transport.refusal(vcp: vcp, value: value) { log.log(why); return Outcome(result: .failed, message: why) }
        if isRunning { return Outcome(result: .busy, message: "Still switching") }
        reset()
        let l = SwitchLock(path: lockPath, pid: pid)
        if case let .busy(owner) = l.take(clock: clock) { return Outcome(result: .busy, message: "Still switching (pid \(owner))") }
        defer { l.release() }
        do {
            try prepare(); try ensureFound(); try checkMonitor()
            try write(vcp, value)
            return Outcome(result: .ok, message: "set \(hex2(vcp))=\(hex4(value))")
        } catch let f as Failure { return Outcome(result: .failed, message: f.message) }
        catch { return Outcome(result: .failed, message: "\(error)") }
    }

    // MARK: - Monitor access

    private func prepare() throws {
        if prepared { return }
        do { try transport.prepare(log: { self.log.log($0) }) } catch let e as ConfigError { throw Failure(e.message) }
        prepared = true
    }

    /// A believable reply for `vcp`, or nil. Retries a reply that fails the code's range check or repeats a
    /// different code's last answer (the stale-read trap), `tries` times, readRetryDelay apart.
    private func read(_ vcp: Int, check: (Int) -> Bool, tries: Int) -> Int? {
        guard let c = active else { return nil }
        for i in 1...max(1, tries) {
            if let v = transport.read(vcp: vcp, on: c),
               !(profile.quirks.staleReads && v == lastV && vcp != lastC), check(v) {
                lastV = v; lastC = vcp
                return v
            }
            if i < tries { clock.sleep(t.readRetryDelay) }
        }
        return nil
    }

    private func forgetReads() { lastV = nil; lastC = nil }

    private func write(_ vcp: Int, _ value: Int) throws {
        guard let c = active else { throw Failure("no monitor connection to write to") }
        let r = transport.write(vcp: vcp, value: value, on: c)
        let v = vcp == profile.vcp.panes?.value ? hex4(value) : hex2(value)
        log.log("set \(hex2(vcp))=\(v)\(r.reply.isEmpty ? "" : " -> \(r.reply)")")
        if !r.ok && r.reply.hasPrefix("refusing") { throw Failure(r.reply) }
    }

    private func connectionIDs() -> [String] { transport.connections().map(\.id) }

    /// The connection that answers DDC (and its input reading). Up to `tries` rounds of one read per
    /// connection, readRetryDelay apart. (g95nc.sh did all tries on one connection before the next, so a dock
    /// listed first, which never answers, cost 3 s.)
    @discardableResult
    private func tryFind(tries: Int) -> Bool {
        for round in 1...max(1, tries) {
            for c in transport.connections() {
                active = c
                if let v = read(profile.vcp.input.value, check: profile.validInputRead, tries: 1) { cur = v; return true }
            }
            if round < tries { clock.sleep(t.readRetryDelay) }
        }
        active = nil
        return false
    }

    /// One read per connection every pollInterval for up to `seconds`, then one full try. (The dock's
    /// connection never answers, so polling with single reads keeps rounds short.)
    private func pollFind(_ seconds: Double) -> Bool {
        let rounds = Int(seconds / t.pollInterval)
        for _ in 0..<max(0, rounds) {
            if tryFind(tries: 1) { return true }
            clock.sleep(t.pollInterval)
        }
        return tryFind(tries: t.readTries)
    }

    private func ensureFound() throws {
        if active != nil { return }
        if justUnparked ? pollFind(t.reacquireTimeout) : tryFind(tries: t.readTries) { return }
        throw Failure("No \(profile.match.nameContains.first ?? "monitor") connection answers DDC (connections: \(connectionIDs().joined(separator: " "))). Is the direct \(profile.label(setup.direct)) cable plugged in?")
    }

    /// Before a retry: if the connection we were using is gone (re-added under a new id), find the new one.
    private func ensureActive() throws {
        if let a = active, connectionIDs().contains(a.id) { return }
        log.log("connection \(active?.id ?? "?") is gone; looking for the monitor again")
        active = nil; forgetReads()
        if pollFind(t.reacquireTimeout) { log.log("monitor back (connection \(active!.id))"); return }
        throw Failure("Monitor didn't come back (see log)")
    }

    private func pbpRead() {
        layout = nil; panes = nil
        guard profile.supportsSplit, let lv = profile.vcp.layout?.value, let pv = profile.vcp.panes?.value else { return }
        layout = read(lv, check: profile.validLayoutRead, tries: t.readTries)
        panes = read(pv, check: profile.validPanesRead, tries: t.readTries)
    }

    /// Write the layout, then wait for macOS to drop and re-add the monitor and find the connection again.
    private func layoutSet(_ value: Int) throws {
        guard let lv = profile.vcp.layout?.value, let def = profile.layout else { return }
        let before = connectionIDs()
        let snap = displays?.snapshot()
        try write(lv, value)
        let w = value == def.off.value ? t.layoutOff : t.layoutOn
        if let d = displays, let s = snap {
            log.log("displays: " + (d.waitForChange(from: s, dropWithin: w.dropWithin, quiet: t.displayQuiet,
                                                     backWithin: w.backWithin, probe: layoutProbe(lv, on: value != def.off.value))
                                    ?? "no display change"))
        } else {
            for _ in 0..<80 { clock.sleep(0.5); if connectionIDs() != before { break } }
        }
        active = nil; forgetReads()
        reconnectDropped()
        if pollFind(t.reacquireTimeout) { log.log("monitor back (connection \(active!.id))"); return }
        throw Failure("The monitor switched, but macOS didn't bring its screens back. Unplug the monitor's cable (and the dock) from the Mac, plug them back in, then switch again.")
    }

    /// Seen live: after a layout change macOS re-adds the monitor switched off ("connected=off" although nobody
    /// parked it), so nothing on it answers and no park record names it. Switch such screens back on.
    private func reconnectDropped() {
        guard let link = link else { return }
        let off = transport.connections().compactMap(\.uuid).filter { link.isConnected(uuid: $0) == false }
        guard !off.isEmpty else { return }
        log.log("came back switched off: \(Self.short(off)); reconnecting")
        for u in off { _ = link.setConnected(uuid: u, true) }
        clock.sleep(1)
        if off.contains(where: { link.isConnected(uuid: $0) == false }) { _ = link.connectAll() }
        settle(t.displayQuiet, 6)
    }

    /// UUIDs for the log: the first block is enough to tell screens apart, and logs get pasted into issues.
    static func short(_ uuids: [String]) -> String { uuids.map { String($0.prefix($0.hasPrefix("MOCK") ? 40 : 8)) }.joined(separator: " ") }

    /// The probe for the wait after a layout write: read the layout every `every` s; `matches` reads in a row
    /// showing the new state end the wait (if `finish`). Logs when it first reads the new state, and a failed
    /// read after that (a sign macOS dropped the monitor after all), so the log shows the real timing.
    private func layoutProbe(_ lv: Int, on: Bool) -> ((Double) -> Bool)? {
        guard let p = t.layoutProbe else { return nil }
        var next = p.after, inRow = 0, firstAt: Double?, failedAfter = false
        return { [self] elapsed in
            guard elapsed >= next else { return false }
            next = elapsed + p.every
            let v = read(lv, check: profile.validLayoutRead, tries: 1)
            let matches = v.map { on ? profile.isSplit($0) : !profile.isSplit($0) && !profile.isPIP($0) } ?? false
            if matches {
                inRow += 1
                if firstAt == nil {
                    firstAt = elapsed
                    log.log(String(format: "layout reads %@ at +%.1fs", hex4(v!), elapsed))
                }
            } else {
                if firstAt != nil && !failedAfter {
                    failedAfter = true
                    log.log(String(format: "layout read %@ at +%.1fs, after it had matched", v.map(hex4) ?? "nothing", elapsed))
                }
                inRow = 0
            }
            return p.finish && inRow >= p.matches
        }
    }

    /// Write the full-screen input, then poll until the monitor reports it. One rewrite if it never does.
    private func setInput(_ write: Int) throws -> Bool {
        let iv = profile.vcp.input.value
        let want = profile.input(forRead: write)
        func matches(_ v: Int?) -> Bool {
            guard let v = v else { return false }
            return want != nil ? profile.input(forRead: v) == want : v == write
        }
        if matches(cur) { log.log("already on \(inputName(cur))"); return true }
        for attempt in 1...2 {
            if attempt > 1 { try ensureActive() }
            try self.write(iv, write)
            var got: Int?
            for _ in 0..<t.inputPollTries {
                clock.sleep(t.pollInterval)
                got = read(iv, check: profile.validInputRead, tries: 1)
                if matches(got) { cur = got; log.log("input reads \(inputName(got))"); return true }
            }
            log.log("input still reads \(got.map(hex2) ?? "none"), wanted \(hex2(write)) (try \(attempt))")
        }
        return false
    }

    /// Split on if needed (PIP guard), then set whichever pane isn't on its source, and read the panes back.
    private func splitPanes(left: Int, right: Int, what: String) throws {
        guard let def = profile.layout, let pd = profile.panes, let pv = profile.vcp.panes?.value else {
            throw Failure("\(what): profile \(profile.id) has no split screen")
        }
        let want = profile.panesValue(left: left, right: right)
        pbpRead()
        if layout == nil, let lv = profile.vcp.layout?.value {
            // Seen live right after unparking: the input read answers, then four layout reads in a row don't.
            // Keep asking for up to reacquireTimeout before calling it unsupported.
            log.log("layout read got no answer; asking again for up to \(Int(t.reacquireTimeout))s")
            for _ in 0..<Int(t.reacquireTimeout / t.pollInterval) {
                clock.sleep(t.pollInterval)
                if let v = read(lv, check: profile.validLayoutRead, tries: 1) {
                    layout = v
                    panes = read(pv, check: profile.validPanesRead, tries: t.readTries)
                    log.log("layout reads \(hex4(v))")
                    break
                }
            }
        }
        guard layout != nil else {
            throw Failure("\(what): the monitor doesn't answer about its split screen. That needs firmware 1009.2 or later; on 1008.2, choose that profile under Settings > Advanced.")
        }
        if !profile.isSplit(layout) {
            try layoutSet(def.split.value)
            pbpRead()
            if profile.quirks.pipBlocksSplit && profile.isPIP(layout) {
                // The split write restores the last-used layout. If that was PIP, no DDC code gets from there
                // to side by side, so back out and ask for the joystick once.
                try layoutSet(def.off.value)
                throw Failure("Monitor remembered PIP. Turn on PBP (side by side) once with the joystick, then retry \(what).")
            }
            guard profile.isSplit(layout) else {
                throw Failure("\(what): PBP didn't turn on (layout reads \(layout.map(hex4) ?? "none"))")
            }
        }
        let lw = profile.paneWrite(pane: pd.left, source: left), rw = profile.paneWrite(pane: pd.right, source: right)
        for attempt in 1...2 {
            if panes == want { return }
            if attempt > 1 { try ensureActive() }
            // A source still showing in the other pane may be refused, so when the new left source is what the
            // right pane shows now, set the right pane first.
            var writes: [Int] = []
            if profile.quirks.refusesSourceShownInOtherPane, let p = panes, p & 0xFF == left & 0xFF {
                writes = [rw, lw]
            } else {
                if panes == nil || panes! >> 8 != left & 0xFF { writes.append(lw) }
                if panes == nil || panes! & 0xFF != right & 0xFF { writes.append(rw) }
            }
            // paneSettle between writes (the monitor ignores a pane write that comes sooner), but after the last
            // one only until the panes read back what we want.
            for (n, w) in writes.enumerated() {
                if n > 0 { clock.sleep(setup.paneSettle) }
                try write(pv, w)
            }
            panes = nil
            for _ in 0..<Int(setup.paneSettle / t.pollInterval) {
                clock.sleep(t.pollInterval)
                if let v = read(pv, check: profile.validPanesRead, tries: 1), v == want {
                    panes = v; log.log("panes read back"); break
                }
            }
            if panes != want { pbpRead() }
        }
        guard panes == want else {
            throw Failure("\(what): panes read \(panes.map(hex4) ?? "none"), wanted \(hex4(want)) (see log)")
        }
    }

    /// Which configured mode the monitor shows. Exact match first; otherwise like g95nc.sh: the main/left
    /// input isn't the toggle-B input -> toggle-A (work), else a split -> the split mode with that input on the
    /// left (mixed), else toggle-B (personal).
    private func currentMode() -> String {
        guard let c = cur else { return "unknown" }
        let main = profile.input(forRead: c)
        if profile.supportsSplit, let lv = profile.vcp.layout?.value, layout == nil {
            layout = read(lv, check: profile.validLayoutRead, tries: t.readTries)
        }
        let bInput: String? = {
            if case let .single(i, _, _)? = setup.modes[setup.toggleB]?.layout { return i }
            return nil
        }()
        if profile.isSplit(layout) {
            if panes == nil, let pv = profile.vcp.panes?.value { panes = read(pv, check: profile.validPanesRead, tries: t.readTries) }
            for name in setup.modeOrder {
                if case let .split(l, r)? = setup.modes[name]?.layout, panes == profile.panesValue(left: l, right: r) { return name }
            }
            if main != nil && main == bInput {
                for name in setup.modeOrder where name != setup.toggleA {
                    if case let .split(l, _)? = setup.modes[name]?.layout, setup.input(pane: l) == bInput { return name }
                }
            }
            return main == bInput ? "unknown" : setup.toggleA
        }
        for name in [setup.toggleB, setup.toggleA] + setup.modeOrder {
            if case let .single(i, _, _)? = setup.modes[name]?.layout, i != nil, i == main { return name }
        }
        return main == bInput ? setup.toggleB : setup.toggleA
    }

    private func inputName(_ v: Int?) -> String {
        guard let v = v else { return "no reply" }
        return profile.input(forRead: v).map { setup.labeled($0) } ?? "unknown (\(hex2(v)))"
    }

    // MARK: - Screens, parking, windows

    private func settle(_ quiet: Double, _ maxWait: Double) {
        if let d = displays {
            if !d.waitQuiet(quiet, max: maxWait) { log.log("displays still changing after \(maxWait)s") }
        } else {
            clock.sleep(maxWait)
        }
    }

    private func wakeDisplays() -> (() -> Void)? {
        guard let d = displays, d.asleep() else { return nil }
        log.log("the Mac's screens are asleep; waking them for this switch")
        let stop = d.keepAwake()
        for _ in 0..<10 {
            clock.sleep(0.5)
            if !d.asleep() { return stop }
        }
        log.log("screens still asleep after 5 s; trying anyway")
        return stop
    }

    /// Give every parked input back to macOS. Checks they're really back before forgetting them: with the
    /// screens asleep a reconnect can fail silently, and a lost park record leaves inputs unplugged for good.
    private func unpark() throws {
        let rec = ParkRecord.load(parkedPath)
        let left = (link?.leftOff() ?? []).filter { rec?.uuids.contains($0) != true }
        if rec == nil && left.isEmpty { return }
        if !left.isEmpty { log.log("screens left off without a park record: \(Self.short(left))") }
        if rec?.method == .mirror, displays?.mirror([]) != true { log.log("couldn't turn mirroring off") }
        let uuids = (rec.map { $0.method == .mirror ? [] : $0.uuids } ?? []) + left
        if !uuids.isEmpty {
            guard let link = link else { throw Failure("The Mac's inputs are parked, but this transport can't plug them back in (BetterDisplay needed)") }
            let accepted = Set(uuids.filter { link.setConnected(uuid: $0, true) })
            var still: [String] = []
            for i in 1...max(1, t.unparkVerifyTries) {
                still = uuids.filter { link.isConnected(uuid: $0) == false }
                // One that took the reconnect but isn't listed yet may just be slow to appear.
                let coming = uuids.contains { accepted.contains($0) && link.isConnected(uuid: $0) == nil }
                if still.isEmpty && !coming { break }
                if i == 3 && !still.isEmpty { log.log("inputs still unplugged: \(Self.short(still)); reconnecting all displays"); _ = link.connectAll() }
                clock.sleep(0.5)
            }
            let unknown = uuids.filter { link.isConnected(uuid: $0) == nil }
            if !unknown.isEmpty {
                // Forgotten below like the script does (a dock unplugged while parked), but say so: with the
                // native transport this is also what a screen BetterDisplay turned off looks like.
                log.log("inputs this transport doesn't know (unplugged, or parked by the other transport?): \(Self.short(unknown))")
            }
            if !still.isEmpty {
                // Screens without a park record stay in the link's own list (leftOff).
                if let r = rec, r.method != .mirror { try? ParkRecord(method: r.method, mode: r.mode, uuids: still).save(parkedPath) }
                throw Failure("Couldn't plug the Mac's monitor inputs back in (were the screens asleep?). Try again; BetterDisplay > Connect all displays, or logging out and in, brings every screen back.")
            }
        }
        unparkedCount = (rec?.uuids.count ?? 0) + left.count
        try? FileManager.default.removeItem(atPath: parkedPath)
        log.log("unparked (\((rec?.method ?? .disconnect).rawValue))")
        events.emit(SwitchEvent(kind: .unparked, command: "unpark", mode: rec?.mode, time: clock.now()))
        justUnparked = true
    }

    /// Take these monitor inputs away from macOS so windows and the cursor stay on the laptop.
    private func park(_ mode: String, uuids: [String], sweep: Bool) {
        guard setup.parking != .off, !uuids.isEmpty else { return }
        if let d = displays, !d.hasBuiltin() { log.log("no built-in screen (lid closed?), not parking"); return }
        settle(setup.parkQuiet, 6)   // let macOS finish re-adding the monitor so every input is there
        let before = displays?.externals() ?? []
        var done: [String] = []
        if setup.parking == .mirror {
            let conns = transport.connections()
            let ids = uuids.compactMap { u in conns.first { $0.uuid == u }?.displayID }
            guard displays?.mirror(ids) == true else { notify("Couldn't park the Mac's monitor inputs (see log)"); return }
            done = uuids
        } else {
            guard let link = link else { log.log("no way to disconnect displays here; not parking"); return }
            var failed: [String] = []
            for u in uuids { if link.setConnected(uuid: u, false) { done.append(u) } else { failed.append(u) } }
            if !failed.isEmpty {
                clock.sleep(3)
                for u in failed { if link.setConnected(uuid: u, false) { done.append(u) } else { log.log("couldn't disconnect \(Self.short([u]))") } }
            }
            if done.isEmpty {
                notify("Switched, but couldn't unplug the Mac's screens (that needs BetterDisplay Pro). Pick another way under Settings > Monitor.")
            }
            if !done.isEmpty && sweep {
                // An input macOS re-adds right after parking would sit there collecting windows nobody can see.
                // Park any monitor entry that showed up; a nameless new screen (the dock's "Non-PnP" re-add)
                // is only logged: once disconnected, only a physical replug brought it back.
                settle(1.5, 5)
                let monitorUUIDs = transport.connections().compactMap(\.uuid)
                if !before.isEmpty {
                    for u in (displays?.externals() ?? []) where !before.contains(u) && !monitorUUIDs.contains(u) {
                        log.log("screen \(Self.short([u])) appeared after parking (not a monitor entry); left connected")
                    }
                }
                for u in monitorUUIDs where !done.contains(u) {
                    if link.setConnected(uuid: u, false) { done.append(u); log.log("parked late input \(Self.short([u]))") }
                    else { log.log("couldn't park late input \(Self.short([u]))") }
                }
            }
        }
        guard !done.isEmpty else { return }
        do { try ParkRecord(method: setup.parking, mode: mode, uuids: done).save(parkedPath) }
        catch { log.log("couldn't write the park record: \(error)") }
        log.log("parked for \(mode) (\(setup.parking.rawValue)): \(Self.short(done))")
    }

    /// Remember the screens and windows while a Mac input is on screen, so Work can put them back.
    private func saveArrangement() {
        guard setup.parking != .off, let w = windows, setup.isMac(cur.flatMap { profile.input(forRead: $0) }) else { return }
        log.log("displays save: " + w.saveArrangement())
        let r = w.saveWindows()
        log.log("displays windows-save: " + r.message)
        if !r.ok {
            w.requestTrust()
            notify("To put windows back in Work, allow this app under Privacy & Security > Accessibility")
        }
    }

    private func startRestore() {
        guard setup.parking != .off, let w = windows, restore == nil else { return }
        restore = w.startRestore { [log] in log.log("displays restore: " + $0) }
    }

    private func finishRestore() {
        guard let r = restore else { return }
        r.switchDone()
        r.wait()
        restore = nil
    }

    /// Are as many monitor screens online as expected? If not, an input didn't come back (seen: the dock's
    /// HDMI went "Non-PnP" while unplugged and only a physical replug brought it back).
    @discardableResult
    private func checkInputs(_ want: Int) -> Bool {
        guard let d = displays else { return true }
        let have = d.externals().count
        if have >= want { return true }
        let dock = setup.dock.map { " (\(profile.label($0)))" } ?? ""
        log.log("only \(have) of \(want) monitor inputs are back (connections: \(connectionIDs().joined(separator: " "))); replug the dock")
        notify("Only \(have) of \(want) monitor inputs came back. Unplug and replug the dock\(dock), then try again.")
        return false
    }

    /// The dock sometimes hands macOS no EDID (low generic resolution). Log the screens; if one is LOW, save a
    /// snapshot and notify, so the bad state can be compared with good ones.
    private func checkDock(_ step: String, macShown: Bool = true) {
        guard let d = displays else { return }
        let s = d.screens(edid: profile.edid)
        log.log("screens: " + s.lines.joined(separator: "; "))
        if s.low || link?.hasNonPnP() == true {
            log.log("dock screen came back without the monitor's EDID (low resolution)")
            _ = snapshot(step)
            // Both times this was seen on the way to the PC, the next Work lost a Mac screen until a replug.
            notify(macShown ? "Dock screen came back at low resolution. Snapshot saved to ~/Library/Logs/g95nc-diag."
                            : "macOS lost track of the dock's screen. Unplug and replug the dock before switching back to the Mac.")
        }
    }

    private func snapshot(_ label: String) -> String? {
        guard let diag = diagnostics else { return nil }
        var reads: [String] = []
        if let a = active {
            for v in [profile.vcp.input.value, profile.vcp.layout?.value, profile.vcp.panes?.value].compactMap({ $0 }) {
                reads.append("\(hex2(v))=\(transport.read(vcp: v, on: a).map(hex4) ?? "no reply")")
                clock.sleep(0.3)
            }
        }
        let path = diag.snapshot(label: label, connection: active, monitorReads: reads, logTail: log.tail(60))
        if let p = path { log.log("snapshot saved: \(p)") }
        return path
    }
}
