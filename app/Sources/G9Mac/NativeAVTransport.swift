import Foundation
import G9Core
import IOKit

/// EXPERIMENTAL. DDC straight over Apple Silicon's IOAVService (the m1ddc approach): no BetterDisplay at all,
/// no CLI round trips, and replies carry the VCP code they answer, so stale replies are rejected exactly
/// instead of guessed. Select with `"transport": "native"` (Settings → Advanced).
///
/// How it finds the monitor: every DCPAVServiceProxy with Location = External sits under an
/// `dispextN:dcpav-service-epic` node; the AppleCLCD2 under the same `dispextN` names the product and carries
/// the EDID vendor/product/serial that DisplayMatcher pairs with a CoreGraphics screen (UUID, display id).
/// Parking and the post-split reinitialize go through NativeLink (SkyLight enable/disable).
public final class NativeAVTransport: DDCTransport {
    typealias CreateFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    typealias ReadFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    typealias WriteFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    let match: [String]
    /// dispextN -> (uuid, displayID): DisplayMatcher.lookup by default.
    let lookup: () -> [String: (String?, UInt32?)]
    /// Make a connection's link renegotiate (NativeLink.bounce); nil = not supported.
    let reinit: ((MonitorConnection) -> Bool)?
    private var create: CreateFn?
    private var readI2C: ReadFn?
    private var writeI2C: WriteFn?
    private var services: [String: CFTypeRef] = [:]
    /// Delay between the request and reading the reply (DDC/CI asks for 40 ms).
    public var replyDelay = 0.05

    public init(match: [String], lookup: @escaping () -> [String: (String?, UInt32?)] = DisplayMatcher.lookup,
                reinit: ((MonitorConnection) -> Bool)? = nil) {
        self.match = match; self.lookup = lookup; self.reinit = reinit
        if let h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) {
            create = dlsym(h, "IOAVServiceCreateWithService").map { unsafeBitCast($0, to: CreateFn.self) }
            readI2C = dlsym(h, "IOAVServiceReadI2C").map { unsafeBitCast($0, to: ReadFn.self) }
            writeI2C = dlsym(h, "IOAVServiceWriteI2C").map { unsafeBitCast($0, to: WriteFn.self) }
        }
    }

    public var name: String { "native" }

    public func prepare(log: (String) -> Void) throws {
        #if !arch(arm64)
        throw ConfigError("the native transport needs Apple silicon; use betterdisplay")
        #endif
        guard create != nil, readI2C != nil, writeI2C != nil else {
            throw ConfigError("IOAVService calls not found on this macOS; use betterdisplay")
        }
        log("native DDC (experimental)")
    }

    static func name(_ e: io_registry_entry_t) -> String {
        var buf = [CChar](repeating: 0, count: 128)
        IORegistryEntryGetName(e, &buf)
        return String(cString: buf)
    }

    static func property(_ e: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(e, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    /// dispextN for an entry: the first ancestor whose name looks like "dispext0:..." or "dispext0".
    static func dispext(_ e: io_registry_entry_t) -> String? {
        var cur = e
        IOObjectRetain(cur)
        for _ in 0..<12 {
            let n = name(cur)
            if n.hasPrefix("dispext") || n.hasPrefix("disp0") {
                IOObjectRelease(cur)
                return String(n.split(whereSeparator: { $0 == ":" || $0 == "@" }).first ?? Substring(n))
            }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(cur, kIOServicePlane, &parent) == KERN_SUCCESS else { break }
            IOObjectRelease(cur)
            cur = parent
        }
        IOObjectRelease(cur)
        return nil
    }

    /// Product names of external displays by dispextN (from AppleCLCD2's DisplayAttributes).
    static func productNames() -> [String: String] {
        var out: [String: String] = [:]
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleCLCD2"), &it) == KERN_SUCCESS else { return out }
        defer { IOObjectRelease(it) }
        while case let e = IOIteratorNext(it), e != 0 {
            defer { IOObjectRelease(e) }
            guard let d = dispext(e),
                  let attrs = property(e, "DisplayAttributes") as? [String: Any],
                  let prod = attrs["ProductAttributes"] as? [String: Any],
                  let n = prod["ProductName"] as? String else { continue }
            out[d] = n
        }
        return out
    }

    public func connections() -> [MonitorConnection] {
        guard let create = create else { return [] }
        let names = Self.productNames()
        let ids = lookup()
        let edid = Dictionary(DisplayMatcher.registryDisplays().map { ($0.dispext, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [MonitorConnection] = []
        var found: [String: CFTypeRef] = [:]
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        while case let e = IOIteratorNext(it), e != 0 {
            defer { IOObjectRelease(e) }
            guard (Self.property(e, "Location") as? String) == "External", let d = Self.dispext(e) else { continue }
            let product = names[d] ?? "?"
            guard match.contains(where: { product.localizedCaseInsensitiveContains($0) }) else { continue }
            guard let svc = create(kCFAllocatorDefault, e)?.takeRetainedValue() else { continue }
            found[d] = svc
            out.append(MonitorConnection(id: d, uuid: ids[d]?.0, displayID: ids[d]?.1, name: product, registryLocation: d,
                                         vendor: edid[d]?.vendor, serial: edid[d]?.serial.map(String.init)))
        }
        services = found
        return out.sorted { $0.id < $1.id }
    }

    public func read(vcp: Int, on c: MonitorConnection) -> Int? {
        guard let svc = services[c.id], let w = writeI2C, let r = readI2C else { return nil }
        var req = DDCPacket.get(vcp: vcp)
        guard w(svc, UInt32(DDCPacket.displayAddress), UInt32(DDCPacket.hostSubaddress), &req, UInt32(req.count)) == KERN_SUCCESS
        else { return nil }
        Thread.sleep(forTimeInterval: replyDelay)
        var buf = [UInt8](repeating: 0, count: 12)
        guard r(svc, UInt32(DDCPacket.displayAddress), UInt32(DDCPacket.hostSubaddress), &buf, UInt32(buf.count)) == KERN_SUCCESS
        else { return nil }
        if case let .success(reply) = DDCPacket.parse(buf, vcp: vcp) { return reply.current }
        return nil
    }

    public func write(vcp: Int, value: Int, on c: MonitorConnection) -> (ok: Bool, reply: String) {
        guard let svc = services[c.id], let w = writeI2C else { return (false, "no AV service for \(c.id)") }
        var msg = DDCPacket.set(vcp: vcp, value: value)
        let r = w(svc, UInt32(DDCPacket.displayAddress), UInt32(DDCPacket.hostSubaddress), &msg, UInt32(msg.count))
        return (r == KERN_SUCCESS, r == KERN_SUCCESS ? "" : "IOAVServiceWriteI2C \(r)")
    }

    public func reinitialize(_ c: MonitorConnection) -> Bool { reinit?(c) ?? false }
}
