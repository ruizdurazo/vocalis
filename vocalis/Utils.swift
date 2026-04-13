// Utils.swift
import Foundation
import NaturalLanguage
import AppKit

struct Utils {
    /// Replaces line breaks with an ellipsis and space so OmniVoice gets a prosodic break
    /// after `sanitizeForSpeech` (which would otherwise collapse newlines into a single space).
    /// Use only on the OmniVoice path, before `sanitizeForSpeech`.
    static func omniVoicePauseMarkersForNewlines(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "\r\n", with: "\n")
        s = s.replacingOccurrences(of: "\r", with: "\n")
        let pause = "\u{2026} "
        return s.replacingOccurrences(of: "\n", with: pause)
    }

    /// Strips `*` (emphasis / bullets) and replaces `_` (emphasis / identifiers) with a space
    /// so Markdown is not spoken literally by OmniVoice. Use only on the OmniVoice path, before `sanitizeForSpeech`.
    static func omniVoiceNormalizeMarkdownForSpeech(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "*", with: "")
        s = s.replacingOccurrences(of: "_", with: " ")
        return s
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
    /// - If a single sentence exceeds the limits, we further split it on word boundaries.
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
                    // No maxWords; fall back to a coarse split by characters (rare).
                    var start = sentence.startIndex
                    while start < sentence.endIndex {
                        let end = sentence.index(start, offsetBy: maxLength, limitedBy: sentence.endIndex) ?? sentence.endIndex
                        let piece = String(sentence[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !piece.isEmpty { chunks.append(piece) }
                        start = end
                    }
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
        return chunks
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
