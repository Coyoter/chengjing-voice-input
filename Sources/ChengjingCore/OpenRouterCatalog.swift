import Foundation

public enum OpenRouterProviderBrand: String, CaseIterable, Codable, Sendable {
    case openai
    case google
    case anthropic

    public var displayName: String {
        switch self {
        case .openai: return "OpenAI"
        case .google: return "Google"
        case .anthropic: return "Anthropic"
        }
    }
}

public struct OpenRouterModelEntry: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let created: Double
    public let contextLength: Int?
    public let inputModalities: [String]
    public let outputModalities: [String]
    public let endpoints: [String]?
    public let supportedParameters: [String]
    public let promptPricePerToken: Decimal?
    public let completionPricePerToken: Decimal?
    public let requestPrice: Decimal?
    public let expirationDateISO: String?

    public init(
        id: String,
        name: String,
        created: Double,
        contextLength: Int? = nil,
        inputModalities: [String],
        outputModalities: [String],
        endpoints: [String]? = nil,
        supportedParameters: [String] = [],
        promptPricePerToken: Decimal?,
        completionPricePerToken: Decimal?,
        requestPrice: Decimal? = 0,
        expirationDateISO: String? = nil
    ) {
        self.id = id
        self.name = name
        self.created = created
        self.contextLength = contextLength
        self.inputModalities = inputModalities
        self.outputModalities = outputModalities
        self.endpoints = endpoints
        self.supportedParameters = supportedParameters
        self.promptPricePerToken = promptPricePerToken
        self.completionPricePerToken = completionPricePerToken
        self.requestPrice = requestPrice
        self.expirationDateISO = expirationDateISO
    }

    public var brandPrefix: String {
        id.split(separator: "/", maxSplits: 1).first.map(String.init)?.lowercased() ?? ""
    }

    public var shortName: String {
        if let colonRange = name.range(of: ": ") {
            return String(name[colonRange.upperBound...])
        }
        return name.isEmpty ? (id.split(separator: "/").last.map(String.init) ?? id) : name
    }

    public var hasComparablePricing: Bool {
        guard let p = promptPricePerToken, let c = completionPricePerToken, let r = requestPrice else {
            return false
        }
        return p >= 0 && c >= 0 && r >= 0
    }

    /// Reference short dictation cost C = 600 * prompt + 180 * completion + request (Spec §15.2).
    public var referenceShortCost: Decimal? {
        guard hasComparablePricing,
              let p = promptPricePerToken,
              let c = completionPricePerToken,
              let r = requestPrice else {
            return nil
        }
        return Decimal(600) * p + Decimal(180) * c + r
    }

    public var formattedMillionPricing: String {
        guard hasComparablePricing,
              let p = promptPricePerToken,
              let c = completionPricePerToken else {
            return "費率請查 OpenRouter"
        }
        let million = Decimal(1_000_000)
        return "$\(Self.formatDecimal(p * million)) / $\(Self.formatDecimal(c * million))"
    }

    private static func formatDecimal(_ value: Decimal) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 5
        formatter.usesGroupingSeparator = true
        return formatter.string(from: value as NSDecimalNumber) ?? "\(value)"
    }
}

public struct ProviderRecommendationSlot: Equatable, Sendable, Identifiable {
    public var id: String { brand.rawValue }
    public let brand: OpenRouterProviderBrand
    public let model: OpenRouterModelEntry?
    public let reason: String
    public let isOfflineSeed: Bool
    public let isPreviewFallback: Bool

    public init(
        brand: OpenRouterProviderBrand,
        model: OpenRouterModelEntry?,
        reason: String,
        isOfflineSeed: Bool = false,
        isPreviewFallback: Bool = false
    ) {
        self.brand = brand
        self.model = model
        self.reason = reason
        self.isOfflineSeed = isOfflineSeed
        self.isPreviewFallback = isPreviewFallback
    }
}

public struct OpenRouterCatalogCache: Codable, Equatable, Sendable {
    public static let currentFormatVersion = 1
    public let formatVersion: Int
    public let etag: String?
    public let fetchedAt: Date
    public let models: [OpenRouterModelEntry]

    public init(formatVersion: Int = currentFormatVersion, etag: String?, fetchedAt: Date, models: [OpenRouterModelEntry]) {
        self.formatVersion = formatVersion
        self.etag = etag
        self.fetchedAt = fetchedAt
        self.models = models
    }
}

