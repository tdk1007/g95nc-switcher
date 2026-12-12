import Foundation
import G9Core
import G9Mac
import G9Mock

let usage = """
usage: g9 [options] <command>

Commands:
  work | personal | mixed | <mode>   switch the monitor (and park/unpark the Mac's inputs)
  switch <mode|scene>                a mode or a scene by name
  toggle                             toggle-B showing -> toggle-A, else toggle-B (default: personal <-> work)
  unpark                             plug the Mac's inputs back in without touching the monitor
  status [--json]                    what the monitor shows (read-only)
  mode                               one word: the current mode
  diag                               save a read-only troubleshooting snapshot
  url <g95nc://...>                  run a URL-scheme command (as the app would)
  event <trigger> [--dry-run]        send an automatic-switch trigger (pc.wake, pc.boot, ...); the rules decide
  sensors                            idle time and call detection, as the automatic-switch guards see them
  screens                            how the native transport pairs monitor connections with screens (no DDC)
  config                             the settings as read (doesn't talk to the monitor)
  labels                             menu text per mode (doesn't talk to the monitor)
  profiles                           monitor profiles found
  get <vcp>                          raw read
  set <vcp> <value> [--confirm]      raw write (never-write codes refused; risky ones need --confirm)

Options:
  --config <file>        config file (default ~/.config/g95nc/config.json, else ~/.config/g95nc.conf)
  --transport <name>     betterdisplay, native (experimental) or mock
  --mock[=<state>]       simulated monitor; start state work, personal (default), mixed, single-hdmi2, pip.
                         Prints the DDC writes. Never touches the real monitor, lock or park record.
  --stale <n,n,...>      mock: these read numbers return the previous reply
  --ignore-pane-writes <n>, --ignore-input-writes <n>, --dock-late <s>, --dock-never, --asleep
  -v, --verbose          log to stderr too
"""

var args = Array(CommandLine.arguments.dropFirst())
var o = Runtime.Options()
var json = false, confirm = false, dryRun = false
var words: [String] = []

func value(_ i: inout Int) -> String {
    i += 1
    guard i < args.count else { FileHandle.standardError.write("missing value for \(args[i - 1])\n".data(using: .utf8)!); exit(2) }
    return args[i]
}

var i = 0
while i < args.count {
    let a = args[i]
    switch a {
    case "-h", "--help", "help": print(usage); exit(0)
    case "--json": json = true
    case "--confirm": confirm = true
    case "--dry-run": dryRun = true
    case "-v", "--verbose": o.echoLog = true
    case "--config": o.configPath = value(&i)
    case "--transport": o.transport = value(&i)
    case "--mock": o.transport = "mock"
    case _ where a.hasPrefix("--mock="): o.transport = "mock"; o.mockState = String(a.dropFirst(7))
    case "--stale": o.mockBehavior.staleReads = Set(value(&i).split(separator: ",").compactMap { Int($0) })
    case "--ignore-pane-writes": o.mockBehavior.ignorePaneWrites = Int(value(&i)) ?? 0
    case "--ignore-input-writes": o.mockBehavior.ignoreInputWrites = Int(value(&i)) ?? 0
    case "--dock-late": o.mockBehavior.dockLate = Double(value(&i)) ?? 0
    case "--dock-never": o.mockBehavior.dockNeverReturns = true
    case "--asleep": o.mockBehavior.asleep = true
    default:
        if a.hasPrefix("-") { FileHandle.standardError.write("unknown option \(a)\n\n\(usage)\n".data(using: .utf8)!); exit(2) }
        words.append(a)
    }
    i += 1
}

guard let verb = words.first else { FileHandle.standardError.write((usage + "\n").data(using: .utf8)!); exit(2) }

func fail(_ m: String) -> Never { FileHandle.standardError.write((m + "\n").data(using: .utf8)!); exit(1) }

if verb == "profiles" {
    for id in ProfileStore.list() { print(id) }
    exit(0)
}

let rt: Runtime
do { rt = try Runtime(o) } catch { fail("\(error)") }
let s = rt.setup

func printMock() {
    guard let m = rt.mock else { return }
    for w in m.monitor.writes { print(w) }
    print("end: \(m.monitor.state)  (simulated \(String(format: "%.1f", m.clock.t)) s)")
}

func finish(_ out: Outcome) -> Never {
    print(out.output ?? out.message)
    printMock()
    exit(out.exitCode)
}

