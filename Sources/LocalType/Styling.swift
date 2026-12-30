import AppKit

// MARK: - Design tokens

/// LocalType's shared design system: warm graphite surfaces, one indigo signal, SF Pro text and
/// tabular numerals for sizes, durations and counts. Every window reads from these tokens.
enum LT {

    enum Palette {
        static let canvas = dynamic(light: 0xF3F2EE, dark: 0x17181C)
        static let sidebar = dynamic(light: 0xEAE8E3, dark: 0x111216)
        static let surface = dynamic(light: 0xFCFBF9, dark: 0x202228)
        static let surfaceRaised = dynamic(light: 0xFFFFFF, dark: 0x282B33)
        static let well = dynamic(light: 0xECE9E3, dark: 0x1B1D22)
        static let wellStrong = dynamic(light: 0xE2DED6, dark: 0x2D3038)

        static let hairline = dynamic(light: 0x1D1C1A, lightAlpha: 0.10, dark: 0xFFFFFF, darkAlpha: 0.09)
        static let hairlineStrong = dynamic(light: 0x1D1C1A, lightAlpha: 0.18, dark: 0xFFFFFF, darkAlpha: 0.17)

        static let ink = dynamic(light: 0x1D1C1A, dark: 0xF2F1ED)
        static let inkMuted = dynamic(light: 0x5F5B54, dark: 0xB1B2B8)
        static let inkSubtle = dynamic(light: 0x716D65, dark: 0x8E9199)

        /// Primary action fill. Paired with `accentInk`.
        static let accent = dynamic(light: 0x3F44C4, dark: 0x5157DE)
        /// Colored text and icons on canvas or surface.
        static let accentText = dynamic(light: 0x353AB4, dark: 0xA9ADFF)
        static let accentInk = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        static let accentSoft = dynamic(light: 0xE7E7F7, dark: 0x2A2D4C)

        static let success = dynamic(light: 0x1F6B45, dark: 0x6CD599)
        static let successSoft = dynamic(light: 0xE3F0E8, dark: 0x1B3327)

        static let warning = dynamic(light: 0x94500B, dark: 0xF4B45E)
        static let warningSoft = dynamic(light: 0xF6E8D8, dark: 0x382A1A)

        static let danger = dynamic(light: 0xA92C24, dark: 0xFF8078)
        static let dangerSoft = dynamic(light: 0xF8E3E1, dark: 0x3A2120)

        static let focus = accent

        private static func dynamic(light: UInt32, lightAlpha: CGFloat = 1, dark: UInt32, darkAlpha: CGFloat = 1) -> NSColor {
            NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                return NSColor(rgb: isDark ? dark : light, alpha: isDark ? darkAlpha : lightAlpha)
            }
        }
    }

    enum Space {
        static let xxs: CGFloat = 2
        static let xs: CGFloat = 4
        static let sm: CGFloat = 6
        static let md: CGFloat = 8
        static let lg: CGFloat = 12
        static let xl: CGFloat = 16
        static let xxl: CGFloat = 20
        static let xxxl: CGFloat = 24
        static let huge: CGFloat = 32
        static let giant: CGFloat = 40
    }

    enum Radius {
        static let keycap: CGFloat = 4
        static let chip: CGFloat = 6
        static let well: CGFloat = 8
        static let card: CGFloat = 12
    }

    enum Text {
        static let display = NSFont.systemFont(ofSize: 24, weight: .bold)
        static let title = NSFont.systemFont(ofSize: 20, weight: .semibold)
        static let heading = NSFont.systemFont(ofSize: 13, weight: .semibold)
        static let subhead = NSFont.systemFont(ofSize: 13, weight: .medium)
        static let body = NSFont.systemFont(ofSize: 13, weight: .regular)
        static let bodyEmphasis = NSFont.systemFont(ofSize: 13, weight: .semibold)
        static let callout = NSFont.systemFont(ofSize: 12, weight: .regular)
        static let calloutMedium = NSFont.systemFont(ofSize: 12, weight: .medium)
        static let caption = NSFont.systemFont(ofSize: 11, weight: .regular)
        static let label = NSFont.systemFont(ofSize: 11, weight: .medium)
        static let button = NSFont.systemFont(ofSize: 13, weight: .medium)

        static func numeric(_ size: CGFloat = 12, weight: NSFont.Weight = .regular) -> NSFont {
            .monospacedDigitSystemFont(ofSize: size, weight: weight)
        }

        static func mono(_ size: CGFloat = 12, weight: NSFont.Weight = .regular) -> NSFont {
            .monospacedSystemFont(ofSize: size, weight: weight)
        }
    }

    enum Motion {
        static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        static let quickFade: TimeInterval = 0.065
        static let popoverFade: TimeInterval = 0.12
    }

    /// Configures a standard LocalType document window with the shared canvas color.
    static func styleWindow(_ window: NSWindow, canvas: NSColor = Palette.canvas) {
        window.backgroundColor = canvas
        window.isOpaque = true
    }
}

