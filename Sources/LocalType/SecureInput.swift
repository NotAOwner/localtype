import AppKit
import Carbon.HIToolbox
import IOKit

/// Detects macOS Secure Input mode (password prompts, Terminal Secure Keyboard Entry, or an app holding a lock)
/// and resolves the owning app name so LocalType can pause cleanly and tell the user why macOS blocks keystrokes.
enum SecureInput {
    static var isEnabled: Bool { IsSecureEventInputEnabled() }

    /// Name of the app holding Secure Input, if macOS reports its PID in `IOConsoleUsers`.
    static var ownerName: String? {
        guard isEnabled, let pid = currentOwnerPID(), pid > 0 else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.localizedName
    }

    /// Returns nil when Secure Input is off, an app name when known, or "" when active with an unknown owner.
    static func activeOwner() -> String? {
        guard isEnabled else { return nil }
        return ownerName ?? ""
    }

    /// Extracts `kCGSSessionSecureInputPID` from IOKit's `IOConsoleUsers` array, preferring the active console user.
    static func ownerPID(in consoleUsers: Any?, currentUID: uid_t = getuid()) -> pid_t? {
        guard let users = consoleUsers as? [[String: Any]] else { return nil }
        func securePID(_ user: [String: Any]) -> pid_t? {
            guard let pid = (user["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value, pid > 0 else { return nil }
            return pid_t(pid)
        }
        let hasSessionMeta = users.contains { $0["kCGSSessionOnConsoleKey"] != nil || $0["kCGSSessionUserIDKey"] != nil }
        if hasSessionMeta {
            if let match = users.first(where: {
                ($0["kCGSSessionOnConsoleKey"] as? Bool) == true
                    && ($0["kCGSSessionUserIDKey"] as? NSNumber).map({ uid_t($0.uint32Value) == currentUID }) ?? true
                    && securePID($0) != nil
            }) {
                return securePID(match)
            }
            if let match = users.first(where: {
                ($0["kCGSSessionOnConsoleKey"] as? Bool) == true && securePID($0) != nil
            }) {
                return securePID(match)
            }
            if let match = users.first(where: {
                ($0["kCGSSessionUserIDKey"] as? NSNumber).map({ uid_t($0.uint32Value) == currentUID }) == true
                    && securePID($0) != nil
            }) {
                return securePID(match)
            }
            return nil
        }
        for user in users {
            if let pid = securePID(user) { return pid }
        }
        return nil
    }

    private static func currentOwnerPID() -> pid_t? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(root) }
        guard let property = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return ownerPID(in: property)
    }
}
