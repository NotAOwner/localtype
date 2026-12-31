import AppKit

/// Click-through floating panel that shows the suggestion at the caret: inline ghost text in the field's own font
/// (default), or a small bubble. Typo fixes strike through the typo and show the fix after it.
final class Overlay {
    private let panel: NSPanel
    var isVisible: Bool { panel.isVisible }
    var isPreview: Bool {
        if case .suggestion(_, _, _, _, let provisional)? = last { return provisional }
        return false
    }
    var appearanceName: NSAppearance.Name? { panel.appearance?.name }
    private let container = NSView()
    private let bubble = NSVisualEffectView()
    private let label = NSTextField(labelWithString: "")
    private let keycap = NSView()
    private let hint = NSTextField(labelWithString: "")
    private let strike = NSView()
    private static let textMetrics = NSLayoutManager()

    /// Font and color of the field the suggestion belongs to (set before each show).
    var fieldStyle: TextStyle?
    /// The field's background next to the caret, sampled from the screen (may arrive after the suggestion).
    var backdrop: NSColor?
    /// The suggestion sits over existing text: draw it on a solid backing so both stay readable.
    var coverText = false
    /// Where the covered text ends (Cocoa x): the backing reaches at least this far.
    var coverUntilX: CGFloat?
    /// Right edge of the focused text field (Cocoa x), so inline ghost text switches to a bubble instead of overflowing.
    var fieldMaxX: CGFloat?
    private enum LastContent {
        case suggestion(text: String, caret: NSRect, isFix: Bool, typo: NSRect?, provisional: Bool)
        case emoji(items: [Emoji.Item], selected: Int, caret: NSRect)
    }
    private var last: LastContent?

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = container

        bubble.material = .popover
        bubble.state = .active
        bubble.wantsLayer = true
        bubble.layer?.cornerRadius = LT.Radius.well
        bubble.layer?.borderWidth = 0.5
        container.wantsLayer = true
        keycap.wantsLayer = true
        keycap.layer?.cornerRadius = LT.Radius.keycap
        bubble.layer?.masksToBounds = true

