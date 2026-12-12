import AppKit
import SwiftUI
import G9Core

/// `G95NCSwitcher --render-settings <dir>`: draw each Settings page (and the editors) to PNGs, in this
/// process's own offscreen windows, so no screen recording permission is needed. For reviews and docs.
enum SettingsRenderer {
    static func run(dir: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let m = SettingsModel()
        m.load()
        NSApp.appearance = NSAppearance(named: .aqua)
        let pages: [(String, AnyView, CGSize)] = [
            ("1-general", AnyView(page("General") { GeneralTab(model: m) }), CGSize(width: 600, height: 560)),
            ("2-monitor", AnyView(page("Monitor") { MonitorTab(model: m) }), CGSize(width: 600, height: 560)),
            ("3-modes", AnyView(page("Modes") { ModesTab(model: m) }), CGSize(width: 600, height: 560)),
            ("4-scenes", AnyView(page("Scenes") { ScenesTab(model: m) }), CGSize(width: 600, height: 560)),
            ("5-automatic", AnyView(page("Automatic") { AutoTab(model: m) }), CGSize(width: 600, height: 760)),
            ("6-advanced", AnyView(page("Advanced") { AdvancedTab(model: m) }), CGSize(width: 600, height: 560)),
            ("7-edit-mode", AnyView(ModeEditor(model: m, name: "work", isNew: false) {}), CGSize(width: 440, height: 360)),
            ("8-new-scene", AnyView(SceneEditor(model: m, index: nil) {}), CGSize(width: 560, height: 520)),
            ("9-new-rule", AnyView(RuleEditor(model: m, index: nil) {}), CGSize(width: 520, height: 760)),
        ]
        for (name, view, size) in pages {
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
                .background(Color(nsColor: .windowBackgroundColor)))
            host.frame = NSRect(origin: .zero, size: size)
            let w = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
                             styleMask: [.borderless], backing: .buffered, defer: false)
            w.contentView = host
            w.orderFrontRegardless()
            for _ in 0..<5 { RunLoop.current.run(until: Date().addingTimeInterval(0.15)); host.layoutSubtreeIfNeeded() }
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            rep.size = size
            host.cacheDisplay(in: host.bounds, to: rep)
            w.orderOut(nil)
            let path = dir + "/" + name + ".png"
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            print(path)
        }
    }

    private static func page<V: View>(_ title: String, @ViewBuilder _ v: () -> V) -> some View {
        VStack(spacing: 0) {
            Text(title).font(.headline).padding(.top, 14).padding(.bottom, 4)
            v()
        }
    }
}
