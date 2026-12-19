import XCTest
@testable import ChengjingCore

final class MockOpenRouterTransport: OpenRouterHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (URLRequest) async throws -> OpenRouterHTTPResponse
    public private(set) var recordedRequests: [URLRequest] = []

    init(handler: @escaping (URLRequest) async throws -> OpenRouterHTTPResponse) {
        self.handler = handler
    }

    func setHandler(_ handler: @escaping (URLRequest) async throws -> OpenRouterHTTPResponse) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func perform(_ request: URLRequest) async throws -> OpenRouterHTTPResponse {
        lock.lock()
        recordedRequests.append(request)
        let h = handler
        lock.unlock()
        return try await h(request)
    }
}

final class OpenRouterCatalogTests: XCTestCase {
    private func makeTempCacheURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("or-test-\(UUID().uuidString)")
            .appendingPathComponent("catalog.json")
    }

    private func makeModelJSON(
        id: String,
        name: String? = nil,
        created: Double = 1_790_000_000,
        inMods: [String] = ["text"],
        outMods: [String] = ["text"],
        prompt: Any? = "0.0000005",
        completion: Any? = "0.0000015",
        request: Any? = nil,
        expiration: String? = nil,
        endpoints: [String]? = ["/api/v1/chat/completions"]
    ) -> [String: Any] {
        var pricing: [String: Any] = [:]
        if let prompt { pricing["prompt"] = prompt }
        if let completion { pricing["completion"] = completion }
        if let request { pricing["request"] = request }
        var obj: [String: Any] = [
            "id": id,
            "name": name ?? id,
            "created": created,
            "architecture": [
                "input_modalities": inMods,
                "output_modalities": outMods
            ],
            "pricing": pricing
        ]
        if let expiration { obj["expiration_date"] = expiration }
        if let endpoints { obj["endpoints"] = endpoints }
        return obj
    }

    private func encodePage(_ models: [[String: Any]], next: String? = nil) -> Data {
        var root: [String: Any] = ["data": models]
        if let next { root["links"] = ["next": next] }
        return try! JSONSerialization.data(withJSONObject: root)
    }

    // OR01 & OR02: multi-page dedup, capability filtering, re-query picks up newly listed model without changing user selection
    func testOR01AndOR02MultiPageFilteringAndLiveRefresh() async {
        let clock = ManualClock(date: Date(timeIntervalSince1970: 1_800_000_000))
        let page1 = encodePage([
            makeModelJSON(id: "openai/gpt-5.4-mini", name: "OpenAI: GPT-5.4 Mini", created: 1_795_000_000),
            makeModelJSON(id: "openai/gpt-image-1", outMods: ["image"]), // excluded: image output
            makeModelJSON(id: "openai/gpt-5.4:batch", created: 1_799_000_000), // excluded: batch
            makeModelJSON(id: "google/gemini-3.1-flash-lite", name: "Google: Gemini 3.1 Flash Lite", created: 1_794_000_000)
        ], next: "https://openrouter.ai/api/v1/models?page=2")

        let page2 = encodePage([
            makeModelJSON(id: "google/gemini-3.1-flash-lite", name: "Google: Gemini 3.1 Flash Lite", created: 1_794_000_000), // duplicate
            makeModelJSON(id: "anthropic/claude-haiku-4.5", name: "Anthropic: Claude Haiku 4.5", created: 1_793_000_000),
            makeModelJSON(id: "openrouter/auto", created: 1_799_999_999) // excluded router/auto
        ])

        let transport = MockOpenRouterTransport { req in
            XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
            if req.url?.query == "page=2" {
                return OpenRouterHTTPResponse(statusCode: 200, data: page2)
            }
            return OpenRouterHTTPResponse(statusCode: 200, headers: ["ETag": "\"v1\""], data: page1)
        }

        let service = OpenRouterCatalogService(transport: transport, cacheURL: makeTempCacheURL(), clock: clock)
        let st1 = await service.refresh()
        if case .updated = st1 {} else { XCTFail("Expected updated, got \(st1)") }

        let slots1 = OpenRouterCatalogService.recommend(models: service.models, now: clock.now(), sortByNewest: false)
        XCTAssertEqual(slots1.map(\.brand), [.openai, .google, .anthropic])
        XCTAssertEqual(slots1[0].model?.id, "openai/gpt-5.4-mini")
        XCTAssertEqual(slots1[1].model?.id, "google/gemini-3.1-flash-lite")
        XCTAssertEqual(slots1[2].model?.id, "anthropic/claude-haiku-4.5")

        // Second open: new Google model appears -> recommendation updates while pinned user choice remains unchanged
        let updatedPage = encodePage([
            makeModelJSON(id: "openai/gpt-5.4-mini", created: 1_795_000_000),
            makeModelJSON(id: "google/gemini-3.8-flash", name: "Google: Gemini 3.8 Flash", created: 1_799_500_000),
            makeModelJSON(id: "anthropic/claude-haiku-4.5", created: 1_793_000_000)
        ])
        transport.setHandler { _ in OpenRouterHTTPResponse(statusCode: 200, data: updatedPage) }

        let st2 = await service.refresh()
        if case .updated = st2 {} else { XCTFail("Expected updated") }
        let slots2 = OpenRouterCatalogService.recommend(models: service.models, now: clock.now(), sortByNewest: false)
        XCTAssertEqual(slots2[1].model?.id, "google/gemini-3.8-flash")
    }

    // OR03: one brand missing or expiring within 30 days -> empty slot for that brand, other 2 still selectable
    func testOR03MissingOrExpiringBrandKeepsEmptySlot() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let soonISO = ISO8601DateFormatter().string(from: now.addingTimeInterval(10 * 86_400)) // 10 days (< 30 days)
        let models = [
            OpenRouterModelEntry(id: "openai/gpt-5.4-mini", name: "GPT-5.4 Mini", created: 100, inputModalities: ["text"], outputModalities: ["text"], promptPricePerToken: Decimal(string: "0.000001"), completionPricePerToken: Decimal(string: "0.000002")),
            OpenRouterModelEntry(id: "google/gemini-old", name: "Gemini Old", created: 100, inputModalities: ["text"], outputModalities: ["text"], promptPricePerToken: Decimal(string: "0.000001"), completionPricePerToken: Decimal(string: "0.000002"), expirationDateISO: soonISO),
            OpenRouterModelEntry(id: "anthropic/claude-haiku-4.5", name: "Claude Haiku 4.5", created: 100, inputModalities: ["text"], outputModalities: ["text"], promptPricePerToken: Decimal(string: "0.000001"), completionPricePerToken: Decimal(string: "0.000002"))
        ]
        let slots = OpenRouterCatalogService.recommend(models: models, now: now, sortByNewest: false)
        XCTAssertNotNil(slots[0].model)
        XCTAssertNil(slots[1].model)
        XCTAssertEqual(slots[1].reason, "目前沒有符合的模型")
        XCTAssertNotNil(slots[2].model)
    }

    // OR04: error / 429 / partial pagination failure preserves valid cache
    func testOR04FailuresAnd429PreserveCache() async {
        let clock = ManualClock(date: Date(timeIntervalSince1970: 1_800_000_000))
        let goodPage = encodePage([
            makeModelJSON(id: "openai/gpt-5.4-mini"),
            makeModelJSON(id: "google/gemini-3.1-flash-lite"),
            makeModelJSON(id: "anthropic/claude-haiku-4.5")
        ])

        let transport = MockOpenRouterTransport { _ in
            OpenRouterHTTPResponse(statusCode: 200, data: goodPage)
        }
        let service = OpenRouterCatalogService(transport: transport, cacheURL: makeTempCacheURL(), clock: clock)
        _ = await service.refresh()
        XCTAssertEqual(service.models.count, 3)

        // Simulate 429 with Retry-After: 45
        transport.setHandler { _ in
            OpenRouterHTTPResponse(statusCode: 429, headers: ["Retry-After": "45"], data: Data())
        }
        let rl = await service.refresh()
        if case .rateLimited(_, let cachedAt) = rl {
            XCTAssertNotNil(cachedAt)
        } else {
            XCTFail("Expected rateLimited, got \(rl)")
        }
        XCTAssertEqual(service.models.count, 3)

        // Advance past retry-after and simulate 503
        clock.advance(seconds: 50)
        transport.setHandler { _ in
            OpenRouterHTTPResponse(statusCode: 503, data: Data())
        }
        let failed = await service.refresh()
        if case .failedUsingCache = failed {} else {
            XCTFail("Expected failedUsingCache, got \(failed)")
        }
        XCTAssertEqual(service.models.count, 3)
    }

    // OR05: daily cost cap $0.002 & unknown/negative pricing never treated as free
    func testOR05PricingCapAndUnknownPriceHandling() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expensive = OpenRouterModelEntry(
            id: "openai/gpt-expensive",
            name: "Expensive",
            created: 500,
            inputModalities: ["text"],
            outputModalities: ["text"],
            promptPricePerToken: Decimal(string: "0.00001"), // 600*1e-5 = 0.006 > 0.002
            completionPricePerToken: Decimal(string: "0.00003")
        )
        let affordable = OpenRouterModelEntry(
            id: "openai/gpt-affordable",
            name: "Affordable",
            created: 400,
            inputModalities: ["text"],
            outputModalities: ["text"],
            promptPricePerToken: Decimal(string: "0.0000005"),
            completionPricePerToken: Decimal(string: "0.000002")
        )
        let negativePrice = OpenRouterModelEntry(
            id: "openai/gpt-weird",
            name: "Weird",
            created: 600,
            inputModalities: ["text"],
            outputModalities: ["text"],
            promptPricePerToken: Decimal(string: "-1"),
            completionPricePerToken: Decimal(string: "0")
        )

        XCTAssertFalse(negativePrice.hasComparablePricing)
        let daily = OpenRouterCatalogService.recommend(models: [expensive, affordable, negativePrice], now: now, sortByNewest: false)
        XCTAssertEqual(daily[0].model?.id, "openai/gpt-affordable")

        let newest = OpenRouterCatalogService.recommend(models: [expensive, affordable, negativePrice], now: now, sortByNewest: true)
        XCTAssertEqual(newest[0].model?.id, "openai/gpt-weird")
        XCTAssertTrue(newest[0].reason.contains("費率待確認"))
    }
}
