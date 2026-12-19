import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

public enum AppleIntelligenceStatus: Equatable, Sendable {
    case available
    case unsupportedOS
    case deviceNotEligible
    case notEnabled
    case modelNotReady
    case unsupportedLocale
    case unknown

    public var isReady: Bool {
        self == .available
    }

    public var title: String {
        isReady ? "本機模型已就緒" : "Apple Intelligence 尚未就緒"
    }

    public var subtitle: String {
        switch self {
        case .available:
            return "語音辨識及文字潤飾都在這台 Mac 上完成。"
        case .unsupportedOS:
            return "需要 macOS 26 以上系統才可使用 Apple Intelligence。"
        case .deviceNotEligible:
            return "這台 Mac 不支援 Apple Intelligence。"
        case .notEnabled:
            return "請先於「系統設定 → Apple Intelligence 與 Siri」啟用功能。"
        case .modelNotReady:
            return "Apple Intelligence 本機模型仍在下載或準備中，請稍候。"
        case .unsupportedLocale:
            return "目前選擇的語言暫未受本機 Apple Intelligence 支援。"
        case .unknown:
            return "目前無法確認 Apple Intelligence 狀態。"
        }
    }
}

/// On-device Apple Intelligence polisher using FoundationModels (macOS 26+, Spec §15.5).
/// Never silently escalates to OpenRouter on unavailability, timeout, refusal, or guard failure.
public final class AppleIntelligencePolisher: TextPolishing, @unchecked Sendable {
    public static let timeoutSeconds: TimeInterval = 21.0

    private let clock: ClockProviding

    public init(clock: ClockProviding = SystemClock()) {
        self.clock = clock
    }

    public func checkStatus(for locale: DictationLocale) -> AppleIntelligenceStatus {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let model = SystemLanguageModel.default
            switch model.availability {
            case .available:
                let targetLocale = Locale(identifier: locale.rawValue)
                if model.supportsLocale(targetLocale) {
                    return .available
                }
                return .unsupportedLocale
            case .unavailable(let reason):
                switch reason {
                case .deviceNotEligible:
                    return .deviceNotEligible
                case .appleIntelligenceNotEnabled:
                    return .notEnabled
                case .modelNotReady:
                    return .modelNotReady
                @unknown default:
                    return .unknown
                }
            @unknown default:
                return .unknown
            }
        }
        #endif
        return .unsupportedOS
    }

    public func polish(transcript: String, settings: AppSettings) async -> PolishResult {
        let start = clock.monotonicSeconds()
        let fallback = { (err: PolishErrorKind) -> PolishResult in
            PolishResult(
                adoptedCandidate: false,
                text: transcript,
                error: err,
                elapsedMs: max(0, Int((self.clock.monotonicSeconds() - start) * 1000))
            )
        }

        guard let systemPrompt = PromptLibrary.buildSystemInstructions(
            style: settings.style,
            customRule: settings.customRule,
            locale: settings.locale
        ) else {
            return fallback(.invalidCustomRule)
        }

        guard let userPayload = try? PromptLibrary.encodeUserPayload(
            locale: settings.locale,
            transcript: transcript
        ) else {
            return fallback(.invalidResponse)
        }

        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard checkStatus(for: settings.locale).isReady else {
                return fallback(.invalidModel)
            }

            do {
                let candidate = try await withThrowingTaskGroup(of: String.self) { group in
                    group.addTask {
                        // Fresh independent session per round with low randomness (Spec §15.5).
                        let session = LanguageModelSession(
                            model: .default,
                            instructions: systemPrompt
                        )
                        let options = GenerationOptions(
                            sampling: .greedy,
                            temperature: 0.1
                        )
                        let response = try await session.respond(to: userPayload, options: options)
                        return response.content
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: UInt64(Self.timeoutSeconds * 1_000_000_000))
                        throw CancellationError()
                    }
                    guard let first = try await group.next() else {
                        throw CancellationError()
                    }
                    group.cancelAll()
                    return first
                }

                let guardResult = TranscriptGuard.validate(
                    source: transcript,
                    candidate: candidate,
                    style: settings.style,
                    activeSystemPrompt: systemPrompt
                )
                let elapsed = max(0, Int((clock.monotonicSeconds() - start) * 1000))
                if guardResult.accepted {
                    return PolishResult(adoptedCandidate: true, text: guardResult.outputText, error: nil, elapsedMs: elapsed)
                } else {
                    return PolishResult(
                        adoptedCandidate: false,
                        text: transcript,
                        error: .guardRejected(guardResult.rejectionReason ?? .wrapperOrPromptLeak),
                        elapsedMs: elapsed
                    )
                }
            } catch let genErr as LanguageModelSession.GenerationError {
                switch genErr {
                case .exceededContextWindowSize:
                    return fallback(.contextTooLong)
                case .guardrailViolation, .refusal:
                    return fallback(.refusalOrFiltered)
                default:
                    return fallback(.invalidResponse)
                }
            } catch {
                return fallback(.networkOrTimeout)
            }
        }
        #endif

        return fallback(.invalidModel)
    }
}
