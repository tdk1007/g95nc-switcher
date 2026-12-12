import AppKit
import SwiftUI
import ServiceManagement
import G9Core
import G9Mac

// The Settings window. Everything a config.json can say has a control here; changes are checked and saved
// to ~/.config/g95nc/config.json automatically (the file stays the storage, so it can still be shared or
// edited by hand). The toggle shortcut and Open at login are per-Mac app preferences, not in the file.

enum SettingsTab { case general, monitor, modes, scenes, auto, advanced }

/// What the Settings window shows and changes. Main thread only.
final class SettingsModel: ObservableObject {
    // App preferences (apply right away)
    @Published var openAtLogin = SMAppService.mainApp.status == .enabled
    @Published var shortcut: Shortcut? = Shortcut.load()
    @Published var recording = false
    @Published var shortcutProblem: String?
    @Published var trusted = MacWindowKeeper.trusted

    // The settings file
    @Published var draft = Config() { didSet { if draft != saved { scheduleSave() } } }
    @Published private(set) var saved = Config()
    @Published var problem: String?
    @Published var savedNote: String?
    @Published var shortcutNames: [String] = []
    @Published var tab = SettingsTab.general

    weak var app: AppDelegate?
    private var monitor: Any?
    private var saveWork: DispatchWorkItem?
    private var loading = false

    // MARK: Loading and saving

    func load() {
        openAtLogin = SMAppService.mainApp.status == .enabled
        trusted = MacWindowKeeper.trusted
        let c = (try? ConfigStore.load().0) ?? Config()
        loading = true
        saved = c
        draft = c
        loading = false
        problem = nil
        loadShortcutNames()
    }

    var profile: Profile? {
        if let p = app?.runtime?.setup.profile, p.id == (draft.profile ?? p.id) { return p }
        return try? ProfileStore.load(id: draft.profile ?? "samsung-g95nc-1009.2")
    }

    /// The setup the draft would produce, or nil when it doesn't check out.
    var setup: Setup? { profile.flatMap { try? Setup(profile: $0, config: draft) } }

