import AppKit

/// Daily usage numbers (local only): what LocalType typed for you each day, and in which app.
final class Stats {
    static let shared = Stats()

    struct Day: Codable { var completions = 0, words = 0, chars = 0, apps: [String: Int] = [:] }
    enum Metric: Int, CaseIterable { case words, completions, characters
        var title: String { ["Words", "Completions", "Characters"][rawValue] }
        func value(_ d: Day) -> Int { [d.words, d.completions, d.chars][rawValue] }
    }
    enum Grouping: Int, CaseIterable { case day, week, month
        var title: String { ["Day", "Week", "Month"][rawValue] }
    }

    private(set) var days: [String: Day] = [:]
    private let url: URL
    private static let keyFormat: DateFormatter = {
        let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian); f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"; return f
    }()

    init(directory: URL = AppPaths.support) {
        url = directory.appendingPathComponent("stats.json")
        if let d = try? Data(contentsOf: url), let v = try? JSONDecoder().decode([String: Day].self, from: d) { days = v }
    }

    private func save() {
        guard let d = try? JSONEncoder().encode(days) else { return }
        try? d.write(to: url, options: .atomic)
    }

    static func key(_ date: Date) -> String { keyFormat.string(from: date) }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).filter { $0.contains { $0.isLetter || $0.isNumber } }.count
    }

    /// Count all inserted text, but only one completion per chain of Tab presses.
    func record(_ text: String, app: String?, startingCompletion: Bool = true, at date: Date = Date()) {
        guard !text.isEmpty else { return }
        let k = Stats.key(date)
        var d = days[k] ?? Day()
        let words = Stats.wordCount(text)
        if startingCompletion { d.completions += 1 }
        d.words += words
        d.chars += text.count
        if let app { d.apps[app, default: 0] += words }
        days[k] = d
        save()
    }

    func reset() { days = [:]; save() }

    var today: Day { days[Stats.key(Date())] ?? Day() }

    /// Buckets for the last `span` days, oldest first: (bucket start, value).
    func series(span: Int, grouping: Grouping, metric: Metric) -> [(Date, Int)] {
        guard span > 0 else { return [] }
        let cal = Calendar.current
        let end = cal.startOfDay(for: Date())
        guard let start = cal.date(byAdding: .day, value: -(span - 1), to: end) else { return [] }
        var buckets: [(Date, Int)] = []
        var cursor = start
        while cursor <= end {
            let bucketStart: Date
            switch grouping {
            case .day: bucketStart = cursor
            case .week: bucketStart = cal.dateInterval(of: .weekOfYear, for: cursor)?.start ?? cursor
            case .month: bucketStart = cal.dateInterval(of: .month, for: cursor)?.start ?? cursor
            }
            let v = days[Stats.key(cursor)].map(metric.value) ?? 0
            if let last = buckets.last, last.0 == bucketStart { buckets[buckets.count - 1].1 += v } else { buckets.append((bucketStart, v)) }
            cursor = cal.date(byAdding: .day, value: 1, to: cursor)!
        }
        return buckets
    }

    /// Total and average per active day over the last `span` days.
    func summary(span: Int, metric: Metric) -> (total: Int, perActiveDay: Int, words: Int) {
        let s = series(span: span, grouping: .day, metric: metric)
        let words = series(span: span, grouping: .day, metric: .words).reduce(0) { $0 + $1.1 }
        let total = s.reduce(0) { $0 + $1.1 }
        let active = s.filter { $0.1 > 0 }.count
        return (total, active > 0 ? total / active : 0, words)
    }

    /// Top apps by accepted word count over the last `span` days, highest first.
    func topApps(span: Int, limit: Int = 5) -> [(bundleID: String, words: Int)] {
        guard span > 0, limit > 0 else { return [] }
        let cal = Calendar.current
        let end = cal.startOfDay(for: Date())
        guard let start = cal.date(byAdding: .day, value: -(span - 1), to: end) else { return [] }
        var totals: [String: Int] = [:]
        var cursor = start
        while cursor <= end {
            if let day = days[Stats.key(cursor)] {
                for (app, words) in day.apps where words > 0 {
                    totals[app, default: 0] += words
                }
            }
            cursor = cal.date(byAdding: .day, value: 1, to: cursor)!
        }
        return totals
            .sorted { $0.value > $1.value || ($0.value == $1.value && $0.key < $1.key) }
            .prefix(limit)
            .map { (bundleID: $0.key, words: $0.value) }
    }

    /// Typing time saved for `words`, as a range at 40 and 30 words per minute.
    static func timeSaved(words: Int) -> String {
        guard words > 0 else { return "–" }
        let lo = Double(words) / 40, hi = Double(words) / 30   // minutes
        if hi < 1.5 { return "≈\(Int((lo * 60).rounded()))–\(Int((hi * 60).rounded())) seconds" }
        if hi < 90 { return "≈\(Int(lo.rounded()))–\(Int(hi.rounded())) minutes" }
        return String(format: "≈%.1f–%.1f hours", lo / 60, hi / 60)
    }
}

