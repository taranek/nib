import Foundation

/// The fast grammar engine: a separate server program with its own fine-tuned
/// model, for the live underlines only. Off by default. It is used when
/// `defaults write loco fastUnderlines -bool true` (or LOCO_FAST_UNDERLINES=1)
/// is set and `Nib/fast-grammar` in Application Support holds all three files.
struct FastGrammar {
    static let port = 18070
    let server: String
    let model: String
    /// The instruction the model was trained on; the server refuses any other.
    let prompt: String

    static func installed() -> FastGrammar? {
        guard UserDefaults.standard.bool(forKey: "fastUnderlines")
                || ProcessInfo.processInfo.environment["LOCO_FAST_UNDERLINES"] == "1" else { return nil }
        let dir = LLMPaths.supportDir.appendingPathComponent("fast-grammar", isDirectory: true)
        let server = dir.appendingPathComponent("server").path
        let model = dir.appendingPathComponent("nib-grammar.gguf").path
        guard FileManager.default.isExecutableFile(atPath: server),
              FileManager.default.fileExists(atPath: model),
              let prompt = try? String(contentsOf: dir.appendingPathComponent("prompt.txt"), encoding: .utf8)
        else { return nil }
        return FastGrammar(server: server, model: model,
                           prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// A word the engine expects to change, reported before the correction itself.
struct EarlyMark {
    let range: NSRange   // in the sentence as sent
    let was: String      // the piece of text it disagrees with
    let now: String      // what it would write there

    /// The marks in a stream event; nil if it isn't a preview.
    static func parse(_ event: Data) -> [EarlyMark]? {
        guard let root = try? JSONSerialization.jsonObject(with: event) as? [String: Any],
              let preview = root["preview"] as? [String: Any],
              let marks = preview["marks"] as? [[String: Any]] else { return nil }
        return marks.compactMap { m in
            guard let start = m["start"] as? Int, let end = m["end"] as? Int, end > start,
                  let was = m["was"] as? String, let now = m["now"] as? String else { return nil }
            return EarlyMark(range: NSRange(location: start, length: end - start), was: was, now: now)
        }
    }

    /// The first mark that will survive the checks a finished correction goes
    /// through. Only one per sentence: later marks are judged as if the first
    /// mistake were still there, and about one in six turns out wrong.
    static func first(of marks: [EarlyMark], in sentence: String) -> NSRange? {
        let ns = sentence as NSString
        return marks.first { m in
            guard NSMaxRange(m.range) <= ns.length else { return false }
            let word = ns.substring(with: m.range)
            let was = plain(m.was), now = plain(m.now)
            if was == now || KnownWords.contains(word) { return false }
            // "That's" -> "That is" is put back afterwards.
            if was.hasPrefix("'") { return false }
            // A capital or full stop the writer left off is not a mistake.
            let opener = plain(word).lowercased()
            if m.range.location == 0, opener != "i", !opener.hasPrefix("i'") {
                let a = was.lowercased(), b = now.lowercased()
                if !a.isEmpty, !b.isEmpty, a.hasPrefix(b) || b.hasPrefix(a) { return false }
            }
            let ending = CharacterSet(charactersIn: ".!?\"}")
            if was.contains("\""), (was + now).unicodeScalars.allSatisfy(ending.contains) { return false }
            return true
        }?.range
    }

    private static func plain(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
    }
}
