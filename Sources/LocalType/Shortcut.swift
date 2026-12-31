import AppKit

/// A key + modifiers combo, stored as "code|flags|label".
struct Shortcut: Equatable {
    var code: Int
    var flags: UInt        // NSEvent.ModifierFlags raw, device-independent, limited to ⌘⌃⌥⇧
    var label: String

    static let mask: NSEvent.ModifierFlags = [.command, .control, .option, .shift]

    var string: String { "\(code)|\(flags)|\(label)" }
    init(code: Int, flags: NSEvent.ModifierFlags, label: String) {
        self.code = code; self.flags = flags.intersection(Shortcut.mask).rawValue; self.label = label
    }
    init?(_ s: String) {
        let p = s.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        guard p.count == 3, let c = Int(p[0]), let f = UInt(p[1]) else { return nil }
        code = c; flags = f & Shortcut.mask.rawValue; label = String(p[2])
    }

    var display: String {
        var m = ""
        let f = NSEvent.ModifierFlags(rawValue: flags)
        if f.contains(.control) { m += "⌃" }
        if f.contains(.option) { m += "⌥" }
        if f.contains(.shift) { m += "⇧" }
        if f.contains(.command) { m += "⌘" }
        return m + label
    }

    func matches(code c: Int64, cgFlags: CGEventFlags) -> Bool {
        var f: UInt = 0
        if cgFlags.contains(.maskControl) { f |= NSEvent.ModifierFlags.control.rawValue }
        if cgFlags.contains(.maskAlternate) { f |= NSEvent.ModifierFlags.option.rawValue }
        if cgFlags.contains(.maskShift) { f |= NSEvent.ModifierFlags.shift.rawValue }
        if cgFlags.contains(.maskCommand) { f |= NSEvent.ModifierFlags.command.rawValue }
        return Int(c) == code && f == flags
    }

    static let functionKeyCodes: Set<Int> = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]

    static func label(for keyCode: Int, charactersIgnoringModifiers: String?) -> String {
        switch keyCode {
        case 48: return "⇥"
        case 49: return "Space"
        case 36, 76: return "↩"
        case 51: return "⌫"
        case 117: return "⌦"
        case 115: return "↖"
        case 119: return "↘"
        case 116: return "⇞"
        case 121: return "⇟"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        case 101: return "F9"
        case 109: return "F10"
        case 103: return "F11"
        case 111: return "F12"
        default:
            if let raw = charactersIgnoringModifiers, !raw.isEmpty,
               raw.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value) }) {
                return raw.uppercased()
            }
            return "Key \(keyCode)"
        }
    }

    static func label(for event: NSEvent) -> String {
        label(for: Int(event.keyCode), charactersIgnoringModifiers: event.charactersIgnoringModifiers)
    }
}

/// Click, press a combo, done. Esc cancels, ⌫ clears.
final class ShortcutRecorder: NSButton {
    private static weak var current: ShortcutRecorder?
    static var isRecording: Bool { current != nil }
    var value: Shortcut? { didSet { refresh() } }
    /// Global shortcuts should require at least one modifier (or a function key) so bare letters cannot hijack typing.
    var requiresModifiers = false
    var onChange: ((Shortcut?) -> Void)?
    private var monitor: Any?

    deinit {
        if let m = monitor { NSEvent.removeMonitor(m) }
        NotificationCenter.default.removeObserver(self)
        if Self.current === self { Self.current = nil }
    }

    convenience init() {
        self.init(title: "", target: nil, action: nil)
        bezelStyle = .rounded
        font = LT.Text.mono(12, weight: .medium)
        target = self; action = #selector(toggle)
        widthAnchor.constraint(equalToConstant: 168).isActive = true
        setAccessibilityLabel("Shortcut")
        refresh()
    }

    private func refresh() {
        let recording = monitor != nil
        title = recording ? "Press keys…" : (value?.display ?? "Record Shortcut")
        font = recording ? LT.Text.bodyEmphasis : LT.Text.mono(12, weight: .medium)
        contentTintColor = recording ? LT.Palette.accentText : LT.Palette.ink
        setAccessibilityValue(recording ? "Recording" : (value?.display ?? "Not set"))
        setAccessibilityHelp("Click, then press the new keys. Escape cancels; Delete clears.")
    }

    /// Processes one captured key press while recording. Returns true if the event was handled.
    @discardableResult
    func acceptRecordedKey(code: Int, flags: NSEvent.ModifierFlags, charactersIgnoringModifiers: String?) -> Bool {
        if code == 53 { stop(); return true }                                        // Esc: cancel
        let mods = flags.intersection(Shortcut.mask)
        if code == 51, mods.isEmpty {                                                // ⌫: clear
            value = nil; onChange?(nil); stop(); return true
        }
        if requiresModifiers, mods.isEmpty, !Shortcut.functionKeyCodes.contains(code) {
            NSSound.beep()
            return true
        }
        let s = Shortcut(code: code, flags: mods,
                         label: Shortcut.label(for: code, charactersIgnoringModifiers: charactersIgnoringModifiers))
        value = s; onChange?(s); stop()
        return true
    }

    @objc private func toggle() {
        if monitor != nil { stop(); return }
        Self.current?.stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            self.acceptRecordedKey(code: Int(e.keyCode), flags: e.modifierFlags,
                                   charactersIgnoringModifiers: e.charactersIgnoringModifiers)
            return nil
        }
        if monitor != nil {
            Self.current = self
            let nc = NotificationCenter.default
            if let window {
                nc.addObserver(self, selector: #selector(stop), name: NSWindow.willCloseNotification, object: window)
                nc.addObserver(self, selector: #selector(stop), name: NSWindow.didResignKeyNotification, object: window)
                nc.addObserver(self, selector: #selector(stop), name: NSWindow.willMiniaturizeNotification, object: window)
            }
            nc.addObserver(self, selector: #selector(stop), name: NSApplication.didResignActiveNotification, object: NSApp)
        }
        refresh()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, monitor != nil { stop() }
        super.viewWillMove(toWindow: newWindow)
    }

    @objc func stop() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        NotificationCenter.default.removeObserver(self)
        monitor = nil
        if Self.current === self { Self.current = nil }
        refresh()
    }
}