    private func scheduleSave() {
        guard !loading else { return }
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.save() }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: w)
    }

    private func save() {
        guard let p = profile else { problem = "No monitor profile found."; return }
        do { _ = try Setup(profile: p, config: draft) } catch {
            problem = "Not saved yet: \(error)"
            return
        }
        let dir = (Paths.configFile as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try ConfigStore.encode(draft).write(toFile: Paths.configFile, atomically: true, encoding: .utf8)
        } catch {
            problem = "Couldn't save: \(error.localizedDescription)"
            return
        }
        saved = draft
        problem = nil
        savedNote = "Saved"
        app?.reloadWhenIdle()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.savedNote = nil }
    }

    private func loadShortcutNames() {
        DispatchQueue.global().async {
            let out = Shell.run("/usr/bin/shortcuts", ["list"]).out
            let names = out.split(separator: "\n").map(String.init).filter { !$0.isEmpty }.sorted()
            DispatchQueue.main.async { self.shortcutNames = names }
        }
    }

    // MARK: Inputs and modes

    /// (id, label) for every input the monitor has, in a stable order.
    var inputs: [(id: String, label: String)] {
        guard let p = profile else { return [] }
        return p.inputs.map { ($0.key, $0.value.label) }.sorted { $0.label < $1.label }
    }
    /// Inputs that can go in half of a split screen.
    var paneInputs: [(id: String, label: String)] {
        guard let p = profile else { return [] }
        return inputs.filter { p.inputs[$0.id]?.pane != nil }
    }
    var supportsSplit: Bool { profile?.supportsSplit ?? false }

    func inputLabel(_ id: String?) -> String {
        guard let id = id, !id.isEmpty else { return "None" }
        return profile?.inputs[id]?.label ?? id
    }

    var modeNames: [String] { setup?.modeOrder ?? Array((draft.modes ?? [:]).keys).sorted() }
    var sceneNames: [String] { (draft.scenes ?? []).map(\.name) }

    func title(_ name: String) -> String {
        if let l = draft.scenes?.first(where: { $0.name == name })?.label { return l }
        return setup?.title(name) ?? name.capitalized
    }

    func modeSummary(_ name: String) -> String { setup?.menuLabel(name) ?? "" }

    static let builtInModes = ["work", "personal", "mixed"]

    /// The mode as an editable definition: the saved override, else what the wiring builds.
    func modeDef(_ name: String) -> Config.ModeDef {
        if let d = draft.modes?[name] { return d }
        if let s = setup, let m = s.modes[name] {
            switch m.layout {
            case let .split(l, r):
                return .init(layout: "split", left: s.input(pane: l), right: s.input(pane: r))
            case let .single(i, _, _):
                return .init(layout: "single", input: i)
            }
        }
        return .init(layout: supportsSplit ? "split" : "single", left: paneInputs.first?.id,
                     right: paneInputs.dropFirst().first?.id, input: inputs.first?.id)
    }

    func setMode(_ name: String, _ d: Config.ModeDef) {
        var m = draft.modes ?? [:]
        m[name] = d
        draft.modes = m
    }

    func removeMode(_ name: String) {
        var m = draft.modes ?? [:]
        m[name] = nil
        draft.modes = m.isEmpty ? nil : m
    }

    /// A short lowercase name for URLs and the CLI, from a label: "Game night" -> "game-night".
    func newName(from label: String, taken: [String]) -> String {
        let base = label.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
            .split(separator: "-").joined(separator: "-")
        let b = base.isEmpty ? "mode" : base
        var n = b, i = 2
        while taken.contains(n) { n = "\(b)-\(i)"; i += 1 }
        return n
    }

    // MARK: Shortcut recording

    func setOpenAtLogin(_ on: Bool) {
        let s = SMAppService.mainApp
        do { if on { try s.register() } else { try s.unregister() } } catch {
            app?.runtime?.switcher.log.log("open at login: couldn't change it: \(error)")
        }
        app?.runtime?.switcher.log.log("open at login: \(s.status == .enabled ? "on" : "off")")
        openAtLogin = s.status == .enabled
    }

    /// Listen for the next key press in this window. Esc cancels; Delete clears the shortcut.
    func record() {
        shortcutProblem = nil
        recording = true
        HotKey.shared.set(nil)   // so pressing the current shortcut records it instead of toggling
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self = self, self.recording else { return e }
            switch Int(e.keyCode) {
            case 53: self.finishRecording()
            case 51, 117: self.shortcut = nil; Shortcut.save(nil); self.finishRecording()
            default:
                if let s = Shortcut(event: e) {
                    self.shortcut = s; Shortcut.save(s); self.finishRecording()
                } else {
                    self.shortcutProblem = "Include ⌃, ⌥ or ⌘, so typing that key alone doesn't switch the monitor."
                }
            }
            return nil
        }
    }

    func clearShortcut() { shortcut = nil; Shortcut.save(nil); HotKey.shared.set(nil); shortcutProblem = nil }

    private func finishRecording() {
        recording = false
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        if !HotKey.shared.set(shortcut), let s = shortcut {
            shortcutProblem = "macOS wouldn't take \(s.display); another app may use it. Try another."
        }
        app?.runtime?.switcher.log.log("toggle shortcut: \(shortcut?.display ?? "none")")
    }
}

// MARK: - Small helpers

extension Binding {
    /// A non-optional binding over an optional value, with a default for nil.
    init(_ source: Binding<Value?>, default d: Value) {
        self.init(get: { source.wrappedValue ?? d }, set: { source.wrappedValue = $0 })
    }
}

private func hm(_ s: String?) -> Date {
    let parts = (s ?? "").split(separator: ":").compactMap { Int($0) }
    var c = DateComponents(); c.hour = parts.first ?? 0; c.minute = parts.count > 1 ? parts[1] : 0
    return Calendar.current.date(from: c) ?? Date()
}

private func hmString(_ d: Date) -> String {
    let c = Calendar.current.dateComponents([.hour, .minute], from: d)
    return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
}

struct Hint: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View { Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
}

// MARK: - Window

struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: $model.tab) {
                GeneralTab(model: model).tabItem { Label("General", systemImage: "gearshape") }.tag(SettingsTab.general)
                MonitorTab(model: model).tabItem { Label("Monitor", systemImage: "display") }.tag(SettingsTab.monitor)
                ModesTab(model: model).tabItem { Label("Modes", systemImage: "rectangle.split.2x1") }.tag(SettingsTab.modes)
                ScenesTab(model: model).tabItem { Label("Scenes", systemImage: "sparkles") }.tag(SettingsTab.scenes)
                AutoTab(model: model).tabItem { Label("Automatic", systemImage: "clock.arrow.2.circlepath") }.tag(SettingsTab.auto)
                AdvancedTab(model: model).tabItem { Label("Advanced", systemImage: "wrench.and.screwdriver") }.tag(SettingsTab.advanced)
            }
            .padding([.horizontal, .top], 12)
            HStack {
                if let p = model.problem {
                    Label(p, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.caption)
                        .lineLimit(2)
                } else if let n = model.savedNote {
                    Label(n, systemImage: "checkmark.circle").foregroundStyle(.secondary).font(.caption)
                } else {
                    Hint("Changes save automatically.")
                }
                Spacer()
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
        }
        .frame(width: 600, height: 560)
    }
}

