// A disposable editor for --selftest-field and --selftest-screen. It does not open user documents.
import AppKit

var protectedReadCount = 0
var trackingProtectedReads = false
let protectedReadsLabel = NSTextField(labelWithString: "0")

func recordProtectedRead() {
    guard trackingProtectedReads else { return }
    protectedReadCount += 1
    protectedReadsLabel.stringValue = "\(protectedReadCount)"
}

final class ProtectedTextView: NSTextView {
    override func accessibilityValue() -> String? {
        recordProtectedRead()
        return super.accessibilityValue()
    }
    override func accessibilityString(for range: NSRange) -> String? {
        recordProtectedRead()
        return super.accessibilityString(for: range)
    }
    override func accessibilitySelectedText() -> String? {
        recordProtectedRead()
        return super.accessibilitySelectedText()
    }
    override func accessibilitySelectedTextRange() -> NSRange {
        recordProtectedRead()
        return super.accessibilitySelectedTextRange()
    }
    override func accessibilityNumberOfCharacters() -> Int {
        recordProtectedRead()
        return super.accessibilityNumberOfCharacters()
    }
}

final class ProtectedSearchFieldCell: NSSearchFieldCell {
    override func accessibilityValue() -> Any? {
        recordProtectedRead()
        return super.accessibilityValue()
    }
    override func accessibilityString(for range: NSRange) -> String? {
        recordProtectedRead()
        return super.accessibilityString(for: range)
    }
    override func accessibilitySelectedText() -> String? {
        recordProtectedRead()
        return super.accessibilitySelectedText()
    }
    override func accessibilitySelectedTextRange() -> NSRange {
        recordProtectedRead()
        return super.accessibilitySelectedTextRange()
    }
    override func accessibilityNumberOfCharacters() -> Int {
        recordProtectedRead()
        return super.accessibilityNumberOfCharacters()
    }
}

final class ProtectedSearchField: NSSearchField {
    override class var cellClass: AnyClass? {
        get { ProtectedSearchFieldCell.self }
        set {}
    }
    override func accessibilityValue() -> String? {
        recordProtectedRead()
        return super.accessibilityValue()
    }
    override func accessibilityString(for range: NSRange) -> String? {
        recordProtectedRead()
        return super.accessibilityString(for: range)
    }
    override func accessibilitySelectedText() -> String? {
        recordProtectedRead()
        return super.accessibilitySelectedText()
    }
    override func accessibilitySelectedTextRange() -> NSRange {
        recordProtectedRead()
        return super.accessibilitySelectedTextRange()
    }
    override func accessibilityNumberOfCharacters() -> Int {
        recordProtectedRead()
        return super.accessibilityNumberOfCharacters()
    }
}

final class ProtectedSecureTextFieldCell: NSSecureTextFieldCell {
    override func accessibilityValue() -> Any? {
        recordProtectedRead()
        return super.accessibilityValue()
    }
    override func accessibilityString(for range: NSRange) -> String? {
        recordProtectedRead()
        return super.accessibilityString(for: range)
    }
    override func accessibilitySelectedText() -> String? {
        recordProtectedRead()
        return super.accessibilitySelectedText()
    }
    override func accessibilitySelectedTextRange() -> NSRange {
        recordProtectedRead()
        return super.accessibilitySelectedTextRange()
    }
    override func accessibilityNumberOfCharacters() -> Int {
        recordProtectedRead()
        return super.accessibilityNumberOfCharacters()
    }
}

final class ProtectedSecureTextField: NSSecureTextField {
    override class var cellClass: AnyClass? {
        get { ProtectedSecureTextFieldCell.self }
        set {}
    }
    override func accessibilityValue() -> String? {
        recordProtectedRead()
        return super.accessibilityValue()
    }
    override func accessibilityString(for range: NSRange) -> String? {
        recordProtectedRead()
        return super.accessibilityString(for: range)
    }
    override func accessibilitySelectedText() -> String? {
        recordProtectedRead()
        return super.accessibilitySelectedText()
    }
    override func accessibilitySelectedTextRange() -> NSRange {
        recordProtectedRead()
        return super.accessibilitySelectedTextRange()
    }
    override func accessibilityNumberOfCharacters() -> Int {
        recordProtectedRead()
        return super.accessibilityNumberOfCharacters()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 580, height: 530),
                      styleMask: [.titled], backing: .buffered, defer: false)
window.title = "LocalType test document"
let label = NSTextField(labelWithString: "Please review the document before Friday.")
label.frame = NSRect(x: 20, y: 286, width: 500, height: 34)
label.font = .systemFont(ofSize: 17)
window.contentView?.addSubview(label)
protectedReadsLabel.frame = NSRect(x: 525, y: 294, width: 35, height: 20)
protectedReadsLabel.font = .systemFont(ofSize: 11)
protectedReadsLabel.setAccessibilityIdentifier("protectedReads")
window.contentView?.addSubview(protectedReadsLabel)

@discardableResult
func textArea(_ id: String, y: CGFloat, prefix: String, selection: String = "", suffix: String = "", protected: Bool = false) -> NSTextView {
    let frame = NSRect(x: 20, y: y, width: 540, height: 40)
    let editor = protected ? ProtectedTextView(frame: frame) : NSTextView(frame: frame)
    editor.setAccessibilityIdentifier(id)
    editor.string = prefix + selection + suffix
    editor.font = .systemFont(ofSize: 16)
    editor.setSelectedRange(NSRange(location: prefix.utf16.count, length: selection.utf16.count))
    window.contentView?.addSubview(editor)
    return editor
}
let editor = textArea("draft", y: 225, prefix: "Thanks for the update, I'll")
textArea("identifier", y: 475, prefix: "Open project", suffix: "_report")
textArea("decimal", y: 425, prefix: "The version is 3.", suffix: "14 today.")
textArea("contraction", y: 375, prefix: "They don’", suffix: "t need it.")
if CommandLine.arguments.last == "private" {
    textArea("privateNote", y: 325, prefix: "Password: example only")
}
textArea("middle", y: 175, prefix: "Please 🌊 check", suffix: " today.")
textArea("selection", y: 125, prefix: "It was", selection: " great ", suffix: "today.")
textArea("readOnly", y: 75, prefix: "Read only text", protected: true).isEditable = false
let search = ProtectedSearchField(frame: NSRect(x: 20, y: 22, width: 255, height: 28))
search.setAccessibilityIdentifier("search")
search.stringValue = "Search text"
let password = ProtectedSecureTextField(frame: NSRect(x: 305, y: 22, width: 255, height: 28))
password.setAccessibilityIdentifier("password")
password.stringValue = "test only"
window.contentView?.addSubview(search)
window.contentView?.addSubview(password)
window.makeFirstResponder(editor)
window.orderFrontRegardless()
window.display()
DispatchQueue.main.async {
    trackingProtectedReads = true
    if let path = CommandLine.arguments.dropFirst().first {
        FileManager.default.createFile(atPath: path, contents: nil)
    }
}
// The runner closes the fixture on exit. Limit its lifetime if the runner stops unexpectedly.
DispatchQueue.main.asyncAfter(deadline: .now() + 180) { app.terminate(nil) }
app.run()
