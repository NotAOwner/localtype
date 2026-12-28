import AppKit

/// A small numbered list under the text (alternative words, synonyms). Press 1–n to pick; Esc closes.
final class ChoicesPanel {
    private let panel: NSPanel
    private let background = NSVisualEffectView()
    private let stack = NSStackView()
    private let title = NSTextField(labelWithString: "")
    private(set) var items: [String] = []
    var isVisible: Bool { panel.isVisible }

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        background.material = .popover
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 10
        background.layer?.cornerCurve = .continuous
        background.layer?.borderWidth = 0.5
        background.layer?.masksToBounds = true
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = LT.Space.sm
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 11, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: background.topAnchor),
            stack.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor),
        ])
        panel.contentView = background
        title.font = LT.Text.label
        title.textColor = LT.Palette.inkMuted
    }

    /// Shows `items` below `anchor` (Cocoa screen coordinates).
    func show(_ items: [String], heading: String, below anchor: NSRect) {
        self.items = items
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        background.effectiveAppearance.performAsCurrentDrawingAppearance {
            background.layer?.borderColor = LT.Palette.hairlineStrong.cgColor
        }
        title.stringValue = heading
        stack.addArrangedSubview(title)
        stack.setCustomSpacing(LT.Space.md, after: title)
        for (i, item) in items.enumerated() {
            let number = NSTextField(labelWithString: "\(i + 1)")
            number.font = LT.Text.numeric(11, weight: .semibold)
            number.textColor = LT.Palette.accentText
            number.alignment = .right
            number.widthAnchor.constraint(equalToConstant: 14).isActive = true
            let text = NSTextField(labelWithString: item.trimmingCharacters(in: .whitespaces))
            text.font = LT.Text.body
            text.textColor = LT.Palette.ink
            text.lineBreakMode = .byTruncatingTail
            let row = NSStackView(views: [number, text])
            row.orientation = .horizontal
            row.alignment = .firstBaseline
            row.spacing = LT.Space.md
            row.setAccessibilityLabel("\(i + 1). \(text.stringValue)")
            stack.addArrangedSubview(row)
        }
        let size = stack.fittingSize
        var origin = NSPoint(x: anchor.minX - 9, y: anchor.minY - size.height - 4)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) }) ?? NSScreen.main {
            origin.x = min(max(origin.x, screen.visibleFrame.minX + 8), screen.visibleFrame.maxX - size.width - 8)
            if origin.y < screen.visibleFrame.minY + 8 { origin.y = anchor.maxY + 4 }   // no room below: show above
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        guard !panel.isVisible else { return }
        if LT.Motion.reduceMotion {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            return
        }
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = LT.Motion.popoverFade; panel.animator().alphaValue = 1 }
    }

    func hide() { panel.orderOut(nil); items = [] }
}
