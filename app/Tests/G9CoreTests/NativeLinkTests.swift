import XCTest
import G9Core
@testable import G9Mac

/// A pretend macOS: screens by id, which are on, and what ColorSync remembers.
final class FakeSkyLight: SkyLightBackend {
    var available = true
    var screens: [UInt32: String] = [1: "BUILTIN", 2: "AAAA", 3: "BBBB"]   // id -> uuid
    var enabled: Set<UInt32> = [1, 2, 3]
    /// Disabled screens still listed online (if macOS turns out to keep them there).
    var disabledStayOnline = false
    var calls: [(UInt32, Bool)] = []
    var failNext = false
    /// How many of the next turn-ons fail.
    var failEnables = 0
    /// Runs in every sleep (to look at the state halfway through a bounce).
    var onSleep: () -> Void = {}

    func online() -> [UInt32] { screens.keys.sorted().filter { disabledStayOnline || enabled.contains($0) } }
    func isBuiltin(_ id: UInt32) -> Bool { id == 1 }
    func uuid(_ id: UInt32) -> String? { screens[id] }
    func id(forUUID uuid: String) -> UInt32? { screens.first { $0.value == uuid }?.key }
    func configure(_ id: UInt32, _ on: Bool) -> Bool {
        calls.append((id, on))
        if failNext { failNext = false; return false }
        if on && failEnables > 0 { failEnables -= 1; return false }
        if on { enabled.insert(id) } else { enabled.remove(id) }
        return true
    }
    func sleep(_ s: Double) { onSleep() }
}

final class NativeLinkTests: XCTestCase {
    func make() -> (NativeLink, FakeSkyLight) {
        let sl = FakeSkyLight()
        return (NativeLink(stateDir: Fixtures.tempDir(), backend: sl), sl)
    }

    func testParkRemembersTheIdAndUnparkUsesIt() {
        let (nl, sl) = make()
        XCTAssertTrue(nl.setConnected(uuid: "AAAA", false))
        XCTAssertFalse(sl.enabled.contains(2))
        XCTAssertEqual(nl.saved(), ["AAAA": 2], "kept on disk: a disabled screen leaves macOS's lists")
        XCTAssertEqual(nl.isConnected(uuid: "AAAA"), false)
        XCTAssertTrue(nl.setConnected(uuid: "AAAA", true))
        XCTAssertTrue(sl.enabled.contains(2))
        XCTAssertEqual(nl.saved(), [:])
        XCTAssertEqual(nl.isConnected(uuid: "AAAA"), true)
    }

    func testParkingTwiceIsFineAndTheIdSurvives() {
        let (nl, _) = make()
        XCTAssertTrue(nl.setConnected(uuid: "AAAA", false))
        XCTAssertTrue(nl.setConnected(uuid: "AAAA", false), "already off by us counts as done")
        XCTAssertEqual(nl.saved(), ["AAAA": 2])
    }

    func testAFailedDisableIsNotRemembered() {
        let (nl, sl) = make()
        sl.failNext = true
        XCTAssertFalse(nl.setConnected(uuid: "AAAA", false))
        XCTAssertEqual(nl.saved(), [:])
    }

    func testNeverTheBuiltInScreen() {
        let (nl, sl) = make()
        XCTAssertFalse(nl.setConnected(uuid: "BUILTIN", false))
        XCTAssertTrue(sl.calls.isEmpty, "the built-in screen is never sent to SkyLight")
        XCTAssertFalse(nl.bounce(uuid: "BUILTIN"))
        XCTAssertTrue(sl.calls.isEmpty)
    }

    func testAScreenParkedByAnotherAppIsTurnedBackOnByItsColorSyncId() {
        // BetterDisplay turned BBBB off: it's not in our file and not online, but ColorSync knows its id.
        let (nl, sl) = make()
        sl.enabled.remove(3)
        XCTAssertNil(nl.isConnected(uuid: "BBBB"))
        XCTAssertTrue(nl.setConnected(uuid: "BBBB", true))
        XCTAssertTrue(sl.enabled.contains(3))
    }

    func testAScreenNobodyKnowsCantBeTurnedOn() {
        let (nl, _) = make()
        XCTAssertFalse(nl.setConnected(uuid: "CCCC", true))
        XCTAssertNil(nl.isConnected(uuid: "CCCC"))
    }

    func testConnectAllTurnsOnOnlyWhatWeTurnedOff() {
        let (nl, sl) = make()
        _ = nl.setConnected(uuid: "AAAA", false)
        sl.enabled.remove(3)   // someone else's
        XCTAssertTrue(nl.connectAll())
        XCTAssertTrue(sl.enabled.contains(2))
        XCTAssertFalse(sl.enabled.contains(3))
        XCTAssertEqual(nl.saved(), [:])
    }

    func testBounceIsOffThenOn() {
        let (nl, sl) = make()
        XCTAssertTrue(nl.bounce(uuid: "AAAA"))
        XCTAssertEqual(sl.calls.map { "\($0.0)\($0.1 ? "on" : "off")" }, ["2off", "2on"])
        XCTAssertEqual(nl.saved(), [:], "a bounce isn't parking")
    }

    func testBounceKeepsTheIdOnDiskWhileTheScreenIsOff() {
        // If the app dies in that second, the next `unpark` finds the screen by this id.
        let (nl, sl) = make()
        var during: [[String: UInt32]] = []
        sl.onSleep = { during.append(nl.saved()) }
        XCTAssertTrue(nl.bounce(uuid: "AAAA"))
        XCTAssertEqual(during, [["AAAA": 2]])
        XCTAssertEqual(nl.saved(), [:])
    }

    func testBounceRetriesTheTurnOn() {
        let (nl, sl) = make()
        sl.failEnables = 2
        XCTAssertTrue(nl.bounce(uuid: "AAAA"))
        XCTAssertTrue(sl.enabled.contains(2))
        XCTAssertEqual(nl.saved(), [:])
        XCTAssertEqual(nl.leftOff(), [])
    }

    func testBounceThatNeverComesBackIsRememberedAndRecoverable() {
        let (nl, sl) = make()
        sl.failEnables = 99
        XCTAssertFalse(nl.bounce(uuid: "AAAA"))
        XCTAssertFalse(sl.enabled.contains(2))
        XCTAssertEqual(nl.leftOff(), ["AAAA"])
        sl.failEnables = 0
        XCTAssertTrue(nl.setConnected(uuid: "AAAA", true))
        XCTAssertTrue(sl.enabled.contains(2))
        XCTAssertEqual(nl.leftOff(), [])
    }

    func testBounceWhoseTurnOffFailsRemembersNothing() {
        let (nl, sl) = make()
        sl.failNext = true
        XCTAssertFalse(nl.bounce(uuid: "AAAA"))
        XCTAssertTrue(sl.enabled.contains(2))
        XCTAssertEqual(nl.saved(), [:])
    }

    func testAScreenBroughtBackUnderANewIdUsesTheNewOne() {
        let (nl, sl) = make()
        _ = nl.setConnected(uuid: "AAAA", false)
        sl.screens[2] = nil; sl.screens[7] = "AAAA"; sl.enabled.insert(7)   // BetterDisplay reconnected it
        XCTAssertTrue(nl.setConnected(uuid: "AAAA", true))
        XCTAssertEqual(sl.calls.last?.0, 7)
        XCTAssertEqual(nl.saved(), [:])
    }

    func testUnavailableSkyLightDoesNothing() {
        let (nl, sl) = make()
        sl.available = false
        XCTAssertFalse(nl.setConnected(uuid: "AAAA", false))
        XCTAssertTrue(sl.calls.isEmpty)
    }
}
