import Foundation

/// DDC/CI message framing (VESA DDC/CI 1.1) for transports that talk I2C themselves, like the native
/// Apple Silicon IOAVService one. Display at 7-bit address 0x37 (0x6E/0x6F), host 0x51 (0x50 for replies).
public enum DDCPacket {
    public static let displayAddress: UInt8 = 0x37
    public static let hostSubaddress: UInt8 = 0x51

    static func checksum(_ start: UInt8, _ bytes: [UInt8]) -> UInt8 { bytes.reduce(start) { $0 ^ $1 } }

    /// Set VCP Feature: length|0x80, 0x03, code, value hi, value lo, checksum. The checksum covers the
    /// destination (0x6E) and source (0x51) addresses too.
    public static func set(vcp: Int, value: Int) -> [UInt8] {
        let body: [UInt8] = [0x84, 0x03, UInt8(vcp & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
        return body + [checksum(0x6E ^ hostSubaddress, body)]
    }

    /// Get VCP Feature request: 0x82, 0x01, code, checksum.
    public static func get(vcp: Int) -> [UInt8] {
        let body: [UInt8] = [0x82, 0x01, UInt8(vcp & 0xFF)]
        return body + [checksum(0x6E ^ hostSubaddress, body)]
    }

    public struct Reply: Equatable { public var vcp: Int; public var type: Int; public var max: Int; public var current: Int }

    public enum ReplyError: Error, Equatable { case short, notAReply, unsupported, wrongCode(Int), checksum }

    /// Parse a Get VCP Feature reply: 0x6E, 0x88, 0x02, result, code, type, max hi, max lo, cur hi, cur lo,
    /// checksum (XOR with the virtual host address 0x50). The echoed code makes stale replies detectable:
    /// an answer for another code is rejected outright, unlike with a CLI that prints only the number.
    public static func parse(_ b: [UInt8], vcp: Int) -> Result<Reply, ReplyError> {
        guard b.count >= 11 else { return .failure(.short) }
        guard b[0] == 0x6E, b[1] & 0x80 != 0, b[2] == 0x02 else { return .failure(.notAReply) }
        guard b[3] == 0x00 else { return .failure(.unsupported) }
        guard Int(b[4]) == vcp & 0xFF else { return .failure(.wrongCode(Int(b[4]))) }
        guard checksum(0x50, Array(b[0..<10])) == b[10] else { return .failure(.checksum) }
        return .success(Reply(vcp: Int(b[4]), type: Int(b[5]), max: Int(b[6]) << 8 | Int(b[7]),
                              current: Int(b[8]) << 8 | Int(b[9])))
    }

    /// A well-formed reply, for tests and the simulator.
    public static func reply(vcp: Int, current: Int, max: Int = 0xFFFF, type: Int = 0) -> [UInt8] {
        let body: [UInt8] = [0x6E, 0x88, 0x02, 0x00, UInt8(vcp & 0xFF), UInt8(type),
                             UInt8((max >> 8) & 0xFF), UInt8(max & 0xFF), UInt8((current >> 8) & 0xFF), UInt8(current & 0xFF)]
        return body + [checksum(0x50, body)]
    }
}
