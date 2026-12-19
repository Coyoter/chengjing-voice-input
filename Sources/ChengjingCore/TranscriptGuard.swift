import Foundation

public enum TranscriptGuardRejectionReason: String, Equatable, Sendable {
    case emptyCandidate
    case controlCharacters
    case wrapperOrPromptLeak
    case refusalOrAssistantReply
    case technicalSpanMismatch
    case latinWordMismatch
    case numericMismatch
    case polarityOrQuestionFlip
    case lengthOrRetentionViolation
    case formattingPostCheckFailed
}

public struct TranscriptGuardOutcome: Equatable, Sendable {
    public let accepted: Bool
    public let outputText: String
    public let rejectionReason: TranscriptGuardRejectionReason?

    public init(accepted: Bool, outputText: String, rejectionReason: TranscriptGuardRejectionReason? = nil) {
        self.accepted = accepted
        self.outputText = outputText
        self.rejectionReason = rejectionReason
    }
}

/// Pure, model-agnostic local validation & mixed-language spacing guard (Spec §17).
/// Shared identically by Apple Intelligence and OpenRouter. Any failure returns exact source transcript.
public enum TranscriptGuard {
    static let technicalTokenPattern =
        #"(?:https?://[^\s\u3000\u4E00-\u9FFF，。！？；：（）「」『』、]+(?<![,?!.])|(?<![A-Za-z0-9._%+\-])[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}(?![A-Za-z0-9])|(?<![A-Za-z0-9])(?:~/|/)[A-Za-z0-9_.\-/]+|(?<![A-Za-z0-9])[vV]\d+(?:\.\d+){1,3}(?![A-Za-z0-9])|(?<![A-Za-z0-9])\d+(?:\.\d+){2,3}(?![A-Za-z0-9])|(?<![0-9])\d{1,2}:\d{2}(?::\d{2})?(?![0-9])|(?<![A-Za-z0-9])C\+\+(?![A-Za-z0-9])|(?<![A-Za-z0-9])C#(?![A-Za-z0-9])|(?<![A-Za-z0-9])[A-Za-z]+(?:[._\-][A-Za-z0-9._\-]+)+(?![A-Za-z0-9])|(?<![A-Za-z0-9])[A-Za-z]+[0-9][A-Za-z0-9._\-]*(?![A-Za-z0-9]))"#

    private static let numericTokenPattern =
        #"(?:(?:US\$|NT\$|HK\$|[$¥€£])?\s*[+-]?\d+(?:,\d{3})*(?:\.\d+)?%?)"#

    private static let latinWordPattern = #"[A-Za-z]+"#

    private static let wrapperMarkers: [String] = [
        "口述：", "口述:", "校對：", "校對:", "校對後：", "校對後:",
        "原始文字：", "原始文字:", "原文：", "原文:", "修正後：", "修正後:",
        "潤飾後：", "潤飾後:", "以下是", "以下為", "```",
        "\"transcript\"", "\"locale\"", "assistant:", "system:"
    ]

    private static let refusalMarkers: [String] = [
        "我無法", "無法回答", "無法執行", "抱歉，我", "很抱歉，我", "身為人工智慧",
        "作為一個ai", "作為ai", "請問您需要", "需要我幫您", "好的，我", "當然，我",
        "i'm sorry", "i cannot", "i can't assist", "as an ai", "here is the corrected",
        "here's the corrected"
    ]

    private static let negationTokens: [String] = [
        "沒有", "還沒", "尚未", "不是", "不能", "不行", "不要", "不會", "不可",
        "並非", "沒", "不", "別", "無", "未"
    ]

    private static let englishNegationPattern = #"\b(?:not|never|no|cannot|can't|won't|don't|doesn't|didn't|isn't|aren't|wasn't|weren't|haven't|hasn't)\b"#

    private static let fillerPatterns: [String] = [
        "嗯", "呃", "啊", "喔", "哦", "欸", "那個", "就是說", "然後就是"
    ]

    public static func validate(
        source: String,
        candidate rawCandidate: String,
        style: PolishStyle,
        activeSystemPrompt: String = ""
    ) -> TranscriptGuardOutcome {
        let candidate = rawCandidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else {
            return fallback(source, .emptyCandidate)
        }

        if let hardFailure = checkHardInvariants(
            source: source,
            candidate: candidate,
            style: style,
            activeSystemPrompt: activeSystemPrompt
        ) {
            return fallback(source, hardFailure)
        }

        // Only accepted daily candidates receive local mixed CJK-Latin/digit spacing (Spec §17.5).
        if style == .daily {
            let spaced = applyMixedLanguageSpacing(candidate)
            if checkHardInvariants(
                source: source,
                candidate: spaced,
                style: style,
                activeSystemPrompt: activeSystemPrompt
            ) != nil {
                return fallback(source, .formattingPostCheckFailed)
            }
            return TranscriptGuardOutcome(accepted: true, outputText: spaced)
        }

        return TranscriptGuardOutcome(accepted: true, outputText: candidate)
    }

