import Foundation
import G9Core

/// Time that passes only when someone sleeps, so a 40-second switch runs in microseconds.
public final class VirtualClock: Clock {
    public private(set) var t: Double = 0
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private var listeners: [() -> Void] = []
    public init() {}
    public func now() -> Date { base.addingTimeInterval(t) }
    public func sleep(_ seconds: Double) {
        t += max(0, seconds)
        listeners.forEach { $0() }
    }
    public func onAdvance(_ f: @escaping () -> Void) { listeners.append(f) }
}

/// How the simulated monitor misbehaves. Defaults = the G95NC on firmware 1009.2 on a good day.
public struct MockBehavior {
    /// "1009.2" (split works, reads 0x11/0x12) or "1008.2" (no split, reads 0x05/0x06).
    public var firmware = "1009.2"
    /// Read numbers (1-based, counting every read) that return the previous reply instead (stale reads).
    public var staleReads: Set<Int> = []
    /// The next N pane writes are ignored.
    public var ignorePaneWrites = 0
    /// The next N input (0x60) writes are ignored.
    public var ignoreInputWrites = 0
    /// A pane write sooner than paneSettle after the previous accepted one is ignored (true to the monitor).
    public var refuseFastPaneWrites = true
    public var paneSettle = 4.0
    /// After a layout change macOS drops the monitor after `drop` s and re-adds it after `back` s.
    public var splitOnDrop = 9.0, splitOnBack = 12.0
    public var splitOffDrop = 1.5, splitOffBack = 5.0
    /// False: a layout change leaves macOS's displays alone (often true on 1009.2 in late 2026).
    public var layoutDropsDisplays = true
    /// Re-added connections get new ids (BetterDisplay tagIDs) and UUIDs.
    public var newIDsOnReadd = true
    /// Only the dock's connection drops and comes back; the direct one stays (seen on some afternoons).
    public var readdOnlyDock = false
    /// Extra seconds before the dock's connection comes back, or never.
    public var dockLate = 0.0
    public var dockNeverReturns = false
    /// Reconnecting a parked input "succeeds" but nothing happens (screens asleep).
    public var reconnectFails = false
    /// A re-added screen comes back switched off, though nobody parked it (seen live 2026-12-11).
    public var readdSwitchedOff = false
    /// A reinitialize turns the screen off and can't turn it back on.
    public var reinitializeFails = false
    /// The dock's screen came back without EDID ("Non-PnP").
    public var nonPnPDock = false
    /// The Mac's screens are asleep at the start.
    public var asleep = false
    public var lidClosed = false
    public init() {}
}

/// A simulated G95NC behind two cables: the direct one answers DDC, the dock's never does. Implements the
/// DDC transport, BetterDisplay-style link control and (with MockDisplays) macOS's view of the screens.
public final class MockMonitor: DDCTransport, LinkControl {
    public struct State: Equatable, CustomStringConvertible {
        /// E2 read value: 0x3900 single, 0x390E single (last split PIP), 0x3901 split, 0x390F PIP.
        public var layout: Int
        /// Full-screen source and pane sources, E3 numbering: 0 HDMI 1, 1 HDMI 2, 2 HDMI 3, 16 DisplayPort.
        public var main: Int, left: Int, right: Int
        public var lastPIP: Bool
        public init(layout: Int, main: Int, left: Int, right: Int, lastPIP: Bool = false) {
            self.layout = layout; self.main = main; self.left = left; self.right = right; self.lastPIP = lastPIP
        }
        public static let personal = State(layout: 0x3900, main: 16, left: 16, right: 1)
        public static let work = State(layout: 0x3901, main: 0, left: 0, right: 1)
        public static let mixed = State(layout: 0x3901, main: 16, left: 16, right: 0)
        public static let singleHDMI2 = State(layout: 0x3900, main: 1, left: 1, right: 0)
        public static let remembersPIP = State(layout: 0x390E, main: 16, left: 16, right: 1, lastPIP: true)
        public static func named(_ s: String) -> State? {
            ["personal": personal, "work": work, "mixed": mixed, "single-hdmi2": singleHDMI2, "pip": remembersPIP][s]
        }
        public var description: String {
            "layout=\(hex4(layout)) main=\(main) left=\(left) right=\(right)\(lastPIP ? " lastPIP" : "")"
        }
    }

    public struct Conn {
        public var input: Int          // pane-source code of the input this cable is plugged into
        public var answersDDC: Bool
        public var id: Int
        public var uuid: String
        public var softConnected = true
        public var online = true
    }

