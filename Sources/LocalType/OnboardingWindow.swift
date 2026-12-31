import AppKit

/// First-launch setup: one scrollable checklist (permissions, model) and the optional extras.
/// Also reachable later from the menu-bar menu ("Setup…").
final class OnboardingWindow: NSObject, NSWindowDelegate, NSTextViewDelegate {
    static let shared = OnboardingWindow()

    private var window: NSWindow?
    private var timer: Timer?
    private struct StatusSnapshot: Equatable {
        let trusted: Bool
        let activeModel: String
        let hasModel: Bool
        let useScreen: Bool
        let screenPermitted: Bool
        let emojiCompletion: Bool
    }
    private var lastSnapshot: StatusSnapshot?
    private let requiredSummary = StatusLabel()
    private let axStatus = StatusLabel()
    private let axButton = ltButton("Grant Access…")
    private let modelStatus = StatusLabel()
    private let modelButton = ltButton("Choose a Model…")
    private let screenSwitch = NSSwitch()
    private let screenStatus = StatusLabel()
    private let emojiSwitch = NSSwitch()
    private let style = NSTextView()
    private let practice = NSTextView()

    func prepare() -> NSWindow? {
        if window == nil { build() }
        syncInstructionsIfIdle()
        refresh()
        return window
    }

    var instructionsText: String { style.string }

    private func syncInstructionsIfIdle() {
        guard window?.firstResponder !== style else { return }
        if style.string != Settings.instructions {
            style.string = Settings.instructions
        }
    }

    private func startPolling() {
        timer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        t.tolerance = 0.25
        timer = t
    }

    func show() {
        guard let window = prepare() else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.center()
        window.makeKeyAndOrderFront(nil)
        startPolling()
    }

    // MARK: Layout

