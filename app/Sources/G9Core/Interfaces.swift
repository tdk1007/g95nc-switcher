import Foundation

// The engine talks to the world only through these, so tests swap in a simulated monitor and clock.

public protocol Clock: AnyObject {
    func now() -> Date
    func sleep(_ seconds: Double)
}

public final class SystemClock: Clock {
    public init() {}
    public func now() -> Date { Date() }
    public func sleep(_ seconds: Double) { if seconds > 0 { Thread.sleep(forTimeInterval: seconds) } }
}

/// One connection of the monitor as the Mac sees it. The monitor shows up once per cable; usually only
/// the direct cable answers DDC (a dock blocks it).
public struct MonitorConnection: Equatable, Codable {
    /// Transport-specific handle (BetterDisplay tagID, IORegistry entry id, ...). Can change on a re-add.
    public var id: String
    public var uuid: String?
    public var displayID: UInt32?
    public var name: String
    public var registryLocation: String?
    /// From the EDID, to tell this monitor from another one. The serial is the same on every cable of one
    /// monitor; it's only compared, never logged or saved.
    public var vendor: Int?
    public var serial: String?

    public init(id: String, uuid: String? = nil, displayID: UInt32? = nil, name: String, registryLocation: String? = nil,
                vendor: Int? = nil, serial: String? = nil) {
        self.id = id; self.uuid = uuid; self.displayID = displayID; self.name = name; self.registryLocation = registryLocation
        self.vendor = vendor; self.serial = serial
    }
}

/// Sends and reads DDC/CI (VCP) codes.
public protocol DDCTransport: AnyObject {
    var name: String { get }
    /// Get ready (e.g. start BetterDisplay). Throws if this transport can't work here.
    func prepare(log: (String) -> Void) throws
    /// The monitor's connections, in the order to try them.
    func connections() -> [MonitorConnection]
    /// nil = no reply.
    func read(vcp: Int, on c: MonitorConnection) -> Int?
    /// Returns the transport's reply text for the log (empty if none); false = the write failed outright.
    func write(vcp: Int, value: Int, on c: MonitorConnection) -> (ok: Bool, reply: String)
    /// Make the link renegotiate (the black-pane fix). false = not supported or failed.
    func reinitialize(_ c: MonitorConnection) -> Bool
}

/// Soft unplug/replug of a display by UUID (BetterDisplay Pro), for parking.
public protocol LinkControl: AnyObject {
    func setConnected(uuid: String, _ on: Bool) -> Bool
    /// true on, false off, nil unknown (e.g. an identity it no longer knows).
    func isConnected(uuid: String) -> Bool?
    func connectAll() -> Bool
    /// A display came back as BetterDisplay "Non-PnP" (no EDID).
    func hasNonPnP() -> Bool
    /// Screens this link turned off itself that are still off, whether or not a park record names them
    /// (a reinitialize that failed or was cut short leaves no park record).
    func leftOff() -> [String]
}

public extension LinkControl {
    func leftOff() -> [String] { [] }
}

/// macOS's view of the screens.
public protocol Displays: AnyObject {
    /// UUIDs of the online external displays.
    func externals() -> [String]
    /// The external displays as sorted "uuid8:WxH" words; changes whenever macOS drops or re-adds one.
    func snapshot() -> String
    func hasBuiltin() -> Bool
    /// The Mac's screens are asleep (DDC and reconnects fail then).
    func asleep() -> Bool
    /// Wake the screens and keep them awake until the returned closure is called.
    func keepAwake() -> () -> Void
    /// Wait until no display change for `quiet` s, at most `max` s. false = still changing.
    func waitQuiet(_ quiet: Double, max: Double) -> Bool
    /// After a layout change: wait for macOS to drop and re-add the monitor (snapshot differs from `from`,
    /// at least as many screens back, still for `quiet` s). Gives up after `dropWithin` s if nothing changes,
    /// or `backWithin` s once it has. Returns a line for the log; nil = nothing changed.
    /// Wait for macOS to drop and re-add the monitor after a layout write. `probe(elapsed)` is called about
    /// every 0.1 s while no display change has started; returning true ends the wait early.
    func waitForChange(from: String, dropWithin: Double, quiet: Double, backWithin: Double,
                       probe: ((Double) -> Bool)?) -> String?
    /// One line per external screen and whether any came back without the monitor's EDID.
    func screens(edid: Profile.EDID?) -> (lines: [String], low: Bool)
    /// Mirror parking (public CoreGraphics). Exactly these display ids mirror the built-in screen; [] = none.
    func mirror(_ displayIDs: [UInt32]) -> Bool
}

