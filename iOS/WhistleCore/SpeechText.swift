import Foundation

// MARK: - Text for listening (the no-model fallback)
//
// What "read aloud" says when the on-device model can't be used (Speaker + OnDeviceAI fall back to
// this): the session's text with markdown, code, tables, URLs and paths taken out or named, cut at
// a sentence end to a listenable length. Also what the model's input is pre-cleaned with.

let speechFallbackLimit = 200

private func regexReplace(_ s: String, _ pattern: String, _ template: String) -> String {
    s.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
}

func plainSpeechText(_ text: String) -> String {
    var out: [String] = []
    var inFence = false
    for raw in text.components(separatedBy: .newlines) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("```") || line.hasPrefix("~~~") {
            if !inFence { out.append("（コードは省略）") }
            inFence.toggle()
            continue
        }
        if inFence { continue }
        if line.hasPrefix("|") {
            if out.last != "（表は省略）" { out.append("（表は省略）") }
            continue
        }
        var l = regexReplace(line, "^(#{1,6}\\s+|>\\s*|[-*+]\\s+|\\d+[.)]\\s+)", "")
        l = regexReplace(l, "!\\[([^\\]]*)\\]\\([^)]*\\)", "$1")          // images → alt
        l = regexReplace(l, "\\[([^\\]]+)\\]\\([^)]*\\)", "$1")           // links → their text
        l = regexReplace(l, "https?://[^\\s)）」]+", "リンク")
        // Absolute / home paths, and relative paths ending in a file name, are read as the file name.
        l = regexReplace(l, "(?<![\\w.])~?/(?:[^\\s/、。，）)」`]+/)+([^\\s/、。，）)」`]+)", "$1")
        l = regexReplace(l, "(?<![\\w./:])(?:[\\w.-]+/)+([\\w-]+\\.\\w+)", "$1")
        l = l.replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "").replacingOccurrences(of: "~~", with: "")
            .replacingOccurrences(of: "*", with: "")
        if !l.trimmingCharacters(in: .whitespaces).isEmpty { out.append(l) }
    }
    return regexReplace(out.joined(separator: " "), "\\s+", " ").trimmingCharacters(in: .whitespaces)
}

// At most `maxChars`, ending at the last sentence end that fits (。！？!? — or "." / "…" followed by a
// space or the end, so "5.5" isn't one). No sentence end in range: a hard cut marked with "…".
func truncateAtSentence(_ s: String, maxChars: Int) -> String {
    guard s.count > maxChars else { return s }
    let chars = Array(s)
    var end: Int?
    for i in 0..<maxChars {
        let c = chars[i]
        let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
        if "。！？!?".contains(c) || (".…".contains(c) && (next == nil || next!.isWhitespace)) { end = i }
    }
    if let end { return String(chars[...end]).trimmingCharacters(in: .whitespaces) }
    return String(chars[..<maxChars]) + "…"
}

func speechFallback(_ text: String) -> String {
    truncateAtSentence(plainSpeechText(text), maxChars: speechFallbackLimit)
}