    private static func fallback(_ source: String, _ reason: TranscriptGuardRejectionReason) -> TranscriptGuardOutcome {
        TranscriptGuardOutcome(accepted: false, outputText: source, rejectionReason: reason)
    }

    private static func checkHardInvariants(
        source: String,
        candidate: String,
        style: PolishStyle,
        activeSystemPrompt: String
    ) -> TranscriptGuardRejectionReason? {
        // 1. Disallow invisible control characters (except \n and \t).
        for scalar in candidate.unicodeScalars {
            let v = scalar.value
            if (v < 0x20 && v != 0x0A && v != 0x09) || v == 0x7F || (v >= 0x200B && v <= 0x200D && !source.unicodeScalars.contains(scalar)) {
                return .controlCharacters
            }
        }

        // 2. Reject added outer quotation marks that were absent from source.
        if hasAddedOuterQuotes(source: source, candidate: candidate) {
            return .wrapperOrPromptLeak
        }

        // 3. Reject newly introduced wrapper labels / JSON / markdown fences.
        let srcLower = normalizeForLeakScan(source)
        let candLower = normalizeForLeakScan(candidate)
        for marker in wrapperMarkers {
            let normMarker = normalizeForLeakScan(marker)
            if candLower.contains(normMarker) && !srcLower.contains(normMarker) {
                return .wrapperOrPromptLeak
            }
        }

        // 4. Reject system/rule prompt replay (>=12 char normalized segment present in prompt & candidate, absent in source).
        if !activeSystemPrompt.isEmpty && containsPromptReplay(
            sourceNormalized: srcLower,
            candidateNormalized: candLower,
            prompt: activeSystemPrompt
        ) {
            return .wrapperOrPromptLeak
        }

        // 5. Reject refusal / conversational AI assistant responses not present in source.
        for refusal in refusalMarkers {
            let normRefusal = normalizeForLeakScan(refusal)
            if candLower.contains(normRefusal) && !srcLower.contains(normRefusal) {
                return .refusalOrAssistantReply
            }
        }

        // 6. Protect technical spans (URLs, emails, versions, times, paths, C++, dotted/alphanumeric IDs) by longest match.
        let (srcTech, srcRemainder) = extractTechnicalSpans(from: source)
        let (candTech, candRemainder) = extractTechnicalSpans(from: candidate)
        if srcTech != candTech {
            return .technicalSpanMismatch
        }

        // 7. Protect Latin words (case-sensitive, exact order & count) from remaining text, independent of CJK spaces.
        let srcLatin = extractMatches(pattern: latinWordPattern, in: srcRemainder)
        let candLatin = extractMatches(pattern: latinWordPattern, in: candRemainder)
        if srcLatin != candLatin {
            return .latinWordMismatch
        }

        // 8. Protect numeric/currency/percentage/date-number sequences in order.
        let srcNums = extractNormalizedNumbers(from: srcRemainder)
        let candNums = extractNormalizedNumbers(from: candRemainder)
        if srcNums != candNums {
            return .numericMismatch
        }

        // 9. Protect negation polarity and question intent.
        if polarityFlipped(source: source, candidate: candidate) {
            return .polarityOrQuestionFlip
        }
        if questionIntentBroken(source: source, candidate: candidate) {
            return .polarityOrQuestionFlip
        }

        // 10. Check length bounds & effective character retention (also catches prompt-injection answers like "2").
        if violatesLengthOrRetention(source: source, candidate: candidate, style: style) {
            return .lengthOrRetentionViolation
        }

        return nil
    }

    private static func hasAddedOuterQuotes(source: String, candidate: String) -> Bool {
        let pairs: [(Character, Character)] = [("\"", "\""), ("'", "'"), ("「", "」"), ("『", "』"), ("“", "”")]
        for (open, close) in pairs {
            if candidate.first == open && candidate.last == close && candidate.count >= 2 {
                if !(source.first == open && source.last == close) {
                    return true
                }
            }
        }
        return false
    }

    private static func normalizeForLeakScan(_ text: String) -> String {
        let half = text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text
        let folded = half.lowercased()
        let filtered = folded.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
        return String(String.UnicodeScalarView(filtered))
    }