    public var state: State
    public var behavior: MockBehavior
    public var conns: [Conn]
    public let clock: VirtualClock
    /// Every DDC write, in g95nc.sh test format: "set 0xE2=0x0001".
    public private(set) var writes: [String] = []
    /// Writes, link changes and window steps in order, to check the order of operations.
    public var journal: [String] = []
    public private(set) var reads = 0
    public private(set) var reinitialized = 0
    /// Screens a failed reinitialize left off.
    private var stuckOff: Set<String> = []
    private var lastReply: Int?
    private var lastPaneWrite: Double = -100
    private var pending: [(Double, () -> Void)] = []
    private var nextID: Int
    private var generation = 0

    public init(state: State, behavior: MockBehavior = MockBehavior(), clock: VirtualClock,
                direct: Int = 1, dock: Int? = 0, firstID: Int = 20) {
        self.state = state; self.behavior = behavior; self.clock = clock
        nextID = firstID + 1
        var c: [Conn] = []
        if let d = dock { c.append(Conn(input: d, answersDDC: false, id: firstID + 100, uuid: "")) }
        c.append(Conn(input: direct, answersDDC: true, id: firstID, uuid: ""))
        conns = c
        for i in conns.indices { conns[i].uuid = uuidFor(conns[i]) }
        clock.onAdvance { [weak self] in self?.tick() }
    }

    private func split(_ l: Int) -> Bool { (l & 0xFF) >= 1 && (l & 0xFF) <= 9 }

    private func uuidFor(_ c: Conn) -> String {
        let kind = split(state.layout) ? "SPLIT" : "FULL"
        let name = ["HDMI1", "HDMI2", "HDMI3"][safe: c.input] ?? "IN\(c.input)"
        return "MOCK-\(name)-\(kind)-\(generation)"
    }

    /// Apply re-adds and drops whose time has come.
    public func tick() {
        let now = clock.t
        let due = pending.filter { $0.0 <= now }
        pending.removeAll { $0.0 <= now }
        due.forEach { $0.1() }
    }

    private func schedule(after s: Double, _ f: @escaping () -> Void) { pending.append((clock.t + s, f)) }

    /// A layout change: macOS drops the monitor and re-adds it, maybe under new ids and UUIDs.
    private func layoutChanged(on: Bool) {
        guard behavior.layoutDropsDisplays else { return }
        let drop = on ? behavior.splitOnDrop : behavior.splitOffDrop
        let back = on ? behavior.splitOnBack : behavior.splitOffBack
        for i in conns.indices where !behavior.readdOnlyDock || !conns[i].answersDDC {
            schedule(after: drop) { [weak self] in self?.conns[i].online = false }
            let isDock = !conns[i].answersDDC
            if isDock && behavior.dockNeverReturns { continue }
            schedule(after: back + (isDock ? behavior.dockLate : 0)) { [weak self] in
                guard let self = self else { return }
                self.conns[i].online = true
                if self.behavior.newIDsOnReadd {
                    self.generation += 1
                    self.conns[i].id = self.nextID; self.nextID += 1
                    self.conns[i].uuid = self.uuidFor(self.conns[i])
                }
                if self.behavior.readdSwitchedOff { self.conns[i].softConnected = false }
            }
        }
    }

    // MARK: DDCTransport

    public var name: String { "mock" }
    public func prepare(log: (String) -> Void) throws {}

    public func connections() -> [MonitorConnection] {
        tick()
        // BetterDisplay goes on listing a screen the re-add left switched off; reads on it just fail.
        return conns.filter { $0.online && ($0.softConnected || behavior.readdSwitchedOff) }.map {
            MonitorConnection(id: String($0.id), uuid: $0.uuid, displayID: UInt32($0.id), name: "Odyssey G95NC",
                              vendor: vendor, serial: "MOCK-1")
        } + otherMonitors
    }

    /// The maker this monitor reports, and any further monitors that pass the name filter.
    public var vendor = 19501
    public var otherMonitors: [MonitorConnection] = []

    private func conn(_ c: MonitorConnection) -> Conn? {
        conns.first { String($0.id) == c.id && $0.online && $0.softConnected }
    }

    private func inputRead(_ src: Int) -> Int {
        if behavior.firmware == "1008.2" { return [0: 0x05, 1: 0x06, 16: 0x0F][src] ?? 0 }
        return [0: 0x11, 1: 0x12, 16: 0x0F][src] ?? 0
    }

