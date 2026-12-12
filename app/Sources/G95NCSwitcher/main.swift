import AppKit
import ServiceManagement
import G9Core
import G9Mac

/// Menu bar app: an icon showing the current mode, a menu to switch, and the g95nc:// URL scheme.
/// Switches run one at a time on a background queue; the icon refreshes after each switch, on display
/// changes (event-driven), and every 10 minutes.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let queue = DispatchQueue(label: "g95nc.switch")
    var runtime: Runtime?
    var loadError: String?
    var mode = "unknown"
    var busy = false
    var lastStatus: StatusReport?
    var refreshPending = false
    var lastLinkNote = Date.distantPast
    var timer: Timer?
    var auto: AutoRunner?
    var sources: [TriggerSource] = []
    /// The automatic switch counting down, if any: what it does, seconds left, cancelled.
    var pending: (what: String, left: Int, cancelled: Bool)?

    func applicationDidFinishLaunching(_ n: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass),
                                                     andEventID: AEEventID(kAEGetURL))
        load()
        // Moving windows back needs Accessibility. Ask once at launch (macOS shows its prompt only the first
        // time; after that, the menu's "Allow moving windows" item opens the same prompt). Not for the mock.
        if let rt = runtime, rt.switcher.transport.name != "mock", !MacWindowKeeper.trusted {
            rt.switcher.log.log("no Accessibility permission yet; asking macOS")
            MacWindowKeeper().requestTrust()
        }
        HotKey.shared.action = { [weak self] in self?.toggle() }
        if let sc = Shortcut.load(), !HotKey.shared.set(sc) {
            runtime?.switcher.log.log("toggle shortcut \(sc.display): macOS refused it (another app may use it)")
        }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        setIcon()
        DisplayWatcher.appRunLoop = true
        DisplayWatcher.shared.start()
        DisplayWatcher.shared.onChange { [weak self] _ in DispatchQueue.main.async { self?.displaysChanged() } }
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in self?.refresh() }
        refresh()
        startAuto()
        if let rt = runtime, !rt.setup.wiringKnown {
            rt.switcher.log.log("first run: asking what's plugged into the monitor")
            SettingsWindow.shared.show(app: self, tab: .monitor)
        }
        // Launched at login = the Mac booted (or the user started the app).
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.trigger("mac.launch") }
    }

    // MARK: Automatic switching (off unless auto.enabled)

    func startAuto() {
        sources.forEach { $0.stop() }
        sources = []
        guard let rt = runtime else { auto = nil; return }
        auto = rt.autoRunner(countdown: AppCountdown(self))
        sources = rt.triggerSources()
        for s in sources { s.start { [weak self] t in self?.trigger(t) } }
        if !sources.isEmpty { rt.switcher.log.log("auto: watching \(sources.count) trigger source(s)") }
    }

    /// A trigger from a source, a URL or an intent. The rules decide; every decision is logged.
    func trigger(_ name: String) {
        guard let a = auto, let rt = runtime else { return }
        guard a.enabled else { rt.switcher.log.log("auto: \(name): automatic switching is off (auto.enabled)"); return }
        if busy { rt.switcher.log.log("auto: \(name): a switch is already running"); return }
        busy = true; setIcon()
        queue.async {
            let out = a.handle(name)
            DispatchQueue.main.async {
                self.busy = false
                self.pending = nil
                if out.result == .ok, let m = out.mode { self.mode = m; self.setIcon() } else { self.refresh() }
            }
        }
    }

    @objc func cancelAuto() { pending?.cancelled = true; setIcon() }

    func load() {
        do {
            var o = Runtime.Options()
            if let t = ProcessInfo.processInfo.environment["G95NC_TRANSPORT"] { o.transport = t }
            runtime = try Runtime(o)
            loadError = nil
            runtime?.switcher.log.log("app started (\(runtime!.configSource))")
        } catch {
            runtime = nil
            loadError = "\(error)"
        }
    }

    // MARK: Icon

    func setIcon() {
        let symbol: String
        if busy { symbol = "arrow.triangle.2.circlepath" }
        else if let s = runtime?.setup, let m = s.modes[mode] {
            let vis = s.visible(m)
            let mac = vis.contains { s.isMac($0) }, pc = vis.contains { s.role($0) == .pc }
            symbol = mac && pc ? "rectangle.split.2x1" : mac ? "laptopcomputer" : pc ? "desktopcomputer" : "display"
        } else { symbol = "display.trianglebadge.exclamationmark" }
        item.button?.image = MenuBarIcon.image(symbol, description: "G95NC: \(mode)")
        item.length = NSStatusItem.variableLength
        item.button?.title = pending.map { " \($0.left)" } ?? ""
        item.button?.imagePosition = pending != nil ? .imageLeading : .imageOnly
        item.button?.toolTip = busy ? "G95NC: switching…" : "G95NC: \(mode)"
    }

    // MARK: Menu (rebuilt every time it opens, so labels follow the config)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let rt = runtime else {
            menu.addItem(disabled("Config problem:"))
            menu.addItem(disabled(loadError ?? "unknown"))
            menu.addItem(.separator())
            menu.addItem(action("Open config folder", #selector(openConfig)))
            menu.addItem(action("Reload config", #selector(reload)))
            menu.addItem(action("Quit", #selector(quit), key: "q"))
            return
        }
        let s = rt.setup
        if !s.wiringKnown {
            menu.addItem(action("Set up your monitor…", #selector(showWiring), symbol: "exclamationmark.triangle"))
            menu.addItem(.separator())
        }
        if rt.needsBetterDisplay {
            menu.addItem(action("BetterDisplay's command-line tool isn't installed…", #selector(getBetterDisplay), symbol: "exclamationmark.triangle"))
            menu.addItem(.separator())
        }
        if let p = pending, !p.cancelled {
            menu.addItem(action("Cancel automatic switch to \(p.what) (\(p.left) s)", #selector(cancelAuto), symbol: "xmark.circle"))
        }
        menu.addItem(disabled(busy ? "Switching…" : "Now: \(s.modes[mode] != nil ? s.title(mode) : mode)"))
        if rt.setup.config.auto?.isOn == true { menu.addItem(disabled("Automatic switching: on")) }
        menu.addItem(.separator())
        for name in s.modeOrder {
            let i = action("\(s.title(name)) — \(s.menuLabel(name))", #selector(switchMode(_:)), symbol: symbol(for: name, s), enabled: !busy)
            i.representedObject = name
            i.state = name == mode ? .on : .off
            menu.addItem(i)
        }
        if !s.scenes.isEmpty {
            let sub = NSMenu()
            for sc in s.scenes {
                let i = action(sc.label ?? sc.name, #selector(switchMode(_:)), enabled: !busy)
                i.representedObject = sc.name
                sub.addItem(i)
            }
            let scenes = NSMenuItem(title: "Scenes", action: nil, keyEquivalent: "")
            scenes.submenu = sub
            menu.addItem(scenes)
        }
        menu.addItem(.separator())
        // On a mode that shows the Mac: put windows back where they were. On one that doesn't (the PC full
        // screen): gather them onto the laptop screen, instead of moving them to screens you can't see.
        let macShown = s.modes[mode].map { m in s.visible(m).contains { s.isMac($0) } } ?? true
        if macShown {
            menu.addItem(action("Put Mac windows back in place", #selector(unpark), enabled: !busy))
        } else {
            menu.addItem(action("Move Mac windows to the laptop screen", #selector(gatherWindows), enabled: !busy))
        }
        if !MacWindowKeeper.trusted {
            menu.addItem(action("Allow moving windows (Accessibility)…", #selector(askTrust), symbol: "exclamationmark.triangle"))
        }
        menu.addItem(.separator())
        menu.addItem(action("Status…", #selector(showStatus)))
        menu.addItem(action("Settings…", #selector(showSettings), key: ","))
        menu.addItem(action("Quit G95NC Switcher", #selector(quit), key: "q"))
    }

    func symbol(for name: String, _ s: Setup) -> String {
        guard let m = s.modes[name] else { return "display" }
        let vis = s.visible(m)
        let mac = vis.contains { s.isMac($0) }, pc = vis.contains { s.role($0) == .pc }
        return mac && pc ? "rectangle.split.2x1" : mac ? "laptopcomputer" : "desktopcomputer"
    }

    func disabled(_ t: String) -> NSMenuItem {
        let i = NSMenuItem(title: t, action: nil, keyEquivalent: ""); i.isEnabled = false; return i
    }

    func action(_ t: String, _ sel: Selector, symbol: String? = nil, key: String = "", enabled: Bool = true) -> NSMenuItem {
        let i = NSMenuItem(title: t, action: enabled ? sel : nil, keyEquivalent: key)
        i.target = self
        if let s = symbol { i.image = NSImage(systemSymbolName: s, accessibilityDescription: nil) }
        return i
    }

    // MARK: Running commands

    func run(_ cmd: Command) {
        guard let rt = runtime else { return }
        if cmd.isSwitch {
            if busy { rt.switcher.notifier.notify("Still switching, try again in a few seconds"); return }
            busy = true
            setIcon()
        }
        queue.async {
            let out = rt.switcher.run(cmd)
            DispatchQueue.main.async {
                if cmd.isSwitch { self.busy = false }
                if let st = out.status { self.lastStatus = st }
                if cmd.isSwitch && out.result == .ok, let m = out.mode { self.mode = m; self.setIcon() }
                else { self.refresh() }
                if cmd == .status, let st = out.status { self.presentStatus(st) }
            }
        }
    }

    func refresh() {
        guard let rt = runtime, !busy else { return }
        queue.async {
            let m = rt.switcher.run(.mode).mode ?? "unknown"
            DispatchQueue.main.async { self.mode = m; self.setIcon() }
        }
    }

    /// Display changes come in bursts (a layout change drops and re-adds screens); refresh once it's quiet.
    func displaysChanged() {
        guard !busy, !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            self.refreshPending = false
            self.refresh()
        }
    }

    @objc func handleURL(_ e: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let s = e.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue, let url = URL(string: s) else { return }
        if url.host == "settings" { showSettings(); return }
        guard let setup = runtime?.setup else { return }
        guard setup.linksOn else {
            runtime?.switcher.log.log("url: ignored, links are off: \(s)")
            if Date().timeIntervalSince(lastLinkNote) > 60 {
                lastLinkNote = Date()
                runtime?.switcher.notifier.notify("Ignored a g95nc:// link. To let links switch the monitor, turn them on under Settings > Advanced.")
            }
            return
        }
        if let t = AutoRunner.parse(url: url) { runtime?.switcher.log.log("url: \(s)"); trigger(t); return }
        guard let cmd = Command.parse(url: url) else {
            runtime?.switcher.log.log("url: not a command: \(s)")
            return
        }
        runtime?.switcher.log.log("url: \(s)")
        // A scene can run commands, and any web page can open a link, so a link always asks first.
        if case let .switchTo(n) = cmd, setup.modes[n] == nil,
           let sc = setup.scenes.first(where: { $0.name.lowercased() == n.lowercased() }), !confirmScene(sc) {
            runtime?.switcher.log.log("url: scene \(sc.name) not confirmed")
            return
        }
        if cmd == .status {
            // A URL can't return anything, so status goes to the clipboard.
            guard let rt = runtime else { return }
            queue.async {
                let out = rt.switcher.run(.status)
                DispatchQueue.main.async {
                    if let st = out.status { self.copy(st.json()) }
                }
            }
            return
        }
        run(cmd)
    }

    private func confirmScene(_ sc: G9Core.Scene) -> Bool {
        let a = NSAlert()
        a.messageText = "A link wants to run the scene \"\(sc.label ?? sc.name)\""
        var lines = sc.mode.map { ["Switch the monitor to \(runtime?.setup.title($0) ?? $0)"] } ?? []
        lines += (sc.actions ?? []).map { "Run " + $0.summary }
        a.informativeText = lines.joined(separator: "\n")
        a.addButton(withTitle: "Cancel")
        a.addButton(withTitle: "Run")
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal() == .alertSecondButtonReturn
    }

    @objc func toggle() { run(.toggle) }
    @objc func unpark() { run(.unpark) }
    @objc func diag() { run(.diag) }
    @objc func switchMode(_ sender: NSMenuItem) { if let n = sender.representedObject as? String { run(.switchTo(n)) } }
    @objc func showStatus() { run(.status) }

    func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    func presentStatus(_ st: StatusReport) {
        let a = NSAlert()
        a.messageText = "G95NC: \(st.mode)"
        a.informativeText = st.text
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Copy as JSON")
        a.addButton(withTitle: "Save diagnostics snapshot")
        NSApp.activate(ignoringOtherApps: true)
        switch a.runModal() {
        case .alertSecondButtonReturn: copy(st.json())
        case .alertThirdButtonReturn: diag()
        default: break
        }
    }

    @objc func askTrust() { MacWindowKeeper().requestTrust() }
    @objc func openLog() {
        let p = runtime.map { Paths.expand($0.setup.config.log ?? Paths.logFile) } ?? Paths.logFile
        NSWorkspace.shared.open(URL(fileURLWithPath: p))
    }
    @objc func openConfig() {
        let dir = (Paths.configFile as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: dir))
    }
    @objc func reload() { load(); setIcon(); refresh(); startAuto() }
    /// After Settings saved the file: reload now, or once the running switch is done.
    func reloadWhenIdle() {
        if busy { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.reloadWhenIdle() }; return }
        reload()
    }
    /// Quitting while the Mac's screens are unplugged leaves them that way until something plugs them back in.
    /// Only the menu's Quit asks; logging out or shutting down isn't held up.
    @objc func quit() {
        if busy { runtime?.switcher.notifier.notify("Still switching, try again in a few seconds"); return }
        guard let rt = runtime, rt.switcher.hasParkedScreens else { NSApp.terminate(nil); return }
        let a = NSAlert()
        a.messageText = "Plug the Mac's monitor screens back in first?"
        a.informativeText = "They're unplugged in software while the monitor shows the other computer. If you quit now they stay that way until you open this app again."
        a.addButton(withTitle: "Plug In and Quit")
        a.addButton(withTitle: "Cancel")
        a.addButton(withTitle: "Quit Anyway")
        NSApp.activate(ignoringOtherApps: true)
        switch a.runModal() {
        case .alertFirstButtonReturn:
            busy = true; setIcon()
            queue.async {
                let out = rt.switcher.run(.unpark)
                DispatchQueue.main.async {
                    self.busy = false; self.setIcon()
                    if out.result == .ok { NSApp.terminate(nil) } else { rt.switcher.notifier.notify(out.message) }
                }
            }
        case .alertThirdButtonReturn: NSApp.terminate(nil)
        default: break
        }
    }
    @objc func showSettings() { SettingsWindow.shared.show(app: self) }
    @objc func showWiring() { SettingsWindow.shared.show(app: self, tab: .monitor) }
    @objc func getBetterDisplay() { NSWorkspace.shared.open(URL(string: "https://github.com/waydabber/betterdisplaycli")!) }
    @objc func gatherWindows() {
        guard let rt = runtime else { return }
        queue.async {
            let r = MacWindowKeeper().gatherToBuiltin()
            rt.switcher.log.log("windows: " + r.message)
            DispatchQueue.main.async { rt.switcher.notifier.notify(r.message.prefix(1).uppercased() + r.message.dropFirst()) }
        }
    }

    /// Start at login via SMAppService (macOS 13+); it shows up under System Settings → General → Login Items.
    @objc func toggleLogin() {
        let s = SMAppService.mainApp
        do {
            if s.status == .enabled { try s.unregister() } else { try s.register() }
            runtime?.switcher.log.log("open at login: \(s.status == .enabled ? "on" : "off")")
        } catch {
            runtime?.switcher.log.log("open at login: couldn't change it: \(error)")
        }
    }
}

/// The countdown before an automatic switch: a notification, seconds next to the menu bar icon, and a
/// "Cancel automatic switch" item at the top of the menu. Runs on the switch queue; the UI on main.
final class AppCountdown: AutoCountdown {
    weak var app: AppDelegate?
    init(_ a: AppDelegate) { app = a }
    func confirm(_ message: String, seconds: Double) -> Bool {
        let what = message.components(separatedBy: "switching to ").last?.components(separatedBy: " in ").first ?? "?"
        DispatchQueue.main.sync {
            app?.pending = (what, Int(seconds.rounded(.up)), false)
            app?.setIcon()
            app?.runtime?.switcher.notifier.notify("\(message). Click the G95NC menu to cancel.")
        }
        var left = seconds
        while left > 0 {
            Thread.sleep(forTimeInterval: 0.1)
            left -= 0.1
            let cancelled: Bool = DispatchQueue.main.sync {
                guard let a = app, var p = a.pending else { return true }
                p.left = max(0, Int(left.rounded(.up)))
                a.pending = p
                a.setIcon()
                return p.cancelled
            }
            if cancelled { DispatchQueue.main.sync { app?.pending = nil; app?.setIcon() }; return false }
        }
        DispatchQueue.main.sync { app?.pending = nil; app?.setIcon() }
        return true
    }
}

let app = NSApplication.shared
if let i = CommandLine.arguments.firstIndex(of: "--render-settings") {
    app.setActivationPolicy(.accessory)
    SettingsRenderer.run(dir: CommandLine.arguments.dropFirst(i + 1).first ?? "settings-pages")
    exit(0)
}
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
