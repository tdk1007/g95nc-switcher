import AppKit
import Carbon.HIToolbox

/// A keyboard shortcut: a key plus at least one of ⌃ ⌥ ⌘ (⇧ may be added).
struct Shortcut: Codable, Equatable {
    var keyCode: UInt16
    var modifiers: UInt          // NSEvent.ModifierFlags raw value (device-independent bits only)
    var key: String              // what the key shows, e.g. "G" or "F5"

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }

    var display: String {
        var s = ""
        if flags.contains(.control) { s += "⌃" }
        if flags.contains(.option) { s += "⌥" }
        if flags.contains(.shift) { s += "⇧" }
        if flags.contains(.command) { s += "⌘" }
        return s + key
    }

    var carbonModifiers: UInt32 {
        var m: UInt32 = 0
        if flags.contains(.command) { m |= UInt32(cmdKey) }
        if flags.contains(.option) { m |= UInt32(optionKey) }
        if flags.contains(.control) { m |= UInt32(controlKey) }
        if flags.contains(.shift) { m |= UInt32(shiftKey) }
        return m
    }

    /// A shortcut from a key press, or nil when it has no ⌃/⌥/⌘ (a plain key would fire while typing).
    init?(event e: NSEvent) {
        let f = e.modifierFlags.intersection([.control, .option, .shift, .command])
        guard !f.intersection([.control, .option, .command]).isEmpty else { return nil }
        keyCode = e.keyCode
        modifiers = f.rawValue
        key = Shortcut.name(for: e)
    }

    static func name(for e: NSEvent) -> String {
        let special: [UInt16: String] = [
            UInt16(kVK_F1): "F1", UInt16(kVK_F2): "F2", UInt16(kVK_F3): "F3", UInt16(kVK_F4): "F4",
            UInt16(kVK_F5): "F5", UInt16(kVK_F6): "F6", UInt16(kVK_F7): "F7", UInt16(kVK_F8): "F8",
            UInt16(kVK_F9): "F9", UInt16(kVK_F10): "F10", UInt16(kVK_F11): "F11", UInt16(kVK_F12): "F12",
            UInt16(kVK_Space): "Space", UInt16(kVK_Return): "↩", UInt16(kVK_Tab): "⇥",
            UInt16(kVK_LeftArrow): "←", UInt16(kVK_RightArrow): "→", UInt16(kVK_UpArrow): "↑", UInt16(kVK_DownArrow): "↓",
        ]
        if let s = special[e.keyCode] { return s }
        return (e.charactersIgnoringModifiers ?? "?").uppercased()
    }

    // Saved in the app's preferences (a per-person setting, not part of the shareable config file).
    private static let defaultsKey = "toggleShortcut"
    static func load() -> Shortcut? {
        guard let d = UserDefaults.standard.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(Shortcut.self, from: d)
    }
    static func save(_ s: Shortcut?) {
        if let s = s, let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: defaultsKey) }
        else { UserDefaults.standard.removeObject(forKey: defaultsKey) }
    }
}

/// One system-wide hotkey through Carbon's RegisterEventHotKey. It needs no Accessibility or Input
/// Monitoring permission, and fires whichever app is in front.
final class HotKey {
    static let shared = HotKey()
    var action: (() -> Void)?
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?

    /// Register `s` (nil = none). False when macOS refuses it (another app may own that combination).
    @discardableResult
    func set(_ s: Shortcut?) -> Bool {
        if let r = ref { UnregisterEventHotKey(r); ref = nil }
        guard let s = s else { return true }
        installHandler()
        let id = EventHotKeyID(signature: OSType(0x4739_4E43), id: 1)   // "G9NC"
        return RegisterEventHotKey(UInt32(s.keyCode), s.carbonModifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr
    }

    private func installHandler() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async { HotKey.shared.action?() }
            return noErr
        }, 1, &spec, nil, &handler)
    }
}
