// A disposable editor for --selftest-field and --selftest-screen. It does not open user documents.
import AppKit

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 580, height: 320),
                      styleMask: [.titled], backing: .buffered, defer: false)
window.title = "LocalType test document"
let label = NSTextField(labelWithString: "Please review the document before Friday.")
label.frame = NSRect(x: 20, y: 266, width: 540, height: 34)
label.font = .systemFont(ofSize: 17)
window.contentView?.addSubview(label)
@discardableResult
func textArea(_ id: String, y: CGFloat, prefix: String, selection: String = "", suffix: String = "") -> NSTextView {
    let editor = NSTextView(frame: NSRect(x: 20, y: y, width: 540, height: 40))
    editor.setAccessibilityIdentifier(id)
    editor.string = prefix + selection + suffix
    editor.font = .systemFont(ofSize: 16)
    editor.setSelectedRange(NSRange(location: prefix.utf16.count, length: selection.utf16.count))
    window.contentView?.addSubview(editor)
    return editor
}
let editor = textArea("draft", y: 215, prefix: "Thanks for the update, I'll")
textArea("middle", y: 165, prefix: "Please 🌊 check", suffix: " today.")
textArea("selection", y: 115, prefix: "It was", selection: " great ", suffix: "today.")
textArea("readOnly", y: 65, prefix: "Read only text").isEditable = false
let search = NSSearchField(frame: NSRect(x: 20, y: 18, width: 255, height: 28))
search.setAccessibilityIdentifier("search")
search.stringValue = "Search text"
let password = NSSecureTextField(frame: NSRect(x: 305, y: 18, width: 255, height: 28))
password.setAccessibilityIdentifier("password")
password.stringValue = "test only"
window.contentView?.addSubview(search)
window.contentView?.addSubview(password)
window.makeFirstResponder(editor)
window.orderFrontRegardless()
window.display()
if let path = CommandLine.arguments.dropFirst().first {
    DispatchQueue.main.async { FileManager.default.createFile(atPath: path, contents: nil) }
}
// The runner closes the fixture on exit. Limit its lifetime if the runner stops unexpectedly.
DispatchQueue.main.asyncAfter(deadline: .now() + 180) { app.terminate(nil) }
app.run()