// MARK: General

struct GeneralTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                Toggle("Open at login", isOn: Binding(get: { model.openAtLogin }, set: { model.setOpenAtLogin($0) }))
                LabeledContent("Toggle shortcut") {
                    HStack {
                        Button(model.recording ? "Press a shortcut…" : (model.shortcut?.display ?? "Record shortcut")) {
                            model.record()
                        }
                        .frame(minWidth: 140)
                        if model.shortcut != nil && !model.recording { Button("Clear") { model.clearShortcut() } }
                    }
                }
                if model.recording { Hint("Esc cancels. Delete removes the shortcut.") }
                if let p = model.shortcutProblem { Text(p).font(.caption).foregroundStyle(.red) }
                let names = model.modeNames
                LabeledContent("Toggle switches between") {
                    HStack(spacing: 6) {
                        Picker("", selection: toggleBinding(0)) {
                            ForEach(names, id: \.self) { Text(model.title($0)).tag($0) }
                        }
                        .labelsHidden().fixedSize()
                        Text("and")
                        Picker("", selection: toggleBinding(1)) {
                            ForEach(names, id: \.self) { Text(model.title($0)).tag($0) }
                        }
                        .labelsHidden().fixedSize()
                    }
                }
                Hint("The shortcut works from any app.")
            }
            Section {
                Toggle("Show a notification after each switch", isOn: Binding($model.draft.notifications, default: true))
                LabeledContent("Moving windows back") {
                    if model.trusted { Text("Allowed").foregroundStyle(.secondary) }
                    else { Button("Allow…") { MacWindowKeeper().requestTrust() } }
                }
            }
        }
        .formStyle(.grouped)
    }

    func toggleBinding(_ i: Int) -> Binding<String> {
        Binding(get: {
            let t = model.draft.toggle ?? ["work", "personal"]
            return t.count > i ? t[i] : ""
        }, set: { v in
            var t = model.draft.toggle ?? ["work", "personal"]
            while t.count < 2 { t.append("") }
            t[i] = v
            model.draft.toggle = t == ["work", "personal"] ? nil : t
        })
    }
}

// MARK: Monitor (wiring and parking)

struct MonitorTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            if model.draft.wiring == nil {
                Section {
                    HStack {
                        Label("Set these to match your cables. The app won't switch the monitor until you do.", systemImage: "exclamationmark.triangle")
                        Spacer()
                        Button("These are right") { model.draft.wiring = Self.defaults }
                    }
                }
            }
            Section {
                ForEach(model.inputs, id: \.id) { input in
                    Picker(input.label, selection: roleBinding(input.id)) {
                        Text("Nothing").tag("")
                        Text("This Mac, with a cable").tag("direct")
                        Text("This Mac, through a dock or hub").tag("dock")
                        Text("Another computer").tag("pc")
                    }
                }
            } header: {
                Text("What's plugged into the monitor")
            } footer: {
                Hint("The app talks to the monitor over this Mac's cable, so one input must be \"This Mac, with a cable\" (a plain cable or USB-C adapter, not a dock). Each choice can be used once; picking it on another input moves it there. Work, Personal and Mixed are built from these unless you change them under Modes.")
            }
            Section {
                Picker("When the Mac isn't on screen", selection: Binding(get: { model.draft.parking?.method ?? "disconnect" }, set: {
                    var p = model.draft.parking ?? Config.Parking()
                    p.method = $0 == "disconnect" ? nil : $0
                    model.draft.parking = (p.method == nil && p.quiet == nil) ? nil : p
                })) {
                    Text("Unplug its screens in software").tag("disconnect")
                    Text("Mirror them onto the laptop screen").tag("mirror")
                    Text("Leave them alone").tag("off")
                }
            } footer: {
                Hint("While the PC fills the monitor, the Mac would otherwise keep windows on screens you can't see. Unplugging moves them to the laptop and puts them back on Work. It uses BetterDisplay Pro, or macOS itself in the experimental mode under Advanced.")
            }
        }
        .formStyle(.grouped)
    }

    static let defaults = Config.Wiring(direct: "hdmi2", dock: "hdmi1", pc: "dp")

    /// The wiring as used, defaults filled in ("" dock = none).
    var effective: (direct: String, dock: String, pc: String) {
        let w = model.draft.wiring
        return (w?.direct ?? "hdmi2", w?.dock ?? "hdmi1", w?.pc ?? "dp")
    }

    /// What one input is: direct, dock, pc or "" (nothing).
    func roleBinding(_ input: String) -> Binding<String> {
        Binding(get: {
            let e = effective
            return e.direct == input ? "direct" : e.dock == input ? "dock" : e.pc == input ? "pc" : ""
        }, set: { role in
            var e = effective
            if e.direct == input { e.direct = "" }
            if e.dock == input { e.dock = "" }
            if e.pc == input { e.pc = "" }
            switch role {
            case "direct": e.direct = input
            case "dock": e.dock = input
            case "pc": e.pc = input
            default: break
            }
            // Always written out in full: a saved wiring is how the app knows the user has set it.
            model.draft.wiring = Config.Wiring(direct: e.direct, dock: e.dock, pc: e.pc)
        })
    }
}

