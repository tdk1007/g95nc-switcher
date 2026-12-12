import Foundation

/// Takes personal details out of text people paste into bug reports: serial numbers, full display UUIDs, web
/// addresses (a webhook's is a secret), what scenes run, the home folder, the user's and the computer's name.
public enum Redact {
    public static func text(_ s: String, home: String = NSHomeDirectory(), user: String = NSUserName(),
                            computer: String? = nil) -> String {
        var t = s
        func sub(_ pattern: String, _ with: String) {
            t = t.replacingOccurrences(of: pattern, with: with, options: .regularExpression)
        }
        // "SerialNumber"=123, "alphanumericSerial" : "ABC", Serial Number: ABC 123
        sub(#"(?im)("[^"\n]*serial[^"\n]*"\s*[=:]\s*)("[^"\n]*"|[^,}\s]+)"#, "$1<hidden>")
        sub(#"(?im)^([^"\n:]*serial[^"\n:]*:[ \t]*).+$"#, "$1<hidden>")
        // Thunderbolt and USB ids
        sub(#"(?im)^(\s*(?:UID|Domain UUID|Switch UID):[ \t]*).+$"#, "$1<hidden>")
        sub(#"([0-9A-Fa-f]{8})-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#, "$1")
        sub(#"(?m)(scene action: ).+$"#, "$1<hidden>")
        sub(#"https?://[^\s"]+"#, "<web address>")
        if home.count > 1 { t = t.replacingOccurrences(of: home, with: "~") }
        if let c = computer, c.count > 2 { t = t.replacingOccurrences(of: c, with: "<this Mac>") }
        if user.count > 2 { t = t.replacingOccurrences(of: user, with: "<user>") }
        return t
    }
}
