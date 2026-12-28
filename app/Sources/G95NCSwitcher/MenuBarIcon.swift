import AppKit

/// Menu bar icons: SF Symbols at 16 pt (what SwiftBar drew for the old G9 menu), redrawn on a canvas as tall
/// as the menu bar with their visible part centered. A symbol's image includes space for text below its
/// baseline, and the laptop is wider than a square item, so drawn as-is it sat slightly high.
enum MenuBarIcon {
    private static var cache: [String: NSImage] = [:]

    static func image(_ symbol: String, description: String) -> NSImage? {
        if let c = cache[symbol] { return c }
        guard let sym = NSImage(systemSymbolName: symbol, accessibilityDescription: description)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)) else { return nil }
        let height = NSStatusBar.system.thickness
        var out = sym
        if let ink = inkRows(sym) {
            let y: CGFloat = (height - CGFloat(ink.top - ink.bottom)) / 2 - CGFloat(ink.bottom)
            out = NSImage(size: NSSize(width: sym.size.width, height: height), flipped: false) { _ in
                sym.draw(in: NSRect(x: 0, y: y, width: sym.size.width, height: sym.size.height))
                return true
            }
            out.accessibilityDescription = description
        }
        out.isTemplate = true
        cache[symbol] = out
        return out
    }

    /// The lowest and highest rows with ink, in points from the image's bottom edge.
    static func inkRows(_ img: NSImage, scale: Int = 4) -> (bottom: Double, top: Double)? {
        let w = Int(ceil(img.size.width)) * scale, h = Int(ceil(img.size.height)) * scale
        guard w > 0, h > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = img.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        img.draw(in: NSRect(origin: .zero, size: img.size))
        NSGraphicsContext.restoreGraphicsState()
        var minRow = h, maxRow = -1   // bitmap rows count from the top
        for y in 0..<h {
            for x in 0..<w where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 {
                minRow = min(minRow, y); maxRow = max(maxRow, y); break
            }
        }
        guard maxRow >= 0 else { return nil }
        let s = Double(scale)
        return (Double(h - 1 - maxRow) / s, Double(h - minRow) / s)
    }
}