    static func makePracticeScroll(for practice: NSTextView) -> NSScrollView {
        // "Try it": the one own text box LocalType suggests in (read directly, never recorded).
        practice.identifier = AX.practiceID
        practice.isRichText = false
        practice.font = .systemFont(ofSize: 14)
        practice.textColor = LT.Palette.ink
        practice.insertionPointColor = LT.Palette.accent
        practice.textContainerInset = NSSize(width: 2, height: 6)
        practice.drawsBackground = false
        practice.isVerticallyResizable = true
        practice.autoresizingMask = [.width]
        practice.textContainer?.widthTracksTextView = true
        practice.isAutomaticSpellingCorrectionEnabled = false
        practice.isAutomaticTextCompletionEnabled = false
        practice.setAccessibilityLabel("Practice field")
        practice.setAccessibilityHelp("Type a sentence here and pause to see a suggestion. This practice text is never recorded.")
        let practiceScroll = NSScrollView(frame: practice.frame)
        practiceScroll.documentView = practice
        practiceScroll.drawsBackground = false
        practiceScroll.borderType = .noBorder
        return practiceScroll
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 760),
                         styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = "Welcome to LocalType"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 560, height: 560)
        w.delegate = self
        LT.styleWindow(w)

        // Header: app icon, title, one-line intro and a live required-steps summary.
        let icon = ltAppIconView(size: 56)
        let title = ltLabel("Welcome to LocalType", font: LT.Text.display)
        let intro = ltLabel(
            "LocalType suggests how to finish your sentences in any app, with a model that runs entirely on this Mac. Two steps are required; the rest can wait or be changed later in Settings.",
            font: LT.Text.body, color: LT.Palette.inkMuted, wraps: true)
        intro.widthAnchor.constraint(lessThanOrEqualToConstant: 470).isActive = true
        let titles = NSStackView(views: [title, intro])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = LT.Space.sm
        let headerTop = NSStackView(views: [icon, titles])
        headerTop.orientation = .horizontal
        headerTop.alignment = .top
        headerTop.spacing = LT.Space.xl
        requiredSummary.set("", kind: .neutral)
        let header = NSStackView(views: [headerTop, requiredSummary])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = LT.Space.lg

        axButton.target = self; axButton.action = #selector(grantAX)
        modelButton.target = self; modelButton.action = #selector(chooseModel)
        screenSwitch.target = self; screenSwitch.action = #selector(screenToggled)
        emojiSwitch.target = self; emojiSwitch.action = #selector(emojiToggled)
        for sw in [screenSwitch, emojiSwitch] { sw.controlSize = .small }
        axButton.setAccessibilityLabel("Grant Accessibility access")
        axButton.setAccessibilityHelp("Opens System Settings to allow LocalType to read text and type suggestions.")
        modelButton.setAccessibilityLabel("Choose a language model")
        modelButton.setAccessibilityHelp("Opens the Models window to download or select a model.")
        screenSwitch.setAccessibilityLabel("Use screen context")
        screenSwitch.setAccessibilityHelp("Reads the window you are typing in on this Mac so replies fit the conversation.")
        emojiSwitch.setAccessibilityLabel("Emoji completion")
        emojiSwitch.setAccessibilityHelp("Type a colon and an emoji name, or a text emoticon, to get an emoji suggestion.")

        style.isRichText = false
        style.font = LT.Text.body
        style.textColor = LT.Palette.ink
        style.insertionPointColor = LT.Palette.accent
        style.string = Settings.instructions
        style.delegate = self
        style.isVerticallyResizable = true
        style.autoresizingMask = [.width]
        style.textContainer?.widthTracksTextView = true
        style.textContainerInset = NSSize(width: 2, height: 6)
        style.drawsBackground = false
        style.isAutomaticSpellingCorrectionEnabled = false
        style.setAccessibilityLabel("How you write")
        let styleScroll = NSScrollView()
        styleScroll.documentView = style
        styleScroll.hasVerticalScroller = true
        styleScroll.autohidesScrollers = true
        styleScroll.drawsBackground = false
        styleScroll.borderType = .noBorder
        styleScroll.heightAnchor.constraint(equalToConstant: 68).isActive = true
        let placeholderNote = ltLabel(
            "For example: “I'm Laura, a nurse. I write in English and Spanish, friendly but short.”",
            font: LT.Text.callout, color: LT.Palette.inkMuted, wraps: true)
        let styleBox = NSStackView(views: [styleScroll, placeholderNote])
        styleBox.orientation = .vertical
        styleBox.alignment = .leading
        styleBox.spacing = LT.Space.sm
        styleBox.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 12, right: 16)
        styleScroll.widthAnchor.constraint(equalTo: styleBox.widthAnchor, constant: -32).isActive = true

        let practiceScroll = Self.makePracticeScroll(for: practice)
        practiceScroll.heightAnchor.constraint(equalToConstant: 50).isActive = true
        let tips = ltLabel(
            "Type something, e.g. “Thanks for the update, I'll”, and pause: the suggestion appears in grey. Each ⇥ takes a word, ⌥⇥ all of it, Esc dismisses. :fire gives 🔥. Needs Accessibility access.",
            font: LT.Text.callout, color: LT.Palette.inkMuted, wraps: true)
        let practiceBox = NSStackView(views: [practiceScroll, tips])
        practiceBox.orientation = .vertical
        practiceBox.alignment = .leading
        practiceBox.spacing = LT.Space.sm
        practiceBox.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 12, right: 16)
        practiceScroll.widthAnchor.constraint(equalTo: practiceBox.widthAnchor, constant: -32).isActive = true

        let done = ltButton("Done", primary: true)
        done.target = self
        done.action = #selector(finish)
        done.controlSize = .large
        done.widthAnchor.constraint(greaterThanOrEqualToConstant: 104).isActive = true
        let footerNote = ltLabel("You can change these later in Settings.", font: LT.Text.callout, color: LT.Palette.inkMuted)
        let footer = NSStackView(views: [footerNote, NSView(), done])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = LT.Space.md

        let contentViews: [NSView] = [
            header,
            section("Required", rows: [
                step(symbol: "accessibility", title: "Accessibility access",
                     desc: "Lets LocalType see the text before your cursor and type the suggestions you accept.",
                     status: axStatus, control: axButton),
                step(symbol: "cpu", title: "A language model", desc: OnboardingWindow.modelHint,
                     status: modelStatus, control: modelButton),
            ], dividerInset: 56),
            section("Optional", rows: [
                step(symbol: "text.viewfinder", title: "Screen context",
                     desc: "Reads the window you're typing in with on-device text recognition so replies fit the conversation. Needs Screen Recording.",
                     status: screenStatus, control: screenSwitch),
                step(symbol: "face.smiling", title: "Emoji completion",
                     desc: "Type :fire or :thumbs_up to get 🔥 or 👍.", status: nil, control: emojiSwitch),
            ], dividerInset: 56),
            section("How you write", content: styleBox, padding: 0),
            section("Try it", content: practiceBox, padding: 0),
            footer,
        ]

        let stack = NSStackView(views: contentViews)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = LT.Space.xxl
        stack.setCustomSpacing(LT.Space.xxxl, after: header)
        for v in contentViews { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }

        let doc = OnboardingDocumentView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 28),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -32),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -28),
        ])

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = doc
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        w.contentView = content
        window = w
    }

    /// A titled card holding rows separated by inset dividers.
    private func section(_ title: String, rows: [NSView], dividerInset: CGFloat) -> NSView {
        let card = CardView()
        let inner = NSStackView()
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 0
        for (i, row) in rows.enumerated() {
            if i > 0 {
                let wrap = NSStackView(views: [Divider()])
                wrap.orientation = .horizontal
                wrap.edgeInsets = NSEdgeInsets(top: 0, left: dividerInset, bottom: 0, right: 0)
                inner.addArrangedSubview(wrap)
                wrap.widthAnchor.constraint(equalTo: inner.widthAnchor).isActive = true
                (wrap.arrangedSubviews.first)?.widthAnchor.constraint(equalTo: wrap.widthAnchor, constant: -dividerInset).isActive = true
            }
            inner.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: inner.widthAnchor).isActive = true
        }
        inner.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.topAnchor.constraint(equalTo: card.topAnchor, constant: 2),
            inner.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -2),
            inner.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: card.trailingAnchor),
        ])
        let heading = ltLabel(title, font: LT.Text.heading)
        let headWrap = NSStackView(views: [heading])
        headWrap.orientation = .horizontal
        headWrap.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0)
        let s = NSStackView(views: [headWrap, card])
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = LT.Space.md
        card.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true
        return s
    }

    /// Card with free-form content, such as a text field and its helper note.
    private func section(_ title: String, content: NSView, padding: CGFloat) -> NSView {
        let card = CardView()
        content.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(content)
        let inset = padding == 0 ? 2 : padding
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: card.topAnchor, constant: inset),
            content.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -inset),
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: card.trailingAnchor),
        ])
        let heading = ltLabel(title, font: LT.Text.heading)
        let headWrap = NSStackView(views: [heading])
        headWrap.orientation = .horizontal
        headWrap.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0)
        let s = NSStackView(views: [headWrap, card])
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = LT.Space.md
        card.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true
        return s
    }

    private static let modelHint = "Download Gemma 4 E2B once to generate suggestions on the Apple Neural Engine."

    private func step(symbol: String, title: String, desc: String, status: StatusLabel?, control: NSView) -> NSView {
        let badge = BadgeView(symbol: symbol, tone: .accent, size: 28)
        let t = ltLabel(title, font: LT.Text.subhead)
        let d = ltLabel(desc, font: LT.Text.callout, color: LT.Palette.inkMuted, wraps: true)
        var texts: [NSView] = [t, d]
        if let status { texts.append(status) }
        let col = NSStackView(views: texts)
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = LT.Space.xs
        col.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [badge, col, spacer, control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = LT.Space.lg
        row.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        row.setAccessibilityLabel(title)
        return row
    }

    // MARK: State

    private func refresh() {
        syncInstructionsIfIdle()
        let trusted = AX.trusted(prompt: false)
        let active = ModelStore.shared.activeName
        let have = ModelStore.installedURL(for: active) != nil
        let useScreen = Settings.useScreen
        let permitted = ScreenContext.permitted
        let emojiOn = Settings.emojiCompletion
        let snapshot = StatusSnapshot(trusted: trusted, activeModel: active, hasModel: have,
                                      useScreen: useScreen, screenPermitted: permitted, emojiCompletion: emojiOn)
        guard snapshot != lastSnapshot else { return }
        lastSnapshot = snapshot

        axStatus.set(trusted ? "Granted." : "Not granted yet.", kind: trusted ? .ok : .warning)
        axButton.isHidden = trusted

        modelStatus.set(have ? "Using \(active)." : "No model selected yet.", kind: have ? .ok : .warning)
        modelButton.title = have ? "Change…" : "Choose a Model…"

        let ready = (trusted ? 1 : 0) + (have ? 1 : 0)
        if ready == 2 {
            requiredSummary.set("2 of 2 required steps are ready.", kind: .ok)
        } else {
            requiredSummary.set("\(ready) of 2 required steps are ready.", kind: .warning)
        }

        screenSwitch.state = useScreen ? .on : .off
        if !useScreen {
            screenStatus.set("Off. No screen content is read.", kind: .neutral)
        } else if permitted {
            screenStatus.set("Screen Recording granted.", kind: .ok)
        } else {
            screenStatus.set("Allow LocalType under Screen & System Audio Recording, then reopen LocalType.", kind: .warning)
        }
        emojiSwitch.state = emojiOn ? .on : .off
    }

    @objc private func grantAX() {
        _ = AX.trusted(prompt: true)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func chooseModel() { ModelsWindow.shared.show() }

    @objc private func screenToggled() {
        Settings.useScreen = screenSwitch.state == .on
        ScreenContext.shared.prewarm()
        if Settings.useScreen, !ScreenContext.permitted { ScreenContext.requestPermission() }
        refresh()
    }

    @objc private func emojiToggled() { Settings.emojiCompletion = emojiSwitch.state == .on }

    func textDidChange(_ n: Notification) { Settings.instructions = style.string }

    @objc private func finish() {
        Settings.onboardingDone = true
        window?.close()
    }

    func windowWillMiniaturize(_ n: Notification) {
        timer?.invalidate(); timer = nil
    }

    func windowDidDeminiaturize(_ n: Notification) {
        refresh()
        startPolling()
    }

    func windowWillClose(_ n: Notification) {
        timer?.invalidate(); timer = nil
        Settings.onboardingDone = true
    }
}

private final class OnboardingDocumentView: NSView {
    override var isFlipped: Bool { true }
}
