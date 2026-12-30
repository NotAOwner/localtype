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
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        migrateLegacyData(from: base.appendingPathComponent("Cotypist", isDirectory: true), to: support,
                          preferences: .standard) {
            let suite = "local.cotypist.clone"
            return UserDefaults(suiteName: suite)?.persistentDomain(forName: suite)
        }
    }

    static func migrateLegacyData(from old: URL, to destination: URL, preferences: UserDefaults,
                                  legacyPreferences: () -> [String: Any]?) {
        let fm = FileManager.default
        let source = old.appendingPathComponent("history.json")
        let target = destination.appendingPathComponent("history.json")
        // History opens the encrypted store first. Never leave an unused plaintext copy beside it.
        if !fm.fileExists(atPath: destination.appendingPathComponent("history.enc").path),
           !fm.fileExists(atPath: target.path),
           (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            try? fm.moveItem(at: source, to: target)
        }

        guard !preferences.bool(forKey: "migratedLegacyDefaults") else { return }
        for (key, value) in legacyPreferences() ?? [:] where !key.hasPrefix("NS") && preferences.object(forKey: key) == nil {
            preferences.set(value, forKey: key)
        }
        preferences.set(true, forKey: "migratedLegacyDefaults")
    }
}