/// Saves where screens and windows were, and puts them back (Accessibility).
public protocol WindowKeeper: AnyObject {
    func saveArrangement() -> String
    /// false = no Accessibility permission.
    func saveWindows() -> (ok: Bool, message: String)
    func requestTrust()
    /// Start putting screens and windows back as soon as they return; runs alongside the switch.
    func startRestore(log: @escaping (String) -> Void) -> RestoreSession
    /// Before a restore asked for by hand: bring back the last saved positions if a switch used them up.
    func prepareManualRestore()
}

public extension WindowKeeper {
    func prepareManualRestore() {}
}

public protocol RestoreSession: AnyObject {
    /// The monitor work is done; the session stops a few quiet seconds later.
    func switchDone()
    func wait()
}

public protocol Notifier: AnyObject { func notify(_ message: String) }

public protocol ActionRunner: AnyObject {
    /// Run a scene action; returns a line for the log.
    func run(_ action: Scene.Action) -> String
}

public protocol Diagnostics: AnyObject {
    /// Save a read-only snapshot for troubleshooting; returns the file path.
    func snapshot(label: String, connection: MonitorConnection?, monitorReads: [String], logTail: [String]) -> String?
}

// MARK: - Events (Home Assistant & co. follow along)

public struct SwitchEvent: Codable, Equatable {
    public enum Kind: String, Codable { case started, finished, failed, busy, unparked }
    /// manual (menu, CLI, URL, Shortcuts, API) or auto (a trigger rule).
    public enum Origin: String, Codable { case manual, auto }
    public var kind: Kind
    public var origin: Origin?
    public var command: String
    public var mode: String?
    public var scene: String?
    public var message: String?
    public var seconds: Double?
    public var time: String

    public init(kind: Kind, command: String, mode: String? = nil, scene: String? = nil, message: String? = nil,
                seconds: Double? = nil, time: Date = Date(), origin: Origin? = nil) {
        self.kind = kind; self.origin = origin; self.command = command; self.mode = mode; self.scene = scene; self.message = message
        self.seconds = seconds
        self.time = ISO8601DateFormatter().string(from: time)
    }
}

public protocol EventSink: AnyObject { func emit(_ e: SwitchEvent) }

// MARK: - Do-nothing defaults

public final class SilentNotifier: Notifier { public init() {}; public func notify(_ m: String) {} }

public final class MultiSink: EventSink {
    public var sinks: [EventSink]
    public init(_ s: [EventSink] = []) { sinks = s }
    public func emit(_ e: SwitchEvent) { sinks.forEach { $0.emit(e) } }
}

// MARK: - Log

/// Millisecond timestamps, so the log shows where a switch spends its time. Thread-safe.
public final class Logger {
    public let path: String?
    public var echo: Bool
    private let clock: Clock
    private let lock = NSLock()
    private var recent: [String] = []
    private let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    public init(path: String?, echo: Bool = false, clock: Clock = SystemClock()) {
        self.path = path; self.echo = echo; self.clock = clock
        if let p = path {
            try? FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent,
                                                     withIntermediateDirectories: true)
        }
    }

    public func log(_ message: String) {
        let line = fmt.string(from: clock.now()) + " " + message
        lock.lock(); defer { lock.unlock() }
        recent.append(line)
        if recent.count > 400 { recent.removeFirst(recent.count - 400) }
        if echo { FileHandle.standardError.write((line + "\n").data(using: .utf8)!) }
        guard let p = path else { return }
        if let h = FileHandle(forWritingAtPath: p) {
            h.seekToEndOfFile(); h.write((line + "\n").data(using: .utf8)!); try? h.close()
        } else {
            try? (line + "\n").write(toFile: p, atomically: false, encoding: .utf8)
        }
    }

    /// The last n lines this process logged.
    public func tail(_ n: Int) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return Array(recent.suffix(n))
    }
}