extension NSColor {
    convenience init(rgb: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
                  green: CGFloat((rgb >> 8) & 0xFF) / 255,
                  blue: CGFloat(rgb & 0xFF) / 255,
                  alpha: alpha)
    }
}

// MARK: - Labels and buttons

func ltLabel(_ text: String, font: NSFont = LT.Text.body, color: NSColor = LT.Palette.ink,
             wraps: Bool = false, alignment: NSTextAlignment = .left) -> NSTextField {
    let field = wraps ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
    field.font = font
    field.textColor = color
    field.alignment = alignment
    field.maximumNumberOfLines = wraps ? 0 : 1
    if !wraps { field.lineBreakMode = .byTruncatingTail }
    return field
}

/// Standard native push button. The single primary button in a view uses the indigo accent fill.
func ltButton(_ title: String, primary: Bool = false, destructive: Bool = false) -> NSButton {
    let button = NSButton(title: title, target: nil, action: nil)
    button.bezelStyle = .rounded
    button.controlSize = .regular
    button.font = LT.Text.button
    if primary {
        button.bezelColor = LT.Palette.accent
        button.keyEquivalent = "\r"
    }
    if destructive {
        button.hasDestructiveAction = true
    }
    button.setContentHuggingPriority(.required, for: .horizontal)
    button.setContentCompressionResistancePriority(.required, for: .horizontal)
    return button
}

/// Filled rounded-square icon tile for headers and rows, with a monochrome symbol.
final class BadgeView: NSView {
    enum Tone {
        case accent, neutral, success, warning

        var background: NSColor {
            switch self {
            case .accent: return LT.Palette.accentSoft
            case .neutral: return LT.Palette.well
            case .success: return LT.Palette.successSoft
            case .warning: return LT.Palette.warningSoft
            }
        }

        var foreground: NSColor {
            switch self {
            case .accent: return LT.Palette.accentText
            case .neutral: return LT.Palette.inkMuted
            case .success: return LT.Palette.success
            case .warning: return LT.Palette.warning
            }
        }
    }

    private let icon = NSImageView()
    private let tone: Tone

    init(symbol: String, tone: Tone = .accent, size: CGFloat = 36) {
        self.tone = tone
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = size * 0.28
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        setAccessibilityElement(false)

        let config = NSImage.SymbolConfiguration(pointSize: size * 0.46, weight: .semibold)
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        icon.imageScaling = .scaleNone
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = tone.background.cgColor
            icon.contentTintColor = tone.foreground
        }
    }
}

/// The app icon at a fixed size, falling back to the indigo cursor badge when no bundle icon exists.
func ltAppIconView(size: CGFloat) -> NSView {
    if let image = NSApp.applicationIconImage {
        let view = NSImageView(image: image)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalToConstant: size).isActive = true
        view.heightAnchor.constraint(equalToConstant: size).isActive = true
        view.setAccessibilityElement(false)
        return view
    }
    return BadgeView(symbol: "text.cursor", tone: .accent, size: size)
}

// MARK: - Surfaces

/// Grouped card: elevated surface with a 1 pt-equivalent hairline border, never both border and shadow.
final class CardView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = LT.Radius.card
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = LT.Palette.surface.cgColor
            layer?.borderColor = LT.Palette.hairline.cgColor
        }
    }
}

/// Tinted well used for previews, notes and inset controls.
final class WellView: NSView {
    init(cornerRadius: CGFloat = LT.Radius.well) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = LT.Palette.well.cgColor
        }
    }
}

/// Opaque background view with an appearance-aware token color.
final class SurfaceView: NSView {
    private let color: NSColor
    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = color.cgColor
        }
    }
}

/// Hairline divider.
final class Divider: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        heightAnchor.constraint(equalToConstant: 1).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = LT.Palette.hairline.cgColor
        }
    }
}

// MARK: - Status and empty states

enum StatusKind {
    case ok, warning, error, neutral, working

    var symbol: String {
        switch self {
        case .ok: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.circle.fill"
        case .error: return "xmark.octagon.fill"
        case .neutral: return "circle.dashed"
        case .working: return "circle.dotted"
        }
    }

    var tint: NSColor {
        switch self {
        case .ok: return LT.Palette.success
        case .warning: return LT.Palette.warning
        case .error: return LT.Palette.danger
        case .neutral: return LT.Palette.inkMuted
        case .working: return LT.Palette.accentText
        }
    }

