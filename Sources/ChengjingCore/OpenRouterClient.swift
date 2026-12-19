import Foundation

public enum PolishErrorKind: Equatable, Sendable {
    case consentMissing
    case missingAPIKey
    case keychainUnavailable
    case invalidModel
    case invalidCustomRule
    case contextTooLong
    case unauthorized
    case insufficientCredits
    case forbiddenOrDataPolicy
    case rateLimited
    case badRequestOrModelNotFound
    case serverError
    case networkOrTimeout
    case invalidResponse
    case refusalOrFiltered
    case guardRejected(TranscriptGuardRejectionReason)

    public var userMessage: String {
        switch self {
        case .consentMissing:
            return "尚未同意雲端潤飾條款。"
        case .missingAPIKey:
            return "尚未儲存 OpenRouter 金鑰。"
        case .keychainUnavailable:
            return "無法讀取鑰匙圈中的金鑰。"
        case .invalidModel:
            return "所選模型已不可用，請重新選擇。"
        case .invalidCustomRule:
            return "自訂規則不可為空白或超過 4,000 字元。"
        case .contextTooLong:
            return "內容超過模型長度上限，保留原文。"
        case .unauthorized:
            return "金鑰驗證失敗，請檢查 OpenRouter API Key。"
        case .insufficientCredits:
            return "OpenRouter 額度不足，請檢查帳號餘額。"
        case .forbiddenOrDataPolicy:
            return "帳號權限或資料政策限制此路由，請檢查 OpenRouter 隱私設定。"
        case .rateLimited:
            return "請求過於頻繁，請稍後再試。"
        case .badRequestOrModelNotFound:
            return "找不到所選模型或參數不相容，請確認模型設定。"
        case .serverError:
            return "OpenRouter 服務暫時異常。"
        case .networkOrTimeout:
            return "連線異常或逾時，請檢查網路。"
        case .invalidResponse:
            return "未收到有效的文字回覆。"
        case .refusalOrFiltered:
            return "模型未完成校對或已拒答。"
        case .guardRejected:
            return "未採用回覆（校對結果未通過原意與格式保護）。"
        }
    }
}

public struct PolishResult: Equatable, Sendable {
    public let adoptedCandidate: Bool
    public let text: String
    public let error: PolishErrorKind?
    public let elapsedMs: Int

    public init(adoptedCandidate: Bool, text: String, error: PolishErrorKind? = nil, elapsedMs: Int = 0) {
        self.adoptedCandidate = adoptedCandidate
        self.text = text
        self.error = error
        self.elapsedMs = elapsedMs
    }
}

public protocol TextPolishing: Sendable {
    func polish(
        transcript: String,
        settings: AppSettings
    ) async -> PolishResult
}

/// OpenRouter chat completions client enforcing strict privacy & ZDR policy (Spec §15.3, §15.4).
public final class OpenRouterPolishClient: TextPolishing, @unchecked Sendable {
    public static let requestTimeoutSeconds: TimeInterval = 10.0

    private let transport: OpenRouterHTTPTransport
    private let keyStore: APIKeyStoring
    private let catalog: OpenRouterCatalogService
    private let clock: ClockProviding

    public init(
        transport: OpenRouterHTTPTransport = EphemeralOpenRouterTransport(timeout: requestTimeoutSeconds),
        keyStore: APIKeyStoring,
        catalog: OpenRouterCatalogService,
        clock: ClockProviding = SystemClock()
    ) {
        self.transport = transport
        self.keyStore = keyStore
        self.catalog = catalog
        self.clock = clock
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

        guard settings.hasValidCloudConsent else {
            return fallback(.consentMissing)
        }
        guard AppSettings.isValidOpenRouterModelID(settings.openRouterModel) else {
            return fallback(.invalidModel)
        }
        guard let systemPrompt = PromptLibrary.buildSystemInstructions(
            style: settings.style,
            customRule: settings.customRule,
            locale: settings.locale
        ) else {
            return fallback(.invalidCustomRule)
        }

        let apiKey: String
        do {
            guard let stored = try keyStore.readKey(), !stored.isEmpty else {
                return fallback(.missingAPIKey)
            }
            apiKey = stored
        } catch {
            return fallback(.keychainUnavailable)
        }

        let modelMeta = catalog.modelEntry(for: settings.openRouterModel)

        // Never truncate user speech to fit context window (Spec §15.4).
        if let ctxLen = modelMeta?.contextLength, ctxLen > 0 {
            let estimatedInputTokens = systemPrompt.count + transcript.count + 128
            if estimatedInputTokens > ctxLen {
                return fallback(.contextTooLong)
            }
        }

        guard let userPayload = try? PromptLibrary.encodeUserPayload(
            locale: settings.locale,
            transcript: transcript
        ) else {
            return fallback(.invalidResponse)
        }

        var body: [String: Any] = [
            "model": settings.openRouterModel,
            "stream": false,
            "provider": [
                "data_collection": "deny",
                "zdr": true,
                "allow_fallbacks": false
            ],
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPayload]
            ]
        ]

        // Only attach optional parameters when declared supported by the selected model (Spec §15.4).
        let supported = Set(modelMeta?.supportedParameters ?? [])
        if supported.contains("temperature") {
            body["temperature"] = 0.1
        }
        if supported.isEmpty || supported.contains("max_tokens") {
            let outputCap = min(8192, max(256, 2 * transcript.count + 128))
            body["max_tokens"] = outputCap
        }

        guard let bodyData = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else {
            return fallback(.invalidResponse)
        }

        var request = URLRequest(
            url: AppMetadata.openRouterChatCompletionsURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: Self.requestTimeoutSeconds
        )
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.httpBody = bodyData
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        do {
            let response = try await transport.perform(request)
            try Task.checkCancellation()

            switch response.statusCode {
            case 200:
                break
            case 400, 404:
                return fallback(.badRequestOrModelNotFound)
            case 401:
                return fallback(.unauthorized)
            case 402:
                return fallback(.insufficientCredits)
            case 403:
                return fallback(.forbiddenOrDataPolicy)
            case 408:
                return fallback(.networkOrTimeout)
            case 429:
                return fallback(.rateLimited)
            case 500...599:
                return fallback(.serverError)
            default:
                return fallback(.invalidResponse)
            }

            guard let candidate = Self.extractValidatedContent(from: response.data) else {
                return fallback(.invalidResponse)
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
        } catch {
            return fallback(.networkOrTimeout)
        }
    }

    /// Strict OpenRouter response parser (Spec §15.4):
    /// Only accepts HTTP 200 with zero top-level/choice errors, single assistant choice,
    /// finish_reason == "stop", non-empty string content, no refusal, and no tool_calls.
    public static func extractValidatedContent(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if root["error"] != nil && !(root["error"] is NSNull) {
            return nil
        }
        guard let choices = root["choices"] as? [[String: Any]], choices.count == 1 else {
            return nil
        }
        let choice = choices[0]
        if choice["error"] != nil && !(choice["error"] is NSNull) {
            return nil
        }
        guard let finishReason = choice["finish_reason"] as? String, finishReason == "stop" else {
            return nil
        }
        guard let message = choice["message"] as? [String: Any] else {
            return nil
        }
        if let role = message["role"] as? String, role != "assistant" {
            return nil
        }
        if let refusal = message["refusal"], !(refusal is NSNull) {
            if let s = refusal as? String, !s.isEmpty { return nil }
            if !(refusal is String) { return nil }
        }
        if let toolCalls = message["tool_calls"] as? [Any], !toolCalls.isEmpty {
            return nil
        }
        guard let content = message["content"] as? String else {
            return nil
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