        label.lineBreakMode = .byClipping
        hint.font = LT.Text.mono(10, weight: .semibold)
        strike.wantsLayer = true
        strike.layer?.backgroundColor = LT.Palette.danger.withAlphaComponent(0.85).cgColor
        for v in [bubble, strike, label, keycap, hint] { container.addSubview(v) }
    }

    private var inline: Bool { Settings.suggestionStyle == 0 }

    private func font(_ caret: NSRect) -> NSFont {
        if inline, let f = fieldStyle?.font { return f }
        return .systemFont(ofSize: max(11, min(caret.height * 0.8, 20)))
    }

    static let ghostOpacity: CGFloat = 0.54
    static let nextWordOpacity: CGFloat = 0.66
    static let restOpacity: CGFloat = 0.40

    /// Picks a legible ghost-text ink color, falling back to high-contrast black or white if an app reports
    /// a foreground color that blends into the sampled background.
    static func contrastInk(fieldColor: NSColor?, backdrop: NSColor?, alpha: CGFloat) -> NSColor {
        if let c = fieldColor?.usingColorSpace(.sRGB), c.alphaComponent > 0.2 {
            if let bg = backdrop {
                let diff = abs(Backdrop.luminance(c) - Backdrop.luminance(bg))
                if diff >= 0.30 { return c.withAlphaComponent(alpha) }
                return NSColor(white: Backdrop.luminance(bg) > 0.55 ? 0 : 1, alpha: alpha)
            }
            return c.withAlphaComponent(alpha)
        }
        if let bg = backdrop {
            return NSColor(white: Backdrop.luminance(bg) > 0.55 ? 0 : 1, alpha: alpha)
        }
        return LT.Palette.ink.withAlphaComponent(alpha)
    }

    private func ghostInk(alpha: CGFloat) -> NSColor {
        Self.contrastInk(fieldColor: fieldStyle?.color, backdrop: backdrop, alpha: alpha)
    }

    /// A faded version of the field's ink, with enough contrast on light and dark backgrounds.
    private var ghostColor: NSColor { ghostInk(alpha: Self.ghostOpacity) }

    /// Emphasizes the next word that a single word-accept press inserts, while keeping the rest softer.
    private func inlineGhostText(_ text: String, font: NSFont) -> NSAttributedString {
        guard Settings.keyAcceptWord != nil else {
            return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ghostColor])
        }
        let (first, rest) = Controller.splitWord(text)
        guard !first.isEmpty, !rest.isEmpty else {
            return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ghostInk(alpha: Self.nextWordOpacity)])
        }
        let s = NSMutableAttributedString(string: first, attributes: [.font: font, .foregroundColor: ghostInk(alpha: Self.nextWordOpacity)])
        s.append(NSAttributedString(string: rest, attributes: [.font: font, .foregroundColor: ghostInk(alpha: Self.restOpacity)]))
        return s
    }

    /// Draw again with what's known now (the background sample usually lands just after the suggestion).
    func refresh() {
        guard panel.isVisible, let last else { return }
        switch last {
        case .suggestion(let text, let caret, let isFix, let typo, let provisional):
            show(text, at: caret, isFix: isFix, typo: typo, provisional: provisional)
        case .emoji(let items, let selected, let caret):
            showEmoji(items, selected: selected, at: caret)
        }
    }

    private var acceptHint: String? { (Settings.keyAcceptWord ?? Settings.keyAcceptAll)?.display }

    /// The shortcut appears when the complete suggestion is ready, so it only moves into place once.
    func show(_ text: String, at caret: NSRect, isFix: Bool = false, typo: NSRect? = nil, provisional: Bool = false) {
        last = .suggestion(text: text, caret: caret, isFix: isFix, typo: typo, provisional: provisional)
        let f = font(caret)
        if isFix {
            let s = inline && typo != nil ? " " + text : "✎ " + text
            present(NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: LT.Palette.warning]),
                    hint: acceptHint, at: caret, strikeThrough: inline ? typo : nil, plainSuggestion: false)
        } else {
            present(inlineGhostText(text, font: f), hint: provisional ? nil : acceptHint, at: caret)
        }
    }

    /// The selected emoji and its name, followed by the other matches; ↓ / ↑ cycle through them.
    func showEmoji(_ items: [Emoji.Item], selected: Int, at caret: NSRect) {
        guard items.indices.contains(selected) else { return }
        last = .emoji(items: items, selected: selected, caret: caret)
        let f = font(caret)
        let small = NSFont.systemFont(ofSize: max(10, f.pointSize * 0.8))
        let s = NSMutableAttributedString()
        s.append(NSAttributedString(string: items[selected].char + " ", attributes: [.font: NSFont.systemFont(ofSize: f.pointSize)]))
        if !items[selected].name.isEmpty {
            s.append(NSAttributedString(string: items[selected].name, attributes: [.font: small, .foregroundColor: LT.Palette.inkMuted]))
        }
        let others = items.indices.filter { $0 != selected }.map { items[$0].char }
        if !others.isEmpty {
            s.append(NSAttributedString(string: "   " + others.joined(separator: " "), attributes: [
                .font: small, .foregroundColor: LT.Palette.inkSubtle]))
        }
        // Emoji always get the bubble: they're a picker, not ghost text.
        let keys = [acceptHint, others.isEmpty ? nil : "↓/→ next"].compactMap { $0 }
        present(s, hint: keys.isEmpty ? nil : keys.joined(separator: "   "), at: caret, forceBubble: true, plainSuggestion: false)
    }

    private func present(_ text: NSAttributedString, hint hintText: String?, at caret: NSRect,
                         strikeThrough typo: NSRect? = nil, forceBubble: Bool = false, plainSuggestion: Bool = true) {
        let point = NSPoint(x: caret.maxX, y: caret.midY)
        let frame = (NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main)?.visibleFrame
        let margin: CGFloat = 7
        let inset: CGFloat = 2   // NSTextField labels draw 2 pt in from their frame.
        let keyPad: CGFloat = 4
        let keyGap: CGFloat = 5

        hint.stringValue = hintText ?? ""
        hint.sizeToFit()
        let keyWidth = hintText == nil ? 0 : hint.frame.width + keyPad * 2
        let inlineLead = typo.map { max(0, caret.maxX - $0.minX) } ?? 0
        label.attributedStringValue = text
        label.sizeToFit()
        let inlineWidth = label.frame.width - inset + (hintText == nil ? 0 : keyGap + keyWidth)
        let isRTL = ChatCompletion.startsRightToLeft(text.string)
        let wouldCoverTypedText = frame.map { caret.maxX + inlineWidth > $0.maxX - margin } ?? false
        let overflowsField = fieldMaxX.map { caret.maxX + inlineWidth > $0 + 18 } ?? false
        let useBubble = !inline || forceBubble || isRTL || wouldCoverTypedText || overflowsField || (coverText && backdrop == nil)
        let solid = !useBubble && coverText && backdrop != nil
        let lead = useBubble ? 0 : inlineLead
        let pad: CGFloat = useBubble ? 7 : 0
        let gap = hintText == nil ? 0 : keyGap

        // Bubbles get the sampled field appearance and their own baseline below (or above) the caret.
        if useBubble, let backdrop {
            panel.appearance = NSAppearance(named: Backdrop.luminance(backdrop) > 0.55 ? .aqua : .darkAqua)
        } else {
            panel.appearance = nil
        }
        if useBubble && plainSuggestion {
            let line = text.string.trimmingCharacters(in: .whitespaces)
            let f = text.length > 0 ? text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil
            var attrs: [NSAttributedString.Key: Any] = [
                .font: f ?? LT.Text.body, .foregroundColor: LT.Palette.ink,
            ]
            if isRTL {
                let style = NSMutableParagraphStyle()
                style.baseWritingDirection = .rightToLeft
                style.alignment = .right
                attrs[.paragraphStyle] = style
            }
            label.attributedStringValue = NSAttributedString(string: line, attributes: attrs)
            label.sizeToFit()
        }
        let maxLabelWidth = frame.map { max(20, $0.width - 2 * margin - 2 * pad - gap - keyWidth) } ?? label.frame.width
        let labelWidth = useBubble ? min(label.frame.width, maxLabelWidth) : label.frame.width
        let labelOffset = useBubble ? pad : lead - inset
        let length = labelOffset + labelWidth
        var width = length + gap + keyWidth + pad
        let keyHeight = hint.frame.height + 2
        let labelHeight = label.frame.height
        let h: CGFloat
        let bottom: CGFloat
        let labelY: CGFloat
        let keyY: CGFloat
        if useBubble {
            h = max(labelHeight, caret.height, hintText == nil ? 0 : keyHeight) + 6
            bottom = caret.minY - h - 4
            labelY = (h - labelHeight) / 2
            keyY = (h - keyHeight) / 2
        } else {
            // Accessibility reports the line's bottom. Its baseline is one font descent above it,
            // even when paragraph spacing gives the line a taller rectangle.
            let f = font(caret)
            let descent = Self.textMetrics.defaultLineHeight(for: f) - Self.textMetrics.defaultBaselineOffset(for: f)
            let labelBottom = caret.minY + descent - label.lastBaselineOffsetFromBottom
            let keyBottom = caret.midY - keyHeight / 2
            bottom = min(caret.minY, labelBottom, hintText == nil ? caret.minY : keyBottom)
            let top = max(caret.maxY, labelBottom + labelHeight, hintText == nil ? caret.maxY : keyBottom + keyHeight)
            h = top - bottom
            labelY = labelBottom - bottom
            keyY = keyBottom - bottom
        }
        label.lineBreakMode = useBubble ? .byTruncatingTail : .byClipping
        label.frame = NSRect(x: labelOffset, y: labelY, width: labelWidth, height: labelHeight)
        hint.frame.origin = NSPoint(x: length + gap + keyPad, y: keyY + 1)
        keycap.frame = NSRect(x: length + gap, y: keyY, width: keyWidth, height: keyHeight)
        hint.isHidden = hintText == nil
        keycap.isHidden = hint.isHidden
        panel.effectiveAppearance.performAsCurrentDrawingAppearance {
            let ink = useBubble ? LT.Palette.ink : ghostColor
            let keyInk = ink.usingColorSpace(.sRGB) ?? ink
            hint.textColor = keyInk.withAlphaComponent(useBubble ? 0.78 : 0.8)
            keycap.layer?.backgroundColor = keyInk.withAlphaComponent(useBubble ? 0.10 : 0.12).cgColor
            bubble.layer?.borderColor = LT.Palette.hairlineStrong.cgColor
            strike.layer?.backgroundColor = LT.Palette.danger.withAlphaComponent(0.85).cgColor
        }

        bubble.isHidden = !useBubble
        bubble.frame = NSRect(x: 0, y: 0, width: width, height: h)
        container.layer?.backgroundColor = solid ? backdrop?.cgColor : nil
        strike.isHidden = useBubble || typo == nil
        if let typo, !useBubble {
            strike.frame = NSRect(x: 0, y: (typo.midY - bottom).rounded(), width: typo.width, height: 1.5)
        }

        var origin = NSPoint(x: useBubble && isRTL ? caret.maxX - width : caret.maxX - lead, y: bottom)
        if solid, let frame, let end = coverUntilX, end > origin.x + width {
            width = max(width, min(end + 2, frame.maxX) - origin.x)
        }
        if useBubble {
            if let frame {
                origin.x = max(frame.minX + margin, min(origin.x, frame.maxX - width - margin))
                if origin.y < frame.minY + margin { origin.y = caret.maxY + 4 }
                origin.y = min(origin.y, frame.maxY - h - margin)
            }
        }
        panel.hasShadow = useBubble
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: h)), display: true)
        if panel.isVisible { panel.alphaValue = 1; return }
        let animate = !LT.Motion.reduceMotion
        panel.alphaValue = animate ? 0.8 : 1
        panel.orderFrontRegardless()
        if animate { NSAnimationContext.runAnimationGroup { $0.duration = LT.Motion.quickFade; panel.animator().alphaValue = 1 } }
    }

    var isBubbleVisible: Bool { panel.isVisible && !bubble.isHidden }

    func hide() { panel.orderOut(nil); last = nil }
}

