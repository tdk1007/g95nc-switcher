import Foundation
import G9Core
import G9Mock

/// Builds a Switcher from the config: the real Mac, or the simulated monitor.
public final class Runtime {
    public struct Options {
        public var configPath: String?
        /// Override the config's transport: betterdisplay, native, mock.
        public var transport: String?
        /// mock: start state (work, personal, mixed, single-hdmi2, pip).
        public var mockState = "personal"
        public var mockBehavior = MockBehavior()
        public var echoLog = false
        public init() {}
    }

    public let setup: Setup
    public let switcher: Switcher
    public let configSource: String
    public let mock: MockRig?
    public let events = MultiSink()
    /// Set up to talk through BetterDisplay, but its command-line tool isn't there.
    public private(set) var needsBetterDisplay = false
    /// Guards for automatic switching (the mock's are settable).
    public let sensors: AutoSensors

    public init(_ o: Options) throws {
        let (config, source) = try ConfigStore.load(path: o.configPath)
        configSource = source
        let profile = try ProfileStore.load(id: config.profile ?? "samsung-g95nc-1009.2")
        setup = try Setup(profile: profile, config: config)
        let transportName = o.transport ?? config.transport ?? "betterdisplay"

        if transportName == "mock" {
            // Never the real state folder: the simulated switch mustn't touch the real lock or park record.
            let dir = NSTemporaryDirectory() + "g95nc-mock-\(getpid())"
            guard let state = MockMonitor.State.named(o.mockState) else {
                throw ConfigError("--mock-state \(o.mockState): use work, personal, mixed, single-hdmi2 or pip")
            }
            let rig = MockRig(setup: setup, state: state, behavior: o.mockBehavior, stateDir: dir, logPath: nil, echo: o.echoLog)
            rig.switcher.notificationsOn = false
            sensors = MockSensors()
            mock = rig
            switcher = rig.switcher
            return
        }
        mock = nil
        sensors = MacSensors()
        let log = Logger(path: Paths.expand(config.log ?? Paths.logFile), echo: o.echoLog)
        let match = profile.match.nameContains
        let bd = BetterDisplayTransport(config: config.betterdisplay, match: match)
        let transport: DDCTransport
        let link: LinkControl?
        var betterDisplay: BetterDisplayTransport? = bd.cli != nil ? bd : nil
        switch transportName {
        case "betterdisplay":
            transport = bd
            link = betterDisplay
        case "native":
            // No BetterDisplay at all: screens are matched by EDID numbers, parking and the reinitialize
            // after a split go through SkyLight.
            let nl = NativeLink()
            transport = NativeAVTransport(match: match, lookup: DisplayMatcher.lookup,
                                          reinit: { c in c.uuid.map { nl.bounce(uuid: $0) } ?? false })
            link = nl.available ? nl : nil
            betterDisplay = nil
        default: throw ConfigError("transport=\(transportName): use betterdisplay, native or mock")
        }
        let displays = MacDisplays()
        if let hook = WebhookSink(config.events?.webhook) { events.sinks.append(hook) }
        switcher = Switcher(setup: setup, transport: transport, link: link, displays: displays,
                            windows: MacWindowKeeper(), notifier: MacNotifier(), events: events,
                            actions: MacActionRunner(),
                            diagnostics: MacDiagnostics(displays: displays, betterDisplay: betterDisplay, edid: profile.edid),
                            log: log)
        switcher.requireWiring = true
        needsBetterDisplay = transportName == "betterdisplay" && bd.cli == nil
    }

    public func autoRunner(countdown: AutoCountdown?) -> AutoRunner {
        AutoRunner(switcher: switcher, sensors: sensors, countdown: countdown)
    }

    /// Trigger sources the config turns on (Mac wake always, presence watchers as configured).
    public func triggerSources() -> [TriggerSource] {
        guard setup.config.auto?.isOn == true, mock == nil else { return [] }
        return [MacWakeSource()] + (setup.config.auto?.presence ?? []).map { PresenceSource($0) }
    }
}
