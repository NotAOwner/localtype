import Foundation

/// On-disk locations, plus a one-time move of data written by builds that still used the old name.
enum AppPaths {
    static let support: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // LOCALTYPE_SUPPORT_DIR lets self-tests use a scratch folder instead of the real data.
        let dir = ProcessInfo.processInfo.environment["LOCALTYPE_SUPPORT_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? base.appendingPathComponent("LocalType", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// Moves history out of the pre-rename folder and copies old preferences.
    /// Safe to call on every launch.
    static func migrateLegacyData() {
        // A scratch destination must never pull in the user's real history or models.
        guard ProcessInfo.processInfo.environment["LOCALTYPE_SUPPORT_DIR"] == nil,
              CommandLine.arguments.dropFirst().first?.hasPrefix("--selftest") != true else { return }
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let old = base.appendingPathComponent("Cotypist", isDirectory: true)
        if fm.fileExists(atPath: old.path) {
            let oldHistory = old.appendingPathComponent("history.json")
            let newHistory = support.appendingPathComponent("history.json")
            if fm.fileExists(atPath: oldHistory.path), !fm.fileExists(atPath: newHistory.path) {
                try? fm.moveItem(at: oldHistory, to: newHistory)
            }
        }

        let d = UserDefaults.standard
        if !d.bool(forKey: "migratedLegacyDefaults") {
            if let legacy = UserDefaults(suiteName: "local.cotypist.clone")?.persistentDomain(forName: "local.cotypist.clone") {
                for (k, v) in legacy where d.object(forKey: k) == nil && !k.hasPrefix("NS") { d.set(v, forKey: k) }
            }
            d.set(true, forKey: "migratedLegacyDefaults")
        }
    }
}
