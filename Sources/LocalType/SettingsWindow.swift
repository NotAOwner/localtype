import AppKit

private final class Trampoline: NSObject {
    let f: (Any?) -> Void
    init(_ f: @escaping (Any?) -> Void) { self.f = f }
    @objc func fire(_ sender: Any?) { f(sender) }
}

private final class FlippedView: NSView { override var isFlipped: Bool { true } }

final class SettingsWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextViewDelegate, NSSearchFieldDelegate {
    static let shared = SettingsWindow()
    private let stats: Stats
    private let hasSyncKey: () -> Bool
    private let rememberWindow: Bool

    init(rememberWindow: Bool = true, stats: Stats = .shared, hasSyncKey: @escaping () -> Bool = { Vault.hasSyncKey }) {
        self.rememberWindow = rememberWindow
        self.stats = stats
        self.hasSyncKey = hasSyncKey
        super.init()
    }

    deinit {
        for observer in liveObservers { NotificationCenter.default.removeObserver(observer) }
    }

    private struct Page { let name: String; let symbol: String; let blurb: String }
    private let pageInfo: [Page] = [
        Page(name: "Setup", symbol: "checkmark.seal", blurb: "Permissions and everything LocalType needs to work well."),
        Page(name: "General", symbol: "slider.horizontal.3", blurb: "When and how suggestions appear, and which model writes them."),
        Page(name: "Context", symbol: "text.viewfinder", blurb: "What LocalType may look at so suggestions fit what you're doing."),
        Page(name: "Personalization", symbol: "wand.and.stars", blurb: "Make suggestions sound like you."),
        Page(name: "Emoji", symbol: "face.smiling", blurb: "Emoji from :names and text emoticons."),
        Page(name: "Shortcuts", symbol: "command", blurb: "Keys to accept, dismiss and control suggestions."),
        Page(name: "Battery", symbol: "battery.50percent", blurb: "Save power when your Mac isn't plugged in."),
        Page(name: "App Settings", symbol: "square.grid.2x2", blurb: "Turn completions or screen context on or off, and set custom instructions per app or website."),
        Page(name: "Labs", symbol: "flask", blurb: "Experimental features: useful, but less polished than the rest."),
        Page(name: "Statistics", symbol: "chart.bar", blurb: "What LocalType has typed for you. Stored only on this Mac."),
        Page(name: "About", symbol: "info.circle", blurb: "Version, updates and credits."),
    ]
    private var pages: [String] { pageInfo.map(\.name) }

    private var window: NSWindow?
    private let sidebar = NSTableView()
    private let scroll = NSScrollView()
    private var retained: [AnyObject] = []
    private var textBindings: [ObjectIdentifier: (String) -> Void] = [:]
    private var liveObservers: [NSObjectProtocol] = []
    private let lengths: [(String, Int)] = [("Current word only", 0), ("Short (~1 – 2 words)", 6), ("Medium (~2 – 4 words)", 12),
                                            ("Long (a phrase)", 32), ("Extra long (a sentence)", 64)]
    private let delays: [(String, Int)] = [("Instant (75 ms)", 75), ("Fast (100 ms)", 100), ("Balanced (150 ms)", 150),
                                           ("Relaxed (250 ms)", 250), ("Patient (400 ms)", 400)]

    /// By name, case-insensitive ("statistics", "App Settings", "app-settings").
    func show(page: String) {
        let key = page.lowercased().replacingOccurrences(of: "-", with: " ")
        show(page: pages.firstIndex { $0.lowercased() == key } ?? 1)
    }

    /// Rebuilds the visible page (after a setting changes what it shows).
    private func reload() { select(currentPage) }

    // Sidebar search: which pages are listed, and the searchable text of each page (built on first search).
    private let searchField = NSSearchField()
    private var visible: [Int] = []
    private var currentPage = 1
    private var pageText: [String]?

