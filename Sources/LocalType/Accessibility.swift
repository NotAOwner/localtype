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
    /// Cached Accessibility field frame (global top-left coordinates) read alongside context to avoid duplicate IPC.
    var fieldFrame: CGRect? = nil
    /// Whether `fieldFrame` was already queried (distinguishing an AXWebArea with nil frame from an unread frame).
    var hasFieldFrame = false
    /// Cached window title read alongside web-context lookup to avoid duplicate IPC.
    var windowTitle: String? = nil
    /// Whether `windowTitle` was already queried during `readContext`.
    var hasWindowTitle = false

    func sameField(as other: FieldContext) -> Bool {
        pid == other.pid && bundleID == other.bundleID && domain == other.domain && isWebField == other.isWebField
            && isPractice == other.isPractice
            && (isPractice || CFEqual(element, other.element))
    }

    func matches(_ other: FieldContext) -> Bool {
        sameField(as: other) && caretIndex == other.caretIndex && trailingLength == other.trailingLength
            && rawPrefix == other.rawPrefix && prefix == other.prefix && suffix == other.suffix
    }

    /// Replacing a long word with a shorter one can reveal text before the previous 1,500-unit window.
    /// Ignore only the newly revealed units. The entire predicted text and absolute caret must still match.
    func matchesAfterReplacement(_ current: FieldContext, shortenedBy units: Int) -> Bool {
        if matches(current) { return true }
        let known = rawPrefix.utf16.count
        guard units > 0, known == Self.windowSize - units,
              current.rawPrefix.utf16.count == min(Self.windowSize, caretIndex),
              current.rawPrefix.utf16.count > known, current.prefix == Self.visiblePrefix(current.rawPrefix) else { return false }
        var aligned = current
        aligned.rawPrefix = String(decoding: current.rawPrefix.utf16.suffix(known), as: UTF16.self)
        aligned.prefix = Self.visiblePrefix(aligned.rawPrefix)
        return matches(aligned)
    }

    /// Rich web editors store invisible characters in the field. They count toward the caret offset only.
    static func visiblePrefix(_ raw: String) -> String {
        let invisible: Set<Character> = ["\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}", "\u{FEFF}"]
        return raw.filter { !invisible.contains($0) }
    }

    // A replacement counts visible characters. An invisible editor marker can make that count unsafe.
    func canReplaceVisibleSuffix(_ count: Int) -> Bool {
        count > 0 && prefix.count >= count && rawPrefix.suffix(count) == prefix.suffix(count)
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

    private static func copyAttr<T>(_ el: AXUIElement, _ name: String) -> (status: AXError, value: T?) {
        var v: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(el, name as CFString, &v)
        guard status == .success else { return (status, nil) }
        return (.success, v as? T)
    }

    private static func copyBoolAttr(_ el: AXUIElement, _ name: String) -> (status: AXError, value: Bool) {
        var v: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(el, name as CFString, &v)
        guard status == .success else { return (status, false) }
        if let v, CFGetTypeID(v) == CFBooleanGetTypeID() {
            return (.success, CFBooleanGetValue((v as! CFBoolean)))
        }
        if let b = v as? Bool { return (.success, b) }
        return (.failure, false)
    }

    enum FieldEligibility: Equatable {
        case eligible
        case ineligible(FieldDiagnostic)

        var isEligible: Bool { self == .eligible }
    }

    /// Pure fail-closed field eligibility evaluator shared by `readContext`, `readSelection`, `diagnoseField`,
    /// and `editableTextFrame`. Never permits reading text when subrole, editability, or bundle ID cannot be verified.
    static func evaluateEligibility(
        roleStatus: AXError = .success,
        role: String?,
        subroleStatus: AXError,
        subrole: String?,
        valueSettableStatus: AXError,
        valueSettable: Bool,
        editableStatus: AXError = .attributeUnsupported,
        isEditable: Bool = false,
        allowWebArea: Bool,
        bundleID: String?,
        appName: String? = nil
    ) -> FieldEligibility {
        switch subroleStatus {
        case .success:
            guard let subrole else { return .ineligible(.protectedField(kind: "unverified field")) }
            if subrole == kAXSecureTextFieldSubrole { return .ineligible(.protectedField(kind: "password field")) }
            if subrole == "AXSearchField" { return .ineligible(.protectedField(kind: "search field")) }
        case .noValue, .attributeUnsupported:
            break
        default:
            return .ineligible(.protectedField(kind: "unverified field"))
        }

        let resolvedRole: String
        switch roleStatus {
        case .success:
            guard let role else { return .ineligible(.protectedField(kind: "unverified field")) }
            resolvedRole = role
        case .noValue, .attributeUnsupported:
            return .ineligible(.unsupportedRole(""))
        default:
            return .ineligible(.protectedField(kind: "unverified field"))
        }

        if resolvedRole == "AXWebArea" {
            guard allowWebArea else { return .ineligible(.unsupportedRole(resolvedRole)) }
            let settableHardError = valueSettableStatus != .success && valueSettableStatus != .noValue && valueSettableStatus != .attributeUnsupported
            let editableHardError = editableStatus != .success && editableStatus != .noValue && editableStatus != .attributeUnsupported
            if settableHardError || editableHardError {
                return .ineligible(.protectedField(kind: "unverified field"))
            }
            let editableProof = (valueSettableStatus == .success && valueSettable)
                || (editableStatus == .success && isEditable)
            if !editableProof {
                if (editableStatus == .success && !isEditable) || (valueSettableStatus == .success && !valueSettable) {
                    return .ineligible(.protectedField(kind: "read-only field"))
                }
                return .ineligible(.protectedField(kind: "unverified field"))
            }
        } else if resolvedRole == kAXTextFieldRole || resolvedRole == kAXTextAreaRole || resolvedRole == kAXComboBoxRole {
            switch valueSettableStatus {
            case .success:
                if !valueSettable { return .ineligible(.protectedField(kind: "read-only field")) }
            case .attributeUnsupported:
                switch editableStatus {
                case .success:
                    if !isEditable { return .ineligible(.protectedField(kind: "read-only field")) }
                default:
                    return .ineligible(.protectedField(kind: "unverified field"))
                }
            default:
                return .ineligible(.protectedField(kind: "unverified field"))
            }
        } else {
            return .ineligible(.unsupportedRole(resolvedRole))
        }

        guard let bundleID, !bundleID.isEmpty else {
            let name = (appName?.isEmpty == false) ? appName! : "unknown app"
            return .ineligible(.blockedApp(name: name, sensitive: false))
        }

        return .eligible
    }

    /// Check the field and process identity before requesting any text from an external process.
    private static func checkEligibility(_ el: AXUIElement, pid: pid_t, allowWebArea: Bool) -> (eligibility: FieldEligibility, app: NSRunningApplication?, bundleID: String?, role: String?) {
        let app = NSRunningApplication(processIdentifier: pid)
        let bundleID = app?.bundleIdentifier
        let appName = app?.localizedName

        let subroleResult: (status: AXError, value: String?) = copyAttr(el, kAXSubroleAttribute)
        if subroleResult.status != .noValue && subroleResult.status != .attributeUnsupported {
            if subroleResult.status != .success || subroleResult.value == nil
                || subroleResult.value == kAXSecureTextFieldSubrole || subroleResult.value == "AXSearchField" {
                let result = evaluateEligibility(
                    roleStatus: .attributeUnsupported, role: nil,
                    subroleStatus: subroleResult.status, subrole: subroleResult.value,
                    valueSettableStatus: .attributeUnsupported, valueSettable: false,
                    allowWebArea: allowWebArea, bundleID: bundleID, appName: appName
                )
                return (result, app, bundleID, nil)
            }
        }

        let roleResult: (status: AXError, value: String?) = copyAttr(el, kAXRoleAttribute)
        let isTextRole = roleResult.status == .success && (
            roleResult.value == kAXTextFieldRole || roleResult.value == kAXTextAreaRole || roleResult.value == kAXComboBoxRole
        )
        let isWebArea = roleResult.status == .success && roleResult.value == "AXWebArea" && allowWebArea
        guard isTextRole || isWebArea else {
            let result = evaluateEligibility(
                roleStatus: roleResult.status, role: roleResult.value,
                subroleStatus: subroleResult.status, subrole: subroleResult.value,
                valueSettableStatus: .attributeUnsupported, valueSettable: false,
                allowWebArea: allowWebArea, bundleID: bundleID, appName: appName
            )
            return (result, app, bundleID, roleResult.value)
        }

        var settable: DarwinBoolean = false
        let settableStatus = AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &settable)
        let editableResult: (status: AXError, value: Bool)
        if isWebArea {
            if settableStatus == .success && settable.boolValue {
                editableResult = (.attributeUnsupported, false)
            } else if settableStatus == .attributeUnsupported || settableStatus == .noValue
                        || (settableStatus == .success && !settable.boolValue) {
                editableResult = copyBoolAttr(el, "AXEditable")
            } else {
                // Hard IPC error on AXValue settable check: fail closed without falling back.
                editableResult = (.attributeUnsupported, false)
            }
        } else if settableStatus == .attributeUnsupported {
            editableResult = copyBoolAttr(el, "AXEditable")
        } else {
            editableResult = (.attributeUnsupported, false)
        }

        let result = evaluateEligibility(
            roleStatus: roleResult.status, role: roleResult.value,
            subroleStatus: subroleResult.status, subrole: subroleResult.value,
            valueSettableStatus: settableStatus, valueSettable: settable.boolValue,
            editableStatus: editableResult.status, isEditable: editableResult.value,
            allowWebArea: allowWebArea, bundleID: bundleID, appName: appName
        )
        return (result, app, bundleID, roleResult.value)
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
        guard AXUIElementGetPid(el, &pid) == .success, pid > 0, pid != getpid() else { return nil }
        let checked = checkEligibility(el, pid: pid, allowWebArea: true)
        guard checked.eligibility.isEligible, let bundleID = checked.bundleID else { return nil }
        let app = checked.app
        let webResult = webInfoAndTitle(of: el, knownRole: checked.role)
        let web = webResult.context
        let domain = web.domain
        guard allowing(bundleID, domain, web.isWebOrUnknown) else { return nil }

        guard case let .ready(window, prefix, suffix, rect, h) = checkedCaret(el, completeInside: completeInside) else {
            return nil
        }
        let (caret, rawPrefix, after, trailingLength) = window
        let restOfLine = after.prefix { !$0.isNewline }
        let hasTextAfter = !restOfLine.allSatisfy({ $0 == " " || $0 == "\t" })
        let prevLen = lastCharacterUTF16Length(in: rawPrefix, caret: caret)
        let fieldRect = fieldFrame(of: el, knownRole: checked.role)
        return FieldContext(element: el, prefix: prefix, rawPrefix: rawPrefix,
                            caretRect: rect, lineHeight: h,
                            bundleID: app?.bundleIdentifier, appName: app?.localizedName, pid: pid, domain: domain,
                            caretIndex: caret, style: textStyle(el, at: caret - prevLen, length: prevLen),
                            hasTextAfter: hasTextAfter,
                            textAfterMaxX: !hasTextAfter ? nil
                                : screenRect(el, location: caret, length: (String(restOfLine) as NSString).length)?.maxX,
                            trailingLength: trailingLength,
                            suffix: suffix,
                            fieldMinX: fieldRect?.minX,
                            fieldMaxX: fieldRect?.maxX,
                            isWebField: web.isWebOrUnknown,
                            fieldFrame: fieldRect,
                            hasFieldFrame: true,
                            windowTitle: webResult.title,
                            hasWindowTitle: webResult.didReadTitle)
    }

    typealias TextWindow = (caret: Int, rawPrefix: String, after: String, trailingLength: Int)

    /// Use bounded reads when possible. A partial reply cannot establish where an edit would land.
    static func textWindow(caret: Int, total: Int?, read: (Int, Int) -> String?, fullText: () -> String?) -> TextWindow? {
        guard caret > 0, caret <= Int.max - FieldContext.windowSize else { return nil }
        let start = max(0, caret - FieldContext.windowSize)
        if let total, total >= caret, total != NSNotFound {
            let trailing = total - caret
            let length = min(trailing, 256)
            if let before = read(start, caret - start), before.utf16.count == caret - start,
               let after = length == 0 ? "" : read(caret, length), after.utf16.count == length {
                return (caret, before, after, trailing)
            }
        }
        guard let value = fullText() else { return nil }
        let ns = value as NSString
        guard caret <= ns.length else { return nil }
        let before = ns.substring(with: NSRange(location: start, length: caret - start))
        let after = ns.substring(with: NSRange(location: caret, length: min(ns.length - caret, 256)))
        return (caret, before, after, ns.length - caret)
    }

    private enum CaretRead {
        case inactive(FieldDiagnostic)
        case ready(TextWindow, prefix: String, suffix: String, rect: NSRect, height: CGFloat)
    }

    /// The menu and the keyboard must agree about the same field. Check permissions before calling this.
    private static func checkedCaret(_ el: AXUIElement, completeInside: Bool) -> CaretRead {
        let window: TextWindow
        var rangeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() {
            var range = CFRange()
            guard AXValueGetValue(rangeRef as! AXValue, .cfRange, &range), range.length >= 0 else {
                return .inactive(.noCaretBounds)
            }
            if range.length > 0 { return .inactive(.hasSelection) }
            if range.location == 0 { return .inactive(.emptyField) }
            guard let text = textWindow(caret: range.location, total: attr(el, kAXNumberOfCharactersAttribute),
                                        read: { stringForRange(el, location: $0, length: $1) },
                                        fullText: { attr(el, kAXValueAttribute) }) else { return .inactive(.noCaretBounds) }
            window = text
        } else if let marker = readMarkerText(el) {
            guard marker.caret > 0 else { return .inactive(.emptyField) }
            window = (marker.caret, marker.rawPrefix, marker.after, marker.trailingLength)
        } else {
            return .inactive(.noCaretBounds)
        }
        let (caret, rawPrefix, after, trailingLength) = window
        let restOfLine = after.prefix { !$0.isNewline }
        if !completeInside && !restOfLine.allSatisfy({ $0 == " " || $0 == "\t" }) { return .inactive(.midLineBlocked) }
        let prefix = FieldContext.visiblePrefix(rawPrefix)
        guard prefix.contains(where: { !$0.isWhitespace }) else { return .inactive(.emptyField) }
        let suffix = FieldContext.visiblePrefix(String(restOfLine.prefix(200)))
        if isInsideWord(prefix: prefix, suffix: suffix) { return .inactive(.insideWord) }
        if SensitiveText.containsCredential(before: prefix, after: suffix) {
            return .inactive(.protectedField(kind: "private text"))
        }
        let prevLen = lastCharacterUTF16Length(in: rawPrefix, caret: caret)
        let isRTL = ChatCompletion.isRightToLeftNearCaret(rawPrefix)
        guard let (rect, h) = caretRect(el, caret: caret, prevChar: rawPrefix.utf16.last, prevLen: prevLen,
                                        isRTL: isRTL, nextChar: after.utf16.first, hasNext: trailingLength > 0)
                ?? markerCaretRect(el) else { return .inactive(.noCaretBounds) }
        return .ready(window, prefix: prefix, suffix: suffix, rect: rect, height: h)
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
        fieldFrame(of: el, knownRole: nil)
    }

    private static func fieldFrame(of el: AXUIElement, knownRole: String?) -> CGRect? {
        let role = knownRole ?? (attr(el, kAXRoleAttribute) as String?)
        guard role != "AXWebArea",
              let p: AXValue = attr(el, kAXPositionAttribute), let s: AXValue = attr(el, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p, .cgPoint, &origin), AXValueGetValue(s, .cgSize, &size), size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// Window containing `el` (or `el` itself if it is an `AXWindow`), with bounded Accessibility IPC timeout.
    static func window(of el: AXUIElement) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(el, axTimeoutSeconds)
        if let w: AXUIElement = attr(el, kAXWindowAttribute) {
            AXUIElementSetMessagingTimeout(w, axTimeoutSeconds)
            return w
        }
        if (attr(el, kAXRoleAttribute) as String?) == kAXWindowRole {
            return el
        }
        return nil
    }

    /// Title of the window containing `el`: in most apps it changes with the tab, chat or message shown.
    static func windowTitle(of el: AXUIElement) -> String? {
        guard let w = window(of: el) else { return nil }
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
    private static let webLookupDeadlineSeconds: TimeInterval = 0.15

    static func invalidateDomainCache() { domainCache = nil }

    // A browser can reuse both the editor and its title on another site. Even a positive exception
    // could enable completions or recording where the app's default would prohibit them.
    static var hasWebsiteOverrides: Bool {
        !Settings.domainRules.isEmpty || !Settings.domainScreenRules.isEmpty || !Settings.domainRecordRules.isEmpty
            || !Settings.domainInstructions.isEmpty || !Settings.domainLengths.isEmpty
    }

    /// Classifies an element's ancestor chain. Only a chain that cleanly reaches AXWindow/AXApplication is `.native`.
    /// A failed role/parent lookup, a depth-limit cutoff, a deadline overrun, or an AXWebArea without a readable
    /// http/https URL returns `.unknown`.
    static func classifyWebAncestry(
        maxDepth: Int = 40,
        deadline: TimeInterval = webLookupDeadlineSeconds,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        step: () -> (role: String?, url: URL?, hasNext: Bool)?
    ) -> WebContext {
        guard maxDepth > 0, deadline.isFinite, deadline > 0 else { return .unknown }
        let start = now()
        for _ in 0..<maxDepth {
            guard now() - start < deadline else { return .unknown }
            guard let node = step(), let role = node.role else { return .unknown }
            guard now() - start < deadline else { return .unknown }
            if role == "AXWebArea" {
                if let url = node.url, let scheme = url.scheme?.lowercased(),
                   scheme == "http" || scheme == "https", let host = url.host,
                   !host.hasPrefix("."), !host.contains("..") {
                    let domain = Settings.canonicalHost(host)
                    if !domain.isEmpty { return .web(domain: domain) }
                }
                return .unknown
            }
            if role == kAXWindowRole || role == kAXApplicationRole { return .native }
            if !node.hasNext { return .unknown }
        }
        return .unknown
    }

    /// Only a readable title and the absence of website overrides permit a cached result.
    static func resolveWebInfo(
        of el: AXUIElement,
        title: String?,
        bypassCache: Bool = hasWebsiteOverrides,
        now: Date = Date(),
        lookup: () -> WebContext
    ) -> WebContext {
        let mayCache = !bypassCache && title?.contains(where: { !$0.isWhitespace }) == true
        if mayCache, let cached = domainCache, CFEqual(cached.element, el), cached.title == title,
           (0..<1.5).contains(now.timeIntervalSince(cached.date)) {
            return cached.context
        }
        let result = lookup()
        domainCache = mayCache && result != .unknown ? (el, title, result, now) : nil
        return result
    }

    static func webLookupTimeout(remaining: TimeInterval) -> Float? {
        // A zero AX timeout resets the default. Stop instead when less than a millisecond remains.
        guard remaining.isFinite, remaining >= 0.001 else { return nil }
        return min(axTimeoutSeconds, Float(remaining))
    }

    /// Detects whether `el` is a confirmed native field, a known web page, or an unknown ancestry/URL.
    /// Share one deadline across title, role, URL and parent reads.
    static func webInfo(of el: AXUIElement) -> WebContext {
        webInfoAndTitle(of: el).context
    }

    private static func webInfoAndTitle(of el: AXUIElement, knownRole: String? = nil) -> (context: WebContext, title: String?, didReadTitle: Bool) {
        let deadline = ProcessInfo.processInfo.systemUptime + webLookupDeadlineSeconds
        func remaining() -> TimeInterval { deadline - ProcessInfo.processInfo.systemUptime }
        func prepare(_ element: AXUIElement) -> Bool {
            guard let timeout = webLookupTimeout(remaining: remaining()) else { return false }
            return AXUIElementSetMessagingTimeout(element, timeout) == .success
        }
        defer { AXUIElementSetMessagingTimeout(el, axTimeoutSeconds) }
        let bypass = hasWebsiteOverrides
        var title: String?
        var didReadTitle = false
        if !bypass, prepare(el), let window: AXUIElement = attr(el, kAXWindowAttribute), prepare(window) {
            title = attr(window, kAXTitleAttribute)
            didReadTitle = true
        }
        guard remaining() > 0 else {
            invalidateDomainCache()
            return (.unknown, nil, false)
        }
        let context = resolveWebInfo(of: el, title: title, bypassCache: bypass) {
            var cur: AXUIElement? = el
            var firstRole = knownRole
            return classifyWebAncestry(deadline: remaining()) {
                guard let e = cur else { return nil }
                let role: String
                if let cachedRole = firstRole {
                    firstRole = nil
                    role = cachedRole
                } else {
                    guard prepare(e), let fetched: String = attr(e, kAXRoleAttribute) else { return nil }
                    role = fetched
                }
                if role == kAXWindowRole || role == kAXApplicationRole { return (role, nil, false) }
                guard prepare(e) else { return nil }
                if role == "AXWebArea" {
                    return (role, attr(e, kAXURLAttribute), false)
                }
                cur = attr(e, kAXParentAttribute)
                return (role, nil, cur != nil)
            }
        }
        return (context, title, didReadTitle)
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

    static func forgetAccessibility(pid: pid_t) {
        accessibilityRequested.remove(pid)
    }

    /// Frame (AX coordinates) of an element if it's an editable text field LocalType could work in.
    static func editableTextFrame(_ el: AXUIElement) -> CGRect? {
        AXUIElementSetMessagingTimeout(el, axTimeoutSeconds)
        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success, pid > 0, pid != getpid() else { return nil }
        let checked = checkEligibility(el, pid: pid, allowWebArea: false)
        guard checked.eligibility.isEligible else { return nil }
        return fieldFrame(of: el, knownRole: checked.role)
    }

    static func isInsideWord(prefix: String, suffix: String) -> Bool {
        guard let left = prefix.last, let right = suffix.first else { return false }
        func part(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }
        func connects(_ a: Character, _ middle: Character, _ b: Character) -> Bool {
            if "'’-".contains(middle) { return part(a) && part(b) }
            return ".,:٫٬".contains(middle) && a.isNumber && b.isNumber
        }
        if part(left) && part(right) { return true }
        if part(left), let after = suffix.dropFirst().first, connects(left, right, after) { return true }
        if part(right), let before = prefix.dropLast().last, connects(before, left, right) { return true }
        return false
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
        guard sel.location <= ns.length else { return nil }
        let restOfLine = ns.substring(from: sel.location).prefix { !$0.isNewline }
        guard Settings.completeInside || restOfLine.allSatisfy({ $0 == " " || $0 == "\t" }) else { return nil }
        let start = max(0, sel.location - FieldContext.windowSize)
        let rawPrefix = ns.substring(with: NSRange(location: start, length: sel.location - start))
        let prefix = FieldContext.visiblePrefix(rawPrefix)
        guard prefix.contains(where: { !$0.isWhitespace }) else { return nil }
        let suffix = FieldContext.visiblePrefix(String(restOfLine.prefix(200)))
        guard !isInsideWord(prefix: prefix, suffix: suffix),
              !SensitiveText.containsCredential(before: prefix, after: suffix) else { return nil }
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
        guard AXUIElementGetPid(el, &pid) == .success, pid > 0, pid != getpid() else { return nil }
        let checked = checkEligibility(el, pid: pid, allowWebArea: false)
        guard checked.eligibility.isEligible, let bundleID = checked.bundleID else { return nil }
        let web = webInfoAndTitle(of: el, knownRole: checked.role).context
        let domain = web.domain
        guard allowing(bundleID, domain, web.isWebOrUnknown),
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
            guard text.utf16.count == range.length,
                  let left = stringForRange(el, location: beforeStart, length: range.location - beforeStart),
                  let right = stringForRange(el, location: range.location + range.length, length: afterEnd - range.location - range.length),
                  left.utf16.count == range.location - beforeStart,
                  right.utf16.count == afterEnd - range.location - range.length else { return nil }
            before = left
            after = right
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
        guard !SensitiveText.containsCredential(before: before, selected: selected, after: after) else { return nil }
        guard !text.isEmpty, !text.contains(where: \.isNewline), text.split(whereSeparator: \.isWhitespace).count <= 4,
              text.contains(where: \.isLetter),
              let rect = screenRect(el, location: range.location, length: range.length) else { return nil }
        return Selection(element: el, domain: domain, isWebField: web.isWebOrUnknown, location: range.location,
                         selected: selected, rect: rect, before: before, after: after)
    }

    /// The focused element of a given app (works while our own menu is open), with bounded IPC timeouts.
    static func focusedElement(ofApp pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, axTimeoutSeconds)
        guard let el: AXUIElement = attr(app, kAXFocusedUIElementAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(el, axTimeoutSeconds)
        return el
    }

    /// Privacy-safe reason why LocalType is active or inactive in the currently focused field (never includes user text).
    enum FieldDiagnostic: Equatable {
        case ready(appName: String, domain: String?)
        case notTrusted
        case ownApp
        case noFocusedElement
        case protectedField(kind: String)
        case unsupportedRole(String)
        case blockedApp(name: String, sensitive: Bool)
        case blockedSite(domain: String)
        case unknownWebContext
        case hasSelection
        case emptyField
        case midLineBlocked
        case insideWord
        case noCaretBounds

        var menuSummary: String? {
            switch self {
            case .ready, .ownApp, .noFocusedElement, .emptyField, .unsupportedRole: return nil
            case .notTrusted: return "Inactive: Accessibility access needed"
            case .protectedField(let kind): return "Inactive here: \(kind)"
            case .blockedApp(let name, true): return "Inactive in \(name) (password manager)"
            case .blockedApp(let name, false): return "Inactive in \(name) (disabled)"
            case .blockedSite(let domain): return "Inactive on \(domain) (disabled)"
            case .unknownWebContext: return "Inactive here: website URL unavailable"
            case .hasSelection: return "Inactive: text selected"
            case .midLineBlocked: return "Inactive: text after cursor (mid-line off)"
            case .insideWord: return "Inactive: cursor inside word"
            case .noCaretBounds: return "Unsupported editor (no caret bounds)"
            }
        }
    }

    /// Explains why LocalType can or cannot suggest in `element` (or the focused field of `pid`), without returning any text.
    static func diagnoseField(element: AXUIElement? = nil, pid targetPID: pid_t? = nil,
                              completeInside: Bool = Settings.completeInside,
                              webContext: WebContext? = nil,
                              allowing: (String?, String?, Bool) -> Bool = { Settings.allowed(bundleID: $0, domain: $1, isWebField: $2) }) -> FieldDiagnostic {
        if element == nil, targetPID == nil, !trusted(prompt: false) { return .notTrusted }
        if element == nil, targetPID == nil, NSApp.isActive { return .ownApp }
        let el: AXUIElement?
        if let element { el = element }
        else if let targetPID { el = focusedElement(ofApp: targetPID) }
        else { el = focusedElement() }
        guard let el else { return .noFocusedElement }
        AXUIElementSetMessagingTimeout(el, axTimeoutSeconds)

        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success, pid > 0 else { return .noFocusedElement }
        if pid == getpid() { return .ownApp }

        let checked = checkEligibility(el, pid: pid, allowWebArea: true)
        if case .ineligible(let diagnostic) = checked.eligibility {
            return diagnostic
        }
        guard let bundleID = checked.bundleID else {
            return .blockedApp(name: checked.app?.localizedName ?? "unknown app", sensitive: false)
        }
        let app = checked.app
        let appName = app?.localizedName ?? bundleID
        let web = webContext ?? webInfoAndTitle(of: el, knownRole: checked.role).context
        let domain = web.domain
        if !allowing(bundleID, domain, web.isWebOrUnknown) {
            if Settings.isSensitive(bundleID), Settings.appRules[bundleID] != true {
                return .blockedApp(name: appName, sensitive: true)
            }
            if web.isWebOrUnknown, domain == nil, Settings.hasDomainCompletionExclusion {
                return .unknownWebContext
            }
            if let domain, Settings.domainRule(for: domain)?.on == false {
                return .blockedSite(domain: Settings.domainRule(for: domain)?.domain ?? domain)
            }
            return .blockedApp(name: appName, sensitive: false)
        }

        switch checkedCaret(el, completeInside: completeInside) {
        case .inactive(let reason): return reason
        case .ready: return .ready(appName: appName, domain: domain)
        }
    }

    enum WindowEvent {
        case windowMoved(AXUIElement?)
        case windowResized(AXUIElement?)
        case windowMiniaturized(AXUIElement?)
        case focusedWindowChanged
        case focusedElementChanged(AXUIElement?)
    }

    struct ObserverBackend {
        let create: (pid_t, @escaping (UInt64, String, AXUIElement) -> Void, UInt64) -> AnyObject?
        let addNotification: (AnyObject, String) -> AXError
        let addSource: (AnyObject) -> Void
        let removeSource: (AnyObject) -> Void
        let removeNotification: (AnyObject, String) -> Void

        private final class LiveHandle {
            let observer: AXObserver
            let appElement: AXUIElement
            let source: CFRunLoopSource
            let token: UInt64
            let deliver: (UInt64, String, AXUIElement) -> Void

            init(observer: AXObserver, appElement: AXUIElement, source: CFRunLoopSource,
                 token: UInt64, deliver: @escaping (UInt64, String, AXUIElement) -> Void) {
                self.observer = observer
                self.appElement = appElement
                self.source = source
                self.token = token
                self.deliver = deliver
            }
        }

        static let live = ObserverBackend(
            create: { pid, deliver, token in
                var obs: AXObserver?
                let callback: AXObserverCallback = { obs, element, notification, refcon in
                    guard let refcon else { return }
                    let handle = Unmanaged<LiveHandle>.fromOpaque(refcon).takeUnretainedValue()
                    guard CFEqual(obs, handle.observer) else { return }
                    handle.deliver(handle.token, notification as String, element)
                }
                guard AXObserverCreate(pid, callback, &obs) == .success, let obs else { return nil }
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, AX.axTimeoutSeconds)
                let src = AXObserverGetRunLoopSource(obs)
                return LiveHandle(observer: obs, appElement: app, source: src, token: token, deliver: deliver)
            },
            addNotification: { raw, name in
                guard let handle = raw as? LiveHandle else { return .failure }
                let refcon = Unmanaged.passUnretained(handle).toOpaque()
                return AXObserverAddNotification(handle.observer, handle.appElement, name as CFString, refcon)
            },
            addSource: { raw in
                guard let handle = raw as? LiveHandle else { return }
                CFRunLoopAddSource(CFRunLoopGetMain(), handle.source, .commonModes)
            },
            removeSource: { raw in
                guard let handle = raw as? LiveHandle else { return }
                CFRunLoopRemoveSource(CFRunLoopGetMain(), handle.source, .commonModes)
            },
            removeNotification: { raw, name in
                guard let handle = raw as? LiveHandle else { return }
                _ = AXObserverRemoveNotification(handle.observer, handle.appElement, name as CFString)
            }
        )
    }

    /// Watches window movement, resize, minimization, and focus shifts in the active app so overlays never float detached.
    final class WindowObserver {
        static let notifications: [String] = [
            kAXMovedNotification,
            kAXResizedNotification,
            kAXWindowMiniaturizedNotification,
            kAXFocusedWindowChangedNotification,
            kAXFocusedUIElementChangedNotification,
        ]
        private let backend: ObserverBackend
        private var activeHandle: AnyObject?
        private var registeredNotifications: [String] = []
        private var token: UInt64 = 0
        private(set) var observedPID: pid_t = 0
        private let onEvent: (WindowEvent) -> Void

        init(backend: ObserverBackend = .live, onEvent: @escaping (WindowEvent) -> Void) {
            self.backend = backend
            self.onEvent = onEvent
        }

        deinit {
            guard activeHandle != nil else { return }
            if Thread.isMainThread {
                stop()
            } else {
                let handle = activeHandle
                let registered = registeredNotifications
                let backend = backend
                DispatchQueue.main.async {
                    if let handle {
                        backend.removeSource(handle)
                        for name in registered {
                            backend.removeNotification(handle, name)
                        }
                    }
                }
            }
        }

        func observe(pid: pid_t) {
            dispatchPrecondition(condition: .onQueue(.main))
            guard pid != observedPID else { return }
            stop()
            guard pid > 0, pid != getpid() else { return }
            token &+= 1
            let currentToken = token
            guard let handle = backend.create(pid, { [weak self] callbackToken, notification, element in
                self?.dispatch(token: callbackToken, notification: notification, element: element)
            }, currentToken) else { return }
            var registered: [String] = []
            for name in Self.notifications {
                let err = backend.addNotification(handle, name)
                if err == .success || err == .notificationAlreadyRegistered {
                    registered.append(name)
                }
            }
            guard !registered.isEmpty else { return }
            activeHandle = handle
            registeredNotifications = registered
            observedPID = pid
            backend.addSource(handle)
        }

        func stopIfObserving(pid: pid_t) {
            dispatchPrecondition(condition: .onQueue(.main))
            if observedPID == pid { stop() }
        }

        func stop() {
            dispatchPrecondition(condition: .onQueue(.main))
            token &+= 1
            if let handle = activeHandle {
                backend.removeSource(handle)
                for name in registeredNotifications {
                    backend.removeNotification(handle, name)
                }
            }
            activeHandle = nil
            registeredNotifications = []
            observedPID = 0
        }

        private func dispatch(token callbackToken: UInt64, notification: String, element: AXUIElement) {
            dispatchPrecondition(condition: .onQueue(.main))
            guard activeHandle != nil, callbackToken == token else { return }
            switch notification {
            case kAXMovedNotification: onEvent(.windowMoved(element))
            case kAXResizedNotification: onEvent(.windowResized(element))
            case kAXWindowMiniaturizedNotification: onEvent(.windowMiniaturized(element))
            case kAXFocusedWindowChangedNotification: onEvent(.focusedWindowChanged)
            case kAXFocusedUIElementChangedNotification: onEvent(.focusedElementChanged(element))
            default: break
            }
        }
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