/// Brief non-activating status pill shown when toggling LocalType via keyboard shortcuts.
final class StatusHUD {
    static let shared = StatusHUD()

    private let panel: NSPanel
    private let background = NSVisualEffectView()
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let stack = NSStackView()
    private var hideWork: DispatchWorkItem?
    private var generation = 0
    var isVisible: Bool { panel.isVisible }

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .statusBar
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

        icon.imageScaling = .scaleNone
        icon.translatesAutoresizingMaskIntoConstraints = false
        label.font = LT.Text.calloutMedium
        label.textColor = LT.Palette.ink

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = LT.Space.sm
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 13, bottom: 8, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(label)
        background.addSubview(stack)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 15),
            icon.heightAnchor.constraint(equalToConstant: 15),
            stack.topAnchor.constraint(equalTo: background.topAnchor),
            stack.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: background.trailingAnchor),
        ])
        panel.contentView = background
    }

    func show(_ message: String, symbol: String, accent: Bool = true, duration: TimeInterval = 1.35) {
        hideWork?.cancel()
        generation &+= 1
        let gen = generation
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        icon.contentTintColor = accent ? LT.Palette.accentText : LT.Palette.inkMuted
        label.stringValue = message
        background.effectiveAppearance.performAsCurrentDrawingAppearance {
            background.layer?.borderColor = LT.Palette.hairlineStrong.cgColor
        }
        let size = stack.fittingSize
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let origin = NSPoint(x: visible.midX - size.width / 2, y: visible.minY + 42)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        if LT.Motion.reduceMotion {
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        } else {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = LT.Motion.popoverFade; panel.animator().alphaValue = 1 }
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen else { return }
            if LT.Motion.reduceMotion {
                self.panel.orderOut(nil)
            } else {
                NSAnimationContext.runAnimationGroup({ $0.duration = 0.18; self.panel.animator().alphaValue = 0 }) {
                    guard self.generation == gen else { return }
                    self.panel.orderOut(nil)
                }
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }
}