    var softBackground: NSColor {
        switch self {
        case .ok: return LT.Palette.successSoft
        case .warning: return LT.Palette.warningSoft
        case .error: return LT.Palette.dangerSoft
        case .neutral, .working: return LT.Palette.well
        }
    }
}

/// Icon + colored text status. Pairs shape with color so state never depends on color alone.
final class StatusLabel: NSView {
    private let icon = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private var kind: StatusKind = .neutral

    init(text: String = "", kind: StatusKind = .neutral) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleNone
        icon.setAccessibilityElement(false)
        label.font = LT.Text.calloutMedium
        label.maximumNumberOfLines = 0
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = LT.Space.sm
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 14),
            icon.heightAnchor.constraint(equalToConstant: 14),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        set(text, kind: kind)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ text: String, kind: StatusKind) {
        self.kind = kind
        label.stringValue = text
        label.textColor = kind == .neutral ? LT.Palette.inkMuted : kind.tint
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        icon.image = NSImage(systemSymbolName: kind.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        icon.contentTintColor = kind.tint
        setAccessibilityLabel(text)
    }
}

/// Full-width inline notice for progress, success, warning and error states. Uses a tinted well, no border.
final class InlineNotice: NSView {
    private let icon = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private var kind: StatusKind = .neutral

    init(text: String = "", kind: StatusKind = .neutral) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = LT.Radius.well
        layer?.cornerCurve = .continuous
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleNone
        icon.setAccessibilityElement(false)
        label.font = LT.Text.calloutMedium
        label.maximumNumberOfLines = 0
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = LT.Space.md
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 15),
            icon.heightAnchor.constraint(equalToConstant: 15),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: LT.Space.lg),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -LT.Space.lg),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: LT.Space.md + 1),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -LT.Space.md - 1),
        ])
        set(text, kind: kind)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    func set(_ text: String, kind: StatusKind) {
        self.kind = kind
        label.stringValue = text
        label.textColor = kind == .neutral ? LT.Palette.inkMuted : kind.tint
        label.isHidden = text.isEmpty
        icon.isHidden = text.isEmpty
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        icon.image = NSImage(systemSymbolName: kind.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        icon.contentTintColor = kind.tint
        needsDisplay = true
        setAccessibilityLabel(text)
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = kind.softBackground.cgColor
        }
    }
}

/// Centered empty or error state with one direct recovery action.
final class EmptyStateView: NSView {
    private var badge: BadgeView
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private let actionButton = ltButton("Action")
    private let stack = NSStackView()
    private var action: (() -> Void)?

    init(symbol: String, title: String, message: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        badge = BadgeView(symbol: symbol, tone: .neutral, size: 44)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = LT.Text.bodyEmphasis
        titleLabel.textColor = LT.Palette.ink
        titleLabel.alignment = .center
        titleLabel.maximumNumberOfLines = 0
        messageLabel.font = LT.Text.callout
        messageLabel.textColor = LT.Palette.inkMuted
        messageLabel.alignment = .center
        messageLabel.maximumNumberOfLines = 0
        actionButton.target = self
        actionButton.action = #selector(fire)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = LT.Space.md
        stack.addArrangedSubview(badge)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(messageLabel)
        stack.addArrangedSubview(actionButton)
        stack.setCustomSpacing(LT.Space.sm, after: titleLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: LT.Space.xxl),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -LT.Space.xxl),
            titleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
            messageLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
        ])
        update(symbol: symbol, title: title, message: message, actionTitle: actionTitle, action: action)
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(symbol: String? = nil, title: String, message: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.action = action
        titleLabel.stringValue = title
        messageLabel.stringValue = message
        actionButton.isHidden = actionTitle == nil
        if let actionTitle { actionButton.title = actionTitle }
        if let symbol {
            let replacement = BadgeView(symbol: symbol, tone: .neutral, size: 44)
            if stack.arrangedSubviews.first === badge {
                stack.removeArrangedSubview(badge)
                badge.removeFromSuperview()
                stack.insertArrangedSubview(replacement, at: 0)
                stack.setCustomSpacing(LT.Space.sm, after: replacement)
            } else {
                let previous = stack.arrangedSubviews.first
                if let previous { stack.removeArrangedSubview(previous); previous.removeFromSuperview() }
                stack.insertArrangedSubview(replacement, at: 0)
                stack.setCustomSpacing(LT.Space.sm, after: replacement)
            }
            badge = replacement
        }
        setAccessibilityLabel("\(title). \(message)")
    }

    @objc private func fire() { action?() }
}

// MARK: - Table header

