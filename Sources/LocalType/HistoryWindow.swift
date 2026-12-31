import AppKit

private final class HistoryTableView: NSTableView {
    var onDelete: (() -> Void)?
    var onCopy: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.isEmpty, event.keyCode == 51 || event.keyCode == 117 {
            onDelete?()
            return
        }
        if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "c" {
            onCopy?()
            return
        }
        super.keyDown(with: event)
    }

    @objc func copy(_ sender: Any?) { onCopy?() }
}

/// Shows the locally recorded writing (Personalization → Show Typing History): search, copy, delete selected, delete all.
final class HistoryWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    static let shared = HistoryWindow()

    private let history: History
    private var window: NSWindow?
    private let table = HistoryTableView()
    private let tableCard = CardView()
    private let search = NSSearchField()
    private let countLabel = NSTextField(labelWithString: "")
    private let emptyState = EmptyStateView(symbol: "tray", title: "", message: "")
    private let copySel = ltButton("Copy selected")
    private let delSel = ltButton("Delete selected", destructive: true)
    private let delAll = ltButton("Delete all…", destructive: true)
    private var rows: [History.Entry] = []
    private var appNames: [String: String] = [:]
    private var historyObservers: [NSObjectProtocol] = []
    private let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    init(history: History = .shared) {
        self.history = history
        super.init()
    }

    deinit {
        for observer in historyObservers { NotificationCenter.default.removeObserver(observer) }
    }

    func prepare() -> NSWindow? {
        if window == nil { build() }
        reloadRows()
        return window
    }

    func show() {
        guard let window = prepare() else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 560),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "Typing History"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 620, height: 420)
        w.delegate = self
        LT.styleWindow(w)
        w.center()

        // Header: what this is and where the data lives.
        let badge = BadgeView(symbol: "clock.arrow.circlepath", tone: .accent, size: 38)
        let title = ltLabel("Typing History", font: LT.Text.display)
        let note = ltLabel("Sentences you wrote, used to make suggestions sound like you. Encrypted and stored only on this Mac.",
                           font: LT.Text.callout, color: LT.Palette.inkMuted, wraps: true)
        let titles = NSStackView(views: [title, note])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = LT.Space.xs
        titles.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [badge, titles])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = LT.Space.lg

        // Search and live count.
        search.placeholderString = "Search text or app"
        search.delegate = self
        search.sendsSearchStringImmediately = true
        search.controlSize = .regular
        search.setAccessibilityLabel("Search typing history")
        search.widthAnchor.constraint(equalToConstant: 280).isActive = true
        countLabel.font = LT.Text.numeric(12, weight: .medium)
        countLabel.textColor = LT.Palette.inkMuted
        countLabel.alignment = .right
        countLabel.setAccessibilityLabel("Recorded text count")
        let toolbar = NSStackView(views: [search, NSView(), countLabel])
        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = LT.Space.md

        // Table with sentence-case headers and hairline dividers only.
        let dateCol = NSTableColumn(identifier: .init("date"))
        dateCol.title = "Date"
        dateCol.width = 150
        dateCol.minWidth = 130
        dateCol.headerCell = ltHeaderCell("Date")
        let appCol = NSTableColumn(identifier: .init("app"))
        appCol.title = "App"
        appCol.width = 140
        appCol.minWidth = 110
        appCol.headerCell = ltHeaderCell("App")
        let textCol = NSTableColumn(identifier: .init("text"))
        textCol.title = "Text"
        textCol.width = 440
        textCol.minWidth = 180
        textCol.resizingMask = .autoresizingMask
        textCol.headerCell = ltHeaderCell("Text")
        for column in [dateCol, appCol, textCol] { table.addTableColumn(column) }
        let headerView = NSTableHeaderView(frame: NSRect(x: 0, y: 0, width: 10, height: 28))
        table.headerView = headerView
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = true
        table.rowHeight = 32
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.style = .plain
        table.backgroundColor = .clear
        table.gridStyleMask = []
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.setAccessibilityLabel("Recorded writing")
        table.onDelete = { [weak self] in self?.deleteSelected() }
        table.onCopy = { [weak self] in _ = self?.copySelected() }
        let sv = NSScrollView()
        sv.documentView = table
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.drawsBackground = false
        sv.borderType = .noBorder
        sv.translatesAutoresizingMaskIntoConstraints = false
        tableCard.addSubview(sv)
        tableCard.addSubview(emptyState)
        NSLayoutConstraint.activate([
            sv.topAnchor.constraint(equalTo: tableCard.topAnchor),
            sv.bottomAnchor.constraint(equalTo: tableCard.bottomAnchor),
            sv.leadingAnchor.constraint(equalTo: tableCard.leadingAnchor),
            sv.trailingAnchor.constraint(equalTo: tableCard.trailingAnchor),
            emptyState.topAnchor.constraint(equalTo: tableCard.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: tableCard.bottomAnchor),
            emptyState.leadingAnchor.constraint(equalTo: tableCard.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: tableCard.trailingAnchor),
        ])

        copySel.target = self; copySel.action = #selector(copySelectedAction)
        delSel.target = self; delSel.action = #selector(deleteSelected)
        delAll.target = self; delAll.action = #selector(deleteAll)
        let bottom = NSStackView(views: [delAll, NSView(), copySel, delSel])
        bottom.orientation = .horizontal
        bottom.alignment = .centerY
        bottom.spacing = LT.Space.md

        let views: [NSView] = [header, toolbar, tableCard, bottom]
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = LT.Space.lg
        stack.setCustomSpacing(LT.Space.xxl, after: header)
        stack.translatesAutoresizingMaskIntoConstraints = false
        tableCard.setContentHuggingPriority(.defaultLow, for: .vertical)
        tableCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        for v in views { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 32),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -28),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),
        ])
        w.contentView = content
        window = w
        let handleHistoryUpdate: (Notification) -> Void = { [weak self] note in
            let refresh = {
                guard let self, self.window?.isVisible == true else { return }
                if let sender = note.object as? History, sender !== self.history { return }
                self.reloadRows()
            }
            if Thread.isMainThread { refresh() } else { DispatchQueue.main.async(execute: refresh) }
        }
        historyObservers = [
            NotificationCenter.default.addObserver(forName: .historyChanged, object: nil, queue: nil, using: handleHistoryUpdate),
            NotificationCenter.default.addObserver(forName: .historySynced, object: nil, queue: nil, using: handleHistoryUpdate),
        ]
    }

    private func appName(_ id: String?) -> String {
        guard let id else { return "–" }
        if let n = appNames[id] { return n }
        let n = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
            .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? id
        appNames[id] = n
        return n
    }

    private func reloadRows() {
        guard history.ensureLoaded() else {
            rows = []
            table.deselectAll(nil)
            table.reloadData()
            table.enclosingScrollView?.isHidden = true
            countLabel.stringValue = "Unavailable"
            emptyState.update(
                symbol: "exclamationmark.triangle",
                title: "Couldn’t read saved writing",
                message: "LocalType couldn’t read your saved writing. Recording is paused until it can be read.",
                actionTitle: "Try again",
                action: { [weak self] in self?.reloadRows() })
            emptyState.isHidden = false
            updateActions()
            return
        }
        let selectedEntries = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil })
        let q = search.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        rows = history.entries.reversed().filter { q.isEmpty || $0.text.lowercased().contains(q) || appName($0.app).lowercased().contains(q) }
        table.reloadData()
        let preserved = IndexSet(rows.indices.filter { selectedEntries.contains(rows[$0]) })
        if preserved.isEmpty {
            table.deselectAll(nil)
        } else {
            table.selectRowIndexes(preserved, byExtendingSelection: false)
        }
        let total = history.count
        countLabel.stringValue = q.isEmpty
            ? "\(rows.count) \(rows.count == 1 ? "text" : "texts")"
            : "\(rows.count) of \(total) \(total == 1 ? "text" : "texts")"
        let isEmpty = rows.isEmpty
        table.enclosingScrollView?.isHidden = isEmpty
        emptyState.isHidden = !isEmpty
        if isEmpty {
            if total == 0 {
                if Settings.recordWriting {
                    emptyState.update(symbol: "tray", title: "Nothing recorded yet",
                                      message: "Finished sentences you write will appear here.",
                                      actionTitle: nil, action: nil)
                } else {
                    emptyState.update(symbol: "pause.circle", title: "Recording is off",
                                      message: "Turn on “Record your writing” in Settings → Personalization to let suggestions learn your phrasing.",
                                      actionTitle: "Open Personalization Settings",
                                      action: { SettingsWindow.shared.show(page: "Personalization") })
                }
            } else {
                emptyState.update(symbol: "magnifyingglass", title: "No texts match your search",
                                  message: "No recorded texts match “\(search.stringValue.trimmingCharacters(in: .whitespaces))”.",
                                  actionTitle: "Clear search",
                                  action: { [weak self] in
                                      guard let self else { return }
                                      self.search.stringValue = ""
                                      self.reloadRows()
                                      self.window?.makeFirstResponder(self.search)
                                  })
            }
        }
        updateActions()
    }

    private func updateActions() {
        let hasSelection = !table.selectedRowIndexes.isEmpty
        copySel.isEnabled = hasSelection
        delSel.isEnabled = hasSelection
        delAll.isEnabled = history.count > 0
    }

    func controlTextDidChange(_ obj: Notification) { reloadRows() }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tv: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        let e = rows[row]
        let id = col?.identifier.rawValue ?? "text"
        let text: String
        let font: NSFont
        let color: NSColor
        switch id {
        case "date":
            text = dateFormat.string(from: e.date)
            font = LT.Text.numeric(12)
            color = LT.Palette.inkMuted
        case "app":
            text = appName(e.app)
            font = LT.Text.body
            color = LT.Palette.inkMuted
        default:
            text = e.text.replacingOccurrences(of: "\n", with: " ")
            font = LT.Text.body
            color = LT.Palette.ink
        }
        let label = ltLabel(text, font: font, color: color)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = e.text
        let cell = NSTableCellView()
        cell.textField = label
        cell.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateActions() }

    func selectRows(_ indexes: IndexSet) {
        table.selectRowIndexes(indexes, byExtendingSelection: false)
        updateActions()
    }

    func selectedTextForCopy() -> String? {
        let selected = table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].text : nil }
        return selected.isEmpty ? nil : selected.joined(separator: "\n")
    }

    @discardableResult
    func copySelected(to pasteboard: NSPasteboard = .general) -> String? {
        guard let text = selectedTextForCopy() else { return nil }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return text
    }

    @objc private func copySelectedAction(_ sender: Any?) { _ = copySelected() }

    @objc func deleteSelected() {
        let sel = table.selectedRowIndexes.map { rows[$0] }
        guard !sel.isEmpty else { return }
        if !history.delete(sel) { Self.showDeleteFailure() }
        reloadRows()
    }

    @objc private func deleteAll() {
        let a = NSAlert()
        a.messageText = "Delete all recorded writing?"
        a.informativeText = "This removes the local history used for personalization. It can't be undone."
        a.addButton(withTitle: "Delete"); a.addButton(withTitle: "Cancel")
        if a.runModal() == .alertFirstButtonReturn {
            if !history.deleteAll() { Self.showDeleteFailure() }
            reloadRows()
        }
    }

    static func showDeleteFailure() {
        let alert = NSAlert()
        alert.messageText = "Could not delete saved writing"
        alert.informativeText = "LocalType could not save the change. Check your disk space and Keychain access. Then try again."
        alert.runModal()
    }
}
