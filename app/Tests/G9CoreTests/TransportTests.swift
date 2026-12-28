import XCTest
@testable import G9Core
import G9Mac

final class TransportTests: XCTestCase {
    // The shape `betterdisplaycli get --identifiers` prints: objects separated by "},{", no brackets.
    let identifiers = """
    {
      "UUID" : "00000000-0000-0000-0000-000000000001",
      "deviceType" : "Display",
      "displayID" : "1",
      "name" : "Built-in Display",
      "originalName" : "Color LCD",
      "registryLocation" : "IOService:\\/AppleARMPE\\/arm-io\\/AppleT600xIO\\/disp0@8A000000\\/AppleCLCD2",
      "tagID" : "2"
    },{
      "UUID" : "00000000-0000-0000-0000-0000000000AA",
      "deviceType" : "Display",
      "displayID" : "4",
      "model" : "29651",
      "name" : "Odyssey G95NC",
      "originalName" : "Odyssey G95NC 1",
      "registryLocation" : "IOService:\\/AppleARMPE\\/arm-io\\/AppleT600xIO\\/dispext1@8B000000\\/AppleCLCD2",
      "tagID" : "16"
    },{
      "deviceType" : "DisplayGroup",
      "name" : "Default Group",
      "tagID" : "-1001"
    }
    """

    func testParseIdentifiers() {
        let ids = BetterDisplayTransport.parseIdentifiers(identifiers)
        XCTAssertEqual(ids.count, 3)
        XCTAssertEqual(ids[1]["tagID"], "16")
        XCTAssertEqual(ids[1]["registryLocation"], "IOService:/AppleARMPE/arm-io/AppleT600xIO/dispext1@8B000000/AppleCLCD2")
        XCTAssertEqual(BetterDisplayTransport.parseIdentifiers("[" + identifiers + "]").count, 3)
        XCTAssertEqual(BetterDisplayTransport.parseIdentifiers("").count, 0)
    }

    func testParseValue() {
        XCTAssertEqual(BetterDisplayTransport.parseValue("15\n"), 15)
        XCTAssertEqual(BetterDisplayTransport.parseValue("0x3901"), 0x3901)
        XCTAssertEqual(BetterDisplayTransport.parseValue("something\n\n14593\n"), 14593)
        XCTAssertNil(BetterDisplayTransport.parseValue("Failed."))
        XCTAssertNil(BetterDisplayTransport.parseValue("Error: timed out"))
        XCTAssertNil(BetterDisplayTransport.parseValue(""))
    }

    func testDDCPackets() {
        // Set input (0x60) to DisplayPort (0x0F): matches m1ddc's framing.
        let set = DDCPacket.set(vcp: 0x60, value: 0x0F)
        XCTAssertEqual(set, [0x84, 0x03, 0x60, 0x00, 0x0F, 0x6E ^ 0x51 ^ 0x84 ^ 0x03 ^ 0x60 ^ 0x00 ^ 0x0F] as [UInt8])
        XCTAssertEqual(DDCPacket.get(vcp: 0xE2), [0x82, 0x01, 0xE2, 0x6E ^ 0x51 ^ 0x82 ^ 0x01 ^ 0xE2] as [UInt8])
        let r = DDCPacket.reply(vcp: 0xE2, current: 0x3901)
        XCTAssertEqual(try DDCPacket.parse(r, vcp: 0xE2).get().current, 0x3901)
        // A reply for another code (what the CLI's stale reads are) is rejected outright.
        XCTAssertEqual(DDCPacket.parse(DDCPacket.reply(vcp: 0x60, current: 0x0F), vcp: 0xE2), .failure(.wrongCode(0x60)))
        var bad = r; bad[9] ^= 1
        XCTAssertEqual(DDCPacket.parse(bad, vcp: 0xE2), .failure(.checksum))
        var unsupported = r; unsupported[3] = 1
        XCTAssertEqual(DDCPacket.parse(unsupported, vcp: 0xE2), .failure(.unsupported))
        XCTAssertEqual(DDCPacket.parse([0x6E], vcp: 0xE2), .failure(.short))
    }
}

final class DisplayMatcherTests: XCTestCase {
    let reg = [RegistryDisplay(dispext: "dispext0", vendor: 19501, product: 29648, serial: 7),
               RegistryDisplay(dispext: "dispext1", vendor: 19501, product: 29651, serial: 7)]

    func testEachConnectionFindsItsScreenByVendorProductAndSerial() {
        let screens = [ScreenID(displayID: 3, uuid: "B", vendor: 19501, model: 29651, serial: 7),
                       ScreenID(displayID: 2, uuid: "A", vendor: 19501, model: 29648, serial: 7),
                       ScreenID(displayID: 9, uuid: "X", vendor: 1552, model: 1, serial: 0)]
        let m = DisplayMatcher.match(reg, screens)
        XCTAssertEqual(m["dispext0"]?.uuid, "A")
        XCTAssertEqual(m["dispext1"]?.uuid, "B")
    }

    func testTwoScreensWithTheSameNumbersAreLeftUnmatched() {
        let screens = [ScreenID(displayID: 2, uuid: "A", vendor: 19501, model: 29651, serial: 7),
                       ScreenID(displayID: 3, uuid: "B", vendor: 19501, model: 29651, serial: 7)]
        XCTAssertNil(DisplayMatcher.match(reg, screens)["dispext1"], "never guess which screen to unplug")
    }

    func testADifferentSerialIsAnotherMonitor() {
        let screens = [ScreenID(displayID: 2, uuid: "A", vendor: 19501, model: 29651, serial: 8)]
        XCTAssertNil(DisplayMatcher.match(reg, screens)["dispext1"])
    }

    func testAScreenWithoutASerialStillMatches() {
        let screens = [ScreenID(displayID: 2, uuid: "A", vendor: 19501, model: 29651, serial: 0)]
        XCTAssertEqual(DisplayMatcher.match(reg, screens)["dispext1"]?.displayID, 2)
    }
}
