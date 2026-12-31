import AppKit
import ScreenCaptureKit

/// Samples the field's background color next to the caret with a tiny screenshot (Screen Recording permission),
/// so suggestions can match their surroundings: readable contrast on any page, and a solid backing when the
/// suggestion has to sit over existing text. Only pixels from the target window are sampled.
enum Backdrop {
    private static var cached: (pid: pid_t, title: String?, point: CGPoint, date: Date, color: NSColor)?
    private static var generation = 0
    private static let cacheTTL: TimeInterval = 2.5

    /// Clears the cached background color when the active window or view may have changed.
    static func invalidate() {
        cached = nil
        generation += 1
    }

    /// `rect` in global top-left coordinates (Accessibility space). Calls back on the main thread.
    static func sample(_ rect: CGRect, pid: pid_t, title: String?, done: @escaping (NSColor?) -> Void) {
        guard !SecureInput.isEnabled, ScreenContext.permitted, rect.width >= 1, rect.height >= 1 else { return done(nil) }
        if let c = cached, c.pid == pid, c.title == title,
           (0..<cacheTTL).contains(Date().timeIntervalSince(c.date)),
           abs(c.point.x - rect.minX) < 120, abs(c.point.y - rect.midY) < 60 {
            return done(c.color)
        }
        generation += 1
        let stamp = generation
        let anchor = CGPoint(x: rect.minX, y: rect.midY)
        Task.detached(priority: .userInitiated) {
            let color = await capture(rect, pid: pid, caret: anchor, title: title)
            await MainActor.run {
                guard stamp == generation, !SecureInput.isEnabled, ScreenContext.permitted else { return done(nil) }
                if let color { cached = (pid, title, anchor, Date(), color) }
                done(color)
            }
        }
    }

    private static func capture(_ rect: CGRect, pid: pid_t, caret: CGPoint, title: String?) async -> NSColor? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              let window = ScreenContext.window(in: content, pid: pid, caret: caret, title: title),
              let display = content.displays.first(where: { $0.frame.contains(caret) }) else { return nil }
        let r = rect.intersection(window.frame).intersection(display.frame)
        guard r.width >= 1, r.height >= 1 else { return nil }
        let filter = SCContentFilter(display: display, including: [window])
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = r.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        cfg.width = max(1, Int(r.width))     // one pixel per point is plenty for a color
        cfg.height = max(1, Int(r.height))
        cfg.showsCursor = false
        guard !SecureInput.isEnabled,
              let img = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { return nil }
        return dominant(img)
    }

    /// Most common color (quantized), i.e. the background even when a few glyphs are in the strip.
    static func dominant(_ img: CGImage) -> NSColor? {
        let w = img.width, h = img.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        var counts: [UInt16: (n: Int, r: Int, g: Int, b: Int)] = [:]
        for i in stride(from: 0, to: px.count, by: 4) {
            let r = Int(px[i]), g = Int(px[i + 1]), b = Int(px[i + 2])
            let key = UInt16(r >> 4) << 8 | UInt16(g >> 4) << 4 | UInt16(b >> 4)
            var c = counts[key] ?? (0, 0, 0, 0)
            c.n += 1; c.r += r; c.g += g; c.b += b
            counts[key] = c
        }
        guard let best = counts.values.max(by: { $0.n < $1.n }) else { return nil }
        let n = CGFloat(best.n) * 255
        return NSColor(srgbRed: CGFloat(best.r) / n, green: CGFloat(best.g) / n, blue: CGFloat(best.b) / n, alpha: 1)
    }

    /// Perceived brightness, 0…1.
    static func luminance(_ c: NSColor) -> CGFloat {
        guard let s = c.usingColorSpace(.sRGB) else { return 0.5 }
        return 0.299 * s.redComponent + 0.587 * s.greenComponent + 0.114 * s.blueComponent
    }
}
