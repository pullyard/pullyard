import SwiftUI

enum CodeHighlighter {
    private static let cache = NSCache<NSString, Box>()
    private final class Box { let value: AttributedString; init(_ value: AttributedString) { self.value = value } }

    private static let keywords: Set<String> = [
        "func", "let", "var", "if", "else", "guard", "return", "for", "while", "in", "switch", "case", "default", "break", "continue",
        "struct", "class", "enum", "protocol", "extension", "import", "init", "self", "Self", "super", "static", "private", "fileprivate",
        "public", "internal", "final", "override", "mutating", "throws", "throw", "try", "catch", "do", "async", "await", "some", "any",
        "where", "is", "as", "nil", "true", "false", "defer", "typealias", "associatedtype", "inout", "weak", "unowned", "lazy",
        "function", "const", "new", "this", "typeof", "instanceof", "export", "from", "interface", "type", "implements", "extends",
        "null", "undefined", "void", "yield", "of", "delete", "def", "elif", "lambda", "pass", "None", "True", "False", "and", "or",
        "not", "with", "raise", "except", "finally", "global", "nonlocal", "fn", "mut", "pub", "impl", "trait", "use", "mod", "crate",
        "match", "loop", "package", "go", "chan", "select", "defer", "map", "range", "fun", "val", "when", "object", "companion",
        "then", "fi", "done", "esac", "echo", "export", "local", "function", "end", "elsif", "unless", "until", "module", "require"
    ]

    private static let hashComments: Set<String> = ["python", "py", "sh", "bash", "zsh", "shell", "ruby", "rb", "yaml", "yml", "toml", "perl", "r", "dockerfile", "make", "makefile"]

    private static let pattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<block>/\*[\s\S]*?\*/)|(?<line>//[^\n]*)|(?<hash>#[^\n]*)|(?<string>"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|`(?:\\.|[^`\\])*`)|(?<number>\b\d+(?:\.\d+)?\b)|(?<word>\b[A-Za-z_][A-Za-z0-9_]*\b)"#
    )

    static func highlight(_ code: String, language: String?) -> AttributedString {
        let lang = (language ?? "").lowercased()
        let key = "\(lang)|\(code)" as NSString
        if let hit = cache.object(forKey: key) { return hit.value }
        var result = AttributedString(code)
        guard code.count <= 30_000, let pattern, !["", "text", "txt", "plain", "diff", "markdown", "md", "log", "output"].contains(lang) else { return result }
        let hashAllowed = hashComments.contains(lang)
        let ns = code as NSString
        for match in pattern.matches(in: code, range: NSRange(location: 0, length: ns.length)) {
            let color: Color?
            if match.range(withName: "block").location != NSNotFound || match.range(withName: "line").location != NSNotFound {
                color = hashAllowed && match.range(withName: "line").location != NSNotFound ? nil : MobileTheme.muted
            } else if match.range(withName: "hash").location != NSNotFound {
                color = hashAllowed ? MobileTheme.muted : nil
            } else if match.range(withName: "string").location != NSNotFound {
                color = MobileTheme.green
            } else if match.range(withName: "number").location != NSNotFound {
                color = MobileTheme.amberInk
            } else if match.range(withName: "word").location != NSNotFound {
                let word = ns.substring(with: match.range)
                if keywords.contains(word) {
                    color = MobileTheme.violet
                } else if let first = word.first, first.isUppercase, word.count > 1 {
                    color = MobileTheme.accent
                } else {
                    color = nil
                }
            } else {
                color = nil
            }
            guard let color, let range = Range(match.range, in: code),
                  let lower = AttributedString.Index(range.lowerBound, within: result),
                  let upper = AttributedString.Index(range.upperBound, within: result) else { continue }
            result[lower..<upper].foregroundColor = color
        }
        cache.setObject(Box(result), forKey: key)
        return result
    }
}