    public func read(vcp: Int, on c: MonitorConnection) -> Int? {
        tick()
        reads += 1
        guard let k = conn(c), k.answersDDC else { return nil }
        if behavior.staleReads.contains(reads), let last = lastReply { return last }
        var v: Int?
        switch vcp {
        case 0x60: v = inputRead(split(state.layout) ? state.left : state.main)
        case 0xE2: v = behavior.firmware == "1008.2" ? nil : state.layout
        case 0xE3: v = behavior.firmware == "1008.2" ? nil : (state.left << 8) | state.right
        case 0x10: v = 50
        default: v = nil
        }
        if v != nil { lastReply = v }
        return v
    }

    public func write(vcp: Int, value: Int, on c: MonitorConnection) -> (ok: Bool, reply: String) {
        tick()
        guard let k = conn(c), k.answersDDC else { return (false, "Failed.") }
        let entry = String(format: "set 0x%02X=0x%04X", vcp, value)
        writes.append(entry); journal.append(entry)
        switch vcp {
        case 0x60:
            if behavior.ignoreInputWrites > 0 { behavior.ignoreInputWrites -= 1; break }
            if let s = [0x05: 0, 0x06: 1, 0x0F: 16][value] { state.main = s; state.left = s }
        case 0xE2:
            guard behavior.firmware != "1008.2" else { break }
            let was = state.layout
            switch value {
            case 0x00:
                state.layout = state.lastPIP ? 0x390E : 0x3900; state.main = state.left
            case 0x01:
                state.layout = state.lastPIP ? 0x390F : 0x3901; state.left = state.main
            case 0x10:
                state.layout = 0x390F; state.lastPIP = true; state.left = state.main
            default: break
            }
            if was != state.layout { layoutChanged(on: split(state.layout) || state.layout == 0x390F) }
        case 0xE3:
            guard behavior.firmware != "1008.2" else { break }
            if behavior.ignorePaneWrites > 0 { behavior.ignorePaneWrites -= 1; journal.append("(ignored)"); break }
            if behavior.refuseFastPaneWrites && clock.t - lastPaneWrite < behavior.paneSettle {
                journal.append("(too soon, ignored)"); break
            }
            lastPaneWrite = clock.t
            let pane = value >> 8, src = value & 0xFF
            // A source already showing in the other pane is refused.
            if pane == 0 && src != state.right { state.left = src; state.main = src }
            else if pane == 1 && src != state.left { state.right = src }
        default: break
        }
        return (true, "")
    }

    public func reinitialize(_ c: MonitorConnection) -> Bool {
        reinitialized += 1
        journal.append("reinitialize \(c.id)")
        if behavior.reinitializeFails, let i = conns.firstIndex(where: { String($0.id) == c.id }) {
            conns[i].softConnected = false   // turned off, and the turn-on half didn't take
            stuckOff.insert(conns[i].uuid)
            return false
        }
        return true
    }

    // MARK: LinkControl

    public func setConnected(uuid: String, _ on: Bool) -> Bool {
        guard let i = conns.firstIndex(where: { $0.uuid == uuid }) else { return false }
        journal.append("\(on ? "connect" : "disconnect") \(uuid)")
        if on && behavior.reconnectFails { return true }
        conns[i].softConnected = on
        return true
    }

    public func isConnected(uuid: String) -> Bool? { conns.first { $0.uuid == uuid }?.softConnected }

    public func connectAll() -> Bool {
        journal.append("connect all")
        if behavior.reconnectFails { return true }
        for i in conns.indices { conns[i].softConnected = true }
        return true
    }

    public func hasNonPnP() -> Bool { behavior.nonPnPDock }

    public func leftOff() -> [String] { stuckOff.filter { isConnected(uuid: $0) == false }.sorted() }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// macOS's view of the simulated monitor's screens.
public final class MockDisplays: Displays {
    public let monitor: MockMonitor
    public var mirrored: [UInt32] = []
    public private(set) var wakes = 0

    public init(_ m: MockMonitor) { monitor = m }

    public func externals() -> [String] {
        monitor.tick()
        return monitor.conns.filter { $0.online && $0.softConnected }.map(\.uuid)
    }

    public func snapshot() -> String {
        externals().map { String($0.prefix(14)) + ":3840x2160" }.sorted().joined(separator: " ")
    }

    public func hasBuiltin() -> Bool { !monitor.behavior.lidClosed }
    public func asleep() -> Bool { monitor.behavior.asleep }

    public func keepAwake() -> () -> Void {
        wakes += 1
        monitor.journal.append("wake")
        monitor.behavior.asleep = false
        return { [weak self] in self?.monitor.journal.append("awake released") }
    }

    public func waitQuiet(_ quiet: Double, max: Double) -> Bool {
        DisplayWaits.quiet(quiet, max: max, clock: monitor.clock, snapshot: snapshot)
    }