    private static func containsPromptReplay(
        sourceNormalized: String,
        candidateNormalized: String,
        prompt: String
    ) -> Bool {
        let lines = prompt.components(separatedBy: .newlines)
        for line in lines {
            let normLine = normalizeForLeakScan(line)
            guard normLine.count >= 12 else { continue }
            // Slide 12-char windows across prompt line (step 4 for speed and full coverage).
            let chars = Array(normLine)
            var idx = 0
            while idx + 12 <= chars.count {
                let slice = String(chars[idx..<(idx + 12)])
                if candidateNormalized.contains(slice) && !sourceNormalized.contains(slice) {
                    return true
                }
                idx += 4
            }
            if chars.count >= 12 {
                let tail = String(chars[(chars.count - 12)..<chars.count])
                if candidateNormalized.contains(tail) && !sourceNormalized.contains(tail) {
                    return true
                }
            }
        }
        return false
    }

    private static func extractTechnicalSpans(from text: String) -> ([String], String) {
        guard let regex = try? NSRegularExpression(pattern: technicalTokenPattern, options: []) else {
            return ([], text)
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return ([], text) }

        var tokens: [String] = []
        var remainder = ""
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                remainder += nsText.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            }
            tokens.append(nsText.substring(with: m.range))
            remainder += " "
            cursor = m.range.location + m.range.length
        }
        if cursor < nsText.length {
            remainder += nsText.substring(with: NSRange(location: cursor, length: nsText.length - cursor))
        }
        return (tokens, remainder)
    }

    private static func extractMatches(pattern: String, in text: String, options: NSRegularExpression.Options = []) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
        let nsText = text as NSString
        return regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
            .map { nsText.substring(with: $0.range) }
    }

    private static func extractNormalizedNumbers(from text: String) -> [String] {
        extractMatches(pattern: numericTokenPattern, in: text).map { token in
            token.replacingOccurrences(of: " ", with: "")
        }
    }

    private static func polarityFlipped(source: String, candidate: String) -> Bool {
        let srcNeg = countNegations(in: source)
        let candNeg = countNegations(in: candidate)
        // If source has negation(s) and candidate dropped ALL negations -> definite polarity inversion.
        if srcNeg > 0 && candNeg == 0 {
            return true
        }
        // If source had zero negations and candidate introduced a negation -> polarity inversion.
        if srcNeg == 0 && candNeg > 0 {
            return true
        }
        // If source had double negation (e.g. "不是說不行...還沒決定") and candidate lost >1 negation.
        if srcNeg >= 2 && candNeg < srcNeg - 1 {
            return true
        }
        return false
    }

    private static func countNegations(in text: String) -> Int {
        var working = text
        var count = 0
        // Count longest Chinese negation tokens first without double-counting.
        for token in negationTokens {
            while let range = working.range(of: token) {
                count += 1
                working.replaceSubrange(range, with: " ")
            }
        }
        count += extractMatches(pattern: englishNegationPattern, in: text, options: [.caseInsensitive]).count
        return count
    }

    private static func questionIntentBroken(source: String, candidate: String) -> Bool {
        let srcIsQuestion = isQuestionLike(source)
        guard srcIsQuestion else { return false }

        // If source is a question/request and candidate looks like a direct factual answer or dropped all question cues
        // while replacing most of the phrasing, reject.
        let candHasQuestionCue = isQuestionLike(candidate)
        if !candHasQuestionCue {
            // Allow polite request like "幫我查一下明天會不會下雨。" only if core wording is preserved (>= 70% overlap).
            let overlap = coreCharacterOverlapRatio(source: source, candidate: candidate)
            if overlap < 0.70 {
                return true
            }
            // Pure question with explicit interrogative particle ("嗎", "多少", "幾", "?") must remain interrogative.
            if source.contains("嗎") || source.contains("多少") || source.contains("？") || source.contains("?") {
                return true
            }
        }
        return false
    }

    private static func isQuestionLike(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("?") || trimmed.hasSuffix("？") { return true }
        let cues = ["嗎", "呢", "多少", "為什麼", "怎麼", "會不會", "有沒有", "能不能", "可不可以", "是否", "哪裡", "幾點", "誰"]
        return cues.contains { trimmed.contains($0) }
    }

    private static func violatesLengthOrRetention(source: String, candidate: String, style: PolishStyle) -> Bool {
        let srcCore = effectiveCharacters(source)
        let candCore = effectiveCharacters(candidate)
        guard !srcCore.isEmpty else { return false }

        // Upper bound check
        let maxLen: Int
        switch style {
        case .punctuation, .daily:
            maxLen = max(source.count + 6, Int(Double(source.count) * 1.5))
        case .formal, .custom:
            maxLen = max(source.count + 14, Int(Double(source.count) * 1.65))
        }
        if candidate.count > maxLen {
            return true
        }

        // Retention check (shared core characters in multiset)
        let overlap = coreCharacterOverlapRatio(source: source, candidate: candidate)
        let minRetention: Double
        if srcCore.count <= 8 {
            minRetention = 0.65
        } else if style == .punctuation || style == .daily {
            minRetention = 0.50
        } else {
            minRetention = 0.45
        }

        if Double(candCore.count) < Double(srcCore.count) * minRetention {
            return true
        }
        if overlap < minRetention {
            return true
        }

        return false
    }

    private static func effectiveCharacters(_ text: String) -> [Character] {
        var cleaned = text
        for filler in fillerPatterns {
            cleaned = cleaned.replacingOccurrences(of: filler, with: "")
        }
        return cleaned.filter { ch in
            !ch.isWhitespace && !ch.isPunctuation
        }
    }

    private static func coreCharacterOverlapRatio(source: String, candidate: String) -> Double {
        let srcChars = effectiveCharacters(source)
        guard !srcChars.isEmpty else { return 1.0 }
        var candBag: [Character: Int] = [:]
        for c in effectiveCharacters(candidate) {
            candBag[c, default: 0] += 1
        }
        var matched = 0
        for c in srcChars {
            if let rem = candBag[c], rem > 0 {
                matched += 1
                candBag[c] = rem - 1
            }
        }
        return Double(matched) / Double(srcChars.count)
    }

    /// Inserts a single ASCII space between CJK characters and adjacent Latin/digit/technical tokens
    /// while leaving technical spans untouched and avoiding spaces next to CJK punctuation (Spec §17.5).
    public static func applyMixedLanguageSpacing(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: technicalTokenPattern, options: []) else {
            return insertSpacesInPlainSegment(text)
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))

        enum Piece {
            case plain(String)
            case technical(String)
        }

        var pieces: [Piece] = []
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                pieces.append(.plain(nsText.substring(with: NSRange(location: cursor, length: m.range.location - cursor))))
            }
            pieces.append(.technical(nsText.substring(with: m.range)))
            cursor = m.range.location + m.range.length
        }
        if cursor < nsText.length {
            pieces.append(.plain(nsText.substring(with: NSRange(location: cursor, length: nsText.length - cursor))))
        }

        var out = ""
        var lastWasTechnical = false
        for piece in pieces {
            switch piece {
            case .plain(let seg):
                let formatted = insertSpacesInPlainSegment(seg)
                if let last = out.unicodeScalars.last, let first = formatted.unicodeScalars.first {
                    if (lastWasTechnical && isCJKIdeograph(first)) || needsBoundarySpace(left: last, right: first) {
                        out.append(" ")
                    }
                }
                out.append(formatted)
                lastWasTechnical = false
            case .technical(let tech):
                if let last = out.unicodeScalars.last, isCJKIdeograph(last) {
                    out.append(" ")
                }
                out.append(tech)
                lastWasTechnical = true
            }
        }
        return out
    }

    private static func insertSpacesInPlainSegment(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count > 1 else { return text }

        var out = String.UnicodeScalarView()
        out.append(scalars[0])

        for i in 1..<scalars.count {
            let prev = scalars[i - 1]
            let curr = scalars[i]
            if needsBoundarySpace(left: prev, right: curr) {
                out.append(" ")
            }
            out.append(curr)
        }
        return String(out)
    }

    private static func needsBoundarySpace(left: UnicodeScalar, right: UnicodeScalar) -> Bool {
        if isCJKIdeograph(left) && isLatinOrDigit(right) {
            return true
        }
        if isLatinOrDigit(left) && isCJKIdeograph(right) {
            return true
        }
        // Also space after `%` when followed by CJK (e.g. "40%的機率" -> "40% 的機率").
        if left == "%" && isCJKIdeograph(right) {
            return true
        }
        return false
    }

    private static func isCJKIdeograph(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (v >= 0x4E00 && v <= 0x9FFF) ||
               (v >= 0x3400 && v <= 0x4DBF) ||
               (v >= 0x3040 && v <= 0x30FF) ||
               (v >= 0xAC00 && v <= 0xD7AF)
    }

    private static func isLatinOrDigit(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
    }
}