public enum OpenRouterCatalogStatus: Equatable, Sendable {
    case idle
    case loading
    case updated(Date)
    case failedUsingCache(Date, String)
    case failedOfflineSeeds(String)
    case rateLimited(retryAfter: Date, cachedAt: Date?)
}

public struct OpenRouterHTTPResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let data: Data

    public init(statusCode: Int, headers: [String: String] = [:], data: Data) {
        self.statusCode = statusCode
        self.headers = headers
        self.data = data
    }

    public func headerValue(_ name: String) -> String? {
        let lower = name.lowercased()
        return headers.first { $0.key.lowercased() == lower }?.value
    }
}

public protocol OpenRouterHTTPTransport: Sendable {
    func perform(_ request: URLRequest) async throws -> OpenRouterHTTPResponse
}

public final class EphemeralOpenRouterTransport: OpenRouterHTTPTransport, @unchecked Sendable {
    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // Strictly refuse redirects on OpenRouter requests (Spec §15.3).
            completionHandler(nil)
        }
    }

    private let session: URLSession
    private let delegate = NoRedirectDelegate()

    public init(timeout: TimeInterval = 10) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func perform(_ request: URLRequest) async throws -> OpenRouterHTTPResponse {
        guard request.url?.scheme?.lowercased() == "https" else {
            throw URLError(.unsupportedURL)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        var headerMap: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            headerMap[String(describing: k)] = String(describing: v)
        }
        return OpenRouterHTTPResponse(statusCode: http.statusCode, headers: headerMap, data: data)
    }
}

/// Pure recommendation engine + live multi-page catalog loader with disk caching (Spec §15.1, §15.2).
public final class OpenRouterCatalogService: @unchecked Sendable {
    public static let dailyReferenceCostThreshold = Decimal(string: "0.002")!
    public static let minExpirationLeadSeconds: TimeInterval = 30 * 86_400

    private static let excludedIDPattern =
        #"(?:image|tts|nano-banana|lyria|cyber|embedding|moderation|realtime|computer-use|deep-research|audio|codex|router/|/auto$|:batch\b)"#
    private static let unstableVariantPattern =
        #"(?:preview|experimental|[-/]exp-|\btest-|beta|alpha|:free$)"#

    private let transport: OpenRouterHTTPTransport
    private let cacheURL: URL
    private let clock: ClockProviding
    private let lock = NSLock()

    private var cachedCatalog: OpenRouterCatalogCache?
    private var nextRequestID: UInt64 = 0
    private var latestAcceptedRequestID: UInt64 = 0
    private var inFlightTask: Task<OpenRouterCatalogStatus, Never>?
    private var rateLimitUntil: Date?

    public init(
        transport: OpenRouterHTTPTransport = EphemeralOpenRouterTransport(timeout: 8),
        cacheURL: URL? = nil,
        clock: ClockProviding = SystemClock()
    ) {
        self.transport = transport
        self.cacheURL = cacheURL ?? AppMetadata.cachesDirectory.appendingPathComponent("openrouter-catalog.json")
        self.clock = clock
        self.cachedCatalog = Self.loadCache(from: self.cacheURL)
    }

    public var currentCache: OpenRouterCatalogCache? {
        lock.lock()
        defer { lock.unlock() }
        return cachedCatalog
    }

    public var models: [OpenRouterModelEntry] {
        currentCache?.models ?? []
    }

    public func modelEntry(for id: String) -> OpenRouterModelEntry? {
        models.first { $0.id == id }
    }

    /// Re-fetches public `/api/v1/models` with pagination, cycle guard, ETag 304, 429 Retry-After,
    /// coalescing concurrent callers and ignoring stale older replies.
    @discardableResult
    public func refresh(forceNewRequest: Bool = false) async -> OpenRouterCatalogStatus {
        let now = clock.now()

        enum RefreshDecision {
            case rateLimited(Date, Date?)
            case join(Task<OpenRouterCatalogStatus, Never>)
            case started(UInt64, Task<OpenRouterCatalogStatus, Never>)
        }

        let decision: RefreshDecision = lock.withLock {
            if let until = rateLimitUntil, now < until {
                return .rateLimited(until, cachedCatalog?.fetchedAt)
            }
            if !forceNewRequest, let existing = inFlightTask {
                return .join(existing)
            }
            nextRequestID += 1
            let requestID = nextRequestID
            let existingETag = cachedCatalog?.etag
            let task = Task<OpenRouterCatalogStatus, Never> { [weak self] in
                guard let self else { return .idle }
                return await self.executeFetch(requestID: requestID, etag: existingETag)
            }
            inFlightTask = task
            return .started(requestID, task)
        }

        switch decision {
        case .rateLimited(let until, let cachedDate):
            return .rateLimited(retryAfter: until, cachedAt: cachedDate)
        case .join(let existing):
            return await existing.value
        case .started(let requestID, let task):
            let result = await task.value
            lock.withLock {
                if nextRequestID == requestID {
                    inFlightTask = nil
                }
            }
            return result
        }
    }