switch verb {
case "config":
    print("config:      \(rt.configSource)")
    print("profile:     \(s.profile.id) (\(s.profile.name), firmware \(s.profile.firmware))")
    print("transport:   \(o.transport ?? s.config.transport ?? "betterdisplay")")
    print("direct:      \(s.profile.label(s.direct))")
    print("dock:        \(s.dock.map { s.profile.label($0) } ?? "none")")
    print("PC:          \(s.profile.label(s.pc))")
    for name in s.modeOrder {
        guard let m = s.modes[name] else { continue }
        switch m.layout {
        case let .split(l, r):
            print("\(name.padding(toLength: 12, withPad: " ", startingAt: 0)) split: \(s.menuLabel(name)); writes \(hex4(s.profile.paneWrite(pane: 0, source: l))) \(hex4(s.profile.paneWrite(pane: 1, source: r)))")
        case let .single(_, w, setting):
            print("\(name.padding(toLength: 12, withPad: " ", startingAt: 0)) full screen: \(s.menuLabel(name)); 0x60 write \(w.map(hex2) ?? "unknown (\(setting))")")
        }
    }
    print("toggle:      \(s.toggleB) -> \(s.toggleA), else -> \(s.toggleB)")
    print("parking:     \(s.parking.rawValue) (quiet \(s.parkQuiet) s)")
    print("scenes:      \(s.scenes.isEmpty ? "none" : s.scenes.map(\.name).joined(separator: ", "))")
    print("pane settle: \(s.paneSettle) s")
    exit(0)
case "labels":
    for name in s.modeOrder { print("\(name)=\(s.menuLabel(name))") }
    for sc in s.scenes { print("scene:\(sc.name)=\(sc.label ?? sc.name)") }
    exit(0)
case "get":
    guard words.count > 1, let v = Hex.parse(words[1]) else { fail("usage: g9 get <vcp, e.g. 0x60>") }
    finish(rt.switcher.rawGet(v))
case "set":
    guard words.count > 2, let v = Hex.parse(words[1]), let val = Hex.parse(words[2]) else { fail("usage: g9 set <vcp> <value> [--confirm]") }
    finish(rt.switcher.rawSet(v, val, confirm: confirm))
case "event":
    guard words.count > 1 else { fail("usage: g9 event <trigger> [--dry-run]") }
    let runner = rt.autoRunner(countdown: TerminalCountdown())
    let trig = AutoRunner.normalize(words[1])
    if dryRun { print("\(trig): \(runner.decide(trig).reason)"); exit(0) }
    finish(runner.handle(trig))
case "sensors":
    print("idle:    \(rt.sensors.macIdleSeconds().map { String(format: "%.1f s", $0) } ?? "unknown")")
    print("in call: \(rt.sensors.inCall().map { $0 ? "yes (microphone or camera in use)" : "no" } ?? "unknown")")
    exit(0)
case "screens":
    // Read-only: how the native transport pairs monitor connections with macOS screens. No DDC.
    let reg = DisplayMatcher.registryDisplays(), scr = DisplayMatcher.screens()
    for r in reg { print("connection \(r.dispext): vendor \(r.vendor) product \(r.product)") }
    for x in scr { print("screen \(x.displayID) \((x.uuid ?? "?").prefix(8)): vendor \(x.vendor) model \(x.model)") }
    let m = DisplayMatcher.match(reg, scr)
    for r in reg { print("\(r.dispext) -> " + (m[r.dispext].map { "screen \($0.displayID) \(($0.uuid ?? "?").prefix(8))" } ?? "no single match")) }
    for line in DisplayMatcher.describeOnline() { print("online " + line) }
    let nl = NativeLink()
    print("soft unplug (SkyLight): \(nl.available ? "available" : "not found")")
    for line in nl.parkedSummary() { print("native-parked \(line)") }
    exit(0)
case "url":
    if words.count > 1, let u = URL(string: words[1]), let trig = AutoRunner.parse(url: u) {
        finish(rt.autoRunner(countdown: TerminalCountdown()).handle(trig))
    }
    guard words.count > 1, let u = URL(string: words[1]), let cmd = Command.parse(url: u) else { fail("not a g95nc:// command URL") }
    let out = rt.switcher.run(cmd)
    if cmd == .status, let st = out.status { print(st.json()); printMock(); exit(out.exitCode) }
    finish(out)
default:
    guard let cmd = Command.parse(words: words) else { fail(usage) }
    let out = rt.switcher.run(cmd)
    if cmd == .status, let st = out.status {
        print(json ? st.json() : st.text)
        printMock()
        exit(out.exitCode)
    }
    finish(out)
}