/// Simple bar chart for the Statistics page.
final class BarChartView: NSView, NSViewToolTipOwner {
    var data: [(Date, Int)] = [] { didSet { needsDisplay = true; needsLayout = true } }
    var grouping: Stats.Grouping = .day
    /// What the bars count, for tooltips ("words", "completions", "characters").
    var unit = "words"
    private var tipIndex: [NSView.ToolTipTag: Int] = [:]

    override func layout() {
        super.layout()
        // One tooltip per bar slot (the whole column, so short bars are easy to hover).
        removeAllToolTips(); tipIndex = [:]
        guard !data.isEmpty, data.contains(where: { $0.1 > 0 }) else { return }
        let slot = bounds.width / CGFloat(data.count)
        for i in data.indices {
            let tag = addToolTip(NSRect(x: slot * CGFloat(i), y: 0, width: slot, height: bounds.height), owner: self, userData: nil)
            tipIndex[tag] = i
        }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        guard let i = tipIndex[tag], i < self.data.count else { return "" }
        let (date, value) = self.data[i]
        let f = DateFormatter()
        switch grouping {
        case .day: f.setLocalizedDateFormatFromTemplate("EEE d MMM")
        case .week: f.setLocalizedDateFormatFromTemplate("d MMM")
        case .month: f.setLocalizedDateFormatFromTemplate("MMMM yyyy")
        }
        let when = (grouping == .week ? "Week of " : "") + f.string(from: date)
        return "\(when): \(value) \(value == 1 ? String(unit.dropLast()) : unit)"
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 156) }

    override func draw(_ dirty: NSRect) {
        let labelH: CGFloat = 18, topPad: CGFloat = 18
        let plot = NSRect(x: 0, y: labelH, width: bounds.width, height: bounds.height - labelH - topPad)
        let maxV = max(data.map(\.1).max() ?? 0, 1)
        let attrs: [NSAttributedString.Key: Any] = [.font: LT.Text.numeric(10), .foregroundColor: LT.Palette.inkMuted]

        LT.Palette.hairline.setFill()
        NSRect(x: 0, y: labelH, width: bounds.width, height: 1).fill()
        guard !data.isEmpty else { return }
        if data.allSatisfy({ $0.1 == 0 }) {
            let note = "Nothing typed with LocalType in this period yet." as NSString
            let a: [NSAttributedString.Key: Any] = [.font: LT.Text.callout, .foregroundColor: LT.Palette.inkSubtle]
            let sz = note.size(withAttributes: a)
            note.draw(at: NSPoint(x: (bounds.width - sz.width) / 2, y: labelH + (plot.height - sz.height) / 2), withAttributes: a)
            return
        }
        let slot = plot.width / CGFloat(data.count)
        let barW = max(2, min(28, slot * 0.7))
        let barRadius = min(LT.Radius.keycap, barW / 2)
        for (i, (_, v)) in data.enumerated() where v > 0 {
            let h = plot.height * CGFloat(v) / CGFloat(maxV)
            let r = NSRect(x: plot.minX + slot * CGFloat(i) + (slot - barW) / 2, y: plot.minY, width: barW, height: max(2, h))
            LT.Palette.accent.setFill()
            NSBezierPath(roundedRect: r, xRadius: barRadius, yRadius: barRadius).fill()
        }
        // Max value at the top left, first and last bucket dates under the axis.
        ("\(maxV)" as NSString).draw(at: NSPoint(x: 0, y: bounds.height - topPad + 2), withAttributes: attrs)
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate(grouping == .month ? "MMM yyyy" : "d MMM")
        let first = f.string(from: data.first!.0) as NSString, last = f.string(from: data.last!.0) as NSString
        first.draw(at: NSPoint(x: 0, y: 1), withAttributes: attrs)
        let lw = last.size(withAttributes: attrs).width
        last.draw(at: NSPoint(x: bounds.width - lw, y: 1), withAttributes: attrs)
    }
}
