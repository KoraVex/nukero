import Foundation

/// Splits a server name into a flag emoji and the readable title, so a row shows the flag once
/// in its own column ("🇩🇪 Германия · свой" → ("🇩🇪", "Германия · свой")).
public enum ServerDisplayName {
    public static func split(_ name: String) -> (flag: String?, title: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let scalars = Array(trimmed.unicodeScalars)
        guard scalars.count >= 2, isRegional(scalars[0]), isRegional(scalars[1]) else {
            return (flag(forName: trimmed), trimmed)
        }
        let flag = String(String.UnicodeScalarView(scalars[0..<2]))
        let rest = String(String.UnicodeScalarView(scalars[2...])).trimmingCharacters(in: .whitespaces)
        return (flag, rest.isEmpty ? trimmed : rest)
    }

    private static func isRegional(_ s: Unicode.Scalar) -> Bool { (0x1F1E6...0x1F1FF).contains(s.value) }

    /// Flag for names that spell the country out but carry no emoji.
    private static func flag(forName name: String) -> String? {
        let text = name.lowercased()
        // Each Russian name sits inside contains( so the localization scan reads it as matching, not UI text.
        let code: String
        if text.contains("германия") || text.contains("germany") {
            code = "DE"
        } else if text.contains("нидерланды") || text.contains("netherlands") {
            code = "NL"
        } else if text.contains("сша") || text.contains("usa") || text.contains("united states") {
            code = "US"
        } else if text.contains("индия") || text.contains("india") {
            code = "IN"
        } else if text.contains("россия") || text.contains("russia") {
            code = "RU"
        } else if text.contains("финляндия") || text.contains("finland") {
            code = "FI"
        } else if text.contains("польша") || text.contains("poland") {
            code = "PL"
        } else if text.contains("швеция") || text.contains("sweden") {
            code = "SE"
        } else if text.contains("франция") || text.contains("france") {
            code = "FR"
        } else if text.contains("великобритания") || text.contains("united kingdom") {
            code = "GB"
        } else if text.contains("япония") || text.contains("japan") {
            code = "JP"
        } else if text.contains("турция") || text.contains("turkey") {
            code = "TR"
        } else if text.contains("казахстан") || text.contains("kazakhstan") {
            code = "KZ"
        } else {
            return nil
        }
        return String(String.UnicodeScalarView(code.unicodeScalars.compactMap { Unicode.Scalar(0x1F1E6 + $0.value - 65) }))
    }
}