    private func executeFetch(requestID: UInt64, etag: String?) async -> OpenRouterCatalogStatus {
        var nextURL: URL? = AppMetadata.openRouterModelsURL
        var seenURLs: Set<String> = []
        var mergedByID: [String: OpenRouterModelEntry] = [:]
        var latestETag: String? = etag
        var isFirstPage = true

        do {
            while let url = nextURL {
                // Validate strict origin + path and cycle guard.
                guard url.scheme?.lowercased() == "https",
                      url.host?.lowercased() == "openrouter.ai",
                      url.path == "/api/v1/models",
                      seenURLs.count < 20,
                      !seenURLs.contains(url.absoluteString) else {
                    throw URLError(.badURL)
                }
                seenURLs.insert(url.absoluteString)

                var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8.0)
                req.httpMethod = "GET"
                req.httpShouldHandleCookies = false
                if isFirstPage, let etag, !etag.isEmpty {
                    req.setValue(etag, forHTTPHeaderField: "If-None-Match")
                }

                let response = try await transport.perform(req)
                if isFirstPage && response.statusCode == 304 {
                    let verifiedAt = clock.now()
                    return commit304(requestID: requestID, verifiedAt: verifiedAt)
                }

                if response.statusCode == 429 {
                    let waitSecs = Double(response.headerValue("Retry-After") ?? "") ?? 30.0
                    let retryDate = clock.now().addingTimeInterval(max(1.0, min(waitSecs, 3600.0)))
                    let cachedAt: Date? = lock.withLock {
                        rateLimitUntil = retryDate
                        return cachedCatalog?.fetchedAt
                    }
                    return .rateLimited(retryAfter: retryDate, cachedAt: cachedAt)
                }

                guard response.statusCode == 200 else {
                    throw URLError(.badServerResponse)
                }

                if isFirstPage, let newETag = response.headerValue("ETag") {
                    latestETag = newETag
                }
                isFirstPage = false

                let page = try Self.decodeCatalogPage(from: response.data)
                guard !page.models.isEmpty else {
                    throw URLError(.cannotParseResponse)
                }
                for entry in page.models {
                    mergedByID[entry.id] = entry
                }

                if let nextHref = page.nextURLString, !nextHref.isEmpty {
                    nextURL = URL(string: nextHref, relativeTo: AppMetadata.openRouterModelsURL)?.absoluteURL
                } else {
                    nextURL = nil
                }
            }

            guard !mergedByID.isEmpty else {
                throw URLError(.cannotParseResponse)
            }

            let sorted = mergedByID.values.sorted { a, b in
                if a.created != b.created { return a.created > b.created }
                return a.id < b.id
            }

            let fetchedAt = clock.now()
            let newCache = OpenRouterCatalogCache(etag: latestETag, fetchedAt: fetchedAt, models: sorted)
            return commitSuccess(requestID: requestID, cache: newCache)
        } catch {
            let existing = lock.withLock { cachedCatalog }
            if let existing {
                return .failedUsingCache(existing.fetchedAt, "無法更新 · 顯示上次清單")
            }
            return .failedOfflineSeeds("無法更新 · 顯示離線示例")
        }
    }

    private func commit304(requestID: UInt64, verifiedAt: Date) -> OpenRouterCatalogStatus {
        lock.lock()
        guard requestID >= latestAcceptedRequestID else {
            let fallbackDate = cachedCatalog?.fetchedAt ?? verifiedAt
            lock.unlock()
            return .updated(fallbackDate)
        }
        latestAcceptedRequestID = requestID
        if let existing = cachedCatalog {
            let refreshed = OpenRouterCatalogCache(
                etag: existing.etag,
                fetchedAt: verifiedAt,
                models: existing.models
            )
            cachedCatalog = refreshed
            let url = cacheURL
            lock.unlock()
            Self.saveCache(refreshed, to: url)
            return .updated(verifiedAt)
        }
        lock.unlock()
        return .updated(verifiedAt)
    }

    private func commitSuccess(requestID: UInt64, cache: OpenRouterCatalogCache) -> OpenRouterCatalogStatus {
        lock.lock()
        guard requestID >= latestAcceptedRequestID else {
            // Stale older response must NEVER overwrite newer catalog (OR04).
            let currentDate = cachedCatalog?.fetchedAt ?? cache.fetchedAt
            lock.unlock()
            return .updated(currentDate)
        }
        latestAcceptedRequestID = requestID
        cachedCatalog = cache
        let url = cacheURL
        lock.unlock()

        Self.saveCache(cache, to: url)
        return .updated(cache.fetchedAt)
    }

    // MARK: - Pure Recommendation Algorithm (Spec §15.2)

    public static func isBasicTextEligible(_ model: OpenRouterModelEntry) -> Bool {
        guard AppSettings.isValidOpenRouterModelID(model.id) else { return false }
        guard model.inputModalities.contains("text") else { return false }
        guard model.outputModalities.contains("text") else { return false }
        // Exclude models that output non-text modalities (e.g. image/audio generation).
        if model.outputModalities.contains(where: { $0 != "text" }) {
            return false
        }
        if let endpoints = model.endpoints, !endpoints.isEmpty {
            guard endpoints.contains("/api/v1/chat/completions") else { return false }
        }
        if model.id.range(of: excludedIDPattern, options: [.regularExpression, .caseInsensitive]) != nil {
            return false
        }
        return true
    }

    public static func isExpiredOrExpiringSoon(_ model: OpenRouterModelEntry, now: Date) -> Bool {
        guard let expStr = model.expirationDateISO, !expStr.isEmpty else { return false }
        guard let expDate = parseISODate(expStr) else { return false }
        return expDate.timeIntervalSince(now) <= minExpirationLeadSeconds
    }

    public static func isStableModel(_ model: OpenRouterModelEntry, now: Date) -> Bool {
        guard !isExpiredOrExpiringSoon(model, now: now) else { return false }
        if model.id.range(of: unstableVariantPattern, options: [.regularExpression, .caseInsensitive]) != nil {
            return false
        }
        return true
    }

    public static func recommend(
        models: [OpenRouterModelEntry]?,
        now: Date,
        sortByNewest: Bool
    ) -> [ProviderRecommendationSlot] {
        guard let models else {
            return factoryOfflineSlots()
        }

        let eligible = models.filter { isBasicTextEligible($0) && !isExpiredOrExpiringSoon($0, now: now) }

        return OpenRouterProviderBrand.allCases.map { brand in
            let brandModels = eligible.filter { $0.brandPrefix == brand.rawValue }
            let stable = brandModels.filter { isStableModel($0, now: now) }

            if stable.isEmpty {
                // Only fall back to preview/unstable candidate if truly no stable model exists, clearly labeled.
                if let preview = brandModels.sorted(by: newestTieBreak).first {
                    return ProviderRecommendationSlot(
                        brand: brand,
                        model: preview,
                        reason: "其他可選 · 預覽版本請確認穩定性",
                        isOfflineSeed: false,
                        isPreviewFallback: true
                    )
                }
                return ProviderRecommendationSlot(
                    brand: brand,
                    model: nil,
                    reason: "目前沒有符合的模型"
                )
            }

            if sortByNewest {
                let newest = stable.sorted(by: newestTieBreak).first!
                let reason = newest.hasComparablePricing ? "最新上架" : "最新上架 · 費率待確認"
                return ProviderRecommendationSlot(brand: brand, model: newest, reason: reason)
            }

            let priced = stable.filter { $0.hasComparablePricing }
            let underDailyCap = priced.filter { ($0.referenceShortCost ?? Decimal.greatestFiniteMagnitude) <= dailyReferenceCostThreshold }

            if let pick = underDailyCap.sorted(by: dailyTieBreak).first {
                return ProviderRecommendationSlot(brand: brand, model: pick, reason: "近期上架 · 日常費率")
            }
            if let pick = priced.sorted(by: dailyTieBreak).first {
                return ProviderRecommendationSlot(brand: brand, model: pick, reason: "最新可用 · 請確認費率")
            }
            let unknownPriced = stable.sorted(by: newestTieBreak).first!
            return ProviderRecommendationSlot(brand: brand, model: unknownPriced, reason: "最新可用 · 費率待確認")
        }
    }

    public static func factoryOfflineSlots() -> [ProviderRecommendationSlot] {
        OpenRouterProviderBrand.allCases.enumerated().map { idx, brand in
            let seed = AppMetadata.openRouterSeedModels[idx]
            let entry = OpenRouterModelEntry(
                id: seed.id,
                name: seed.name,
                created: 0,
                inputModalities: ["text"],
                outputModalities: ["text"],
                promptPricePerToken: nil,
                completionPricePerToken: nil,
                requestPrice: nil
            )
            return ProviderRecommendationSlot(
                brand: brand,
                model: entry,
                reason: "離線示例 · 待連線確認",
                isOfflineSeed: true
            )
        }
    }

    private static func dailyTieBreak(_ a: OpenRouterModelEntry, _ b: OpenRouterModelEntry) -> Bool {
        if a.created != b.created { return a.created > b.created }
        let ca = a.referenceShortCost ?? Decimal.greatestFiniteMagnitude
        let cb = b.referenceShortCost ?? Decimal.greatestFiniteMagnitude
        if ca != cb { return ca < cb }
        return a.id < b.id
    }

    private static func newestTieBreak(_ a: OpenRouterModelEntry, _ b: OpenRouterModelEntry) -> Bool {
        if a.created != b.created { return a.created > b.created }
        return a.id < b.id
    }

    // MARK: - JSON Decoding & Disk Cache

    private struct DecodedPage {
        let models: [OpenRouterModelEntry]
        let nextURLString: String?
    }

    private static func decodeCatalogPage(from data: Data) throws -> DecodedPage {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawList = root["data"] as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }

        let links = root["links"] as? [String: Any]
        let nextStr = links?["next"] as? String

        var parsed: [OpenRouterModelEntry] = []
        parsed.reserveCapacity(rawList.count)

        for item in rawList {
            guard let id = item["id"] as? String else { continue }
            let name = (item["name"] as? String) ?? id
            let created = parseDouble(item["created"]) ?? 0
            let contextLength = parseInt(item["context_length"])

            let arch = item["architecture"] as? [String: Any]
            let inMods = (arch?["input_modalities"] as? [String]) ?? ["text"]
            let outMods = (arch?["output_modalities"] as? [String]) ?? ["text"]
            let endpoints = item["endpoints"] as? [String]
            let supportedParams = (item["supported_parameters"] as? [String]) ?? []

            let pricing = item["pricing"] as? [String: Any]
            let promptPrice = parseDecimal(pricing?["prompt"])
            let completionPrice = parseDecimal(pricing?["completion"])
            let requestPrice = pricing?["request"] == nil ? Decimal(0) : parseDecimal(pricing?["request"])
            let expiration = item["expiration_date"] as? String

            parsed.append(OpenRouterModelEntry(
                id: id,
                name: name,
                created: created,
                contextLength: contextLength,
                inputModalities: inMods,
                outputModalities: outMods,
                endpoints: endpoints,
                supportedParameters: supportedParams,
                promptPricePerToken: promptPrice,
                completionPricePerToken: completionPrice,
                requestPrice: requestPrice,
                expirationDateISO: expiration
            ))
        }

        return DecodedPage(models: parsed, nextURLString: nextStr)
    }

    private static func parseDecimal(_ raw: Any?) -> Decimal? {
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let d = Decimal(string: trimmed, locale: Locale(identifier: "en_US_POSIX")), !d.isNaN, d >= 0 else {
                return nil
            }
            return d
        }
        if let num = raw as? NSNumber {
            let d = num.decimalValue
            guard !d.isNaN, d >= 0 else { return nil }
            return d
        }
        return nil
    }

    private static func parseDouble(_ raw: Any?) -> Double? {
        if let d = raw as? Double, d.isFinite { return d }
        if let i = raw as? Int { return Double(i) }
        if let s = raw as? String, let d = Double(s), d.isFinite { return d }
        return nil
    }

    private static func parseInt(_ raw: Any?) -> Int? {
        if let i = raw as? Int { return i }
        if let d = raw as? Double, d.isFinite { return Int(d) }
        if let s = raw as? String { return Int(s) }
        return nil
    }

    private static func parseISODate(_ raw: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: raw) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: raw) { return d }
        iso.formatOptions = [.withFullDate]
        return iso.date(from: raw)
    }

    private static func loadCache(from url: URL) -> OpenRouterCatalogCache? {
        guard let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(OpenRouterCatalogCache.self, from: data),
              cache.formatVersion == OpenRouterCatalogCache.currentFormatVersion,
              !cache.models.isEmpty else {
            return nil
        }
        return cache
    }

    private static func saveCache(_ cache: OpenRouterCatalogCache, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(cache) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
