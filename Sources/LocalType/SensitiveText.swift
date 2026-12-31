import Foundation

/// Explicit credential formats can turn up in ordinary notes, browser forms and chat messages.
/// Apply the same exclusions before using text as context or learning from a sentence.
enum SensitiveText {
    private static let english = #"(?:password|passphrase|passcode|pin|otp|2fa|mfa|(?:verification|security|recovery|one[- ]time)\h+code)"#
    private static let spanish = #"(?:contraseña|clave\h+de\h+acceso|código\h+de\h+(?:verificación|acceso|seguridad|un\h+solo\h+uso))"#
    private static let labels = [
        english, spanish, #"authorization|pwd|api[-_ ]?key|client[-_ ]?secret|(?:access|refresh|auth|session)[-_ ]?token"#,
        #"mot\h+de\h+passe|passwort|senha|كلمة\h+المرور|ה?סיסמ[הא]"#,
    ].joined(separator: "|")
    private static let statements = [
        #"\#(english)\h+(?:is|was)"#, #"\#(spanish)\h+(?:es|fue)"#,
        #"mot\h+de\h+passe\h+est|passwort\h+ist|senha\h+é|password\h+è"#,
        #"كلمة\h+المرور\h+هي|ה?סיסמ[הא]\h+היא"#,
    ].joined(separator: "|")
    private static let tokens = [
        #"sk-[A-Za-z0-9_-]{16,}"#, #"gh[pousr]_[A-Za-z0-9]{20,}"#, #"github_pat_[A-Za-z0-9_]{20,}"#,
        #"(?:AKIA|ASIA)[0-9A-Z]{16}"#, #"xox[baprs]-[A-Za-z0-9-]{16,}"#,
        #"eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"#,
        #"(?i:bearer)\h+[A-Za-z0-9._~+/-]{20,}"#,
    ].joined(separator: "|")
    private static let pattern = try? NSRegularExpression(pattern: [
        #"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"#,
        #"(?:^|[^\p{L}\d])(?:\#(tokens))"#,
        // Underscores separate words in names such as SERVICE_API_KEY.
        #"(?i:(?:^|[^\p{L}\d])(?:\#(labels))["']?\h*[:=：])"#,
        #"(?i:\b(?:\#(statements))\b)"#,
    ].joined(separator: "|"))

    static func containsCredential(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        guard let pattern else { return true }
        let normalized = text.utf8.allSatisfy({ $0 < 0x80 }) ? text : text.precomposedStringWithCanonicalMapping
        return pattern.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)) != nil
    }

    /// A cursor or selection can split a label. The model also sees the parts separated by markers.
    static func containsCredential(before: String, selected: String = "", after: String) -> Bool {
        if selected.isEmpty && after.isEmpty { return containsCredential(before) }
        return containsCredential(before + selected + after) || containsCredential(after)
            || (!selected.isEmpty && containsCredential(selected + after)) || containsCredential(before)
    }
}
