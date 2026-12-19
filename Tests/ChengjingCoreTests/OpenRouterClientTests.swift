import XCTest
@testable import ChengjingCore

final class InMemoryKeyStore: APIKeyStoring, @unchecked Sendable {
    var key: String?
    var locked: Bool = false
    var keyRevision: Int = 0

    func hasKey() -> Bool { key != nil && !locked }
    func readKey() throws -> String? {
        if locked { throw KeychainStoreError.accessDeniedOrLocked }
        return key
    }
    func saveKey(_ rawKey: String) throws {
        key = try KeychainStore.sanitizeAndValidate(rawKey)
        keyRevision += 1
    }
    func deleteKey() throws {
        key = nil
        keyRevision += 1
    }
}

final class OpenRouterClientTests: XCTestCase {
    // OR07: Key validation rejects control chars / newlines; settings JSON never contains key
    func testOR07KeyValidationAndZeroSettingsLeakage() throws {
        XCTAssertEqual(try KeychainStore.sanitizeAndValidate("  sk-or-v1-abc123  "), "sk-or-v1-abc123")
        XCTAssertThrowsError(try KeychainStore.sanitizeAndValidate("sk-or-v1-abc\n123"))
        XCTAssertThrowsError(try KeychainStore.sanitizeAndValidate("   "))

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("settings-\(UUID().uuidString).json")
        let store = SettingsStore(fileURL: tmp)
        store.update { $0.polisher = .openRouter }
        let raw = try String(contentsOf: tmp, encoding: .utf8)
        XCTAssertFalse(raw.contains("sk-or"))
        XCTAssertFalse(raw.lowercased().contains("apikey"))
    }

    // OR08: Request structure checks (single model, ZDR, data_collection deny, no fallbacks, no Referer, no target text)
    func testOR08RequestPrivacyAndParameters() async throws {
        let keyStore = InMemoryKeyStore()
        try keyStore.saveKey("sk-or-test-key")

        let catalogData = try JSONSerialization.data(withJSONObject: [
            "data": [[
                "id": "google/gemini-3.1-flash-lite",
                "name": "Google: Gemini 3.1 Flash Lite",
                "created": 1_795_000_000,
                "context_length": 32768,
                "architecture": ["input_modalities": ["text"], "output_modalities": ["text"]],
                "supported_parameters": ["temperature", "max_tokens"],
                "pricing": ["prompt": "0.0000001", "completion": "0.0000004"]
            ]]
        ])

        var capturedBody: [String: Any]?
        var capturedAuth: String?
        var capturedReferer: String?

        let transport = MockOpenRouterTransport { req in
            if req.url?.path == "/api/v1/models" {
                return OpenRouterHTTPResponse(statusCode: 200, data: catalogData)
            }
            capturedAuth = req.value(forHTTPHeaderField: "Authorization")
            capturedReferer = req.value(forHTTPHeaderField: "HTTP-Referer")
            if let body = req.httpBody {
                capturedBody = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            }
            let reply = try JSONSerialization.data(withJSONObject: [
                "choices": [[
                    "finish_reason": "stop",
                    "message": [
                        "role": "assistant",
                        "content": "明天下午 3 點，我會跟 Jeff 討論 API 的版本。"
                    ]
                ]]
            ])
            return OpenRouterHTTPResponse(statusCode: 200, data: reply)
        }

        let cacheURL = FileManager.default.temporaryDirectory.appendingPathComponent("or-client-\(UUID().uuidString).json")
        let catalog = OpenRouterCatalogService(transport: transport, cacheURL: cacheURL)
        _ = await catalog.refresh()

        let client = OpenRouterPolishClient(transport: transport, keyStore: keyStore, catalog: catalog)
        var settings = AppSettings()
        settings.polisher = .openRouter
        settings.style = .daily
        settings.cloudConsentVersion = AppMetadata.currentCloudConsentVersion
        settings.openRouterModelConfirmed = true

        let result = await client.polish(transcript: PromptLibrary.sampleTestTranscript, settings: settings)
        XCTAssertTrue(result.adoptedCandidate)
        XCTAssertEqual(result.text, "明天下午 3 點，我會跟 Jeff 討論 API 的版本。")
        XCTAssertEqual(capturedAuth, "Bearer sk-or-test-key")
        XCTAssertNil(capturedReferer)

        let provider = capturedBody?["provider"] as? [String: Any]
        XCTAssertEqual(provider?["data_collection"] as? String, "deny")
        XCTAssertEqual(provider?["zdr"] as? Bool, true)
        XCTAssertEqual(provider?["allow_fallbacks"] as? Bool, false)
        XCTAssertEqual(capturedBody?["model"] as? String, "google/gemini-3.1-flash-lite")
        XCTAssertEqual(capturedBody?["stream"] as? Bool, false)
        XCTAssertNotNil(capturedBody?["temperature"])
        XCTAssertNotNil(capturedBody?["max_tokens"])
    }

    // OR09: 401/402/403/429/5xx, HTTP 200 with embedded error, length truncation, tool_calls, refusal -> single fallback, zero retries
    func testOR09ErrorStatusesAndMalformed200FallbackOnceWithoutRetry() async throws {
        let keyStore = InMemoryKeyStore()
        try keyStore.saveKey("sk-or-test-key")
        let cacheURL = FileManager.default.temporaryDirectory.appendingPathComponent("or-err-\(UUID().uuidString).json")

        let errorCases: [(Int, Data, PolishErrorKind)] = [
            (401, Data(), .unauthorized),
            (402, Data(), .insufficientCredits),
            (403, Data(), .forbiddenOrDataPolicy),
            (429, Data(), .rateLimited),
            (502, Data(), .serverError),
            (200, try JSONSerialization.data(withJSONObject: ["error": ["message": "provider down"]]), .invalidResponse),
            (200, try JSONSerialization.data(withJSONObject: ["choices": [["finish_reason": "length", "message": ["role": "assistant", "content": "截斷"]]]]), .invalidResponse),
            (200, try JSONSerialization.data(withJSONObject: ["choices": [["finish_reason": "stop", "message": ["role": "assistant", "content": "OK", "tool_calls": [["id": "1"]]]]]]), .invalidResponse),
            (200, try JSONSerialization.data(withJSONObject: ["choices": [["finish_reason": "stop", "message": ["role": "assistant", "content": "OK", "refusal": "nope"]]]]), .invalidResponse)
        ]

        var settings = AppSettings()
        settings.polisher = .openRouter
        settings.cloudConsentVersion = AppMetadata.currentCloudConsentVersion
        settings.openRouterModelConfirmed = true

        let source = "而且就我所知，Jeff也沒有。"

        for (code, payload, expectedErr) in errorCases {
            let transport = MockOpenRouterTransport { _ in
                OpenRouterHTTPResponse(statusCode: code, data: payload)
            }
            let catalog = OpenRouterCatalogService(transport: transport, cacheURL: cacheURL)
            let client = OpenRouterPolishClient(transport: transport, keyStore: keyStore, catalog: catalog)

            let res = await client.polish(transcript: source, settings: settings)
            XCTAssertFalse(res.adoptedCandidate, "Status \(code) should fallback")
            XCTAssertEqual(res.text, source)
            XCTAssertEqual(res.error, expectedErr)
            XCTAssertEqual(transport.recordedRequests.count, 1, "Must NEVER retry during formal dictation")
        }
    }
}
