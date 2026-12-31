import AppKit

final class ModelsWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    static let shared = ModelsWindow()

    private var window: NSWindow?
    private let table = NSTableView()
    private let installedCard = CardView()
    private let emptyState = EmptyStateView(
        symbol: "tray",
        title: "No models installed",
        message: "Download a model below, or import a .litertlm file from this Mac.")
    private let picker = NSPopUpButton()
    private let download = ltButton("Download")
    private let cancel = ltButton("Cancel")
    private let useBtn = ltButton("Use selected", primary: true)
    private let delBtn = ltButton("Delete selected", destructive: true)
    private let importBtn = ltButton("Import model…")
    private let bar = NSProgressIndicator()
    private let progressRow = NSStackView()
    private let progressLabel = NSTextField(labelWithString: "0%")
    private let status = InlineNotice()
    private var statusText = ""
    private var models: [InstalledModel] = []
    private var importing = false
    private let store = ModelStore.shared
    private var modelObserver: NSObjectProtocol?

    deinit {
        if let modelObserver { NotificationCenter.default.removeObserver(modelObserver) }
    }

    /// Called whenever the model list or active model may have changed.
    var onChange: (() -> Void)?

    func prepare() -> NSWindow? {
        if window == nil { build() } else { refresh() }
        return window
    }

    func show() {
        guard let window = prepare() else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 670),
                         styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = "LocalType Models"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isMovableByWindowBackground = true
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.minSize = NSSize(width: 600, height: 640)
        LT.styleWindow(w)
        w.center()

        // Header
        let badge = BadgeView(symbol: "cpu", tone: .accent, size: 38)
        let title = ltLabel("Models", font: LT.Text.display)
        let blurb = ltLabel("Models run on the Apple Neural Engine. Downloaded files stay on this Mac.",
                            font: LT.Text.callout, color: LT.Palette.inkMuted, wraps: true)
        let titles = NSStackView(views: [title, blurb])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = LT.Space.xs
        let header = NSStackView(views: [badge, titles])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = LT.Space.lg

        // Installed models table with a quiet header row.
        let activeCol = NSTableColumn(identifier: .init("active"))
        activeCol.title = ""
        activeCol.width = 30
        activeCol.minWidth = 30
        activeCol.maxWidth = 30
        activeCol.headerCell = ltHeaderCell("")
        let nameCol = NSTableColumn(identifier: .init("name"))
        nameCol.title = "Model"
        nameCol.width = 430
        nameCol.minWidth = 160
        nameCol.headerCell = ltHeaderCell("Model")
        let sizeCol = NSTableColumn(identifier: .init("size"))
        sizeCol.title = "Size"
        sizeCol.width = 96
        sizeCol.minWidth = 96
        sizeCol.maxWidth = 96
        sizeCol.headerCell = ltHeaderCell("Size", alignment: .right)
        for column in [activeCol, nameCol, sizeCol] { table.addTableColumn(column) }
        let headerView = NSTableHeaderView(frame: NSRect(x: 0, y: 0, width: 10, height: 28))
        table.headerView = headerView
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 36
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.style = .plain
        table.backgroundColor = .clear
        table.gridStyleMask = []
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.setAccessibilityLabel("Installed models")
        let sv = NSScrollView()
        sv.documentView = table
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.drawsBackground = false
        sv.borderType = .noBorder
        sv.translatesAutoresizingMaskIntoConstraints = false
        installedCard.addSubview(sv)
        installedCard.addSubview(emptyState)
        NSLayoutConstraint.activate([
            sv.topAnchor.constraint(equalTo: installedCard.topAnchor),
            sv.bottomAnchor.constraint(equalTo: installedCard.bottomAnchor),
            sv.leadingAnchor.constraint(equalTo: installedCard.leadingAnchor),
            sv.trailingAnchor.constraint(equalTo: installedCard.trailingAnchor),
            installedCard.heightAnchor.constraint(equalToConstant: 190),
            emptyState.topAnchor.constraint(equalTo: installedCard.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: installedCard.bottomAnchor),
            emptyState.leadingAnchor.constraint(equalTo: installedCard.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: installedCard.trailingAnchor),
        ])

        useBtn.target = self; useBtn.action = #selector(useSelected)
        delBtn.target = self; delBtn.action = #selector(deleteSelected)
        importBtn.target = self; importBtn.action = #selector(importFile)
        let rowBtns = NSStackView(views: [importBtn, NSView(), delBtn, useBtn])
        rowBtns.orientation = .horizontal
        rowBtns.alignment = .centerY
        rowBtns.spacing = LT.Space.md

        // Download controls
        picker.addItems(withTitles: ModelStore.catalog.map(\.title))
        picker.font = LT.Text.body
        picker.controlSize = .regular
        picker.setContentHuggingPriority(.defaultLow, for: .horizontal)
        picker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        picker.setAccessibilityLabel("Model to download")
        download.target = self; download.action = #selector(startDownload)
        cancel.target = self; cancel.action = #selector(cancelDownload)
        cancel.isHidden = true
        cancel.setAccessibilityLabel("Cancel download")
        let downloadRow = NSStackView(views: [picker, download, cancel])
        downloadRow.orientation = .horizontal
        downloadRow.alignment = .centerY
        downloadRow.spacing = LT.Space.md

        bar.style = .bar
        bar.isIndeterminate = false
        bar.minValue = 0; bar.maxValue = 1
        bar.controlSize = .small
        progressLabel.font = LT.Text.numeric(12, weight: .medium)
        progressLabel.textColor = LT.Palette.inkMuted
        progressLabel.alignment = .right
        progressLabel.widthAnchor.constraint(equalToConstant: 42).isActive = true
        progressLabel.setAccessibilityLabel("Download progress")
        progressRow.orientation = .horizontal
        progressRow.alignment = .centerY
        progressRow.spacing = LT.Space.md
        progressRow.addArrangedSubview(bar)
        progressRow.addArrangedSubview(progressLabel)
        bar.setContentHuggingPriority(.defaultLow, for: .horizontal)
        progressRow.isHidden = true

        let downloadHint = ltLabel("Models download over the network and are saved only on this Mac.",
                                   font: LT.Text.callout, color: LT.Palette.inkMuted, wraps: true)
        let downloadStack = NSStackView(views: [downloadRow, progressRow, downloadHint])
        downloadStack.orientation = .vertical
        downloadStack.alignment = .leading
        downloadStack.spacing = LT.Space.lg
        downloadStack.translatesAutoresizingMaskIntoConstraints = false
        let dlCard = CardView()
        dlCard.addSubview(downloadStack)
        NSLayoutConstraint.activate([
            downloadStack.topAnchor.constraint(equalTo: dlCard.topAnchor, constant: LT.Space.xl),
            downloadStack.bottomAnchor.constraint(equalTo: dlCard.bottomAnchor, constant: -LT.Space.xl),
            downloadStack.leadingAnchor.constraint(equalTo: dlCard.leadingAnchor, constant: LT.Space.xl),
            downloadStack.trailingAnchor.constraint(equalTo: dlCard.trailingAnchor, constant: -LT.Space.xl),
            downloadRow.widthAnchor.constraint(equalTo: downloadStack.widthAnchor),
            progressRow.widthAnchor.constraint(equalTo: downloadStack.widthAnchor),
            downloadHint.widthAnchor.constraint(equalTo: downloadStack.widthAnchor),
        ])

        func heading(_ text: String) -> NSView {
            let l = ltLabel(text, font: LT.Text.heading)
            let wrap = NSStackView(views: [l])
            wrap.orientation = .horizontal
            wrap.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 0)
            return wrap
        }
        let installedHeader = heading("Installed")
        let downloadHeader = heading("Download a model")

        let views: [NSView] = [header, installedHeader, installedCard, rowBtns, downloadHeader, dlCard, status]
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = LT.Space.md
        stack.setCustomSpacing(LT.Space.xxl, after: header)
        stack.setCustomSpacing(LT.Space.xxl, after: rowBtns)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for v in views { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 32),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -28),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -24),
        ])
        w.contentView = content
        window = w
        modelObserver = NotificationCenter.default.addObserver(forName: .localModelChanged, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.window != nil else { return }
            self.reloadInstalledList()
        }
        refresh()
    }

    private func reloadInstalledList() {
        models = store.list()
        table.reloadData()
        let isEmpty = models.isEmpty
        table.enclosingScrollView?.isHidden = isEmpty
        emptyState.isHidden = !isEmpty
        updateActions()
        refreshPrimary()
    }

    private func setStatus(_ text: String, kind: StatusKind) {
        statusText = text
        status.set(text, kind: kind)
    }

    private func idleStatus() -> String {
        models.isEmpty ? "Download a Core AI model or import a .litertlm file to get started."
                       : "Select an installed model to make it active."
    }

    private func refresh(_ message: String? = nil, kind: StatusKind = .ok) {
        models = store.list()
        table.reloadData()
        let isEmpty = models.isEmpty
        table.enclosingScrollView?.isHidden = isEmpty
        emptyState.isHidden = !isEmpty
        if let message {
            setStatus(message, kind: kind)
        } else if !store.isBusy && !importing {
            setStatus(idleStatus(), kind: .neutral)
        }
        updateActions()
        refreshPrimary()
    }

    private func refreshPrimary() {
        let hasModels = !models.isEmpty
        useBtn.bezelColor = hasModels ? LT.Palette.accent : nil
        useBtn.keyEquivalent = hasModels ? "\r" : ""
        download.bezelColor = hasModels ? nil : LT.Palette.accent
        download.keyEquivalent = hasModels ? "" : "\r"
    }

    private func updateActions() {
        let hasSelection = selected != nil
        let busy = store.isBusy || importing
        delBtn.isEnabled = hasSelection && !busy
        useBtn.isEnabled = hasSelection && !busy
        importBtn.isEnabled = !busy
        download.isEnabled = !busy
    }

    func numberOfRows(in tableView: NSTableView) -> Int { models.count }

    func tableView(_ tv: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        let m = models[row]
        let id = col?.identifier.rawValue ?? ""
        let cell = NSTableCellView()
        if id == "active" {
            guard store.activeName == m.name else { return cell }
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            let img = NSImageView(image: NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Active model")?
                .withSymbolConfiguration(config) ?? NSImage())
            img.contentTintColor = LT.Palette.accentText
            img.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(img)
            NSLayoutConstraint.activate([
                img.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                img.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                img.widthAnchor.constraint(equalToConstant: 16),
                img.heightAnchor.constraint(equalToConstant: 16),
            ])
            return cell
        }
        let active = store.activeName == m.name
        let text: String
        if id == "size" {
            text = m.size > 0 ? ByteCountFormatter.string(fromByteCount: m.size, countStyle: .file) : ""
        } else {
            text = m.name
        }
        let label = ltLabel(text, font: id == "size" ? LT.Text.numeric(12) : (active ? LT.Text.bodyEmphasis : LT.Text.body),
                            color: id == "size" ? LT.Palette.inkMuted : LT.Palette.ink, alignment: id == "size" ? .right : .left)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = id == "size" ? .byTruncatingTail : .byTruncatingMiddle
        label.toolTip = m.name
        cell.textField = label
        cell.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: id == "size" ? 0 : 6),
            label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: id == "size" ? -6 : -6),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateActions() }

    private var selected: InstalledModel? {
        table.selectedRow >= 0 && table.selectedRow < models.count ? models[table.selectedRow] : nil
    }

    // MARK: Actions

    @objc private func useSelected() {
        guard let m = selected else { return }
        store.activeName = m.name
        refresh("Using \(m.name).", kind: .ok)
    }

    @objc private func deleteSelected() {
        guard let m = selected else { return }
        let a = NSAlert()
        a.messageText = "Delete \(m.name)?"
        a.informativeText = "This removes the model files from disk. You can download it again later."
        a.addButton(withTitle: "Delete"); a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        do {
            let active = store.activeName
            try store.delete(m.name)
            refresh("Deleted \(m.name).", kind: .ok)
            if active == store.activeName { onChange?() }
        } catch {
            setStatus(error.localizedDescription, kind: .error)
            updateActions()
        }
    }

    @objc private func importFile() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = false
        p.canChooseDirectories = false
        p.message = "Choose a Core AI .litertlm model file"
        guard p.runModal() == .OK, let url = p.url else { return }
        guard url.pathExtension.lowercased() == "litertlm" else {
            setStatus("Choose a .litertlm model.", kind: .error)
            return
        }
        guard !store.isBusy, !importing else { return }
        importing = true
        setStatus("Copying \(url.lastPathComponent)…", kind: .working)
        updateActions()
        DispatchQueue.global().async {
            let err = ModelStore.shared.importFile(url)
            DispatchQueue.main.async {
                self.importing = false
                if let err {
                    self.setStatus(err, kind: .error)
                    self.updateActions()
                    return
                }
                self.didInstall(url.lastPathComponent)
                self.refresh("Imported \(url.lastPathComponent).", kind: .ok)
            }
        }
    }

    private func didInstall(_ name: String) {
        // Choosing the first model already posts localModelChanged. Reload once on a replacement, too.
        if ModelStore.installedURL(for: store.activeName) == nil { store.activeName = name }
        else { onChange?() }
    }

    @objc private func startDownload() {
        let index = picker.indexOfSelectedItem
        guard ModelStore.catalog.indices.contains(index), !store.isBusy, !importing else { return }
        let entry = ModelStore.catalog[index]
        cancel.isHidden = false
        progressRow.isHidden = false
        bar.isIndeterminate = false
        bar.doubleValue = 0
        progressLabel.stringValue = "0%"
        setStatus("Starting download…", kind: .working)
        store.download(entry) { [weak self] message, fraction in
            guard let self else { return }
            if let fraction {
                self.bar.stopAnimation(nil)
                self.bar.isIndeterminate = false
                self.bar.doubleValue = fraction
                self.progressLabel.stringValue = "\(Int((fraction * 100).rounded()))%"
            } else {
                self.bar.isIndeterminate = true
                self.bar.startAnimation(nil)
                self.progressLabel.stringValue = "…"
            }
            self.cancel.isHidden = self.store.isInstalling
            self.setStatus(message, kind: .working)
        } done: { [weak self] error in
            guard let self else { return }
            if let error {
                let kind: StatusKind = error == "Download cancelled." ? .neutral : .error
                self.endDownload(error, kind: kind)
                if error == "Download cancelled." { self.setStatus(self.idleStatus(), kind: .neutral) }
                return
            }
            self.didInstall(entry.file)
            self.endDownload("Downloaded \(entry.title).", kind: .ok)
            self.refresh(self.statusText, kind: .ok)
        }
        updateActions()
    }

    private func endDownload(_ message: String, kind: StatusKind = .neutral) {
        cancel.isHidden = true
        progressRow.isHidden = true
        bar.stopAnimation(nil)
        bar.isIndeterminate = false
        setStatus(message, kind: kind)
        updateActions()
    }

    @objc private func cancelDownload() { store.cancelDownload() }
}
