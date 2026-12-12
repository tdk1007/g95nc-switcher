import CoreGraphics
import ColorSync
import Foundation
import G9Core

// EXPERIMENTAL: what the native transport uses instead of BetterDisplay.
//  - DisplayMatcher: which macOS screen (UUID, display id) a monitor connection (dispextN) is, by the EDID
//    numbers both sides report: vendor, product and serial.
//  - NativeLink: "unplug" and "replug" a screen in software by disabling and enabling it with SkyLight's
//    CGSConfigureDisplayEnabled (the private call BetterDisplay's soft-disconnect is built on), and the
//    off/on "reinitialize" of the direct cable after a split.

/// One external connection as the IO registry describes it (AppleCLCD2 DisplayAttributes.ProductAttributes).
public struct RegistryDisplay: Equatable {
    public var dispext: String
    public var vendor: Int
    public var product: Int
    public var serial: Int?
    public init(dispext: String, vendor: Int, product: Int, serial: Int?) {
        self.dispext = dispext; self.vendor = vendor; self.product = product; self.serial = serial
    }
}

/// One screen as CoreGraphics describes it.
public struct ScreenID: Equatable {
    public var displayID: UInt32
    public var uuid: String?
    public var vendor: Int
    public var model: Int
    public var serial: Int
    public init(displayID: UInt32, uuid: String?, vendor: Int, model: Int, serial: Int) {
        self.displayID = displayID; self.uuid = uuid; self.vendor = vendor; self.model = model; self.serial = serial
    }
}

public enum DisplayMatcher {
    /// dispextN -> the screen with the same vendor and product (and serial, when both report one). A
    /// connection whose numbers fit no screen, or more than one, is left out rather than guessed: parking
    /// the wrong screen is worse than not parking.
    public static func match(_ reg: [RegistryDisplay], _ screens: [ScreenID]) -> [String: ScreenID] {
        var out: [String: ScreenID] = [:]
        var used = Set<UInt32>()
        for r in reg {
            let fits = screens.filter { s in
                s.vendor == r.vendor && s.model == r.product && (r.serial == nil || s.serial == 0 || s.serial == r.serial!)
                    && !used.contains(s.displayID)
            }
            guard fits.count == 1, let s = fits.first else { continue }
            out[r.dispext] = s
            used.insert(s.displayID)
        }
        return out
    }

    /// The registry side, read now.
    public static func registryDisplays() -> [RegistryDisplay] {
        var out: [RegistryDisplay] = []
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleCLCD2"), &it) == KERN_SUCCESS else { return out }
        defer { IOObjectRelease(it) }
        while case let e = IOIteratorNext(it), e != 0 {
            defer { IOObjectRelease(e) }
            guard let d = NativeAVTransport.dispext(e), d.hasPrefix("dispext"),
                  let attrs = NativeAVTransport.property(e, "DisplayAttributes") as? [String: Any],
                  let p = attrs["ProductAttributes"] as? [String: Any],
                  let v = (p["LegacyManufacturerID"] as? NSNumber)?.intValue,
                  let m = (p["ProductID"] as? NSNumber)?.intValue else { continue }
            out.append(RegistryDisplay(dispext: d, vendor: v, product: m, serial: (p["SerialNumber"] as? NSNumber)?.intValue))
        }
        return out
    }

    /// The CoreGraphics side: every online external screen.
    public static func screens() -> [ScreenID] {
        CG.online().filter { CGDisplayIsBuiltin($0) == 0 }.map {
            ScreenID(displayID: $0, uuid: CG.uuid($0), vendor: Int(CGDisplayVendorNumber($0)),
                     model: Int(CGDisplayModelNumber($0)), serial: Int(CGDisplaySerialNumber($0)))
        }
    }

    /// Every online display (id, UUID, size, built-in/main/inactive), for `g9 screens`.
    public static func describeOnline() -> [String] { CG.online().map(CG.describe) }

    /// dispextN -> (UUID, display id), for the native transport's connections.
    public static func lookup() -> [String: (String?, UInt32?)] {
        match(registryDisplays(), screens()).mapValues { ($0.uuid, $0.displayID) }
    }
}

/// What NativeLink needs from macOS, so its bookkeeping can be tested without turning real screens off.
public protocol SkyLightBackend: AnyObject {
    var available: Bool { get }
    /// Online display ids (CGGetOnlineDisplayList), built-in included.
    func online() -> [UInt32]
    func isBuiltin(_ id: UInt32) -> Bool
    func uuid(_ id: UInt32) -> String?
    /// ColorSync's id for a UUID. Also answers for screens that are offline, e.g. turned off by
    /// BetterDisplay's soft disconnect. nil = never seen.
    func id(forUUID uuid: String) -> UInt32?
    /// Enable or disable one screen for the login session.
    func configure(_ id: UInt32, _ on: Bool) -> Bool
    func sleep(_ s: Double)
}

public final class MacSkyLight: SkyLightBackend {
    typealias EnableFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    private let enable: EnableFn?

    public init() {
        if let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
           let f = dlsym(h, "CGSConfigureDisplayEnabled") {
            enable = unsafeBitCast(f, to: EnableFn.self)
        } else {
            enable = nil
        }
    }