/// Sentence-case table header with a hairline bottom rule instead of a heavy bezel.
final class LTTableHeaderCell: NSTableHeaderCell {
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        drawInterior(withFrame: cellFrame, in: controlView)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: LT.Text.label,
            .foregroundColor: LT.Palette.inkMuted,
            .paragraphStyle: style,
        ]
        let text = stringValue as NSString
        let size = text.size(withAttributes: attributes)
        let inset: CGFloat = 6
        let x: CGFloat
        switch alignment {
        case .right: x = cellFrame.maxX - inset - size.width
        case .center: x = cellFrame.midX - size.width / 2
        default: x = cellFrame.minX + inset
        }
        let lineY = controlView.isFlipped ? cellFrame.maxY - 1 : cellFrame.minY
        let y = cellFrame.midY - size.height / 2
        text.draw(at: NSPoint(x: x, y: y), withAttributes: attributes)
        LT.Palette.hairline.setFill()
        NSRect(x: cellFrame.minX, y: lineY, width: cellFrame.width, height: 1).fill()
    }
}

func ltHeaderCell(_ title: String, alignment: NSTextAlignment = .left) -> LTTableHeaderCell {
    let cell = LTTableHeaderCell(textCell: title)
    cell.alignment = alignment
    return cell
}

// MARK: - Settings preview

/// Settings → Appearance: what a suggestion looks like in the chosen style, on a sample sentence.
final class SuggestionPreview: NSView {
    var bubble = false {
        didSet { invalidateIntrinsicContentSize(); needsDisplay = true }
    }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: bubble ? 61 : 36) }

    override func draw(_ dirty: NSRect) {
        LT.Palette.well.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: LT.Radius.chip, yRadius: LT.Radius.chip).fill()

        let font = LT.Text.body
        let typed = NSAttributedString(string: "Thanks for the update, I'll", attributes: [
            .font: font, .foregroundColor: LT.Palette.ink,
        ])
        let h = typed.size().height
        let y = bubble ? bounds.height - h - 8 : (bounds.height - h) / 2
        let x0: CGFloat = 10
        typed.draw(at: NSPoint(x: x0, y: y))
        let x = x0 + typed.size().width + 1
        LT.Palette.accent.setFill()
        NSRect(x: x, y: y + 1, width: 1.5, height: h - 2).fill()

        let hint = (Settings.keyAcceptWord ?? Settings.keyAcceptAll).map {
            NSAttributedString(string: $0.display, attributes: [
                .font: LT.Text.mono(10, weight: .semibold),
                .foregroundColor: LT.Palette.inkMuted,
            ])
        }
        let ghost: NSAttributedString
        if bubble {
            ghost = NSAttributedString(string: "send it over this afternoon.", attributes: [
                .font: font, .foregroundColor: LT.Palette.ink,
            ])
        } else {
            let s = NSMutableAttributedString(string: " send", attributes: [
                .font: font, .foregroundColor: LT.Palette.ink.withAlphaComponent(Overlay.nextWordOpacity),
            ])
            s.append(NSAttributedString(string: " it over this afternoon.", attributes: [
                .font: font, .foregroundColor: LT.Palette.ink.withAlphaComponent(Overlay.restOpacity),
            ]))
            ghost = s
        }
        let keyWidth = hint.map { $0.size().width + 8 } ?? 0
        let keyGap: CGFloat = hint == nil ? 0 : 5
        let ghostWidth = ghost.size().width
        let textOrigin: NSPoint
        if bubble {
            let width = ghostWidth + keyGap + keyWidth + 14
            let box = NSRect(x: max(x0, min(x, bounds.maxX - width - x0)), y: 7, width: width, height: h + 6)
            let path = NSBezierPath(roundedRect: box, xRadius: LT.Radius.well, yRadius: LT.Radius.well)
            LT.Palette.surfaceRaised.setFill(); path.fill()
            LT.Palette.hairlineStrong.setStroke(); path.lineWidth = 0.5; path.stroke()
            textOrigin = NSPoint(x: box.minX + 7, y: box.minY + 3)
        } else {
            textOrigin = NSPoint(x: x + 1, y: y)
        }
        ghost.draw(at: textOrigin)
        if let hint {
            let keyHeight = hint.size().height + 2
            let key = NSRect(x: textOrigin.x + ghostWidth + keyGap, y: textOrigin.y + (h - keyHeight) / 2,
                             width: keyWidth, height: keyHeight)
            LT.Palette.ink.withAlphaComponent(0.10).setFill()
            NSBezierPath(roundedRect: key, xRadius: LT.Radius.keycap, yRadius: LT.Radius.keycap).fill()
            hint.draw(at: NSPoint(x: key.minX + 4, y: key.minY + 1))
        }
    }
}