    public func waitForChange(from: String, dropWithin: Double, quiet: Double, backWithin: Double,
                              probe: ((Double) -> Bool)?) -> String? {
        DisplayWaits.change(from: from, dropWithin: dropWithin, quiet: quiet, backWithin: backWithin,
                            clock: monitor.clock, snapshot: snapshot, probe: probe)
    }

    public func screens(edid: Profile.EDID?) -> (lines: [String], low: Bool) {
        let low = monitor.behavior.nonPnPDock
        let lines = externals().map { "\($0) 3840x2160 vendor=19501 OK" } + (low ? ["NONPNP 1024x768 vendor=0 LOW"] : [])
        return (lines, low)
    }

    public func mirror(_ displayIDs: [UInt32]) -> Bool {
        mirrored = displayIDs
        monitor.journal.append(displayIDs.isEmpty ? "mirror off" : "mirror \(displayIDs.map(String.init).joined(separator: " "))")
        return true
    }
}

/// Records what would happen to windows, in the monitor's journal.
public final class MockWindowKeeper: WindowKeeper {
    public let monitor: MockMonitor
    public var trusted = true
    public init(_ m: MockMonitor) { monitor = m }
    public func saveArrangement() -> String { monitor.journal.append("save arrangement"); return "saved 3 displays" }
    public func saveWindows() -> (ok: Bool, message: String) {
        monitor.journal.append("save windows")
        return trusted ? (true, "saved 5 windows on external screens") : (false, "no Accessibility permission; windows not saved")
    }
    public func requestTrust() { monitor.journal.append("ask for Accessibility") }
    public func startRestore(log: @escaping (String) -> Void) -> RestoreSession {
        monitor.journal.append("restore start")
        return Session(monitor, log)
    }
    final class Session: RestoreSession {
        let m: MockMonitor; let log: (String) -> Void
        init(_ m: MockMonitor, _ log: @escaping (String) -> Void) { self.m = m; self.log = log }
        func switchDone() { m.journal.append("restore switch done") }
        func wait() { log("+0.0s windows back: moved 5"); m.journal.append("restore done") }
    }
}

public final class RecordingNotifier: Notifier {
    public private(set) var messages: [String] = []
    public init() {}
    public func notify(_ m: String) { messages.append(m) }
}

public final class RecordingSink: EventSink {
    public private(set) var events: [SwitchEvent] = []
    public init() {}
    public func emit(_ e: SwitchEvent) { events.append(e) }
}

public final class RecordingActions: ActionRunner {
    public let monitor: MockMonitor
    public init(_ m: MockMonitor) { monitor = m }
    public func run(_ a: Scene.Action) -> String { monitor.journal.append("action \(a.summary)"); return "ran \(a.summary)" }
}

/// Everything wired up against the simulated monitor: for tests and `g9 --mock`.
public final class MockRig {
    public let clock = VirtualClock()
    public let monitor: MockMonitor
    public let displays: MockDisplays
    public let windows: MockWindowKeeper
    public let notifier = RecordingNotifier()
    public let sink = RecordingSink()
    public let switcher: Switcher
    public let log: Logger

    public init(setup: Setup, state: MockMonitor.State, behavior: MockBehavior = MockBehavior(), stateDir: String,
                logPath: String? = nil, echo: Bool = false) {
        let direct = setup.profile.inputs[setup.direct]?.pane?.value ?? 1
        let dock = setup.dock.flatMap { setup.profile.inputs[$0]?.pane?.value }
        monitor = MockMonitor(state: state, behavior: behavior, clock: clock, direct: direct, dock: dock)
        displays = MockDisplays(monitor)
        windows = MockWindowKeeper(monitor)
        log = Logger(path: logPath, echo: echo, clock: clock)
        switcher = Switcher(setup: setup, transport: monitor, link: monitor, displays: displays, windows: windows,
                            notifier: notifier, events: sink, actions: RecordingActions(monitor), diagnostics: nil,
                            log: log, clock: clock, stateDir: stateDir)
    }
}

/// Sensor values for the automatic-switch guards.
public final class MockSensors: AutoSensors {
    public var idle: Double?
    public var call: Bool?
    public init(idle: Double? = 600, call: Bool? = false) { self.idle = idle; self.call = call }
    public func macIdleSeconds() -> Double? { idle }
    public func inCall() -> Bool? { call }
}

/// Answers the countdown with `allow`, and records what it was asked.
public final class MockCountdown: AutoCountdown {
    public var allow = true
    public private(set) var asked: [String] = []
    public init(allow: Bool = true) { self.allow = allow }
    public func confirm(_ message: String, seconds: Double) -> Bool { asked.append(message); return allow }
}