    public var available: Bool { enable != nil }
    public func online() -> [UInt32] { CG.online() }
    public func isBuiltin(_ id: UInt32) -> Bool { CGDisplayIsBuiltin(id) != 0 }
    public func uuid(_ id: UInt32) -> String? { CG.uuid(id) }

    public func id(forUUID uuid: String) -> UInt32? {
        guard let u = CFUUIDCreateFromString(nil, uuid as CFString) else { return nil }
        let id = CGDisplayGetDisplayIDFromUUID(u)
        return id == 0 ? nil : id
    }

    public func configure(_ id: UInt32, _ on: Bool) -> Bool {
        guard let f = enable else { return false }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return false }
        guard f(cfg, id, on) == .success else { CGCancelDisplayConfiguration(cfg); return false }
        // For the login session: if anything goes wrong, logging out brings every screen back.
        return CGCompleteDisplayConfiguration(cfg, .forSession) == .success
    }

    public func sleep(_ s: Double) { Thread.sleep(forTimeInterval: s) }
}

/// Soft unplug/replug through SkyLight. Remembers the display id of every screen it turned off
/// (stateDir/native-parked.json), because a disabled screen leaves macOS's lists and can only be turned
/// back on by that id. A screen another app turned off (BetterDisplay) is found by ColorSync's UUID -> id
/// lookup instead.
public final class NativeLink: LinkControl {
    let sl: SkyLightBackend
    let path: String
    private let lock = NSLock()

    public init(stateDir: String = Paths.stateDir, backend: SkyLightBackend = MacSkyLight()) {
        path = stateDir + "/native-parked.json"
        sl = backend
    }

    public var available: Bool { sl.available }

    func saved() -> [String: UInt32] {
        guard let d = FileManager.default.contents(atPath: path),
              let m = try? JSONDecoder().decode([String: UInt32].self, from: d) else { return [:] }
        return m
    }

    func save(_ m: [String: UInt32]) {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if m.isEmpty { try? FileManager.default.removeItem(atPath: path); return }
        if let d = try? JSONEncoder().encode(m) { try? d.write(to: URL(fileURLWithPath: path), options: .atomic) }
    }

    func onlineID(_ uuid: String) -> UInt32? { sl.online().first { sl.uuid($0) == uuid } }

    /// Enable or disable one screen. Never the built-in one.
    func configure(_ id: UInt32, _ on: Bool) -> Bool {
        guard sl.available, !sl.isBuiltin(id) else { return false }
        return sl.configure(id, on)
    }

    public func setConnected(uuid: String, _ on: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var m = saved()
        if on {
            if onlineID(uuid) != nil, m[uuid] == nil { return true }   // already on
            // Ours: the id we saved. Not ours (parked by BetterDisplay): ColorSync still knows its id.
            // Online wins over the saved id: another app may have brought it back under a new one.
            guard let id = onlineID(uuid) ?? m[uuid] ?? sl.id(forUUID: uuid) else { return false }
            let ok = configure(id, true)
            if ok { m[uuid] = nil; save(m) }
            return ok
        }
        guard let id = onlineID(uuid) else { return m[uuid] != nil }   // already off (by us) or unknown
        m[uuid] = id
        save(m)                      // remember before turning it off, so a crash can't lose the id
        let ok = configure(id, false)
        if !ok { m[uuid] = nil; save(m) }
        return ok
    }

    public func isConnected(uuid: String) -> Bool? {
        if onlineID(uuid) != nil { return true }
        if saved()[uuid] != nil { return false }
        return nil
    }

    public func connectAll() -> Bool {
        lock.lock(); defer { lock.unlock() }
        var m = saved(), ok = true
        for (u, id) in m { if configure(id, true) { m[u] = nil } else { ok = false } }
        save(m)
        return ok
    }

    /// No BetterDisplay to ask, so: an external screen that reports no vendor (no EDID).
    public func hasNonPnP() -> Bool {
        CG.online().contains { CGDisplayIsBuiltin($0) == 0 && CGDisplayVendorNumber($0) == 0 && !CG.isMirror($0) }
    }

    public func leftOff() -> [String] { saved().keys.filter { isConnected(uuid: $0) == false }.sorted() }

    /// Off, a second, on: the software version of replugging the cable (makes the link renegotiate). The id is
    /// on disk the whole time the screen is off, and stays there if it won't come back on, so `unpark` (or the
    /// next switch) can still find the screen after a failure or a crash.
    public func bounce(uuid: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let id = onlineID(uuid), !sl.isBuiltin(id) else { return false }
        var m = saved()
        m[uuid] = id
        save(m)
        guard configure(id, false) else { m[uuid] = nil; save(m); return false }
        for _ in 1...4 {
            sl.sleep(1)
            if configure(id, true) { m[uuid] = nil; save(m); return true }
        }
        return false
    }

    /// For `g9 screens`: what this link turned off and can turn back on.
    public func parkedSummary() -> [String] {
        saved().sorted { $0.key < $1.key }.map { u, id in
            "\(u.prefix(8)) id \(id): " + (onlineID(u) != nil ? "online again" : "off (turned off by the native transport)")
        }
    }
}
