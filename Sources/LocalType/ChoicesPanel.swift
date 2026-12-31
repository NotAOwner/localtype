import AppKit

/// A small numbered list under the text (alternative words, synonyms).
/// Press 1–n, use ↓/↑ + Return/Tab, or click an item to pick; Esc closes.
final class ChoicesPanel {
    private let panel: NSPanel
    private let background = NSVisualEffectView()
    private let stack = NSStackView()
    private let title = NSTextField(labelWithString: "")
    private var rows: [ChoiceRowView] = []
    private(set) var items: [String] = []
    private(set) var selectedIndex: Int?
    var onSelect: ((Int) -> Void)?
    var isVisible: Bool { panel.isVisible }
    var frame: NSRect { panel.frame }
    var hasRenderedRows: Bool { !stack.arrangedSubviews.isEmpty }

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = false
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
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 9, left: 8, bottom: 9, right: 8)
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

    /// True if a Quartz top-left screen point falls inside the open panel.
    func contains(cgPoint point: CGPoint) -> Bool {
        guard isVisible, let primaryH = NSScreen.screens.first?.frame.height else { return false }
        let cocoa = NSPoint(x: point.x, y: primaryH - point.y)
        return panel.frame.contains(cocoa)
    }

    func moveSelection(delta: Int) {
        guard !items.isEmpty else { return }
        if let current = selectedIndex {
            selectedIndex = (current + delta + items.count) % items.count
        } else {
            selectedIndex = delta >= 0 ? 0 : items.count - 1
        }
        updateHighlights()
    }

    private func updateHighlights() {
        for (i, row) in rows.enumerated() {
            row.isHighlighted = (i == selectedIndex)
        }
    }

    /// Shows `items` below `anchor` (Cocoa screen coordinates).
    func show(_ items: [String], heading: String, below anchor: NSRect) {
        self.items = items
        selectedIndex = nil
        rows = []
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        background.effectiveAppearance.performAsCurrentDrawingAppearance {
            background.layer?.borderColor = LT.Palette.hairlineStrong.cgColor
        }
        title.stringValue = heading
        let header = NSStackView(views: [title])
        header.orientation = .horizontal
        header.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        stack.addArrangedSubview(header)
        stack.setCustomSpacing(LT.Space.sm, after: header)
        for (i, item) in items.enumerated() {
            let row = ChoiceRowView(index: i, text: item.trimmingCharacters(in: .whitespaces),
                                    onEnter: { [weak self] entered in
                                        guard let self else { return }
                                        self.selectedIndex = entered
                                        self.updateHighlights()
                                    },
                                    onExit: { [weak self] exited in
                                        guard let self, self.selectedIndex == exited else { return }
                                        self.selectedIndex = nil
                                        self.updateHighlights()
                                    },
                                    onClick: { [weak self] index in
                                        self?.onSelect?(index)
                                    })
            rows.append(row)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
        }
        let size = stack.fittingSize
        var origin = NSPoint(x: anchor.minX - 9, y: anchor.minY - size.height - 4)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) }) ?? NSScreen.main {
            let vis = screen.visibleFrame
            origin.x = min(max(origin.x, vis.minX + 8), vis.maxX - size.width - 8)
            if origin.y < vis.minY + 8 { origin.y = anchor.maxY + 4 }   // no room below: show above
            origin.y = min(origin.y, vis.maxY - size.height - 8)
            origin.y = max(origin.y, vis.minY + 8)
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

    func hide() {
        panel.orderOut(nil)
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        items = []
        rows = []
        selectedIndex = nil
    }

    func simulateHoverEnter(row index: Int) {
        guard rows.indices.contains(index) else { return }
        rows[index].triggerEnter()
    }

    func simulateHoverExit(row index: Int) {
        guard rows.indices.contains(index) else { return }
        rows[index].triggerExit()
    }
}

private final class ChoiceRowView: NSView {
    private let index: Int
    private let onEnter: (Int) -> Void
    private let onExit: (Int) -> Void
    private let onClick: (Int) -> Void
    private var tracking: NSTrackingArea?

    var isHighlighted = false {
        didSet {
            guard isHighlighted != oldValue else { return }
            updateFill()
        }
    }

    init(index: Int, text: String, onEnter: @escaping (Int) -> Void, onExit: @escaping (Int) -> Void, onClick: @escaping (Int) -> Void) {
        self.index = index
        self.onEnter = onEnter
        self.onExit = onExit
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = LT.Radius.keycap
        layer?.cornerCurve = .continuous

        let number = NSTextField(labelWithString: "\(index + 1)")
        number.font = LT.Text.numeric(11, weight: .semibold)
        number.textColor = LT.Palette.accentText
        number.alignment = .right
        number.widthAnchor.constraint(equalToConstant: 14).isActive = true
        let label = NSTextField(labelWithString: text)
        label.font = LT.Text.body
        label.textColor = LT.Palette.ink
        label.lineBreakMode = .byTruncatingTail
        let row = NSStackView(views: [number, label])
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = LT.Space.md
        row.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor),
            row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(index + 1). \(text)")
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    func triggerEnter() { onEnter(index) }
    func triggerExit() { onExit(index) }

    override func mouseEntered(with event: NSEvent) { onEnter(index) }
    override func mouseExited(with event: NSEvent) { onExit(index) }
    override func mouseDown(with event: NSEvent) { onClick(index) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateFill()
    }

    private func updateFill() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isHighlighted ? LT.Palette.accentSoft.cgColor : nil
        }
    }
}
