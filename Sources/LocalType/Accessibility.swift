import AppKit
import ApplicationServices

/// The look of the text in a field, for drawing suggestions that blend in.
struct TextStyle {
    let font: NSFont
    let color: NSColor?
}

struct FieldContext {
    /// Accessibility measures positions in UTF-16 units. Some characters, including emoji, use more than one.
    static let windowSize = 1500

    let element: AXUIElement
    private(set) var prefix: String      // text before caret with invisible characters removed
    /// Raw text before the caret as stored by the field (last 1500 UTF-16 units), with the caret's absolute UTF-16
    /// position in `caretIndex`, for tracking newly written text and accepted sentences.
    private(set) var rawPrefix: String
    let caretRect: NSRect   // Cocoa screen coords (bottom-left origin)
    let lineHeight: CGFloat
    let bundleID: String?
    let appName: String?
    let pid: pid_t
    /// Website host when the field is inside a web page (any browser), for per-website rules.
    let domain: String?
    private(set) var caretIndex: Int
    let style: TextStyle?
    /// Text follows the caret on the same line (only with "complete inside existing text").
    let hasTextAfter: Bool
    /// Right edge (Cocoa x) of that following text, so a suggestion's backing can hide all of it.
    let textAfterMaxX: CGFloat?
    /// The "Try it" box in LocalType's own Setup window (read directly, never recorded).
    var isPractice = false
    /// UTF-16 length after the caret. Moving over existing text changes this, appending text does not.
    var trailingLength = 0
    /// Visible text after the caret on the same line (used when completing inside existing text).
    var suffix = ""
    /// Left and right edges of the focused text field in Cocoa screen coordinates, if known.
    var fieldMinX: CGFloat? = nil
    var fieldMaxX: CGFloat? = nil
    /// True when the field sits inside a browser AXWebArea (even if URL lookup fails).
    var isWebField = false

    func sameField(as other: FieldContext) -> Bool {
        pid == other.pid && bundleID == other.bundleID && domain == other.domain && isPractice == other.isPractice
            && (isPractice || CFEqual(element, other.element))
    }

    func matches(_ other: FieldContext) -> Bool {
        sameField(as: other) && caretIndex == other.caretIndex && trailingLength == other.trailingLength
            && rawPrefix == other.rawPrefix && prefix == other.prefix && suffix == other.suffix
    }

    /// Rich web editors store invisible characters in the field. They count toward the caret offset only.
    static func visiblePrefix(_ raw: String) -> String {
        let invisible: Set<Character> = ["\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}", "\u{FEFF}"]
        return raw.filter { !invisible.contains($0) }
    }

    /// Expected state after synthetic typing, before the next Accessibility read.
    func inserting(_ text: String) -> FieldContext {
        replacingSuffix(0, with: text)
    }

    /// Expected state after deleting `deleteCount` characters before the caret and inserting `text`.
    func replacingSuffix(_ deleteCount: Int, with text: String) -> FieldContext {
        var result = self
        let clamped = min(max(0, deleteCount), rawPrefix.count)
        let removedUTF16 = clamped == 0 ? 0 : String(rawPrefix.suffix(clamped)).utf16.count
        let keptRaw = clamped == 0 ? rawPrefix : String(rawPrefix.dropLast(clamped))
        result.caretIndex = max(0, caretIndex - removedUTF16) + text.utf16.count
        result.rawPrefix = String(decoding: (keptRaw + text).utf16.suffix(Self.windowSize), as: UTF16.self)
        result.prefix = Self.visiblePrefix(result.rawPrefix)
        return result
    }

    /// Where the person is writing, for the prompt: the app, plus the website when it's a web page
    /// ("Google Chrome on github.com"). Web-based apps that are the site itself (Discord) stay just the app.
    var place: String? {
        guard let domain else { return appName }
        guard let app = appName else { return domain }
        let labels = domain.split(separator: ".")
        let site = labels.count >= 2 ? labels[labels.count - 2] : labels.first ?? ""
        // Exact match only: "Google Chrome" on docs.google.com must keep the site.
        return app.lowercased().replacingOccurrences(of: " ", with: "") == site ? app : "\(app) on \(domain)"
    }

