import AppKit

/// Optional floating button at the corner of the text field you're typing in; clicking it opens LocalType's
/// menu right there (turn completions off for this app or site, Settings…). It follows the focused field and
/// hides when the focus isn't in a text field where LocalType works.
final class AccessoryButton {
    static let shared = AccessoryButton()

    /// Shows the menu at a screen point (set by the app delegate, which owns the menu).
    var openMenu: ((NSPoint) -> Void)?

    private let panel: NSPanel
    private var timer: Timer?
    private static let size: CGFloat = 24

    private init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Self.size, height: Self.size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let b = NSButton(frame: NSRect(x: 0, y: 0, width: Self.size, height: Self.size))
        b.bezelStyle = .circular
        b.isBordered = true
        let images = NSImage(systemSymbolName: "text.cursor", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        images?.isTemplate = true
        b.image = images
        b.imagePosition = .imageOnly
        b.contentTintColor = LT.Palette.ink
        b.toolTip = "LocalType menu"
        b.setAccessibilityLabel("LocalType menu")
        b.setAccessibilityHelp("Opens LocalType controls for this app or website.")
        b.target = self
        b.action = #selector(clicked(_:))
        panel.contentView = b
    }

    /// Starts or stops following the focused field according to the setting.
    func update() {
        if Settings.showAccessoryButton && Settings.enabled && !Controller.shared.isTemporarilyPaused {
            if timer == nil {
                timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in self?.follow() }
            }
            follow()
        } else {
            timer?.invalidate(); timer = nil
            panel.orderOut(nil)
        }
    }

    @objc private func clicked(_ sender: NSButton) {
        openMenu?(NSPoint(x: panel.frame.minX, y: panel.frame.minY - 4))
    }

    /// Convert the visible part of an Accessibility field to Cocoa coordinates, including secondary displays.
    static func position(field: CGRect, primaryHeight: CGFloat, screens: [NSRect]) -> NSPoint? {
        let rect = NSRect(x: field.minX, y: primaryHeight - field.maxY, width: field.width, height: field.height)
        guard let screen = screens.max(by: { a, b in
            let left = a.intersection(rect), right = b.intersection(rect)
            return left.width * left.height < right.width * right.height
        }), screen.width >= size, screen.height >= size else { return nil }
        let visible = screen.intersection(rect)
        guard visible.width >= 80, visible.height >= 16 else { return nil }
        let y = visible.maxY - size - min(4, (visible.height - size) / 2)
        return NSPoint(x: visible.maxX - size - 4, y: min(screen.maxY - size, max(screen.minY, y)))
    }

    /// Repositions the accessory button immediately after a window move, resize, or focus change.
    func repositionIfNeeded() {
        guard Settings.showAccessoryButton && Settings.enabled && !Controller.shared.isTemporarilyPaused else { return }
        follow()
    }

    private func follow() {
        guard !SecureInput.isEnabled, !Controller.shared.isTemporarilyPaused,
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let el = AX.focusedElement(ofApp: app.processIdentifier),
              let frame = AX.editableTextFrame(el) else {
            panel.orderOut(nil); return
        }
        let web = AX.webInfo(of: el)
        guard Controller.shared.isAllowed(app.bundleIdentifier, domain: web.domain, isWebField: web.isWebOrUnknown),
              let height = NSScreen.screens.first?.frame.height,
              let origin = Self.position(field: frame, primaryHeight: height, screens: NSScreen.screens.map(\.visibleFrame)) else {
            panel.orderOut(nil); return
        }
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
    }
}
