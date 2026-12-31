import AppKit

/// "A new version is available": release notes, then Install and Relaunch with progress.
final class UpdateWindow: NSObject, NSWindowDelegate {
    static let shared = UpdateWindow()

    private var window: NSWindow?
    private var release: Updates.Release?
    private var updater: Updater?
    private var isDownloading = false
    private let heading = NSTextField(labelWithString: "")
    private let subheading = NSTextField(wrappingLabelWithString: "")
    private let notes = NSTextView()
    private let bar = NSProgressIndicator()
    private let progressRow = NSStackView()
    private let progressLabel = NSTextField(labelWithString: "")
    private let statusSlot = NSView()
    private let status = InlineNotice()
    private let install = ltButton("Install and Relaunch", primary: true)
    private let later = ltButton("Later")
    private let github = ltButton("View on GitHub")

    func prepare(_ release: Updates.Release) -> NSWindow? {
        if window == nil { build() }
        if updater == nil { self.release = release; fill() }
        return window
    }

    func show(_ release: Updates.Release) {
        guard let window = prepare(release) else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 590),
                         styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = "Software Update"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        w.delegate = self
        LT.styleWindow(w)

        let icon = ltAppIconView(size: 56)
        heading.font = LT.Text.title
        heading.textColor = LT.Palette.ink
        heading.lineBreakMode = .byTruncatingTail
        subheading.font = LT.Text.callout
        subheading.textColor = LT.Palette.inkMuted
        subheading.maximumNumberOfLines = 0
        subheading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let titles = NSStackView(views: [heading, subheading])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = LT.Space.xs
        let header = NSStackView(views: [icon, titles])
        header.orientation = .horizontal
        header.alignment = .top
        header.spacing = LT.Space.lg
        header.setAccessibilityLabel("Software update")