// MARK: Modes

struct ModesTab: View {
    @ObservedObject var model: SettingsModel
    @State private var editing: String?
    @State private var adding = false

    var body: some View {
        Form {
            Section {
                ForEach(model.modeNames, id: \.self) { name in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(model.draft.modes?[name]?.label ?? model.title(name))
                            Text(model.modeSummary(name)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Edit") { editing = name }
                    }
                }
                Button { adding = true } label: { Label("Add a mode", systemImage: "plus") }
            } footer: {
                Hint("Each mode is a menu item. A mode shows one input full screen, or two side by side.")
            }
        }
        .formStyle(.grouped)
        .sheet(item: Binding(get: { editing.map { EditTarget(name: $0) } }, set: { editing = $0?.name })) { t in
            ModeEditor(model: model, name: t.name, isNew: false) { editing = nil }
        }
        .sheet(isPresented: $adding) {
            ModeEditor(model: model, name: nil, isNew: true) { adding = false }
        }
    }
}

struct EditTarget: Identifiable { let name: String; var id: String { name } }

struct ModeEditor: View {
    @ObservedObject var model: SettingsModel
    let name: String?
    let isNew: Bool
    let done: () -> Void
    @State private var d = Config.ModeDef(layout: "single")
    @State private var label = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isNew ? "New mode" : "Edit \(model.title(name ?? ""))").font(.headline)
            Form {
                TextField("Name in the menu", text: $label, prompt: Text(isNew ? "e.g. Game night" : model.title(name ?? "")))
                if model.supportsSplit {
                    Picker("Layout", selection: $d.layout) {
                        Text("Full screen").tag("single")
                        Text("Side by side").tag("split")
                    }
                    .pickerStyle(.segmented)
                }
                if d.layout == "split" {
                    Picker("Left half", selection: Binding($d.left, default: "")) {
                        ForEach(model.paneInputs, id: \.id) { Text($0.label).tag($0.id) }
                    }
                    Picker("Right half", selection: Binding($d.right, default: "")) {
                        ForEach(model.paneInputs, id: \.id) { Text($0.label).tag($0.id) }
                    }
                } else {
                    Picker("Input", selection: Binding($d.input, default: "")) {
                        ForEach(model.inputs, id: \.id) { Text($0.label).tag($0.id) }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                if !isNew, let n = name {
                    if SettingsModel.builtInModes.contains(n) {
                        Button("Reset to default") { model.removeMode(n); done() }
                            .disabled(model.draft.modes?[n] == nil)
                    } else {
                        Button("Delete", role: .destructive) { model.removeMode(n); done() }
                    }
                }
                Spacer()
                Button("Cancel") { done() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Done") { apply(); done() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isNew && label.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            if let n = name { d = model.modeDef(n); label = d.label ?? "" }
            else { d = model.modeDef("") }
        }
    }

    func apply() {
        var def = d
        let l = label.trimmingCharacters(in: .whitespaces)
        def.label = l.isEmpty ? nil : l
        if def.layout == "split" { def.input = nil } else { def.left = nil; def.right = nil }
        let n = name ?? model.newName(from: l, taken: model.modeNames + model.sceneNames)
        model.setMode(n, def)
    }
}

// MARK: Scenes

struct ScenesTab: View {
    @ObservedObject var model: SettingsModel
    @State private var editing: Int?
    @State private var adding = false

    var body: some View {
        Form {
            Section {
                ForEach(Array((model.draft.scenes ?? []).enumerated()), id: \.offset) { i, sc in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(sc.label ?? sc.name)
                            Text(sceneSummary(sc)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Edit") { editing = i }
                    }
                }
                Button { adding = true } label: { Label("Add a scene", systemImage: "plus") }
            } footer: {
                Hint("Run a Shortcut (lights, music), open an app or link, or run a command when changing displays.")
            }
        }
        .formStyle(.grouped)
        .sheet(item: Binding(get: { editing.map { IndexTarget(i: $0) } }, set: { editing = $0?.i })) { t in
            SceneEditor(model: model, index: t.i) { editing = nil }
        }
        .sheet(isPresented: $adding) { SceneEditor(model: model, index: nil) { adding = false } }
    }

    func sceneSummary(_ sc: G9Core.Scene) -> String {
        let m = sc.mode.map { model.title($0) } ?? "no monitor change"
        let n = sc.actions?.count ?? 0
        return n == 0 ? m : "\(m), then \(n) action\(n == 1 ? "" : "s")"
    }
}

struct IndexTarget: Identifiable { let i: Int; var id: Int { i } }

struct ActionDraft: Identifiable, Equatable {
    var id = UUID()
    var kind = "shortcut"     // shortcut, open, shell
    var value = ""
    var before = false

    init() {}
    init(_ a: G9Core.Scene.Action) {
        if let s = a.shortcut { kind = "shortcut"; value = s }
        else if let s = a.open { kind = "open"; value = s }
        else if let s = a.shell { kind = "shell"; value = s }
        before = a.runsBefore
    }
    var action: G9Core.Scene.Action {
        G9Core.Scene.Action(shortcut: kind == "shortcut" ? value : nil, shell: kind == "shell" ? value : nil,
                     open: kind == "open" ? value : nil, when: before ? "before" : nil)
    }
}

struct SceneEditor: View {
    @ObservedObject var model: SettingsModel
    let index: Int?
    let done: () -> Void
    @State private var label = ""
    @State private var mode = ""
    @State private var actions: [ActionDraft] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(index == nil ? "New scene" : "Edit scene").font(.headline)
            Form {
                TextField("Name in the menu", text: $label, prompt: Text("e.g. Game time"))
                Picker("Monitor", selection: $mode) {
                    Text("Don't change it").tag("")
                    ForEach(model.modeNames, id: \.self) { Text(model.title($0)).tag($0) }
                }
                Section("Also do") {
                    ForEach($actions) { $a in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Picker("", selection: $a.kind) {
                                    Text("Run a Shortcut").tag("shortcut")
                                    Text("Open an app or link").tag("open")
                                    Text("Run a command").tag("shell")
                                }
                                .labelsHidden().frame(width: 180)
                                Picker("", selection: $a.before) {
                                    Text("after switching").tag(false)
                                    Text("before switching").tag(true)
                                }
                                .labelsHidden().frame(width: 150)
                                Spacer()
                                Button { actions.removeAll { $0.id == a.id } } label: { Image(systemName: "minus.circle") }
                                    .buttonStyle(.borderless)
                            }
                            if a.kind == "shortcut" && !model.shortcutNames.isEmpty {
                                Picker("Shortcut", selection: $a.value) {
                                    Text("Choose…").tag("")
                                    ForEach(model.shortcutNames, id: \.self) { Text($0).tag($0) }
                                }
                            } else {
                                TextField(a.kind == "open" ? "App name, file or link" : a.kind == "shell" ? "Command" : "Shortcut name",
                                          text: $a.value,
                                          prompt: Text(a.kind == "open" ? "e.g. Steam, or steam://open/bigpicture" : a.kind == "shell" ? "e.g. open -a Slack" : ""))
                            }
                        }
                    }
                    Button { actions.append(ActionDraft()) } label: { Label("Add an action", systemImage: "plus") }
                }
            }
            .formStyle(.grouped)
            HStack {
                if let i = index {
                    Button("Delete", role: .destructive) {
                        var s = model.draft.scenes ?? []
                        if i < s.count { s.remove(at: i) }
                        model.draft.scenes = s.isEmpty ? nil : s
                        done()
                    }
                }
                Spacer()
                Button("Cancel") { done() }.keyboardShortcut(.cancelAction)
                Button(index == nil ? "Add" : "Done") { apply(); done() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(label.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560, height: 520)
        .onAppear {
            guard let i = index, let sc = model.draft.scenes?[safe: i] else { return }
            label = sc.label ?? sc.name
            mode = sc.mode ?? ""
            actions = (sc.actions ?? []).map(ActionDraft.init)
        }
    }

    func apply() {
        let l = label.trimmingCharacters(in: .whitespaces)
        let acts = actions.filter { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }.map(\.action)
        var s = model.draft.scenes ?? []
        if let i = index, i < s.count {
            s[i].label = l; s[i].mode = mode.isEmpty ? nil : mode; s[i].actions = acts.isEmpty ? nil : acts
        } else {
            let n = model.newName(from: l, taken: model.modeNames + model.sceneNames)
            s.append(G9Core.Scene(name: n, label: l, mode: mode.isEmpty ? nil : mode, actions: acts.isEmpty ? nil : acts))
        }
        model.draft.scenes = s
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

// MARK: Automatic switching

struct AutoTab: View {
    @ObservedObject var model: SettingsModel
    @State private var editing: Int?
    @State private var adding = false
    enum Ping { case idle, running, answered, silent }
    @State private var pingState = Ping.idle

    /// One ping (2 s), the same check the presence watcher repeats every 10 seconds.
    func check() {
        let host = pcHost.wrappedValue.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return }
        pingState = .running
        DispatchQueue.global().async {
            let ok = Shell.run("/sbin/ping", ["-c", "1", "-t", "2", host], timeout: 4).status == 0
            DispatchQueue.main.async { pingState = ok ? .answered : .silent }
        }
    }

    static let triggers: [(id: String, label: String)] = [
        ("mac.wake", "The Mac wakes from sleep"),
        ("mac.launch", "The Mac starts up (the app opens at login)"),
        ("mac.screens.wake", "The Mac's screens wake"),
        ("pc.online", "The PC appears on the network"),
        ("pc.offline", "The PC leaves the network"),
        ("pc.wake", "The PC says it woke (needs a task on the PC)"),
        ("pc.boot", "The PC says it started (needs a task on the PC)"),
    ]

    var auto: Binding<AutoConfig> {
        Binding(get: { model.draft.auto ?? AutoConfig() }, set: { model.draft.auto = $0 })
    }

    var body: some View {
        Form {
            Section {
                Toggle("Switch automatically", isOn: Binding(auto.enabled, default: false))
                Hint("When something happens (the Mac wakes, the PC turns on), switch the monitor for you. Before switching it counts down so you can cancel from the menu.")
            }
            Section("Rules") {
                ForEach(Array((auto.wrappedValue.rules ?? []).enumerated()), id: \.offset) { i, r in
                    HStack {
                        Toggle("", isOn: Binding(get: { r.enabled != false }, set: { on in
                            var rs = auto.wrappedValue.rules ?? []
                            rs[i].enabled = on ? nil : false
                            auto.wrappedValue.rules = rs
                        })).labelsHidden()
                        VStack(alignment: .leading) {
                            Text("When \(triggerLabel(r.trigger).lowercased())")
                            Text(ruleSummary(r)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Edit") { editing = i }
                    }
                }
                Button { adding = true } label: { Label("Add a rule", systemImage: "plus") }
            }
            Section("Be polite") {
                Stepper("Count down \(Int(auto.wrappedValue.countdownSeconds)) seconds before switching",
                        value: Binding(auto.countdown, default: 5), in: 0...30)
                Stepper("Don't switch for \(Int(auto.wrappedValue.manualCooldown ?? 10)) minutes after I switch by hand",
                        value: Binding(auto.manualCooldown, default: 10), in: 0...120, step: 5)
                Stepper("Don't take the screen from the Mac if I used it in the last \(Int(auto.wrappedValue.inUseSeconds)) seconds",
                        value: Binding(auto.macInUseSeconds, default: 60), in: 0...600, step: 15)
                Toggle("Don't take the screen from the Mac during a call (mic or camera on)", isOn: Binding(auto.skipDuringCalls, default: true))
            }
            Section {
                HStack {
                    TextField("PC's network address", text: pcHost, prompt: Text("e.g. my-pc.local or 192.168.1.20"))
                    Button(pingState == .running ? "Checking…" : "Check") { check() }
                        .disabled(pcHost.wrappedValue.isEmpty || pingState == .running)
                }
                switch pingState {
                case .answered: Label("The PC answers. \"The PC appears on the network\" will work.", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.green)
                case .silent: Label("No answer. Check the address, that the PC is on, and that Windows allows ping (below).", systemImage: "xmark.circle").font(.caption).foregroundStyle(.red)
                default: EmptyView()
                }
            } header: {
                Text("Watch for the PC")
            } footer: {
                Hint(auto.wrappedValue.isOn
                     ? "Needed for \"The PC appears on the network\". The app pings this address every 10 seconds. Windows blocks ping by default: allow \"File and Printer Sharing (Echo Request)\" in Windows Firewall."
                     : "Turn on \"Switch automatically\" to use this.")
            }
            .disabled(!auto.wrappedValue.isOn)
        }
        .formStyle(.grouped)
        .sheet(item: Binding(get: { editing.map { IndexTarget(i: $0) } }, set: { editing = $0?.i })) { t in
            RuleEditor(model: model, index: t.i) { editing = nil }
        }
        .sheet(isPresented: $adding) { RuleEditor(model: model, index: nil) { adding = false } }
    }

    var pcHost: Binding<String> {
        Binding(get: { auto.wrappedValue.presence?.first(where: { $0.name == "pc" })?.host ?? "" }, set: { h in
            var a = auto.wrappedValue
            var ps = (a.presence ?? []).filter { $0.name != "pc" }
            let t = h.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { ps.append(Presence(name: "pc", host: t)) }
            a.presence = ps.isEmpty ? nil : ps
            auto.wrappedValue = a
        })
    }

    func triggerLabel(_ t: String) -> String { Self.triggers.first { $0.id == t }?.label ?? t }

    func ruleSummary(_ r: AutoRule) -> String {
        var parts = [actionLabel(r.action, model)]
        if let b = r.between, b.count == 2 { parts.append("between \(b[0]) and \(b[1])") }
        if let w = r.weekdays, !w.isEmpty, w.count < 7 {
            let names = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
            parts.append(w.sorted().compactMap { names[safe: $0 - 1] }.joined(separator: " "))
        }
        if let o = r.onlyFrom, !o.isEmpty { parts.append("only from " + o.map { model.title($0) }.joined(separator: " or ")) }
        return parts.joined(separator: ", ")
    }
}

func actionLabel(_ a: String, _ model: SettingsModel) -> String {
    let w = a.split(separator: " ").map(String.init)
    if w.first == "toggle" { return "toggle" }
    if w.first == "unpark" { return "put Mac windows back" }
    let target = w.first == "switch" ? (w.count > 1 ? w[1] : "") : (w.first ?? "")
    return "switch to \(model.title(target))"
}

struct RuleEditor: View {
    @ObservedObject var model: SettingsModel
    let index: Int?
    let done: () -> Void
    @State private var r = AutoRule(trigger: "mac.wake", action: "switch work")
    @State private var timed = false
    @State private var from = hm("07:00")
    @State private var to = hm("19:00")
    @State private var days: Set<Int> = Set(1...7)
    @State private var onlyFrom: Set<String> = []
    @State private var ownCountdown = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(index == nil ? "New rule" : "Edit rule").font(.headline)
            Form {
                Picker("When", selection: $r.trigger) {
                    ForEach(AutoTab.triggers, id: \.id) { Text($0.label).tag($0.id) }
                }
                Picker("Then", selection: $r.action) {
                    ForEach(model.modeNames + model.sceneNames, id: \.self) { Text("Switch to \(model.title($0))").tag("switch \($0)") }
                    Text("Toggle").tag("toggle")
                    Text("Put Mac windows back").tag("unpark")
                }
                Toggle("Only at certain times", isOn: $timed)
                if timed {
                    DatePicker("From", selection: $from, displayedComponents: .hourAndMinute)
                    DatePicker("To", selection: $to, displayedComponents: .hourAndMinute)
                    Hint("It can run past midnight, e.g. 17:00 to 02:00.")
                }
                LabeledContent("Days") {
                    HStack(spacing: 4) {
                        ForEach(Array(["M", "T", "W", "T", "F", "S", "S"].enumerated()), id: \.offset) { i, d in
                            Toggle(d, isOn: Binding(get: { days.contains(i + 1) }, set: { on in
                                if on { days.insert(i + 1) } else { days.remove(i + 1) }
                            }))
                            .toggleStyle(.button)
                        }
                    }
                }
                LabeledContent("Only if the monitor shows") {
                    VStack(alignment: .leading) {
                        ForEach(model.modeNames, id: \.self) { m in
                            Toggle(model.title(m), isOn: Binding(get: { onlyFrom.contains(m) }, set: { on in
                                if on { onlyFrom.insert(m) } else { onlyFrom.remove(m) }
                            }))
                        }
                        Hint(onlyFrom.isEmpty ? "Any mode." : "")
                    }
                }
                Toggle("Its own countdown", isOn: $ownCountdown)
                if ownCountdown {
                    Stepper("\(Int(r.countdown ?? 5)) seconds", value: Binding($r.countdown, default: 5), in: 0...30)
                }
                Toggle("Switch even if I'm using the Mac or just switched by hand", isOn: Binding($r.force, default: false))
            }
            .formStyle(.grouped)
            HStack {
                if let i = index {
                    Button("Delete", role: .destructive) {
                        var a = model.draft.auto ?? AutoConfig()
                        var rs = a.rules ?? []
                        if i < rs.count { rs.remove(at: i) }
                        a.rules = rs.isEmpty ? nil : rs
                        model.draft.auto = a
                        done()
                    }
                }
                Spacer()
                Button("Cancel") { done() }.keyboardShortcut(.cancelAction)
                Button(index == nil ? "Add" : "Done") { apply(); done() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520, height: 600)
        .onAppear {
            if let i = index, let existing = model.draft.auto?.rules?[safe: i] { r = existing }
            else if let first = model.modeNames.first { r.action = "switch \(first)" }
            if let b = r.between, b.count == 2 { timed = true; from = hm(b[0]); to = hm(b[1]) }
            days = Set(r.weekdays ?? Array(1...7))
            onlyFrom = Set(r.onlyFrom ?? [])
            ownCountdown = r.countdown != nil
        }
    }

    func apply() {
        var rule = r
        rule.between = timed ? [hmString(from), hmString(to)] : nil
        rule.weekdays = days.count == 7 || days.isEmpty ? nil : days.sorted()
        rule.onlyFrom = onlyFrom.isEmpty ? nil : model.modeNames.filter { onlyFrom.contains($0) }
        if !ownCountdown { rule.countdown = nil }
        if rule.force == false { rule.force = nil }
        var a = model.draft.auto ?? AutoConfig()
        var rs = a.rules ?? []
        if let i = index, i < rs.count { rs[i] = rule } else { rs.append(rule) }
        a.rules = rs
        model.draft.auto = a
    }
}

// MARK: Advanced

struct AdvancedTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                TextField("Send each switch to (web address)", text: Binding(get: { model.draft.events?.webhook ?? "" }, set: { v in
                    let t = v.trimmingCharacters(in: .whitespaces)
                    model.draft.events = t.isEmpty ? nil : Config.Events(webhook: t)
                }), prompt: Text("e.g. a Home Assistant webhook URL"))
            } header: {
                Text("Tell another app")
            } footer: {
                Hint("The app sends a short message here when a switch starts, finishes or fails, for example to trigger a Home Assistant automation.")
            }
            Section {
                Picker("Monitor model", selection: Binding(get: { model.draft.profile ?? "samsung-g95nc-1009.2" }, set: {
                    model.draft.profile = $0 == "samsung-g95nc-1009.2" ? nil : $0
                })) {
                    ForEach(ProfileStore.list(), id: \.self) { Text($0).tag($0) }
                }
                Picker("Talk to the monitor through", selection: Binding(get: { model.draft.transport ?? "betterdisplay" }, set: {
                    model.draft.transport = $0 == "betterdisplay" ? nil : $0
                })) {
                    Text("BetterDisplay").tag("betterdisplay")
                    Text("macOS directly, no BetterDisplay (experimental)").tag("native")
                }
            } header: {
                Text("Monitor connection")
            } footer: {
                Hint("Leave these alone unless you have a different monitor or firmware.")
            }
            Section {
                Toggle("Let links switch the monitor", isOn: Binding(get: { model.draft.links == "on" }, set: { model.draft.links = $0 ? "on" : nil }))
            } header: {
                Text("Links")
            } footer: {
                Hint("For g95nc:// links from Shortcuts, Stream Deck and the like, such as g95nc://switch/work. Off by default because any web page can open one. A link that runs a scene always asks first.")
            }
            Section("Files") {
                HStack {
                    Button("Show settings file") { model.app?.openConfig() }
                    Button("Open log") { model.app?.openLog() }
                    Spacer()
                    Button("Reload") { model.load(); model.app?.reload() }
                }
                Hint("Settings are stored in \(Paths.configFile), so they can be copied to another Mac.")
            }
        }
        .formStyle(.grouped)
    }
}

/// One Settings window, reused.
final class SettingsWindow {
    static let shared = SettingsWindow()
    let model = SettingsModel()
    private var window: NSWindow?

    func show(app: AppDelegate, tab: SettingsTab? = nil) {
        model.app = app
        if let t = tab { model.tab = t }
        model.load()
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
            w.title = "G95NC Switcher Settings"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
