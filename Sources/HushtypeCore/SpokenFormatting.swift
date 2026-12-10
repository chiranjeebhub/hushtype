import Foundation

/// Turns spoken layout commands into the characters they name: "new line", "new paragraph", and
/// "open quote … close quote".
///
/// A command only counts at a phrase boundary, at the start of the text or right after a
/// punctuation mark ("Thanks, new line, Sam" or "Thanks. New paragraph. Sam"), so everyday
/// speech like "a new line of products" stays as it is. Quotes only count as a pair, so a lone
/// "close quote" in a sentence about stock prices is left alone.
public enum SpokenFormatting {
    /// Says whether `text` holds anything this would change, cheaply, before doing the work.
    public static func mentionsCommand(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("new line") || lower.contains("newline") || lower.contains("new paragraph")
            || lower.contains("open quote")
    }

    public static func apply(_ text: String) -> String {
        guard mentionsCommand(text) else { return text }
        var result = applyBreaks(text)
        result = applyQuotes(result)
        return result
    }

    // MARK: Line breaks

    /// Boundary, then the command, then any punctuation the transcriber or polisher put after it.
    private static let breakPattern = try! NSRegularExpression(
        pattern: #"(^|[.,;:!?…]["”’)]?)[ \t]*\b(new[ -]?line|new paragraph)\b[.,;:!?…]*[ \t]*"#,
        options: [.caseInsensitive, .anchorsMatchLines])

    private static func applyBreaks(_ text: String) -> String {
        var result = text
        // Work backwards so earlier ranges stay valid.
        let matches = breakPattern.matches(in: result, range: NSRange(result.startIndex..., in: result))
        for match in matches.reversed() {
            guard let whole = Range(match.range, in: result),
                  let boundary = Range(match.range(at: 1), in: result),
                  let command = Range(match.range(at: 2), in: result) else { continue }
            let isParagraph = result[command].lowercased().hasSuffix("paragraph")
            // Keep the comma or full stop before the command ("Hi Sam," stays "Hi Sam,").
            let kept = String(result[boundary])
            result.replaceSubrange(whole, with: kept + (isParagraph ? "\n\n" : "\n"))
        }
        return capitalizeAfterBreaks(result)
    }

    /// A new line starts with a capital, like the start of any sentence.
    private static func capitalizeAfterBreaks(_ text: String) -> String {
        var characters = Array(text)
        var afterBreak = false
        for index in characters.indices {
            let character = characters[index]
            if character == "\n" {
                afterBreak = true
            } else if afterBreak, character.isLetter {
                characters[index] = Character(character.uppercased())
                afterBreak = false
            } else if !character.isWhitespace {
                afterBreak = false
            }
        }
        return String(characters)
    }

    // MARK: Quotes

    private static let quotePattern = try! NSRegularExpression(
        pattern: #"\bopen quote\b[.,;:]*\s*(.*?)[\s,;:]*\b(?:close|end|unquote) quote\b|\bopen quote\b[.,;:]*\s*(.*?)[\s,;:]*\bunquote\b"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators])

    private static func applyQuotes(_ text: String) -> String {
        var result = text
        let matches = quotePattern.matches(in: result, range: NSRange(result.startIndex..., in: result))
        for match in matches.reversed() {
            guard let whole = Range(match.range, in: result) else { continue }
            let innerRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            guard let inner = Range(innerRange, in: result) else { continue }
            let quoted = result[inner].trimmingCharacters(in: .whitespaces)
            guard !quoted.isEmpty else { continue }
            result.replaceSubrange(whole, with: "\"" + quoted + "\"")
        }
        return result
    }
}