    func show(page: Int = 0) {
        guard let window = prepare(page: page) else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func prepare(page: Int) -> NSWindow? {
        if window == nil { build() }
        let index = pageInfo.indices.contains(page) ? page : 1
        currentPage = index
        searchField.stringValue = ""
        visible = Array(pageInfo.indices)
        sidebar.reloadData()
        sidebar.selectRowIndexes([index], byExtendingSelection: false)
        select(index)
        return window
    }

    /// Every string a page shows (titles, descriptions, buttons, menu items), lowercased, for search.
    private func searchableText(_ i: Int) -> String {
        var out: [String] = [pageInfo[i].name, pageInfo[i].blurb]
        func collect(_ v: NSView) {
            if let p = v as? NSPopUpButton { out += p.itemTitles }
            else if let t = v as? NSTextField { out.append(t.stringValue) }
            else if let b = v as? NSButton { out.append(b.title) }
            v.subviews.forEach(collect)
        }
        build(page: i).forEach(collect)
        return out.joined(separator: " ").lowercased()
    }

    func searchIndex() -> [String] {
        let savedRetained = retained
        let savedTextBindings = textBindings
        defer {
            retained = savedRetained
            textBindings = savedTextBindings
        }
        return pageInfo.indices.map(searchableText)
    }

    func controlTextDidChange(_ n: Notification) {
        guard (n.object as? NSSearchField) === searchField else { return }
        let words = searchField.stringValue.lowercased().split(separator: " ").map(String.init)
        if words.isEmpty {
            visible = Array(pageInfo.indices)
        } else {
            if pageText == nil { pageText = searchIndex() }
            visible = pageInfo.indices.filter { i in words.allSatisfy { pageText![i].contains($0) } }
        }
        sidebar.reloadData()
        if let row = visible.firstIndex(of: currentPage) {
            sidebar.selectRowIndexes([row], byExtendingSelection: false)
        } else if let first = visible.first {
            currentPage = first
            sidebar.selectRowIndexes([0], byExtendingSelection: false)
            select(first)
        }
    }

    // MARK: Window

    /// Two-pane layout: a solid sidebar with search, and a scrollable page column with a fixed reading width.
    private func build() {
        let sidebarVC = NSViewController()
        let col = NSTableColumn(identifier: .init("s"))
        sidebar.addTableColumn(col)
        sidebar.headerView = nil
        sidebar.style = .sourceList
        sidebar.rowHeight = 34
        sidebar.intercellSpacing = NSSize(width: 0, height: 2)
        sidebar.backgroundColor = .clear
        sidebar.dataSource = self
        sidebar.delegate = self
        let sbScroll = NSScrollView()
        sbScroll.documentView = sidebar
        sbScroll.drawsBackground = false
        sbScroll.hasVerticalScroller = false
        sbScroll.autohidesScrollers = true
        searchField.placeholderString = "Search settings"
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.controlSize = .regular
        searchField.setAccessibilityLabel("Search settings")
        let sideView = SurfaceView(color: LT.Palette.sidebar)
        let version = ltLabel("LocalType \(Updates.current)", font: LT.Text.numeric(11), color: LT.Palette.inkSubtle)
        version.setAccessibilityLabel("LocalType version \(Updates.current)")
        for v in [searchField, sbScroll, version] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            sideView.addSubview(v)
        }
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: sideView.safeAreaLayoutGuide.topAnchor, constant: 10),
            searchField.leadingAnchor.constraint(equalTo: sideView.leadingAnchor, constant: 12),
            searchField.trailingAnchor.constraint(equalTo: sideView.trailingAnchor, constant: -12),
            sbScroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            sbScroll.leadingAnchor.constraint(equalTo: sideView.leadingAnchor),
            sbScroll.trailingAnchor.constraint(equalTo: sideView.trailingAnchor),
            sbScroll.bottomAnchor.constraint(equalTo: version.topAnchor, constant: -8),
            version.leadingAnchor.constraint(equalTo: sideView.leadingAnchor, constant: 16),
            version.bottomAnchor.constraint(equalTo: sideView.bottomAnchor, constant: -12),
        ])
        sbScroll.automaticallyAdjustsContentInsets = false
        sbScroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
        sidebarVC.view = sideView

        let contentVC = NSViewController()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = true
        contentVC.view = scroll

        let split = NSSplitViewController()
        let sbItem = NSSplitViewItem(viewController: sidebarVC)
        sbItem.canCollapse = false
        sbItem.minimumThickness = 224
        sbItem.maximumThickness = 224
        sbItem.titlebarSeparatorStyle = .none
        let contentItem = NSSplitViewItem(viewController: contentVC)
        contentItem.minimumThickness = 580
        contentItem.titlebarSeparatorStyle = .automatic   // a line only once content scrolls under the title bar
        split.addSplitViewItem(sbItem)
        split.addSplitViewItem(contentItem)
        split.splitView.dividerStyle = .thin

        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 660),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.contentViewController = split
        w.title = "LocalType Settings"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.toolbar = NSToolbar(identifier: "settings")
        w.toolbarStyle = .unifiedCompact
        w.titlebarSeparatorStyle = .automatic
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 820, height: 480)
        w.setContentSize(NSSize(width: 900, height: 660))
        w.delegate = self
        LT.styleWindow(w)
        w.center()
        if rememberWindow { w.setFrameAutosaveName("LocalTypeSettings") }
        window = w
        let nc = NotificationCenter.default
        liveObservers = [
            nc.addObserver(forName: .localModelChanged, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.window?.isVisible == true else { return }
                let page = self.pages[self.currentPage]
                guard page == "General" || page == "Setup" || page == "Battery",
                      !(self.window?.firstResponder is NSTextView) else { return }
                self.reload()
            },
            nc.addObserver(forName: .historyChanged, object: nil, queue: .main) { [weak self] _ in
                self?.reloadHistoryAffectedPage()
            },
            nc.addObserver(forName: .historySynced, object: nil, queue: .main) { [weak self] _ in
                self?.reloadHistoryAffectedPage()
            },
        ]
    }

    private func reloadHistoryAffectedPage() {
        guard window?.isVisible == true, !(window?.firstResponder is NSTextView) else { return }
        let page = pages[currentPage]
        guard page == "Personalization" || page == "App Settings" else { return }
        reload()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }
    func tableView(_ tv: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        guard visible.indices.contains(row) else { return nil }
        let p = pageInfo[visible[row]]
        let cell = NSTableCellView()
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        let img = NSImageView(image: NSImage(systemSymbolName: p.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) ?? NSImage())
        img.imageScaling = .scaleNone
        img.setAccessibilityElement(false)
        let label = ltLabel(p.name, font: LT.Text.body)
        label.lineBreakMode = .byTruncatingTail
        cell.imageView = img
        cell.textField = label     // NSTableCellView turns it white on the selected row
        for v in [img, label] { v.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(v) }
        NSLayoutConstraint.activate([
            img.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            img.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            img.widthAnchor.constraint(equalToConstant: 18), img.heightAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: img.trailingAnchor, constant: 8),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
    func tableViewSelectionDidChange(_ n: Notification) {
        let row = sidebar.selectedRow
        if row >= 0, row < visible.count, visible[row] != currentPage { select(visible[row]) }
    }

    /// Title and one-line description at the top of each page. No hero, no icon clutter.
    private func header(_ p: Page) -> NSView {
        let title = ltLabel(p.name, font: LT.Text.display)
        let blurb = ltLabel(p.blurb, font: LT.Text.body, color: LT.Palette.inkMuted, wraps: true)
        let texts = NSStackView(views: [title, blurb])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = LT.Space.xs
        let h = NSStackView(views: [texts])
        h.orientation = .horizontal
        h.alignment = .leading
        h.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 2, right: 0)
        return h
    }

    /// The page shown last, so Settings… reopens where you were.
    static var lastPage: String {
        get { Settings.preferences.string(forKey: "settingsLastPage") ?? "General" }
        set { Settings.preferences.set(newValue, forKey: "settingsLastPage") }
    }

    private func build(page i: Int) -> [NSView] {
        switch pages[i] {
        case "Setup": return setup()
        case "Labs": return labs()
        case "About": return about()
        case "Emoji": return emojiPage()
        case "General": return general()
        case "Context": return context()
        case "Personalization": return personalization()
        case "Shortcuts": return shortcuts()
        case "Battery": return battery()
        case "App Settings": return appSettings()
        default: return statistics()
        }
    }

    private func select(_ i: Int) {
        retained = []; textBindings = [:]
        if rememberWindow { SettingsWindow.lastPage = pageInfo[i].name }
        window?.title = pageInfo[i].name
        window?.subtitle = ""
        currentPage = i
        let sections = build(page: i)
        let all = [header(pageInfo[i])] + sections
        let stack = NSStackView(views: all)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = LT.Space.xxxl + 2
        stack.setCustomSpacing(LT.Space.xl + 2, after: all[0])
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 0, bottom: 36, right: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        let clip = scroll.contentView
        // A centered column: comfortable to read on a wide window, filling a narrow one.
        let fill = stack.widthAnchor.constraint(equalTo: doc.widthAnchor, constant: -56)
        fill.priority = .defaultHigh
        NSLayoutConstraint.activate([
            doc.topAnchor.constraint(equalTo: clip.topAnchor),
            doc.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            doc.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            stack.centerXAnchor.constraint(equalTo: doc.centerXAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 660),
            fill,
        ])
        for v in all { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: -scroll.contentInsets.top))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    // MARK: Row builders

    private func action(_ f: @escaping (Any?) -> Void) -> Trampoline { let t = Trampoline(f); retained.append(t); return t }

    private func row(_ title: String, _ desc: String?, _ control: NSView?, indent: Bool = false) -> NSView {
        let t = ltLabel(title, font: LT.Text.body, wraps: true)
        var labels: [NSView] = [t]
        if let desc {
            let d = ltLabel(desc, font: LT.Text.callout, color: LT.Palette.inkMuted, wraps: true)
            labels.append(d)
        }
        for l in labels { l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let left = NSStackView(views: labels)
        left.orientation = .vertical
        left.alignment = .leading
        left.spacing = LT.Space.xs
        left.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var views: [NSView] = [left]
        if let control {
            control.setContentHuggingPriority(.required, for: .horizontal)
            control.setContentCompressionResistancePriority(.required, for: .horizontal)
            // Long labels (model names) shouldn't squeeze the description into a sliver.
            if control is NSPopUpButton { control.widthAnchor.constraint(lessThanOrEqualToConstant: 280).isActive = true }
            views += [control]
        }
        let h = NSStackView(views: views)
        h.orientation = .horizontal
        h.alignment = .centerY
        h.spacing = LT.Space.xl
        h.distribution = .fill
        h.edgeInsets = NSEdgeInsets(top: 12, left: indent ? 32 : 16, bottom: 12, right: 16)
        h.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
        return h
    }

    private func card(_ rows: [NSView]) -> NSView {
        var views: [NSView] = []
        for (i, r) in rows.enumerated() {
            if i > 0 {
                let d = Divider()
                let wrap = NSStackView(views: [d])
                wrap.orientation = .horizontal
                wrap.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
                d.widthAnchor.constraint(equalTo: wrap.widthAnchor, constant: -32).isActive = true
                views.append(wrap)
            }
            views.append(r)
        }
        let s = NSStackView(views: views)
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 0
        for v in views { v.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true }
        let box = CardView()
        s.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(s)
        NSLayoutConstraint.activate([
            s.topAnchor.constraint(equalTo: box.topAnchor, constant: 2),
            s.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -2),
            s.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            s.trailingAnchor.constraint(equalTo: box.trailingAnchor),
        ])
        return box
    }

    private func section(_ title: String?, _ rows: [NSView]) -> NSView {
        var views: [NSView] = []
        if let title {
            let l = ltLabel(title, font: LT.Text.heading)
            let wrap = NSStackView(views: [l])
            wrap.orientation = .horizontal
            wrap.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0)
            views.append(wrap)
        }
        let c = card(rows)
        views.append(c)
        let s = NSStackView(views: views)
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = LT.Space.md
        c.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true
        return s
    }

    private func toggle(_ title: String, _ desc: String?, indent: Bool = false, get: @escaping () -> Bool,
                        set: @escaping (Bool) -> Void) -> NSView {
        let sw = NSSwitch()
        sw.controlSize = .small
        sw.state = get() ? .on : .off
        sw.setAccessibilityLabel(title)
        if let desc { sw.setAccessibilityHelp(desc) }
        sw.target = action { s in set((s as? NSSwitch)?.state == .on) }
        sw.action = #selector(Trampoline.fire(_:))
        return row(title, desc, sw, indent: indent)
    }

    /// Borderless pop-up with chevrons, as in System Settings.
    private func styledPopup() -> NSPopUpButton {
        let p = NSPopUpButton()
        p.isBordered = false
        (p.cell as? NSPopUpButtonCell)?.arrowPosition = .arrowAtBottom
        p.font = LT.Text.body
        p.controlSize = .regular
        p.focusRingType = .exterior
        (p.cell as? NSPopUpButtonCell)?.lineBreakMode = .byTruncatingMiddle
        return p
    }

    private func popup(_ title: String, _ desc: String?, items: [String], selected: Int, set: @escaping (Int) -> Void) -> NSView {
        let p = styledPopup()
        p.addItems(withTitles: items)
        p.selectItem(at: max(0, min(selected, items.count - 1)))
        p.setAccessibilityLabel(title)
        if let desc { p.setAccessibilityHelp(desc) }
        p.target = action { s in
            guard let idx = (s as? NSPopUpButton)?.indexOfSelectedItem, idx >= 0 else { return }
            set(idx)
        }
        p.action = #selector(Trampoline.fire(_:))
        return row(title, desc, p)
    }

    private func button(_ title: String, _ desc: String?, _ label: String, _ f: @escaping () -> Void) -> NSView {
        let b = ltButton(label)
        b.target = action { _ in f() }
        b.action = #selector(Trampoline.fire(_:))
        return row(title, desc, b)
    }

    private func recorder(_ title: String, _ desc: String, get: @escaping () -> Shortcut?, set: @escaping (Shortcut?) -> Void,
                          indent: Bool = false, requiresModifiers: Bool = false) -> NSView {
        let r = ShortcutRecorder()
        r.requiresModifiers = requiresModifiers
        r.value = get()
        r.onChange = set
        r.setAccessibilityLabel(title)
        r.setAccessibilityHelp(desc)
        retained.append(r)
        return row(title, desc, r, indent: indent)
    }

    private func textArea(height: CGFloat, text: String, onChange: @escaping (String) -> Void) -> NSView {
        let tv = NSTextView()
        tv.isRichText = false
        tv.font = LT.Text.mono(12)
        tv.textColor = LT.Palette.ink
        tv.insertionPointColor = LT.Palette.accent
        tv.drawsBackground = false
        tv.string = text
        tv.delegate = self
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainerInset = NSSize(width: 16, height: 12)
        tv.setAccessibilityLabel("Custom AI instructions")
        textBindings[ObjectIdentifier(tv)] = onChange
        let sv = NSScrollView()
        sv.documentView = tv
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.drawsBackground = false
        sv.borderType = .noBorder
        sv.heightAnchor.constraint(equalToConstant: height).isActive = true
        let h = NSStackView(views: [sv])
        h.orientation = .horizontal
        h.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        sv.widthAnchor.constraint(equalTo: h.widthAnchor).isActive = true
        return h
    }

    func textDidChange(_ n: Notification) {
        guard let tv = n.object as? NSTextView, let f = textBindings[ObjectIdentifier(tv)] else { return }
        f(tv.string)
    }

    // MARK: Pages

    /// Icon + colored text status, optionally followed by a recovery button.
    private func status(_ ok: Bool, _ okText: String, _ badText: String, button: (String, () -> Void)? = nil) -> NSView {
        let l = StatusLabel(text: ok ? okText : badText, kind: ok ? .ok : .warning)
        var views: [NSView] = [l]
        if !ok, let (title, f) = button {
            let b = ltButton(title)
            b.controlSize = .small
            b.setAccessibilityLabel(title)
            b.target = action { _ in f() }
            b.action = #selector(Trampoline.fire(_:))
            views.append(b)
        }
        let st = NSStackView(views: views)
        st.orientation = .horizontal
        st.alignment = .centerY
        st.spacing = LT.Space.md
        return st
    }

    static var inlinePredictionOn: Bool {
        UserDefaults.standard.object(forKey: "NSAutomaticInlinePredictionEnabled") as? Bool ?? true
    }

    private func emojiPage() -> [NSView] {
        let tones = ["Neutral 👋", "Light 👋🏻", "Medium-light 👋🏼", "Medium 👋🏽", "Medium-dark 👋🏾", "Dark 👋🏿"]
        return [
            section(nil, [
                toggle("Emoji suggestions",
                       "Type “ :” for the emoji you use most, or keep typing a name to search (:fire, :thumbs_up, or :sweat_smile: with a closing colon). Tab inserts the emoji; ↓ and ↑ show the other matches. Search can miss; the macOS emoji picker (⌃⌘Space) is always there as a fallback.",
                       get: { Settings.emojiCompletion }, set: { Settings.emojiCompletion = $0 }),
                toggle("Turn emoticons into emoji",
                       "Typing a text emoticon such as :-)  ;-)  :(  or <3 offers the matching emoji. When off, only the colon search is left.",
                       indent: true, get: { Settings.emojiEmoticons }, set: { Settings.emojiEmoticons = $0 }),
            ]),
            section("Customization", [
                popup("Preferred skin tone", "Used for emoji that come in different skin tones.",
                      items: tones, selected: Settings.emojiSkinTone, set: { Settings.emojiSkinTone = $0 }),
                toggle("Also suggest the neutral variant", "Offers the default yellow version next to your preferred skin tone.",
                       indent: true, get: { Settings.emojiIncludeNeutral }, set: { Settings.emojiIncludeNeutral = $0 }),
                popup("Preferred gender", "For people emoji that have separate woman and man versions (police officer, firefighter, scientist…).",
                      items: ["Gender-neutral 🧑", "Woman 👩", "Man 👨"], selected: Settings.emojiGender,
                      set: { Settings.emojiGender = $0 }),
            ]),
        ]
    }

    /// A sample sentence drawn in the chosen suggestion style.
    private func previewRow() -> NSView {
        let p = SuggestionPreview()
        p.bubble = Settings.suggestionStyle == 1
        let label = ltLabel("Preview", font: LT.Text.label, color: LT.Palette.inkMuted)
        let s = NSStackView(views: [label, p])
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = LT.Space.sm
        s.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 14, right: 16)
        p.widthAnchor.constraint(equalTo: s.widthAnchor, constant: -32).isActive = true
        return s
    }

    private func about() -> [NSView] {
        let icon = ltAppIconView(size: 60)
        let name = ltLabel("LocalType \(Updates.current)", font: LT.Text.title)
        let sub = ltLabel("Build \(Updates.build). On-device autocomplete for any Mac app. An independent project, not affiliated with Cotypist.",
                          font: LT.Text.callout, color: LT.Palette.inkMuted, wraps: true)
        let texts = NSStackView(views: [name, sub])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = LT.Space.xs
        texts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [icon, texts])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = LT.Space.xl
        header.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)

        let status = ltLabel(Settings.lastUpdateCheck == .distantPast ? "Not checked yet."
            : "Last checked \(DateFormatter.localizedString(from: Settings.lastUpdateCheck, dateStyle: .medium, timeStyle: .short)).",
            font: LT.Text.callout, color: LT.Palette.inkMuted, wraps: true)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let checkNow = ltButton("Check now")
        checkNow.target = action { [weak checkNow, weak status] _ in
            checkNow?.isEnabled = false
            status?.stringValue = "Checking…"
            Updates.check { outcome in
                checkNow?.isEnabled = true
                switch outcome {
                case .upToDate: status?.stringValue = "LocalType \(Updates.current) is the latest version."
                case .failed(let why): status?.stringValue = "Couldn't check: \(why)"
                case .available(let r):
                    status?.stringValue = "LocalType \(r.version) is available."
                    UpdateWindow.shared.show(r)
                }
            }
        }
        checkNow.action = #selector(Trampoline.fire(_:))
        let checkRow = NSStackView(views: [status, NSView(), checkNow])
        checkRow.orientation = .horizontal
        checkRow.alignment = .centerY
        checkRow.spacing = LT.Space.lg
        checkRow.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)

        func credit(_ title: String, _ detail: String, _ url: String) -> NSView {
            button(title, detail, "Open website") { NSWorkspace.shared.open(URL(string: url)!) }
        }
        return [
            section(nil, [header]),
            section("Updates", [
                checkRow,
                toggle("Check for updates automatically", "Looks for a new release on GitHub once a day and lets you know; nothing is installed until you choose Install and Relaunch.",
                       get: { Settings.autoCheckUpdates }, set: { Settings.autoCheckUpdates = $0 }),
                button("Source code", "The project, its issues and its releases.", "Open GitHub") { NSWorkspace.shared.open(Updates.repoURL) },
            ]),
            section("Third-party acknowledgments", [
                credit("LiteRT-LM", "Runs text generation on the Apple Neural Engine.", "https://github.com/google-ai-edge/LiteRT-LM"),
                credit("Gemma 4 E2B Skyfall", "An Apache 2.0 Core AI model prepared by Kamil Pyc.", "https://huggingface.co/KamilPyc/gemma-4-E2B-skyfall-coreai"),
            ]),
        ]
    }

    private func labs() -> [NSView] {
        let configured = hasSyncKey()
        let syncStatus = ltLabel("", font: LT.Text.callout, color: LT.Palette.inkMuted, wraps: true)
        syncStatus.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        func describe(_ r: Sync.Result?) {
            if case .failed(let why)? = r {
                syncStatus.stringValue = why
                syncStatus.textColor = LT.Palette.danger
                syncStatus.setAccessibilityLabel("Sync failed: \(why)")
                return
            }
            syncStatus.textColor = LT.Palette.inkMuted
            if !Sync.available {
                syncStatus.stringValue = "iCloud Drive isn't turned on for this Mac."
                syncStatus.setAccessibilityLabel(syncStatus.stringValue)
                return
            }
            if !configured {
                syncStatus.stringValue = "No sync passphrase set yet."
                syncStatus.setAccessibilityLabel(syncStatus.stringValue)
                return
            }
            var text = Sync.lastSync.map { "Last synced \(DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short))." } ?? "Not synced yet."
            if case .ok(let added, let macs)? = r { text += " \(macs) Mac\(macs == 1 ? "" : "s"); \(added) change\(added == 1 ? "" : "s") merged." }
            syncStatus.stringValue = text
            syncStatus.setAccessibilityLabel(text)
        }
        describe(nil)
        let syncNow = ltButton("Sync Now")
        syncNow.controlSize = .small
        syncNow.target = action { [weak syncNow] _ in
            syncNow?.isEnabled = false
            Sync.runInBackground { result in
                syncNow?.isEnabled = true
                describe(result)
            }
        }
        syncNow.action = #selector(Trampoline.fire(_:))
        syncNow.setAccessibilityLabel("Sync typing history now")
        let statusRow = NSStackView(views: [syncStatus, NSView(), syncNow])
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = LT.Space.lg
        statusRow.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)

        return [
            section("Alternative Words", [
                popup("Show alternative suggestions",
                      "Offers other ways to continue under the cursor, either after a short pause on a suggestion or when you press the shortcut. Press 1–5 to insert one. Meant for the occasional wording hiccup, not for every word.",
                      items: ["Don't show", "After a short pause", "Only with the shortcut"],
                      selected: Settings.alternativesMode, set: { Settings.alternativesMode = $0 }),
                recorder("Show alternatives now", "Opens the list for the suggestion on screen.",
                         get: { Settings.keyAlternatives }, set: { Settings.keyAlternatives = $0 }, indent: true),
            ]),
            section("Synonyms", [
                popup("Suggest synonyms for selected words",
                      "Select a word or short phrase to see synonyms that fit the sentence, either after a moment or when you press the shortcut. Press 1–5 to replace the selection.",
                      items: ["Off", "Automatically", "Only with the shortcut"],
                      selected: Settings.synonymsMode, set: { Settings.synonymsMode = $0 }),
                recorder("Show synonyms now", "Looks up synonyms for the current selection.",
                         get: { Settings.keySynonyms }, set: { Settings.keySynonyms = $0 }, indent: true, requiresModifiers: true),
            ]),
            section("iCloud Sync", [
                toggle("Sync your typing history between your Macs",
                       "Your recorded writing (Personalization) is synced through iCloud Drive, end-to-end encrypted with a passphrase you choose and enter on each Mac. Apple only ever sees encrypted files; the passphrase isn't stored, only a key derived from it, in this Mac's Keychain. Deleting text on one Mac removes it on the others." + (Sync.available ? "" : " iCloud Drive must be on."),
                       get: { Settings.syncHistory }, set: { on in
                           Settings.syncHistory = on
                           if on, !Settings.recordWriting {
                               let a = NSAlert()
                               a.messageText = "Typing history is off"
                               a.informativeText = "There's nothing to sync until “Record your writing for personalization” is on (Personalization)."
                               a.runModal()
                           }
                           self.reload()
                       }),
                button("Sync passphrase", !configured ? "Use the same passphrase (8+ characters) on every Mac."
                                                               : "Set. Changing it makes other Macs' files unreadable until you change it there too.",
                       !configured ? "Set Passphrase…" : "Change…") {
                    let a = NSAlert()
                    a.messageText = "Sync passphrase"
                    a.informativeText = "Enter the same passphrase on each Mac you want to sync. At least 8 characters. It can't be recovered: if you forget it, set a new one on every Mac."
                    let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
                    a.accessoryView = field
                    a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
                    a.window.initialFirstResponder = field
                    guard a.runModal() == .alertFirstButtonReturn else { return }
                    do {
                        try Sync.setPassphrase(field.stringValue)
                        Sync.update()
                        self.reload()
                    } catch {
                        let e = NSAlert()
                        e.messageText = error.localizedDescription
                        e.runModal()
                    }
                },
                statusRow,
            ]),
        ]
    }

    private func setup() -> [NSView] {
        let ax = AX.trusted(prompt: false)
        let screen = ScreenContext.permitted
        let active = ModelStore.shared.activeName
        let haveModel = ModelStore.installedURL(for: active) != nil
        let modelStatus = ltLabel(haveModel ? active : "No model selected", font: LT.Text.calloutMedium,
                                  color: haveModel ? LT.Palette.success : LT.Palette.warning)
        modelStatus.lineBreakMode = .byTruncatingMiddle
        modelStatus.widthAnchor.constraint(lessThanOrEqualToConstant: 260).isActive = true
        let manage = ltButton("Manage…")
        manage.controlSize = .small
        manage.target = action { _ in ModelsWindow.shared.show() }
        manage.action = #selector(Trampoline.fire(_:))
        manage.setAccessibilityLabel("Manage models")
        let modelRow = NSStackView(views: [modelStatus, manage])
        modelRow.orientation = .horizontal
        modelRow.alignment = .centerY
        modelRow.spacing = LT.Space.md
        let predictionOn = SettingsWindow.inlinePredictionOn
        let secureOwner = SecureInput.activeOwner()
        let ready = ax && haveModel && !predictionOn && secureOwner == nil
        var requiredRows: [NSView] = [
            row("Accessibility permission", "Lets LocalType read the text before your cursor and type the suggestions you accept.",
                status(ax, "Granted", "Not granted", button: ("Grant…", {
                    _ = AX.trusted(prompt: true)
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                }))),
            row("AI model", "The model that writes the suggestions.", modelRow),
        ]
        if let secureOwner {
            let source = secureOwner.isEmpty ? "another app" : secureOwner
            requiredRows.append(row("macOS Secure Input",
                                    "macOS is hiding keystrokes while Secure Input is active in \(source). Close password prompts or turn off Secure Keyboard Entry to resume suggestions.",
                                    status(false, "Off", "Active")))
        }
        return [
            section(nil, [
                row(ready ? "All set" : "Almost there",
                    ready ? "LocalType is ready. The items below are here if you want to check or change them."
                          : "Fix the highlighted items below for LocalType to work well.", nil),
            ]),
            section("Required", requiredRows),
            section("Recommended", [
                row("Screen Recording permission",
                    "For screen context: the window you're typing in is read on this Mac to make suggestions fit. Nothing is stored or sent anywhere.",
                    status(screen, "Granted", "Not granted", button: ("Grant…", {
                        ScreenContext.requestPermission()
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                    }))),
                row("macOS inline predictive text",
                    "macOS's own inline predictions compete with LocalType for the same spot and the same Tab key. Turn off “Show inline predictive text” in System Settings → Keyboard → Input Sources → Edit….",
                    status(!predictionOn, "Off", "On — conflicts", button: ("Open Keyboard Settings", {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!)
                    }))),
                toggle("Clipboard context", "Adds the start of your clipboard text to the prompt so suggestions reflect what you're working with. Processed on this Mac only.",
                       get: { Settings.useClipboard }, set: { Settings.useClipboard = $0 }),
            ]),
        ]
    }

    private func general() -> [NSView] {
        let store = ModelStore.shared
        let modelPopup = styledPopup()
        let names = store.list().map(\.name)
        modelPopup.addItems(withTitles: names)
        if let selected = names.firstIndex(of: store.activeName) {
            modelPopup.selectItem(at: selected)
        } else {
            modelPopup.select(nil)
        }
        if !names.isEmpty { modelPopup.menu?.addItem(.separator()) }
        modelPopup.addItem(withTitle: "Manage models…")
        modelPopup.target = action { [weak modelPopup] _ in
            guard let p = modelPopup, let title = p.titleOfSelectedItem else { return }
            if title == "Manage models…" {
                if let current = names.firstIndex(of: store.activeName) { p.selectItem(at: current) }
                else { p.select(nil) }
                ModelsWindow.shared.show()
                return
            }
            store.activeName = title
        }
        modelPopup.action = #selector(Trampoline.fire(_:))

        return [
            section(nil, [
                toggle("Launch automatically at login", nil, get: { Settings.launchAtLogin }, set: { Settings.launchAtLogin = $0 }),
                toggle("Show accessory button",
                       "A small floating button at the corner of the text field you're typing in. It opens LocalType's menu right there: turn completions off for this app or website, open Settings, and more.",
                       get: { Settings.showAccessoryButton }, set: { Settings.showAccessoryButton = $0 }),
                toggle("Show menu bar icon", "Display the LocalType icon in the menu bar. If hidden, reopen the app to get back here.",
                       get: { Settings.showMenuBarIcon }, set: { Settings.showMenuBarIcon = $0 }),
            ]),
            section("Appearance", [
                popup("Suggestion style",
                      "Inline draws the suggestion as faded text in the field's own font, right where you type. Bubble shows it in a small box next to the cursor.",
                      items: ["Inline, in the field's font", "Bubble"], selected: Settings.suggestionStyle,
                      set: { Settings.suggestionStyle = $0; self.reload() }),
                previewRow(),
            ]),
            section("AI Settings", [
                row("AI model", "Generates suggestions on the Apple Neural Engine.", modelPopup),
                button("Model files", "Open the folder containing downloaded models.", "Reveal in Finder") {
                    NSWorkspace.shared.open(ModelStore.directory)
                },
                button("Models", "Download, import, or switch your Core AI model.", "Manage…") {
                    ModelsWindow.shared.show()
                },
            ]),
            section("Completion Settings", [
                toggle("Enable completions by default",
                       "When disabled, completions are turned off for all apps unless individually enabled per app in the App Settings pane.",
                       get: { Settings.enabledByDefault }, set: { Settings.enabledByDefault = $0 }),
                toggle("Complete inside existing text",
                       "Normally LocalType suggests only at the end of a line. Turn this on to get mid-line completions that fit the text already after the cursor.",
                       get: { Settings.completeInside }, set: { Settings.completeInside = $0 }),
                toggle("Match smart quotes",
                       "Matches curly or straight quotes and apostrophes to your document and macOS Smart Quotes, while keeping code editors straight.",
                       get: { Settings.matchSmartQuotes }, set: { Settings.matchSmartQuotes = $0 }),
                popup("Maximum completion length",
                      "Controls how long generated completions can be. Medium is recommended: longer completions are slower and more likely to drift from your intent — the next-word shortcut lets you take just part of them. “Current word only” finishes the word you're typing and never suggests the next one: spelling help without writing suggestions.",
                      items: lengths.map { $0.0 },
                      selected: lengths.enumerated().min { abs($0.element.1 - Settings.maxTokens) < abs($1.element.1 - Settings.maxTokens) }?.offset ?? 1,
                      set: { idx in
                          guard self.lengths.indices.contains(idx) else { return }
                          Settings.maxTokens = self.lengths[idx].1
                      }),
                popup("Suggestion delay",
                      "How long to wait after your last keystroke before requesting a suggestion.",
                      items: delays.map { $0.0 },
                      selected: delays.enumerated().min { abs($0.element.1 - Settings.debounceMs) < abs($1.element.1 - Settings.debounceMs) }?.offset ?? 1,
                      set: { idx in
                          guard self.delays.indices.contains(idx) else { return }
                          Settings.debounceMs = self.delays[idx].1
                      }),
            ]),
            section("Privacy", [
                row("Nothing leaves your Mac", "The model processes your text on this Mac. Model downloads and update checks use the network.", nil),
            ]),
            section("Autocorrect", [
                toggle("Don't show completions when typo suspected",
                       "Hides the completion when the word you're typing looks misspelled, so LocalType doesn't extend a typo. Words you frequently write are learned automatically.",
                       get: { Settings.typoGuard }, set: { Settings.typoGuard = $0 }),
                toggle("Show suggested fixes", "When a likely correction is available (mid-word or right after a space), offer it (orange ✎) and let the accept key replace the typo.",
                       indent: true, get: { Settings.suggestFixes }, set: { Settings.suggestFixes = $0 }),
            ]),
        ]
    }

    private func context() -> [NSView] {
        [
            section("Screen Settings", [
                toggle("Use screen content for context",
                       "Reads the text in the window you're typing in (an email you're replying to, a chat, a document) so completions fit the conversation. The window is captured and read with on-device text recognition; nothing is saved or sent anywhere. Needs Screen Recording permission.",
                       get: { Settings.useScreen }, set: { on in
                           Settings.useScreen = on
                           ScreenContext.shared.prewarm()
                           if on, !ScreenContext.permitted { ScreenContext.requestPermission() }
                           self.reload()
                       }),
                Settings.useScreen
                    ? (ScreenContext.permitted
                        ? row("Screen Recording", "Granted.", nil, indent: true)
                        : button("Screen Recording", "Not granted yet. Allow LocalType in System Settings → Privacy & Security → Screen & System Audio Recording, then quit and reopen LocalType.",
                                 "Open Settings…") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                        })
                    : row("Tip", "Turn it off in apps with sensitive content from App Settings, or with the per-app shortcut.", nil, indent: true),
            ]),
            section("Appearance", [
                toggle("Use screenshots to improve suggestion appearance",
                       "Takes a tiny screenshot next to the cursor to match the field's background: readable contrast on any page, and a solid backing when a suggestion has to sit over text after the cursor. May briefly show the Screen Recording indicator in the menu bar.",
                       get: { Settings.matchAppearance }, set: { Settings.matchAppearance = $0 }),
            ]),
            section("Clipboard Settings", [
                toggle("Use clipboard for context",
                       "When enabled, the first 400 characters of your clipboard text are added to the prompt so completions can reflect what you're working with. It's processed locally and never sent anywhere.",
                       get: { Settings.useClipboard }, set: { Settings.useClipboard = $0 }),
            ]),
        ]
    }

    private func personalization() -> [NSView] {
        let count = ltLabel("", font: LT.Text.callout, color: LT.Palette.inkMuted)
        let updateCount = {
            let text = History.shared.ensureLoaded()
                ? "\(History.shared.count) texts have been recorded so far." : "Typing history is unavailable."
            count.stringValue = text
            count.setAccessibilityLabel(text)
        }
        updateCount()
        let slider = NSSlider(value: Settings.personalization, minValue: 0, maxValue: 1, target: nil, action: nil)
        slider.target = action { s in Settings.personalization = (s as? NSSlider)?.doubleValue ?? 0.5 }
        slider.action = #selector(Trampoline.fire(_:))
        slider.widthAnchor.constraint(equalToConstant: 160).isActive = true
        slider.setAccessibilityLabel("Personalize word choice")
        let sliderRow = NSStackView(views: [ltLabel("Off", font: LT.Text.caption, color: LT.Palette.inkMuted),
                                            slider,
                                            ltLabel("Max", font: LT.Text.caption, color: LT.Palette.inkMuted)])
        sliderRow.orientation = .horizontal
        sliderRow.alignment = .centerY
        sliderRow.spacing = LT.Space.sm

        let del = ltButton("Delete All…", destructive: true)
        del.controlSize = .small
        del.target = action { _ in
            let a = NSAlert()
            a.messageText = "Delete all recorded writing?"
            a.informativeText = "This removes the local history used for personalization. It can't be undone."
            a.addButton(withTitle: "Delete"); a.addButton(withTitle: "Cancel")
            if a.runModal() == .alertFirstButtonReturn {
                if !History.shared.deleteAll() { HistoryWindow.showDeleteFailure() }
                updateCount()
            }
        }
        del.action = #selector(Trampoline.fire(_:))
        del.setAccessibilityLabel("Delete all recorded writing")
        let existingRow = NSStackView(views: [count, NSView(), del])
        existingRow.orientation = .horizontal
        existingRow.alignment = .centerY
        existingRow.spacing = LT.Space.lg
        existingRow.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)

        let reset = ltButton("Reset to Default")
        reset.controlSize = .small
        reset.target = action { _ in
            Settings.instructions = ""; self.reload()
        }
        reset.action = #selector(Trampoline.fire(_:))
        reset.setAccessibilityLabel("Reset custom AI instructions to default")

        return [
            section("Typing History", [
                toggle("Record your writing for personalization",
                       "LocalType can record sentences you write in fields where it suggests text, so completions can echo your own words and phrases. Recorded text is encrypted and stored only on this Mac (the key is in your Keychain); nothing is sent anywhere unless you turn on iCloud sync in Labs.",
                       get: { Settings.recordWriting }, set: { Settings.recordWriting = $0 }),
                toggle("Record text even when you accept no suggestion",
                       "When disabled, LocalType records only text where you accepted at least one completion.",
                       indent: true, get: { Settings.recordWithoutAccept }, set: { Settings.recordWithoutAccept = $0 }),
                row("Personalize word choice",
                    "Shows the model a few of your past sentences that resemble what you're typing. Higher values show more; too many may occasionally bias toward a less fitting word. Slightly slower, since the prompt changes each time.",
                    sliderRow, indent: true),
                existingRow,
                button("Recorded texts", "See, search and delete what has been recorded. Per-app deletion is in App Settings.",
                       "Show Typing History") { HistoryWindow.shared.show() },
            ]),
            section("Custom AI Instructions", [
                row("Custom AI Instructions", "Describe how you write: your occupation, languages, tone. A few sentences work best; keep it short — it is added to every prompt.", reset),
                textArea(height: 110, text: Settings.instructions) { Settings.instructions = $0 },
            ]),
            section("Custom Vocabulary", [
                row("Custom words", "Names, product terms, or acronyms (comma- or line-separated) that LocalType never flags as typos and suggests when finishing partial words.", nil),
                textArea(height: 68, text: Settings.customVocabulary.joined(separator: ", ")) { text in
                    Settings.customVocabulary = [text]
                },
            ]),
        ]
    }

    private func shortcuts() -> [NSView] {
        [
            section(nil, [
                recorder("Trigger full completion", "Accepts the entire completion at once. Default: ⌥Tab.",
                         get: { Settings.keyAcceptAll }, set: { Settings.keyAcceptAll = $0 }),
                recorder("Complete only the next word",
                         "Each press inserts one more word, so you take exactly as much as you want and keep typing. Default: Tab.",
                         get: { Settings.keyAcceptWord }, set: { Settings.keyAcceptWord = $0 }),
                toggle("Include trailing space", "Accepting a single word also inserts the space after it.", indent: true,
                       get: { Settings.includeTrailingSpace }, set: { Settings.includeTrailingSpace = $0 }),
                popup("Include trailing punctuation",
                      "Whether accepting also inserts the comma or period after the words. Leaving it out helps when you keep writing, or don't want a chat message to end in a period. Punctuation left out stays in the suggestion, so another press inserts it.",
                      items: ["Never", "Only with full completion", "Always"],
                      selected: Settings.punctuationMode, set: { Settings.punctuationMode = $0 }),
            ]),
            section(nil, [
                popup("When you press Escape",
                      "Only changes what Escape does while a suggestion is showing. Pausing applies only to the current field, and a second press goes to the app.",
                      items: ["Dismiss suggestion", "Pause completions for a few seconds"],
                      selected: Settings.escapePauses ? 1 : 0, set: { Settings.escapePauses = $0 == 1 }),
                recorder("Pass Tab through to app",
                         "Dismisses the visible suggestion and sends a literal Tab key to the app.",
                         get: { Settings.keyPassTab }, set: { Settings.keyPassTab = $0 }),
                recorder("Force-activate completions", "Some fields don't report typing; this requests a completion right now.",
                         get: { Settings.keyForce }, set: { Settings.keyForce = $0 }, requiresModifiers: true),
                recorder("Undo last accepted suggestion",
                         "Reverts the most recent accepted completion, typo fix, or emoji when the text has not changed.",
                         get: { Settings.keyUndo }, set: { Settings.keyUndo = $0 }, requiresModifiers: true),
                recorder("Temporarily toggle completions in the current app",
                         "Turns completions off for 5 minutes in the frontmost app, or back on if currently disabled.",
                         get: { Settings.keyToggleApp }, set: { Settings.keyToggleApp = $0 }, requiresModifiers: true),
                recorder("Toggle completions globally", "Disables completions everywhere until you press it again.",
                         get: { Settings.keyToggleGlobal }, set: { Settings.keyToggleGlobal = $0 }, requiresModifiers: true),
            ]),
            section(nil, [row("Tip", "Click a shortcut, press the new keys. Esc cancels, ⌫ clears it.", nil)]),
        ]
    }

    private func battery() -> [NSView] {
        let modelPopup = styledPopup()
        modelPopup.addItem(withTitle: "Same as usual")
        for model in ModelStore.shared.list() { modelPopup.addItem(withTitle: model.name) }
        if modelPopup.item(withTitle: Settings.batteryModel) != nil {
            modelPopup.selectItem(withTitle: Settings.batteryModel)
        }
        modelPopup.target = action { [weak modelPopup] _ in
            guard let p = modelPopup else { return }
            Settings.batteryModel = p.indexOfSelectedItem <= 0 ? "" : (p.titleOfSelectedItem ?? "")
        }
        modelPopup.action = #selector(Trampoline.fire(_:))
        let plugged = !Controller.onBattery
        return [
            section(nil, [
                row(plugged ? "You're plugged in" : "You're on battery power",
                    plugged ? "The settings below take effect automatically when the Mac switches to battery." : "The settings below are in effect now.", nil),
            ]),
            section("On Battery Power", [
                toggle("Only show completions on demand",
                       "LocalType stops suggesting on its own and waits for the force-activate shortcut (set it in Shortcuts), so you get suggestions only where you want them.",
                       get: { Settings.batteryOnDemand }, set: { Settings.batteryOnDemand = $0 }),
                row("Use a smaller model", "A lighter model uses less power and answers faster, with somewhat weaker suggestions.", modelPopup),
                toggle("Generate slightly shorter completions", "Shorter completions finish sooner, which saves power.",
                       get: { Settings.batteryShorter }, set: { Settings.batteryShorter = $0 }),
            ]),
            section("Power", [
                toggle("Pause on battery power", "Turns completions off whenever the Mac isn't plugged in.",
                       get: { Settings.pauseOnBattery }, set: { Settings.pauseOnBattery = $0 }),
                toggle("Pause in Low Power Mode", "Skip suggestions when macOS Low Power Mode is on.",
                       get: { Settings.pauseLowPower }, set: { Settings.pauseLowPower = $0 }),
            ]),
        ]
    }

    /// A list row: icon, title and subtitle on the left, controls on the right.
    private func listRow(icon: NSImage?, _ title: String, _ subtitle: String?, _ controls: [NSView]) -> NSView {
        let img = NSImageView(image: icon ?? NSImage())
        img.imageScaling = .scaleProportionallyUpOrDown
        img.translatesAutoresizingMaskIntoConstraints = false
        img.widthAnchor.constraint(equalToConstant: 22).isActive = true
        img.heightAnchor.constraint(equalToConstant: 22).isActive = true
        img.contentTintColor = LT.Palette.inkMuted
        img.setAccessibilityElement(false)
        let t = ltLabel(title, font: LT.Text.body)
        var texts: [NSView] = [t]
        if let subtitle {
            let st = ltLabel(subtitle, font: LT.Text.caption, color: LT.Palette.inkMuted)
            st.lineBreakMode = .byTruncatingMiddle
            texts.append(st)
        }
        for l in texts { l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let col = NSStackView(views: texts)
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = LT.Space.xxs
        col.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for c in controls {
            c.setContentHuggingPriority(.required, for: .horizontal)
            c.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let h = NSStackView(views: [img, col, spacer] + controls)
        h.orientation = .horizontal
        h.alignment = .centerY
        h.spacing = LT.Space.lg
        h.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
        return h
    }

    private func onOffSwitch(_ on: Bool, label: String, _ set: @escaping (Bool) -> Void) -> NSSwitch {
        let sw = NSSwitch()
        sw.controlSize = .small
        sw.state = on ? .on : .off
        sw.target = action { s in set((s as? NSSwitch)?.state == .on) }
        sw.action = #selector(Trampoline.fire(_:))
        sw.setAccessibilityLabel(label)
        return sw
    }

    /// "⋯" pull-down with named actions.
    private func moreMenu(label: String, _ items: [(String, () -> Void)]) -> NSPopUpButton {
        let p = NSPopUpButton(frame: .zero, pullsDown: true)
        p.bezelStyle = .texturedRounded
        p.addItem(withTitle: "⋯")
        p.setAccessibilityLabel(label)
        for (title, f) in items {
            let mi = NSMenuItem(title: title, action: #selector(Trampoline.fire(_:)), keyEquivalent: "")
            mi.target = action { _ in f() }
            p.menu?.addItem(mi)
        }
        return p
    }

    private func appInfo(_ bundleID: String) -> (name: String, icon: NSImage?) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return (bundleID, nil) }
        let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        return (name, NSWorkspace.shared.icon(forFile: url.path))
    }

    static func defaultRuleForAddedApp(_ bundleID: String) -> Bool {
        !Settings.allowed(bundleID: bundleID)
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return }
        var rules = Settings.appRules
        for url in panel.urls {
            guard let id = Bundle(url: url)?.bundleIdentifier, rules[id] == nil else { continue }
            rules[id] = Self.defaultRuleForAddedApp(id)   // adding an app is usually to flip it from its current default
        }
        Settings.appRules = rules
        reload()
    }

    private func addWebsite() {
        let a = NSAlert()
        a.messageText = "Add a website"
        a.informativeText = "Enter a domain such as mail.google.com or google.com. A domain also covers its subdomains, in any browser."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "example.com"
        a.accessoryView = field
        a.addButton(withTitle: "Add"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn else { return }
        var d = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let u = URL(string: d.contains("://") ? d : "https://" + d), let host = u.host { d = host }
        d = Settings.canonicalHost(d)
        guard d.contains("."), !d.contains(" ") else { return }
        var rules = Settings.domainRules
        rules[d] = rules[d] ?? !Settings.enabledByDefault
        Settings.domainRules = rules
        reload()
    }

    static let instructionPresets: [(title: String, text: String)] = [
        ("Formal email", "Write in clear, polite, professional prose. Keep sentences concise and avoid slang."),
        ("Casual chat", "Keep replies short, warm, and conversational. Avoid unnecessary formality."),
        ("Concise & technical", "Use clear, direct technical wording. Keep sentences short and precise."),
        ("Bilingual English & Spanish", "Match the draft's language between English and Spanish naturally without mixing languages."),
    ]

    static func editCustomInstructions(for name: String, current: String, save: @escaping (String) -> Void) {
        let a = NSAlert()
        a.messageText = "Custom instructions for \(name)"
        a.informativeText = "Describe tone, language, or style just for \(name). Leave blank to use only your global instructions."
        let preset = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 26), pullsDown: true)
        preset.addItem(withTitle: "Insert preset…")
        for item in instructionPresets { preset.addItem(withTitle: item.title) }
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 340, height: 84))
        tv.isRichText = false
        tv.font = LT.Text.body
        tv.string = current
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainerInset = NSSize(width: 6, height: 6)
        let trampoline = Trampoline { sender in
            guard let p = sender as? NSPopUpButton else { return }
            let idx = p.indexOfSelectedItem - 1
            guard instructionPresets.indices.contains(idx) else { return }
            tv.string = instructionPresets[idx].text
            p.selectItem(at: 0)
        }
        preset.target = trampoline
        preset.action = #selector(Trampoline.fire(_:))
        let sv = NSScrollView(frame: NSRect(x: 0, y: 0, width: 340, height: 88))
        sv.documentView = tv
        sv.hasVerticalScroller = true
        sv.borderType = .bezelBorder
        let box = NSStackView(views: [preset, sv])
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = LT.Space.sm
        box.frame = NSRect(x: 0, y: 0, width: 340, height: 122)
        preset.widthAnchor.constraint(equalToConstant: 340).isActive = true
        sv.widthAnchor.constraint(equalToConstant: 340).isActive = true
        sv.heightAnchor.constraint(equalToConstant: 88).isActive = true
        a.accessoryView = box
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            a.addButton(withTitle: "Clear")
        }
        a.window.initialFirstResponder = tv
        NSApp.activate(ignoringOtherApps: true)
        let response = withExtendedLifetime(trampoline) { a.runModal() }
        if response == .alertFirstButtonReturn {
            save(tv.string.trimmingCharacters(in: .whitespacesAndNewlines))
        } else if response == .alertThirdButtonReturn {
            save("")
        }
    }

    private func editCompletionLength(for name: String, current: Int?, save: @escaping (Int?) -> Void) {
        let a = NSAlert()
        a.messageText = "Completion length for \(name)"
        a.informativeText = "Override the global completion length just for \(name) (for example, Short in chat apps or Long in documents)."
        let popup = styledPopup()
        popup.frame = NSRect(x: 0, y: 0, width: 260, height: 28)
        popup.addItem(withTitle: "Use default")
        for item in lengths { popup.addItem(withTitle: item.0) }
        if let current, let idx = lengths.enumerated().min(by: { abs($0.element.1 - current) < abs($1.element.1 - current) })?.offset {
            popup.selectItem(at: idx + 1)
        } else {
            popup.selectItem(at: 0)
        }
        a.accessoryView = popup
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let selected = popup.indexOfSelectedItem
        save(selected <= 0 ? nil : lengths[selected - 1].1)
        reload()
    }

    private func lengthLabel(for value: Int?) -> String? {
        guard let value else { return nil }
        return lengths.min { abs($0.1 - value) < abs($1.1 - value) }?.0.split(separator: " ").first.map(String.init)
    }

    private func appSettings() -> [NSView] {
        let appIDs = Set(Settings.appRules.keys)
            .union(Settings.appInstructions.keys)
            .union(Settings.appScreenRules.keys)
            .union(Settings.appLengths.keys)
            .union(Settings.appRecordRules.keys)
        let apps = appIDs.map { id in
            (id: id, on: Settings.allowed(bundleID: id), info: appInfo(id))
        }.sorted { $0.info.name.localizedCaseInsensitiveCompare($1.info.name) == .orderedAscending }
        var appRows: [NSView] = apps.map { app in
            let n = History.shared.count(app: app.id)
            let customInstr = Settings.appInstructions[app.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let customLength = Settings.appLengths[app.id]
            let screenOn = Settings.screenRuleAllows(bundleID: app.id)
            let recordOn = Settings.recordingRuleAllows(bundleID: app.id)
            var parts: [String] = [app.id]
            if n > 0 { parts.append("\(n) texts recorded") }
            if !customInstr.isEmpty { parts.append("Custom instructions") }
            if let lenName = lengthLabel(for: customLength) { parts.append("Length: \(lenName)") }
            if !screenOn { parts.append("Screen context off") }
            if !recordOn { parts.append("Recording off") }
            var menu: [(String, () -> Void)] = [
                (customInstr.isEmpty ? "Custom instructions…" : "Edit custom instructions…", {
                    SettingsWindow.editCustomInstructions(for: app.info.name, current: customInstr) { text in
                        var dict = Settings.appInstructions
                        dict[app.id] = text.isEmpty ? nil : text
                        Settings.appInstructions = dict
                        self.reload()
                    }
                }),
                ("Completion length…", {
                    self.editCompletionLength(for: app.info.name, current: customLength) { value in
                        var dict = Settings.appLengths
                        dict[app.id] = value
                        Settings.appLengths = dict
                    }
                }),
                (screenOn ? "Disable screen context" : "Enable screen context", {
                    var dict = Settings.appScreenRules
                    dict[app.id] = !screenOn
                    Settings.appScreenRules = dict
                    self.reload()
                }),
                (recordOn ? "Disable writing recording" : "Enable writing recording", {
                    var dict = Settings.appRecordRules
                    dict[app.id] = !recordOn
                    Settings.appRecordRules = dict
                    self.reload()
                }),
                ("Remove from list", {
                    var r = Settings.appRules; r[app.id] = nil; Settings.appRules = r
                    var instr = Settings.appInstructions; instr[app.id] = nil; Settings.appInstructions = instr
                    var len = Settings.appLengths; len[app.id] = nil; Settings.appLengths = len
                    var scr = Settings.appScreenRules; scr[app.id] = nil; Settings.appScreenRules = scr
                    var rec = Settings.appRecordRules; rec[app.id] = nil; Settings.appRecordRules = rec
                    self.reload()
                }),
            ]
            if n > 0 {
                menu.insert(("Delete typing history (\(n))…", {
                    let a = NSAlert()
                    a.messageText = "Delete the typing history recorded in \(app.info.name)?"
                    a.informativeText = "\(n) recorded texts will be removed. This can't be undone."
                    a.addButton(withTitle: "Delete"); a.addButton(withTitle: "Cancel")
                    if a.runModal() == .alertFirstButtonReturn {
                        if !History.shared.delete(app: app.id) { HistoryWindow.showDeleteFailure() }
                        self.reload()
                    }
                }), at: 2)
            }
            return listRow(icon: app.info.icon, app.info.name, parts.joined(separator: " · "), [
                onOffSwitch(app.on, label: "Completions in \(app.info.name)") { on in var r = Settings.appRules; r[app.id] = on; Settings.appRules = r },
                moreMenu(label: "More actions for \(app.info.name)", menu),
            ])
        }
        if appRows.isEmpty {
            appRows = [row("No apps yet", "Every app follows the default above. Add an app to give it its own setting, custom instructions, or screen-context rule.", nil)]
        }
        let addAppBtn = ltButton("Add App…")
        addAppBtn.target = action { _ in self.addApp() }
        addAppBtn.action = #selector(Trampoline.fire(_:))
        let addAppRow = NSStackView(views: [NSView(), addAppBtn])
        addAppRow.orientation = .horizontal
        addAppRow.edgeInsets = NSEdgeInsets(top: LT.Space.sm, left: 0, bottom: 0, right: 0)

        let siteKeys = Set(Settings.domainRules.keys)
            .union(Settings.domainInstructions.keys)
            .union(Settings.domainScreenRules.keys)
            .union(Settings.domainLengths.keys)
            .union(Settings.domainRecordRules.keys)
            .sorted()
        var siteRows: [NSView] = siteKeys.map { domain in
            let n = History.shared.count(domain: domain)
            let on = Settings.allowed(bundleID: nil, domain: domain)
            let customInstr = Settings.domainInstructions[domain]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let customLength = Settings.domainLengths[domain]
            let screenOn = Settings.screenRuleAllows(bundleID: nil, domain: domain)
            let recordOn = Settings.recordingRuleAllows(bundleID: nil, domain: domain)
            var parts: [String] = []
            if n > 0 { parts.append("\(n) texts recorded") }
            if !customInstr.isEmpty { parts.append("Custom instructions") }
            if let lenName = lengthLabel(for: customLength) { parts.append("Length: \(lenName)") }
            if !screenOn { parts.append("Screen context off") }
            if !recordOn { parts.append("Recording off") }
            var menu: [(String, () -> Void)] = [
                (customInstr.isEmpty ? "Custom instructions…" : "Edit custom instructions…", {
                    SettingsWindow.editCustomInstructions(for: domain, current: customInstr) { text in
                        var dict = Settings.domainInstructions
                        dict[domain] = text.isEmpty ? nil : text
                        Settings.domainInstructions = dict
                        self.reload()
                    }
                }),
                ("Completion length…", {
                    self.editCompletionLength(for: domain, current: customLength) { value in
                        var dict = Settings.domainLengths
                        dict[domain] = value
                        Settings.domainLengths = dict
                    }
                }),
                (screenOn ? "Disable screen context" : "Enable screen context", {
                    var dict = Settings.domainScreenRules
                    dict[domain] = !screenOn
                    Settings.domainScreenRules = dict
                    self.reload()
                }),
                (recordOn ? "Disable writing recording" : "Enable writing recording", {
                    var dict = Settings.domainRecordRules
                    dict[domain] = !recordOn
                    Settings.domainRecordRules = dict
                    self.reload()
                }),
                ("Remove from list", {
                    var r = Settings.domainRules; r[domain] = nil; Settings.domainRules = r
                    var instr = Settings.domainInstructions; instr[domain] = nil; Settings.domainInstructions = instr
                    var len = Settings.domainLengths; len[domain] = nil; Settings.domainLengths = len
                    var scr = Settings.domainScreenRules; scr[domain] = nil; Settings.domainScreenRules = scr
                    var rec = Settings.domainRecordRules; rec[domain] = nil; Settings.domainRecordRules = rec
                    self.reload()
                }),
            ]
            if n > 0 {
                menu.insert(("Delete typing history (\(n))…", {
                    let a = NSAlert()
                    a.messageText = "Delete the typing history recorded on \(domain)?"
                    a.informativeText = "\(n) recorded texts will be removed. This can't be undone."
                    a.addButton(withTitle: "Delete"); a.addButton(withTitle: "Cancel")
                    if a.runModal() == .alertFirstButtonReturn {
                        if !History.shared.delete(domain: domain) { HistoryWindow.showDeleteFailure() }
                        self.reload()
                    }
                }), at: 2)
            }
            return listRow(icon: NSImage(systemSymbolName: "globe", accessibilityDescription: nil), domain,
                           parts.isEmpty ? nil : parts.joined(separator: " · "), [
                onOffSwitch(on, label: "Completions on \(domain)") { val in var r = Settings.domainRules; r[domain] = val; Settings.domainRules = r },
                moreMenu(label: "More actions for \(domain)", menu),
            ])
        }
        if siteRows.isEmpty {
            siteRows = [row("No websites yet", "A website rule applies in every browser and wins over the browser's own app setting.", nil)]
        }
        let addSiteBtn = ltButton("Add Website…")
        addSiteBtn.target = action { _ in self.addWebsite() }
        addSiteBtn.action = #selector(Trampoline.fire(_:))
        let addSiteRow = NSStackView(views: [NSView(), addSiteBtn])
        addSiteRow.orientation = .horizontal
        addSiteRow.edgeInsets = NSEdgeInsets(top: LT.Space.sm, left: 0, bottom: 0, right: 0)

        return [
            section(nil, [
                toggle("Enable completions by default", "Apps and websites without their own setting below follow this. Password managers stay off by default.",
                       get: { Settings.enabledByDefault }, set: { Settings.enabledByDefault = $0; self.reload() }),
            ]),
            section("Apps", appRows),
            addAppRow,
            section("Websites", siteRows),
            addSiteRow,
        ]
    }

    private var statsSpan = 30
    private var statsGrouping = Stats.Grouping.day
    private var statsMetric = Stats.Metric.words

    /// A big number with a caption under it.
    private func tile(_ value: String, _ caption: String) -> NSView {
        let v = ltLabel(value, font: LT.Text.numeric(26, weight: .semibold), color: LT.Palette.ink)
        let c = ltLabel(caption, font: LT.Text.caption, color: LT.Palette.inkMuted)
        let st = NSStackView(views: [v, c])
        st.orientation = .vertical
        st.alignment = .leading
        st.spacing = LT.Space.xxs
        return st
    }

    private func statistic(_ value: Int) -> NSView {
        let l = ltLabel("\(value)", font: LT.Text.numeric(13, weight: .medium), color: LT.Palette.ink, alignment: .right)
        l.setContentHuggingPriority(.required, for: .horizontal)
        return l
    }

    private func statistics() -> [NSView] {
        let today = stats.today
        let tiles = NSStackView(views: [tile("\(today.completions)", "Completions"), tile("\(today.words)", "Words"),
                                        tile("\(today.chars)", "Characters")])
        tiles.orientation = .horizontal
        tiles.alignment = .top
        tiles.distribution = .fillEqually
        tiles.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)

        let spans = [(7, "Last 7 Days"), (30, "Last 30 Days"), (90, "Last 90 Days"), (365, "Last 12 Months")]
        let chart = BarChartView()
        chart.grouping = statsGrouping
        chart.unit = statsMetric.title.lowercased()
        chart.data = stats.series(span: statsSpan, grouping: statsGrouping, metric: statsMetric)
        chart.setAccessibilityLabel("\(statsMetric.title) chart, \(spans.first { $0.0 == statsSpan }?.1 ?? "")")
        let sum = stats.summary(span: statsSpan, metric: statsMetric)
        func picker(_ items: [String], _ sel: Int, label: String, _ f: @escaping (Int) -> Void) -> NSPopUpButton {
            let p = self.styledPopup()
            p.addItems(withTitles: items)
            p.selectItem(at: sel)
            p.setAccessibilityLabel(label)
            p.target = action { s in
                guard let idx = (s as? NSPopUpButton)?.indexOfSelectedItem, idx >= 0 else { return }
                f(idx)
                self.reload()
            }
            p.action = #selector(Trampoline.fire(_:))
            return p
        }
        let pickers = NSStackView(views: [
            picker(spans.map(\.1), spans.firstIndex { $0.0 == statsSpan } ?? 1, label: "Time span") { idx in
                if spans.indices.contains(idx) { self.statsSpan = spans[idx].0 }
            },
            picker(Stats.Grouping.allCases.map(\.title), statsGrouping.rawValue, label: "Group by") { idx in
                if let grouping = Stats.Grouping(rawValue: idx) { self.statsGrouping = grouping }
            },
            picker(Stats.Metric.allCases.map(\.title), statsMetric.rawValue, label: "Measure") { idx in
                if let metric = Stats.Metric(rawValue: idx) { self.statsMetric = metric }
            },
        ])
        pickers.orientation = .horizontal
        pickers.alignment = .centerY
        pickers.spacing = LT.Space.md
        pickers.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 0, right: 16)
        let chartBox = NSStackView(views: [chart])
        chartBox.orientation = .horizontal
        chartBox.edgeInsets = NSEdgeInsets(top: LT.Space.md, left: 16, bottom: LT.Space.md, right: 16)
        chart.widthAnchor.constraint(equalTo: chartBox.widthAnchor, constant: -32).isActive = true
        let summary = NSStackView(views: [tile("\(sum.total)", "Total \(statsMetric.title.lowercased())"),
                                          tile("\(sum.perActiveDay)", "Daily average (active days)"),
                                          tile(Stats.timeSaved(words: sum.words), "Estimated time saved")])
        summary.orientation = .horizontal
        summary.alignment = .top
        summary.distribution = .fillEqually
        summary.edgeInsets = NSEdgeInsets(top: LT.Space.md, left: 16, bottom: 16, right: 16)

        let topApps = stats.topApps(span: statsSpan, limit: 5)
        let totalAppWords = max(1, sum.words)
        let topAppRows: [NSView] = topApps.map { entry in
            let info = appInfo(entry.bundleID)
            let share = min(1.0, Double(entry.words) / Double(totalAppWords))
            let pct = Int((share * 100).rounded())
            let track = SurfaceView(color: LT.Palette.hairline)
            track.layer?.cornerRadius = 2.5
            track.layer?.masksToBounds = true
            track.translatesAutoresizingMaskIntoConstraints = false
            let fill = SurfaceView(color: LT.Palette.accent)
            fill.layer?.cornerRadius = 2.5
            fill.translatesAutoresizingMaskIntoConstraints = false
            track.addSubview(fill)
            NSLayoutConstraint.activate([
                track.widthAnchor.constraint(equalToConstant: 84),
                track.heightAnchor.constraint(equalToConstant: 5),
                fill.leadingAnchor.constraint(equalTo: track.leadingAnchor),
                fill.topAnchor.constraint(equalTo: track.topAnchor),
                fill.bottomAnchor.constraint(equalTo: track.bottomAnchor),
                fill.widthAnchor.constraint(equalToConstant: max(4, CGFloat(share) * 84)),
            ])
            let countLabel = ltLabel("\(entry.words) word\(entry.words == 1 ? "" : "s") (\(pct)%)",
                                     font: LT.Text.numeric(12, weight: .medium), color: LT.Palette.inkMuted, alignment: .right)
            countLabel.setContentHuggingPriority(.required, for: .horizontal)
            return listRow(icon: info.icon ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil),
                           info.name, nil, [track, countLabel])
        }

        let rate = Settings.shown > 0 ? String(format: "%.0f%%", Double(Settings.accepted) / Double(Settings.shown) * 100) : "–"
        var sections: [NSView] = [
            section("Today", [tiles]),
            section("Completion Statistics", [pickers, chartBox, summary]),
        ]
        if stats.needsRetry {
            let retry = button("Daily statistics unavailable",
                               "Totals may be incomplete. New counts stay in memory until LocalType can save them.", "Retry") {
                self.stats.flush()
                self.reload()
            }
            sections.insert(section(nil, [retry]), at: 0)
        }
        if !topAppRows.isEmpty {
            sections.append(section("Top Apps", topAppRows))
        }
        sections.append(
            section("All Time (stored only on this Mac)", [
                row("Suggestions shown", nil, statistic(Settings.shown)),
                row("Suggestions accepted", nil, statistic(Settings.accepted)),
                row("Acceptance rate", nil, ltLabel(rate, font: LT.Text.numeric(13, weight: .medium), color: LT.Palette.ink, alignment: .right)),
                row("Words inserted", Settings.wordsAccepted > 0 ? Stats.timeSaved(words: Settings.wordsAccepted) + " of typing saved" : nil,
                    statistic(Settings.wordsAccepted)),
                row("Typo fixes applied", nil, statistic(Settings.fixesApplied)),
                row("Emoji inserted", nil, statistic(Settings.emojiInserted)),
                button("Reset statistics", "Clears all numbers on this page, including the daily history.", "Reset…") {
                    let a = NSAlert()
                    a.messageText = "Reset all statistics?"
                    a.informativeText = "This can't be undone."
                    a.addButton(withTitle: "Reset"); a.addButton(withTitle: "Cancel")
                    guard a.runModal() == .alertFirstButtonReturn else { return }
                    guard self.stats.reset() else {
                        let error = NSAlert()
                        error.messageText = "Could not reset statistics"
                        error.informativeText = "LocalType could not save the change. Your counts are unchanged."
                        error.runModal()
                        return
                    }
                    Settings.resetStats()
                    self.reload()
                },
            ])
        )
        return sections
    }

    func windowWillClose(_ notification: Notification) { retained = []; textBindings = [:] }
}