        notes.isEditable = false
        notes.isSelectable = true
        notes.drawsBackground = false
        notes.textContainerInset = NSSize(width: 14, height: 14)
        notes.textContainer?.lineFragmentPadding = 0
        notes.isVerticallyResizable = true
        notes.autoresizingMask = [.width]
        notes.textContainer?.widthTracksTextView = true
        notes.setAccessibilityLabel("Release notes")
        let sv = NSScrollView()
        sv.documentView = notes
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.drawsBackground = false
        sv.borderType = .noBorder
        sv.translatesAutoresizingMaskIntoConstraints = false
        let notesCard = CardView()
        notesCard.setContentHuggingPriority(.defaultLow, for: .vertical)
        notesCard.addSubview(sv)
        NSLayoutConstraint.activate([
            sv.topAnchor.constraint(equalTo: notesCard.topAnchor),
            sv.bottomAnchor.constraint(equalTo: notesCard.bottomAnchor),
            sv.leadingAnchor.constraint(equalTo: notesCard.leadingAnchor),
            sv.trailingAnchor.constraint(equalTo: notesCard.trailingAnchor),
            notesCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 210),
        ])

        bar.style = .bar
        bar.minValue = 0
        bar.maxValue = 1
        bar.isIndeterminate = true
        bar.controlSize = .small
        bar.isHidden = true
        progressLabel.font = LT.Text.numeric(12, weight: .medium)
        progressLabel.textColor = LT.Palette.inkMuted
        progressLabel.alignment = .right
        progressLabel.widthAnchor.constraint(equalToConstant: 44).isActive = true
        progressLabel.setAccessibilityLabel("Update progress")
        progressRow.orientation = .horizontal
        progressRow.alignment = .centerY
        progressRow.spacing = LT.Space.md
        progressRow.addArrangedSubview(bar)
        progressRow.addArrangedSubview(progressLabel)
        bar.setContentHuggingPriority(.defaultLow, for: .horizontal)
        progressRow.heightAnchor.constraint(equalToConstant: 20).isActive = true

        statusSlot.translatesAutoresizingMaskIntoConstraints = false
        statusSlot.setContentHuggingPriority(.required, for: .vertical)
        statusSlot.heightAnchor.constraint(greaterThanOrEqualToConstant: 38).isActive = true
        status.translatesAutoresizingMaskIntoConstraints = false
        status.isHidden = true
        statusSlot.addSubview(status)
        NSLayoutConstraint.activate([
            status.topAnchor.constraint(equalTo: statusSlot.topAnchor),
            status.bottomAnchor.constraint(equalTo: statusSlot.bottomAnchor),
            status.leadingAnchor.constraint(equalTo: statusSlot.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: statusSlot.trailingAnchor),
        ])

        install.target = self; install.action = #selector(installNow)
        later.target = self; later.action = #selector(close)
        later.keyEquivalent = "\u{1b}"
        github.target = self; github.action = #selector(openGitHub)
        install.setAccessibilityLabel("Install and Relaunch")
        later.setAccessibilityLabel("Later")
        github.setAccessibilityLabel("View this release on GitHub")
        let buttons = NSStackView(views: [github, NSView(), later, install])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = LT.Space.md

        let views: [NSView] = [header, notesCard, progressRow, statusSlot, buttons]
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = LT.Space.lg
        stack.setCustomSpacing(LT.Space.xxl, after: header)
        stack.setCustomSpacing(LT.Space.md, after: notesCard)
        stack.setCustomSpacing(LT.Space.md, after: statusSlot)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for v in views { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 36),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -28),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),
        ])
        w.contentView = content
        window = w
    }

    private func setNotice(_ text: String, kind: StatusKind) {
        status.set(text, kind: kind)
        status.isHidden = text.isEmpty
    }

    private func fill() {
        guard let r = release else { return }
        heading.stringValue = "LocalType \(r.version) is available"
        let permissions = Updater.runningAppHasSigningCertificate
            ? "LocalType checks that the update uses your existing signing identity."
            : "macOS may ask you to grant Accessibility or Screen Recording again after updating this ad hoc build."
        subheading.stringValue = "You have \(Updates.current). Your settings and models carry over. \(permissions)"
        // Release notes as rendered Markdown (bold, code, links), keeping their line structure; headings become
        // bold lines and list dashes become bullets.
        let text = r.notes.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n").map { line -> String in
            var l = line
            if let m = l.range(of: #"^#{1,6}\s+"#, options: .regularExpression) { l.removeSubrange(m); return "**\(l)**" }
            if let m = l.range(of: #"^\s*[-*]\s+"#, options: .regularExpression) { l.replaceSubrange(m, with: "•  ") }
            return l
        }.joined(separator: "\n")
        let md = (try? NSAttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? NSAttributedString(string: text)
        let styled = NSMutableAttributedString(attributedString: md)
        let all = NSRange(location: 0, length: styled.length)
        if styled.length == 0 || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let empty = NSMutableParagraphStyle()
            empty.lineSpacing = 3
            notes.textStorage?.setAttributedString(NSAttributedString(string: "No release notes were provided for this release.", attributes: [
                .font: LT.Text.callout, .foregroundColor: LT.Palette.inkMuted, .paragraphStyle: empty,
            ]))
        } else {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 4
            paragraph.paragraphSpacing = 6
            styled.addAttribute(.paragraphStyle, value: paragraph, range: all)
            styled.addAttribute(.foregroundColor, value: LT.Palette.ink, range: all)
            styled.enumerateAttribute(.font, in: all) { value, range, _ in
                let bold = (value as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) == true
                styled.addAttribute(.font, value: NSFont.systemFont(ofSize: 12, weight: bold ? .semibold : .regular), range: range)
            }
            styled.enumerateAttribute(.link, in: all) { value, range, _ in
                if value != nil { styled.addAttribute(.foregroundColor, value: LT.Palette.accentText, range: range) }
            }
            notes.textStorage?.setAttributedString(styled)
        }
        notes.scrollToBeginningOfDocument(nil)
        bar.stopAnimation(nil)
        bar.isHidden = true
        bar.isIndeterminate = true
        progressLabel.stringValue = ""
        if let problem = r.installProblem {
            setNotice(problem, kind: .warning)
        } else {
            setNotice("", kind: .neutral)
        }
        install.isEnabled = r.installProblem == nil
        later.title = "Later"
        later.isEnabled = true
        github.isEnabled = true
    }

    /// Exposed for tests verifying progress bar scaling and button state transitions.
    var progressBarMaxValue: Double { bar.maxValue }
    var progressBarValue: Double { bar.doubleValue }
    var isInstallActive: Bool { updater != nil }

    func applyStep(_ step: Updater.Step) {
        switch step {
        case .downloading(let f):
            isDownloading = true
            later.title = "Cancel"
            later.isEnabled = true
            bar.isHidden = false
            if let f {
                bar.stopAnimation(nil)
                bar.isIndeterminate = false
                bar.doubleValue = f
                progressLabel.stringValue = "\(Int((f * 100).rounded()))%"
                setNotice("Downloading update…", kind: .working)
            } else {
                bar.isIndeterminate = true
                bar.startAnimation(nil)
                progressLabel.stringValue = ""
                setNotice("Downloading update…", kind: .working)
            }
        case .verifying:
            isDownloading = false
            later.title = "Later"
            later.isEnabled = false
            bar.isIndeterminate = true
            bar.startAnimation(nil)
            progressLabel.stringValue = ""
            setNotice("Verifying the download…", kind: .working)
        case .installing:
            isDownloading = false
            later.title = "Later"
            later.isEnabled = false
            setNotice("Installing update…", kind: .working)
            progressLabel.stringValue = ""
        case .relaunching:
            isDownloading = false
            later.title = "Later"
            later.isEnabled = false
            setNotice("Relaunching LocalType…", kind: .working)
            progressLabel.stringValue = ""
        case .failed(let why):
            isDownloading = false
            updater = nil
            bar.stopAnimation(nil)
            bar.isHidden = true
            progressLabel.stringValue = ""
            setNotice("Update failed: \(why)", kind: .error)
            install.isEnabled = release?.installProblem == nil
            later.title = "Later"
            later.isEnabled = true
        }
    }

    @objc private func installNow() {
        guard updater == nil, let r = release else { return }
        install.isEnabled = false
        isDownloading = true
        later.title = "Cancel"
        later.isEnabled = true
        bar.isHidden = false
        bar.isIndeterminate = true
        bar.startAnimation(nil)
        progressLabel.stringValue = ""
        let u = Updater()
        updater = u
        u.install(r) { [weak self] step in
            self?.applyStep(step)
        }
    }

    @objc private func openGitHub() { if let r = release { NSWorkspace.shared.open(r.url) } }
    @objc private func close() {
        if isDownloading, let u = updater {
            u.cancel()
            updater = nil
            isDownloading = false
            bar.stopAnimation(nil)
            bar.isHidden = true
            progressLabel.stringValue = ""
            setNotice("Update download cancelled.", kind: .neutral)
            install.isEnabled = release?.installProblem == nil
            later.title = "Later"
            later.isEnabled = true
            return
        }
        window?.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isDownloading {
            close()
            return true
        }
        return updater == nil   // not mid-install
    }
}
