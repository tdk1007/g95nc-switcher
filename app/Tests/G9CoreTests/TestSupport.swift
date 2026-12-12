import XCTest
@testable import G9Core
import G9Mock

enum Fixtures {
    /// The shipped profile, without the layout probe unless asked: the parity cases replay g95nc.sh, which
    /// always waits for macOS (LayoutProbeTests covers the probe).
    static func profile(_ id: String = "samsung-g95nc-1009.2", probe: Bool = false) -> Profile {
        var p = try! ProfileStore.load(id: id, paths: [ProfileStore.sourceProfiles])
        if !probe { p.timing.layoutProbe = nil }
        return p
    }

    /// Settings the way g95nc.sh takes them (G95NC_* variables), through the legacy importer.
    static func setup(_ env: [String: String] = [:], parking: String = "off", profile: String = "samsung-g95nc-1009.2") throws -> Setup {
        var c = LegacyConfig.parse("", env: env)
        if c.parking == nil { c.parking = Config.Parking(method: parking) }
        return try Setup(profile: Fixtures.profile(profile), config: c)
    }

    static func tempDir() -> String {
        let d = NSTemporaryDirectory() + "g9tests-" + UUID().uuidString
        try! FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        return d
    }

    static func rig(_ state: MockMonitor.State, env: [String: String] = [:], parking: String = "off",
                    behavior: MockBehavior = MockBehavior(), profile: String = "samsung-g95nc-1009.2") throws -> MockRig {
        let r = MockRig(setup: try setup(env, parking: parking, profile: profile), state: state, behavior: behavior,
                        stateDir: tempDir(), echo: ProcessInfo.processInfo.environment["G9_TEST_LOG"] != nil)
        r.switcher.pid = Int32.random(in: 100_000...200_000)   // a pid that isn't alive: tests don't share the lock owner
        return r
    }
}

extension MockMonitor.State {
    /// "layout main left right", as tests/expected.txt ends each case.
    var short: String { "\(hex4(layout)) \(main) \(left) \(right)" }
}