    /// Caret position in global top-left coordinates (the space Accessibility and screen capture use).
    var caretPoint: CGPoint {
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: caretRect.minX, y: primaryH - caretRect.midY)
    }
}

enum AX {
    static func trusted(prompt: Bool) -> Bool {
        let opts = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    private static func attr<T>(_ el: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v as? T
    }

    private static let axTimeoutSeconds: Float = 0.25

    static func focusedElement() -> AXUIElement? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, axTimeoutSeconds)
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &v) == .success,
              let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        let el = v as! AXUIElement
        AXUIElementSetMessagingTimeout(el, axTimeoutSeconds)
        return el
    }

    /// Check the field and the app rules before requesting any text from an external process.
    private static func editable(_ el: AXUIElement, allowWebArea: Bool = false) -> Bool {
        let role: String? = attr(el, kAXRoleAttribute)
        let subrole: String? = attr(el, kAXSubroleAttribute)
        guard subrole != kAXSecureTextFieldSubrole, subrole != "AXSearchField" else { return false }
        if allowWebArea && role == "AXWebArea" { return true }
        guard role == kAXTextFieldRole || role == kAXTextAreaRole || role == kAXComboBoxRole else { return false }
        var settable: DarwinBoolean = false
        let result = AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable)
        return result != .success || settable.boolValue
    }

    /// Reads the focused text field. Returns nil for secure fields, selections, mid-line carets, etc.
    /// `element` defaults to the system-wide focused element (the self-test passes one app's focused field).
    static func readContext(element: AXUIElement? = nil, completeInside: Bool = Settings.completeInside,
                            allowing: (String?, String?, Bool) -> Bool = { Settings.allowed(bundleID: $0, domain: $1, isWebField: $2) }) -> FieldContext? {
        // LocalType's own windows are never queried through Accessibility: the request would be answered by this
        // same main thread, which is busy waiting for it (a freeze of several seconds).
        if element == nil, NSApp.isActive { return ownContext() }
        guard let el = element ?? focusedElement() else { return nil }
        AXUIElementSetMessagingTimeout(el, axTimeoutSeconds)

        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success, pid > 0, pid != getpid(), editable(el, allowWebArea: true) else { return nil }
        let app = NSRunningApplication(processIdentifier: pid)
        let web = webInfo(of: el)
        let domain = web.domain
        guard allowing(app?.bundleIdentifier, domain, web.isWebOrUnknown) else { return nil }

        // Read numeric selection range first; fall back to WebKit/Chromium text markers when unavailable.
        let caret: Int
        let rawPrefix: String
        let after: String
        let trailingLength: Int
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() {
            var range = CFRange()
            guard AXValueGetValue(rangeRef as! AXValue, .cfRange, &range), range.length == 0 else { return nil }
            caret = range.location
            guard caret > 0 else { return nil }

            // Read only a small window around the caret over Accessibility IPC when supported, avoiding full-document copies.
            let start = max(0, caret - FieldContext.windowSize)
            if let total: Int = attr(el, kAXNumberOfCharactersAttribute), caret <= total,
               let windowPrefix = stringForRange(el, location: start, length: caret - start) {
                rawPrefix = windowPrefix
                trailingLength = total - caret
                guard let suffix = stringForRange(el, location: caret, length: min(trailingLength, 256)) else { return nil }
                after = suffix
            } else {
                guard let value: String = attr(el, kAXValueAttribute) else { return nil }
                let ns = value as NSString
                guard caret <= ns.length else { return nil }
                rawPrefix = ns.substring(with: NSRange(location: start, length: caret - start))
                trailingLength = ns.length - caret
                after = trailingLength > 0 ? ns.substring(with: NSRange(location: caret, length: min(trailingLength, 256))) : ""
            }
        } else if let marker = readMarkerText(el) {
            caret = marker.caret
            rawPrefix = marker.rawPrefix
            after = marker.after
            trailingLength = marker.trailingLength
            guard caret > 0 else { return nil }
        } else {
            return nil
        }

        // Only complete at end of line (nothing but whitespace after caret on this line),
        // and never split an existing word when completing mid-line.
        let restOfLine = after.prefix { !$0.isNewline }
        guard completeInside || restOfLine.allSatisfy({ $0 == " " || $0 == "\t" }) else { return nil }

        let prefix = FieldContext.visiblePrefix(rawPrefix)
        guard prefix.contains(where: { !$0.isWhitespace }) else { return nil }
        let suffix = FieldContext.visiblePrefix(String(restOfLine.prefix(200)))
        guard !isInsideWord(prefix: prefix, suffix: suffix) else { return nil }

        let prevLen = lastCharacterUTF16Length(in: rawPrefix, caret: caret)
        let isRTL = ChatCompletion.isRightToLeftNearCaret(rawPrefix)
        guard let (rect, h) = caretRect(el, caret: caret, prevChar: rawPrefix.utf16.last, prevLen: prevLen,
                                        isRTL: isRTL, nextChar: after.utf16.first, hasNext: trailingLength > 0)
                ?? markerCaretRect(el)
        else { return nil }
        let fieldRect = fieldFrame(of: el)
        return FieldContext(element: el, prefix: prefix, rawPrefix: rawPrefix,
                            caretRect: rect, lineHeight: h,
                            bundleID: app?.bundleIdentifier, appName: app?.localizedName, pid: pid, domain: domain,
                            caretIndex: caret, style: textStyle(el, at: caret - prevLen, length: prevLen),
                            hasTextAfter: !restOfLine.allSatisfy({ $0 == " " || $0 == "\t" }),
                            textAfterMaxX: restOfLine.isEmpty ? nil
                                : screenRect(el, location: caret, length: (String(restOfLine) as NSString).length)?.maxX,
                            trailingLength: trailingLength,
                            suffix: suffix,
                            fieldMinX: fieldRect?.minX,
                            fieldMaxX: fieldRect?.maxX,
                            isWebField: web.isWebOrUnknown)
    }

    private static func stringForRange(_ el: AXUIElement, location: Int, length: Int) -> String? {
        guard length >= 0 else { return nil }
        if length == 0 { return "" }
        var r = CFRange(location: location, length: length)
        guard let rv = AXValueCreate(.cfRange, &r) else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, kAXStringForRangeParameterizedAttribute as CFString, rv, &out) == .success,
              let text = out as? String else { return nil }
        return text
    }

    /// Frame of a text field in global top-left coordinates; nil for a whole web page (a rich editor that is the
    /// page itself), whose frame says nothing about where the field is.
    static func fieldFrame(of el: AXUIElement) -> CGRect? {
        guard (attr(el, kAXRoleAttribute) as String?) != "AXWebArea",
              let p: AXValue = attr(el, kAXPositionAttribute), let s: AXValue = attr(el, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p, .cgPoint, &origin), AXValueGetValue(s, .cgSize, &size), size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// Title of the window containing `el`: in most apps it changes with the tab, chat or message shown.
    static func windowTitle(of el: AXUIElement) -> String? {
        guard let w: AXUIElement = attr(el, kAXWindowAttribute) else { return nil }
        return attr(w, kAXTitleAttribute)
    }

    enum WebContext: Equatable {
        case native
        case web(domain: String)
        case unknown   // AXWebArea without readable URL, or parent chain failed/truncated before window root

        var domain: String? {
            if case .web(let d) = self { return d }
            return nil
        }

        var isWebOrUnknown: Bool { self != .native }
    }

    private static var domainCache: (element: AXUIElement, title: String?, context: WebContext, date: Date)?

    static func invalidateDomainCache() { domainCache = nil }

    /// Classifies an element's ancestor chain. Only a chain that cleanly reaches AXWindow/AXApplication is `.native`.
    /// A failed role/parent lookup, a depth-limit cutoff, or an AXWebArea without a readable http/https URL returns `.unknown`.
    static func classifyWebAncestry(maxDepth: Int = 40, step: () -> (role: String?, url: URL?, hasNext: Bool)?) -> WebContext {
        for _ in 0..<maxDepth {
            guard let node = step(), let role = node.role else { return .unknown }
            if role == "AXWebArea" {
                if let url = node.url, let scheme = url.scheme?.lowercased(),
                   scheme == "http" || scheme == "https", let host = url.host {
                    return .web(domain: Settings.canonicalHost(host))
                }
                return .unknown
            }
            if role == kAXWindowRole || role == kAXApplicationRole { return .native }
            if !node.hasNext { return .unknown }
        }
        return .unknown
    }

    /// Detects whether `el` is a confirmed native field, a known web page, or an unknown ancestry/URL.
    /// Never caches `.unknown` so website exclusions cannot be bypassed by transient Accessibility failures.
    static func webInfo(of el: AXUIElement) -> WebContext {
        let title = windowTitle(of: el)
        if let cached = domainCache, CFEqual(cached.element, el), cached.title == title,
           Date().timeIntervalSince(cached.date) < 1.5 {
            return cached.context
        }
        var cur: AXUIElement? = el
        let result = classifyWebAncestry(maxDepth: 40) {
            guard let e = cur else { return nil }
            let role: String? = attr(e, kAXRoleAttribute)
            let url: URL? = role == "AXWebArea" ? attr(e, kAXURLAttribute) : nil
            let parent: AXUIElement? = (role == "AXWebArea" || role == kAXWindowRole || role == kAXApplicationRole)
                ? nil : attr(e, kAXParentAttribute)
            cur = parent
            return (role, url, parent != nil)
        }
        if result != .unknown {
            domainCache = (el, title, result, Date())
        }
        return result
    }

    static func webDomain(of el: AXUIElement) -> String? { webInfo(of: el).domain }

    /// Font and color of the character at `index`, from the field's attributed string.
    static func textStyle(_ el: AXUIElement, at index: Int, length: Int = 1) -> TextStyle? {
        var r = CFRange(location: max(0, index), length: max(1, length))
        guard let rv = AXValueCreate(.cfRange, &r) else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, kAXAttributedStringForRangeParameterizedAttribute as CFString, rv, &out) == .success,
              let s = out as? NSAttributedString, s.length > 0 else { return nil }
        let attrs = s.attributes(at: 0, effectiveRange: nil)
        guard let f = attrs[NSAttributedString.Key("AXFont")] as? [String: Any],
              let size = (f["AXFontSize"] as? NSNumber).map({ CGFloat(truncating: $0) }), size > 4 else { return nil }
        let font = (f["AXFontName"] as? String).flatMap { NSFont(name: $0, size: size) }
            ?? (f["AXFontFamily"] as? String).flatMap { NSFontManager.shared.font(withFamily: $0, traits: [], weight: 5, size: size) }
            ?? NSFont.systemFont(ofSize: size)
        let fg = attrs[NSAttributedString.Key("AXForegroundColor")]
        let color = fg.flatMap { CFGetTypeID($0 as CFTypeRef) == CGColor.typeID ? NSColor(cgColor: $0 as! CGColor) : nil }
        return TextStyle(font: font, color: color)
    }

    /// Screen rect (Cocoa coordinates) of a range of the field's text.
    static func screenRect(_ el: AXUIElement, location: Int, length: Int) -> NSRect? {
        guard let r = bounds(el, location, length) else { return nil }
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: r.minX, y: primaryH - r.maxY, width: r.width, height: r.height)
    }

    /// Caret position through the text-marker API (Chromium/WebKit). Rich editors in web and Electron apps
    /// (Discord, Slack, Notion…) often return an empty rect for AXBoundsForRange but a real one here.
    private static func markerCaretRect(_ el: AXUIElement) -> (NSRect, CGFloat)? {
        var range: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, "AXSelectedTextMarkerRange" as CFString, &range) == .success, let range else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, "AXBoundsForTextMarkerRange" as CFString, range, &out) == .success,
              let out, CFGetTypeID(out) == AXValueGetTypeID() else { return nil }
        var r = CGRect.zero
        guard AXValueGetValue(out as! AXValue, .cgRect, &r), r.height > 0, r.origin != .zero else { return nil }
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        // A collapsed range: its left edge is the caret.
        return (NSRect(x: r.minX, y: primaryH - r.minY - r.height, width: 0, height: r.height), r.height)
    }

    /// Reads collapsed caret text through Chromium/WebKit text-marker APIs when numeric AXSelectedTextRange is absent.
    /// Uses bounded marker indices when supported and rejects incomplete suffix reads rather than assuming an empty suffix.
    private static func readMarkerText(_ el: AXUIElement) -> (rawPrefix: String, after: String, caret: Int, trailingLength: Int)? {
        var selRange: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, "AXSelectedTextMarkerRange" as CFString, &selRange) == .success,
              let selRange else { return nil }
        var startMarker: CFTypeRef?, endMarker: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, "AXStartTextMarkerForTextMarkerRange" as CFString, selRange, &startMarker) == .success,
              AXUIElementCopyParameterizedAttributeValue(el, "AXEndTextMarkerForTextMarkerRange" as CFString, selRange, &endMarker) == .success,
              let startMarker, let endMarker, CFEqual(startMarker, endMarker) else { return nil }

        func markerAt(_ index: Int) -> CFTypeRef? {
            var out: CFTypeRef?
            let num = NSNumber(value: max(0, index))
            guard AXUIElementCopyParameterizedAttributeValue(el, "AXTextMarkerForIndex" as CFString, num, &out) == .success else { return nil }
            return out
        }

        func textBetween(_ a: CFTypeRef, _ b: CFTypeRef) -> String? {
            if CFEqual(a, b) { return "" }
            let pair = [a, b] as CFArray
            var range: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(el, "AXTextMarkerRangeForUnorderedTextMarkers" as CFString, pair, &range) == .success,
                  let range else { return nil }
            var out: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(el, "AXStringForTextMarkerRange" as CFString, range, &out) == .success,
                  let str = out as? String else { return nil }
            return str
        }

        var indexOut: CFTypeRef?
        let knownCaret: Int? = (AXUIElementCopyParameterizedAttributeValue(el, "AXIndexForTextMarker" as CFString, startMarker, &indexOut) == .success)
            ? (indexOut as? NSNumber)?.intValue : nil

        let prefixStartMarker: CFTypeRef
        if let c = knownCaret, let bounded = markerAt(max(0, c - FieldContext.windowSize)) {
            prefixStartMarker = bounded
        } else {
            var docStart: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, "AXStartTextMarker" as CFString, &docStart) == .success,
                  let docStart else { return nil }
            prefixStartMarker = docStart
        }
        guard let fullBefore = textBetween(prefixStartMarker, startMarker), !fullBefore.isEmpty else { return nil }
        let caret = knownCaret ?? fullBefore.utf16.count
        let nsBefore = fullBefore as NSString
        let rawPrefix = nsBefore.length > FieldContext.windowSize
            ? nsBefore.substring(from: nsBefore.length - FieldContext.windowSize)
            : fullBefore

        var docEnd: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, "AXEndTextMarker" as CFString, &docEnd) == .success,
              let docEnd else { return nil }

        let after: String
        let trailingLength: Int
        if CFEqual(endMarker, docEnd) {
            after = ""
            trailingLength = 0
        } else if let c = knownCaret,
                  let total: Int = attr(el, kAXNumberOfCharactersAttribute), total >= c,
                  let boundedEnd = markerAt(min(total, c + 256)),
                  let boundedAfter = textBetween(endMarker, boundedEnd) {
            after = boundedAfter
            trailingLength = total - c
        } else {
            guard let fullAfter = textBetween(endMarker, docEnd) else { return nil }
            let nsAfter = fullAfter as NSString
            trailingLength = nsAfter.length
            after = nsAfter.length > 256 ? nsAfter.substring(to: 256) : fullAfter
        }
        return (rawPrefix, after, caret, trailingLength)
    }

    /// Chromium and Electron apps (Chrome, Slack, Discord, VS Code, Obsidian…) only build their accessibility tree
    /// once an assistive tool asks for it. Only record completion on success or unsupported so transient startup errors retry.
    private static var accessibilityRequested = Set<pid_t>()
    static func enableAccessibility(for app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid != ProcessInfo.processInfo.processIdentifier, !accessibilityRequested.contains(pid) else { return }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, axTimeoutSeconds)
        let err = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if err == .success || err == .attributeUnsupported {
            accessibilityRequested.insert(pid)
        }
    }

    /// Frame (AX coordinates) of an element if it's an editable text field LocalType could work in.
    static func editableTextFrame(_ el: AXUIElement) -> CGRect? {
        editable(el) ? fieldFrame(of: el) : nil
    }

    static func isInsideWord(prefix: String, suffix: String) -> Bool {
        prefix.last?.isLetter == true && suffix.first?.isLetter == true
    }

    /// Number of UTF-16 code units occupied by the final grapheme cluster before `caret`.
    /// Prevents splitting surrogate pairs (emoji, skin-tone modifiers) when querying Accessibility bounds or styles.
    static func lastCharacterUTF16Length(in rawPrefix: String, caret: Int) -> Int {
        guard caret > 0 else { return 0 }
        return min(caret, max(1, rawPrefix.last?.utf16.count ?? 1))
    }

    /// Identifier of the "Try it" text box in the Setup window, the only own field that gets suggestions.
    static let practiceID = NSUserInterfaceItemIdentifier("localtype.practice")

    /// The practice box, read straight from the text view.
    static func ownContext(_ textView: NSTextView? = nil) -> FieldContext? {
        guard let tv = textView ?? NSApp.keyWindow?.firstResponder as? NSTextView, tv.identifier == practiceID else { return nil }
        let sel = tv.selectedRange()
        guard sel.length == 0, sel.location > 0 else { return nil }
        let ns = tv.string as NSString
        let restOfLine = ns.substring(from: sel.location).prefix { !$0.isNewline }
        guard Settings.completeInside || restOfLine.allSatisfy({ $0 == " " || $0 == "\t" }) else { return nil }
        let start = max(0, sel.location - FieldContext.windowSize)
        let rawPrefix = ns.substring(with: NSRange(location: start, length: sel.location - start))
        let prefix = FieldContext.visiblePrefix(rawPrefix)
        guard prefix.contains(where: { !$0.isWhitespace }) else { return nil }
        let suffix = FieldContext.visiblePrefix(String(restOfLine.prefix(200)))
        guard !isInsideWord(prefix: prefix, suffix: suffix) else { return nil }
        let rect = tv.firstRect(forCharacterRange: NSRange(location: sel.location, length: 0), actualRange: nil)
        guard rect.height > 0 else { return nil }
        let me = ProcessInfo.processInfo.processIdentifier
        let boxScreen = tv.window.map { $0.convertToScreen(tv.convert(tv.bounds, to: nil)) }
        return FieldContext(element: AXUIElementCreateApplication(me), prefix: prefix, rawPrefix: rawPrefix,
                            caretRect: NSRect(x: rect.minX, y: rect.minY, width: 0, height: rect.height), lineHeight: rect.height,
                            bundleID: Bundle.main.bundleIdentifier, appName: "LocalType", pid: me, domain: nil,
                            caretIndex: sel.location, style: TextStyle(font: tv.font ?? .systemFont(ofSize: 13), color: tv.textColor),
                            hasTextAfter: !restOfLine.allSatisfy({ $0 == " " || $0 == "\t" }), textAfterMaxX: nil, isPractice: true,
                            trailingLength: ns.length - sel.location,
                            suffix: suffix,
                            fieldMinX: boxScreen?.minX,
                            fieldMaxX: boxScreen?.maxX)
    }

    struct Selection {
        let element: AXUIElement
        let domain: String?
        let isWebField: Bool
        let location: Int
        let selected: String
        var text: String { selected.trimmingCharacters(in: .whitespaces) }
        let rect: NSRect       // Cocoa coordinates
        let before: String     // context around it, for the model
        let after: String

        init(element: AXUIElement, domain: String?, isWebField: Bool = false, location: Int, selected: String,
             rect: NSRect, before: String, after: String) {
            self.element = element
            self.domain = domain
            self.isWebField = isWebField
            self.location = location
            self.selected = selected
            self.rect = rect
            self.before = before
            self.after = after
        }

        func matches(_ other: Selection) -> Bool {
            CFEqual(element, other.element) && domain == other.domain && isWebField == other.isWebField
                && location == other.location && selected == other.selected
                && before == other.before && after == other.after
        }

        func replacing(with word: String) -> String {
            guard !text.isEmpty, let range = selected.range(of: text) else { return selected }
            return selected.replacingCharacters(in: range, with: word)
        }
    }

    /// A short selection (a word or phrase, up to 4 words) in an editable text field, for synonyms.
    static func readSelection(element: AXUIElement? = nil,
                              allowing: (String?, String?, Bool) -> Bool = { Settings.allowed(bundleID: $0, domain: $1, isWebField: $2) }) -> Selection? {
        guard element != nil || !NSApp.isActive, let el = element ?? focusedElement() else { return nil }
        AXUIElementSetMessagingTimeout(el, axTimeoutSeconds)
        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success, pid > 0, pid != getpid(), editable(el) else { return nil }
        let web = webInfo(of: el)
        let domain = web.domain
        guard allowing(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, domain, web.isWebOrUnknown),
              let rv: AXValue = attr(el, kAXSelectedTextRangeAttribute) else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rv, .cfRange, &range), range.length > 0, range.length <= 40,
              range.location >= 0, range.location <= Int.max - range.length - 120 else { return nil }
        let selected: String
        let before: String
        let after: String
        if let total: Int = attr(el, kAXNumberOfCharactersAttribute), range.location + range.length <= total,
           let text = stringForRange(el, location: range.location, length: range.length) {
            selected = text
            let beforeStart = max(0, range.location - 200)
            let afterEnd = min(total, range.location + range.length + 120)
            before = stringForRange(el, location: beforeStart, length: range.location - beforeStart) ?? ""
            after = stringForRange(el, location: range.location + range.length, length: afterEnd - range.location - range.length) ?? ""
        } else {
            guard let value: String = attr(el, kAXValueAttribute) else { return nil }
            let ns = value as NSString
            guard range.location + range.length <= ns.length else { return nil }
            selected = ns.substring(with: NSRange(location: range.location, length: range.length))
            let beforeStart = max(0, range.location - 200), afterEnd = min(ns.length, range.location + range.length + 120)
            before = ns.substring(with: NSRange(location: beforeStart, length: range.location - beforeStart))
            after = ns.substring(with: NSRange(location: range.location + range.length, length: afterEnd - range.location - range.length))
        }
        let text = selected.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !text.contains(where: \.isNewline), text.split(whereSeparator: \.isWhitespace).count <= 4,
              text.contains(where: \.isLetter),
              let rect = screenRect(el, location: range.location, length: range.length) else { return nil }
        return Selection(element: el, domain: domain, isWebField: web.isWebOrUnknown, location: range.location,
                         selected: selected, rect: rect, before: before, after: after)
    }

    /// The focused element of a given app (works while our own menu is open).
    static func focusedElement(ofApp pid: pid_t) -> AXUIElement? {
        attr(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute)
    }

    private static func bounds(_ el: AXUIElement, _ location: Int, _ length: Int) -> CGRect? {
        var r = CFRange(location: location, length: length)
        guard let rv = AXValueCreate(.cfRange, &r) else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, kAXBoundsForRangeParameterizedAttribute as CFString, rv, &out) == .success,
              let out, CFGetTypeID(out) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(out as! AXValue, .cgRect, &rect), rect.height > 0, rect.width >= 0 else { return nil }
        return rect
    }

    /// Chooses insertion-point coordinates when valid and adjacent to the preceding character; otherwise falls back to
    /// the preceding character's trailing edge (left edge for RTL, right edge for LTR).
    static func resolveCaretRect(insertionPoint: CGRect?, previousChar: CGRect, isRTL: Bool) -> (x: CGFloat, top: CGFloat, height: CGFloat) {
        if let ip = insertionPoint, ip.height > 0, ip.origin != .zero,
           abs(ip.midY - previousChar.midY) < previousChar.height,
           ip.minX >= previousChar.minX - 4, ip.minX <= previousChar.maxX + 4 {
            return (ip.minX, ip.minY, ip.height)
        }
        return (isRTL ? previousChar.minX : previousChar.maxX, previousChar.minY, previousChar.height)
    }

    /// Where the caret sits, as a zero-width rect in Cocoa coordinates, plus the line height.
    /// Prefers zero-length insertion-point bounds when valid and adjacent to the previous character; right after a line break
    /// that character is on the previous line, so use the insertion point itself or the start of the next character.
    private static func caretRect(_ el: AXUIElement, caret: Int, prevChar: UInt16?, prevLen: Int = 1,
                                  isRTL: Bool = false, nextChar: UInt16?, hasNext: Bool) -> (NSRect, CGFloat)? {
        guard let prev = prevChar else { return nil }
        let atLineStart = prev == 10 || prev == 13 || prev == 0x2028 || prev == 0x2029
        var x: CGFloat, top: CGFloat, height: CGFloat
        if !atLineStart {
            let len = max(1, min(prevLen, caret))
            guard let prevBox = bounds(el, caret - len, len) ?? (len > 1 ? bounds(el, caret - 1, 1) : nil) else { return nil }
            let resolved = resolveCaretRect(insertionPoint: bounds(el, caret, 0), previousChar: prevBox, isRTL: isRTL)
            x = resolved.x; top = resolved.top; height = resolved.height
        } else {
            let prevLine = bounds(el, caret - 1, 1)
            let isBelow = { (r: CGRect) in prevLine == nil || r.minY >= prevLine!.maxY - 1 }
            if let r = bounds(el, caret, 0), r.height > 0, isBelow(r) {
                x = r.minX; top = r.minY; height = r.height
            } else if hasNext, nextChar != 10, let r = bounds(el, caret, 1), isBelow(r) {
                x = r.minX; top = r.minY; height = r.height
            } else if let r = bounds(el, caret, 0), let p = prevLine {
                // NSTextView (TextEdit, Mail…) reports an empty last line's insertion point at the left margin
                // but on the line above; the caret really is one line further down.
                x = r.minX; top = p.maxY; height = p.height
            } else {
                return nil   // empty last line and the app reports no insertion-point bounds
            }
        }
        // AX coords: origin top-left of primary screen. Convert to Cocoa.
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let cocoa = NSRect(x: x, y: primaryH - top - height, width: 0, height: height)
        return (cocoa, height)
    }
}
