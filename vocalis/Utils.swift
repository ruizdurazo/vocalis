// Utils.swift
import Foundation
import NaturalLanguage
import AppKit

struct Utils {
    /// Replaces line breaks with an ellipsis and space so local TTS gets a prosodic break
    /// after `sanitizeForSpeech` (which would otherwise collapse newlines into a single space).
    static func localTTSPauseMarkersForNewlines(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "\r\n", with: "\n")
        s = s.replacingOccurrences(of: "\r", with: "\n")
        let pause = "\u{2026} "
        return s.replacingOccurrences(of: "\n", with: pause)
    }

    /// Strips `*` (emphasis / bullets) and replaces `_` (emphasis / identifiers) with a space
    /// so Markdown is not spoken literally by local engines. Use before `sanitizeForSpeech`.
    static func localTTSStripMarkdownForSpeech(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "*", with: "")
        s = s.replacingOccurrences(of: "_", with: " ")
        return s
    }

    /// Markdown newline pause + strip for OmniVoice / Qwen3 / Supertonic (before `sanitizeForSpeech`).
    static func prepareTextForLocalEngines(_ text: String) -> String {
        let withPauses = localTTSPauseMarkersForNewlines(text)
        return localTTSStripMarkdownForSpeech(withPauses)
    }

    /// Removes a leading `>` from each line (Markdown blockquote) so TTS does not speak "greater than".
    static func stripLeadingGreaterThan(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "\r\n", with: "\n")
        s = s.replacingOccurrences(of: "\r", with: "\n")
        s = s
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { stripLeadingGreaterThanPrefix(String($0)) }
            .joined(separator: "\n")
        return stripLeadingGreaterThanPrefix(s)
    }

    /// If `text` starts with `>`, removes consecutive leading `>` markers and one following space.
    static func stripLeadingGreaterThanPrefix(_ text: String) -> String {
        var rest = String(text.drop(while: { $0 == " " || $0 == "\t" }))
        guard rest.hasPrefix(">") else { return text }
        while rest.hasPrefix(">") {
            rest.removeFirst()
        }
        if rest.hasPrefix(" ") || rest.hasPrefix("\t") {
            rest.removeFirst()
        }
        return rest
    }

    /// Removes / neutralizes characters Supertonic’s model rejects before they hit `validate_text`
    /// (unicode indexer). Common in pasted rich text:
    /// - **U+FFFC** OBJECT REPLACEMENT CHARACTER — embed placeholder (Word, PDF, browsers).
    /// - **U+FFFD** REPLACEMENT CHARACTER — invalid UTF-8 substitute.
    /// - **U+FEFF** BOM, zero-width / bidi format characters — often invisible but not in the TTS vocabulary.
    /// - **Emoji presentation** scalars (**U+FE0F**, **U+FE0E**) and **U+20E3** combining enclosing keycap (digit keycap emoji).
    /// - **Typographic quotes and dashes** (e.g. **U+201E „**) — not in the indexer; mapped to ASCII like
    ///   Supertonic’s own `_normalize_symbols`, which runs *after* validation on the server.
    /// - **Non-ASCII symbols** (e.g. **U+25B6 ▶**, emoji, geometric shapes) — replaced with a space;
    ///   ASCII symbols such as `$` and `+` are kept.
    static func sanitizeForSupertonic(_ text: String) -> String {
        var s = applySupertonicTypographicReplacements(text)
        s = s.replacingOccurrences(of: "\u{FFFC}", with: " ")
        s = s.replacingOccurrences(of: "\u{FFFD}", with: " ")
        s = s.replacingOccurrences(of: "\u{FEFF}", with: "")

        var out = String.UnicodeScalarView()
        out.reserveCapacity(s.unicodeScalars.count)
        for sc in s.unicodeScalars {
            switch supertonicScalarAction(sc) {
            case .keep:
                out.append(sc)
            case .drop:
                continue
            case .space:
                out.append(" ")
            }
        }

        return String(out)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private enum SupertonicScalarAction {
        case keep, drop, space
    }

    /// Per-scalar policy for Supertonic: drop invisible/format controls, space out symbols the model lacks.
    private static func supertonicScalarAction(_ sc: Unicode.Scalar) -> SupertonicScalarAction {
        if isSupertonicStrippedFormatScalar(sc) { return .drop }
        switch sc.properties.generalCategory {
        case .control:
            switch sc.value {
            case 0x09, 0x0A, 0x0D: return .space
            default: return .drop
            }
        case .surrogate, .unassigned, .privateUse:
            return .drop
        case .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
            return sc.value > 0x7F ? .space : .keep
        default:
            return .keep
        }
    }

    /// Maps punctuation Supertonic’s `UnicodeProcessor.validate_text` rejects to ASCII / spaces,
    /// aligned with `supertonic.core._SYMBOL_REPLACEMENTS` plus common low-9 / guillemet quotes.
    private static func applySupertonicTypographicReplacements(_ text: String) -> String {
        var s = text
        let pairs: [(String, String)] = [
            ("\u{2013}", "-"), ("\u{2011}", "-"), ("\u{2014}", "-"),
            ("\u{201C}", "\""), ("\u{201D}", "\""),
            ("\u{2018}", "'"), ("\u{2019}", "'"),
            ("\u{201E}", "\""), ("\u{201A}", "'"),
            ("\u{00AB}", "\""), ("\u{00BB}", "\""),
            ("\u{2039}", "'"), ("\u{203A}", "'"),
            ("\u{00B4}", "'"),
            ("\u{00AF}", " "),
            ("`", "'"),
            ("[", " "), ("]", " "), ("|", " "), ("/", " "), ("#", " "),
            ("\u{2192}", " "), ("\u{2190}", " ")
        ]
        for (from, to) in pairs {
            s = s.replacingOccurrences(of: from, with: to)
        }
        return s
    }

    private static func isSupertonicStrippedFormatScalar(_ sc: Unicode.Scalar) -> Bool {
        switch sc.value {
        case 0x00AD: return true // soft hyphen
        case 0x034F: return true // combining grapheme joiner
        case 0x061C: return true // arabic letter mark
        case 0x115F, 0x1160: return true // hangul fillers
        case 0x17B4, 0x17B5: return true // khmer invisible vowels
        case 0x180E: return true // mongolian vowel separator
        case 0x200B...0x200F: return true // ZWSP, ZWNJ, ZWJ, LRM, RLM, etc.
        case 0x202A...0x202E: return true // bidi embedding / override
        case 0x2060...0x2064: return true // word joiner, invisible plus, …
        case 0x2066...0x2069: return true // isolate / pop directional isolate
        case 0x20E3: return true // combining enclosing keycap (emoji digit keycaps, e.g. 1⃣)
        case 0xFE0E, 0xFE0F: return true // text / emoji presentation variation selectors (e.g. 1️⃣)
        case 0xFEFF: return true // BOM (defensive; often already removed)
        default: return false
        }
    }

    /// Sanitize captured text into plain speech-friendly content.
    ///
    /// This removes HTML-like tags (e.g. `<aside>`) that can disrupt native TTS,
    /// decodes common entities, and normalizes whitespace.
    static func sanitizeForSpeech(_ text: String) -> String {
        guard !text.isEmpty else { return text }

        var sanitized = text

        // Remove HTML comments first to avoid speaking hidden metadata.
        sanitized = replacingMatches(
            in: sanitized,
            pattern: "<!--[\\s\\S]*?-->",
            with: " "
        )

        // Remove opening/closing tags only when they look like real tags
        // (starts with a letter after optional '/'), so expressions like "1 < 2"
        // are left untouched.
        sanitized = replacingMatches(
            in: sanitized,
            pattern: "</?[A-Za-z][^>]*>",
            with: " "
        )

        sanitized = decodeHTMLEntities(in: sanitized)

        // Collapse whitespace while preserving sentence readability.
        sanitized = replacingMatches(
            in: sanitized,
            pattern: "\\s+",
            with: " "
        )

        return sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replacingMatches(in input: String, pattern: String, with replacement: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return input
        }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: replacement)
    }

    private static func decodeHTMLEntities(in input: String) -> String {
        let namedEntities: [String: String] = [
            "&amp;": "&",
            "&lt;": "<",
            "&gt;": ">",
            "&quot;": "\"",
            "&apos;": "'",
            "&#39;": "'",
            "&nbsp;": " ",
            "&ndash;": "-",
            "&mdash;": "-",
            "&hellip;": "..."
        ]

        var output = input
        for (entity, replacement) in namedEntities {
            output = output.replacingOccurrences(of: entity, with: replacement)
        }

        // Decode numeric entities such as &#8212; and &#x2014;.
        guard let regex = try? NSRegularExpression(pattern: "&#(\\d+);|&#x([0-9A-Fa-f]+);", options: []) else {
            return output
        }

        let matches = regex.matches(
            in: output,
            options: [],
            range: NSRange(output.startIndex..<output.endIndex, in: output)
        )

        for match in matches.reversed() {
            let wholeRange = match.range(at: 0)
            guard let wholeSwiftRange = Range(wholeRange, in: output) else { continue }

            let decimalRange = match.range(at: 1)
            let hexRange = match.range(at: 2)

            let scalarValue: UInt32?
            if decimalRange.location != NSNotFound, let swiftRange = Range(decimalRange, in: output) {
                scalarValue = UInt32(output[swiftRange], radix: 10)
            } else if hexRange.location != NSNotFound, let swiftRange = Range(hexRange, in: output) {
                scalarValue = UInt32(output[swiftRange], radix: 16)
            } else {
                scalarValue = nil
            }

            if let scalarValue, let scalar = UnicodeScalar(scalarValue) {
                output.replaceSubrange(wholeSwiftRange, with: String(Character(scalar)))
            }
        }

        return output
    }

    /// Split `text` into chunks along sentence boundaries, with optional limits.
    ///
    /// - Parameters:
    ///   - maxLength: Maximum character count per chunk (default 500).
    ///   - maxWords: Optional maximum word count per chunk. If provided, both limits are enforced.
    ///
    /// Notes:
    /// - This is a best-effort heuristic for TTS; it favors "nice" boundaries over perfect packing.
    /// - If a single sentence exceeds the limits, it is split on **whitespace** between words; only a
    ///   token with **no** whitespace that still exceeds `maxLength` is split by **character** count.
    static func chunkText(text: String, maxLength: Int = 500, maxWords: Int? = nil) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        func wordCount(_ s: String) -> Int {
            // Simple, fast approximation.
            s.split { $0.isWhitespace || $0.isNewline }.count
        }

        func splitByWords(_ s: String, maxWords: Int, maxLength: Int) -> [String] {
            // Splits a (possibly long) sentence into chunks on whitespace.
            let parts = s.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            if parts.isEmpty { return [] }
            var out: [String] = []
            out.reserveCapacity(max(1, parts.count / max(1, maxWords)))

            var curWords = 0
            var cur = ""

            for p in parts {
                let w = String(p)
                let candidate = cur.isEmpty ? w : "\(cur) \(w)"
                let nextWords = curWords + 1
                let wouldExceedWords = nextWords > maxWords
                let wouldExceedChars = candidate.count > maxLength

                if (!cur.isEmpty) && (wouldExceedWords || wouldExceedChars) {
                    out.append(cur)
                    cur = w
                    curWords = 1
                } else {
                    cur = candidate
                    curWords = nextWords
                }
            }

            if !cur.isEmpty { out.append(cur) }
            return out
        }

        let sentenceTokenizer = NLTokenizer(unit: .sentence)
        sentenceTokenizer.string = trimmed

        var chunks: [String] = []
        var currentChunk = ""
        var currentWords = 0

        func flushCurrent() {
            let t = currentChunk.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { chunks.append(t) }
            currentChunk = ""
            currentWords = 0
        }

        sentenceTokenizer.enumerateTokens(in: trimmed.startIndex..<trimmed.endIndex) { range, _ in
            let sentence = String(trimmed[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if sentence.isEmpty { return true }

            let sentenceWords = wordCount(sentence)
            let maxW = maxWords

            // If a single sentence is too large, split it by word boundaries.
            if sentence.count > maxLength || (maxW != nil && sentenceWords > maxW!) {
                flushCurrent()
                if let mw = maxW {
                    chunks.append(contentsOf: splitByWords(sentence, maxWords: mw, maxLength: maxLength))
                } else {
                    chunks.append(contentsOf: splitLongSegmentRespectingWhitespace(sentence, maxLength: maxLength))
                }
                return true
            }

            let separator = currentChunk.isEmpty ? "" : " "
            let candidate = currentChunk + separator + sentence
            let candidateWords = currentWords + sentenceWords

            let wouldExceedChars = candidate.count > maxLength
            let wouldExceedWords = (maxW != nil) ? (candidateWords > maxW!) : false

            if !currentChunk.isEmpty && (wouldExceedChars || wouldExceedWords) {
                flushCurrent()
                currentChunk = sentence
                currentWords = sentenceWords
            } else {
                currentChunk = candidate
                currentWords = candidateWords
            }

            return true
        }
        
        flushCurrent()
        return chunks.map { stripLeadingGreaterThanPrefix($0) }.filter { !$0.isEmpty }
    }

    /// Packs whitespace-separated tokens into segments of at most `maxLength` characters.
    /// Splits only on whitespace between tokens; a single token longer than `maxLength` (no whitespace inside it)
    /// is split by character as a last resort.
    private static func splitLongSegmentRespectingWhitespace(_ s: String, maxLength: Int) -> [String] {
        let words = s.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).map(String.init)
        guard !words.isEmpty else {
            return s.isEmpty ? [] : splitRunExceedingMaxLengthByCharacters(s, maxLength: maxLength)
        }

        var chunks: [String] = []
        var current = ""

        func appendCharacterChunks(of run: String) {
            var start = run.startIndex
            while start < run.endIndex {
                let end = run.index(start, offsetBy: maxLength, limitedBy: run.endIndex) ?? run.endIndex
                chunks.append(String(run[start..<end]))
                start = end
            }
        }

        for w in words where !w.isEmpty {
            if w.count > maxLength {
                if !current.isEmpty {
                    chunks.append(current)
                    current = ""
                }
                appendCharacterChunks(of: w)
                continue
            }

            let candidate = current.isEmpty ? w : "\(current) \(w)"
            if candidate.count <= maxLength {
                current = candidate
            } else {
                if !current.isEmpty {
                    chunks.append(current)
                }
                current = w
            }
        }

        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    /// Last resort: no whitespace to form words; slice by `maxLength` grapheme clusters (Character count).
    private static func splitRunExceedingMaxLengthByCharacters(_ s: String, maxLength: Int) -> [String] {
        guard maxLength > 0 else { return s.isEmpty ? [] : [s] }
        var out: [String] = []
        var chars: [Character] = []
        chars.reserveCapacity(min(maxLength, s.count))
        for ch in s {
            chars.append(ch)
            if chars.count == maxLength {
                out.append(String(chars))
                chars.removeAll(keepingCapacity: true)
            }
        }
        if !chars.isEmpty {
            out.append(String(chars))
        }
        return out
    }
    
    static func showAlert(message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.runModal()
    }
    
    static func detectLanguage(text: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        return recognizer.dominantLanguage?.rawValue
    }
}
