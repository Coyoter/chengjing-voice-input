import Foundation

/// Shared locale normalization for both Cohere Nano and Apple Speech (Spec §14).
/// Produces the authoritative source transcript ("原文") while preserving technical spans.
public enum TranscriptNormalizer {
    private static let technicalSpanPattern =
        #"(?:https?://[^\s\u3000\u4E00-\u9FFF，。！？；：（）「」『』、]+(?<![,?!.])|(?<![A-Za-z0-9._%+\-])[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}(?![A-Za-z0-9])|(?<![A-Za-z0-9])(?:~/|/)[A-Za-z0-9_.\-/]+|(?<![A-Za-z0-9])[vV]?\d+(?:\.\d+){1,3}(?![A-Za-z0-9])|(?<![0-9])\d{1,2}:\d{2}(?::\d{2})?(?![0-9])|(?<![0-9])[+-]?\d+(?:,\d{3})*(?:\.\d+)?%?(?![0-9])|(?<![A-Za-z0-9])[A-Za-z]+(?:[+#]{1,2}|[._\-/][A-Za-z0-9._\-]+)+(?![A-Za-z0-9]))"#

    public static func normalize(_ raw: String, locale: DictationLocale) -> String {
        let trimmed = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmed.isEmpty else { return "" }

        switch locale {
        case .zhTW:
            return applyOutsideTechnicalSpans(trimmed) { segment in
                let converted = segment.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? segment
                return convertHalfWidthPunctuationInCJKContext(converted)
            }
        case .zhCN:
            return trimmed
        case .enUS, .jaJP, .zhHK, .koKR:
            return trimmed
        }
    }

    /// Merges Apple Speech segments cleanly (Spec §14):
    /// English words get single spaces as needed; CJK characters are not spaced letter-by-letter.
    public static func joinSpeechSegments(_ segments: [String]) -> String {
        var result = ""
        for raw in segments {
            let piece = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { continue }
            if result.isEmpty {
                result = piece
                continue
            }
            if needsInterSegmentSpace(left: result, right: piece) {
                result += " " + piece
            } else {
                result += piece
            }
        }
        return result
    }

    private static func needsInterSegmentSpace(left: String, right: String) -> Bool {
        guard let lastScalar = left.unicodeScalars.last,
              let firstScalar = right.unicodeScalars.first else {
            return false
        }
        let isLeftASCIIWord = isASCIIAlphaNum(lastScalar)
        let isRightASCIIWord = isASCIIAlphaNum(firstScalar)
        if isLeftASCIIWord && isRightASCIIWord {
            return true
        }
        // Sentence-ending ASCII punctuation followed by Latin word.
        if (lastScalar == "." || lastScalar == "," || lastScalar == "?" || lastScalar == "!") && isRightASCIIWord {
            return true
        }
        return false
    }

    private static func isASCIIAlphaNum(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
    }

    private static func isCJKScalar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (v >= 0x4E00 && v <= 0x9FFF) ||
               (v >= 0x3400 && v <= 0x4DBF) ||
               (v >= 0x3000 && v <= 0x303F) ||
               (v >= 0xFF00 && v <= 0xFFEF)
    }

    private static func convertHalfWidthPunctuationInCJKContext(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        guard !scalars.isEmpty else { return text }

        var output = ""
        output.reserveCapacity(text.count)

        for i in 0..<scalars.count {
            let s = scalars[i]
            if s == "," || s == "?" || s == "!" {
                let prevIsCJK = i > 0 && isCJKScalar(scalars[i - 1])
                let nextIsCJK = (i + 1 < scalars.count) && isCJKScalar(scalars[i + 1])
                let nextIsEndOrSpace = (i + 1 == scalars.count) || scalars[i + 1] == " " || scalars[i + 1] == "\n"
                if (prevIsCJK && (nextIsCJK || nextIsEndOrSpace)) || (i == 0 && nextIsCJK) {
                    switch s {
                    case ",": output.append("，")
                    case "?": output.append("？")
                    case "!": output.append("！")
                    default: output.unicodeScalars.append(s)
                    }
                    continue
                }
            }
            output.unicodeScalars.append(s)
        }
        return output
    }

    static func findTechnicalRanges(in text: String) -> [NSRange] {
        guard let regex = try? NSRegularExpression(pattern: technicalSpanPattern, options: []) else {
            return []
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
        return matches.map(\.range)
    }

    private static func applyOutsideTechnicalSpans(_ text: String, transform: (String) -> String) -> String {
        let ranges = findTechnicalRanges(in: text)
        guard !ranges.isEmpty else {
            return transform(text)
        }
        let nsText = text as NSString
        var cursor = 0
        var out = ""
        for range in ranges {
            if range.location > cursor {
                let plain = nsText.substring(with: NSRange(location: cursor, length: range.location - cursor))
                out += transform(plain)
            }
            out += nsText.substring(with: range)
            cursor = range.location + range.length
        }
        if cursor < nsText.length {
            let tail = nsText.substring(with: NSRange(location: cursor, length: nsText.length - cursor))
            out += transform(tail)
        }
        return out
    }
}
