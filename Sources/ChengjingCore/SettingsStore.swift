import Foundation

public enum AppearancePreference: String, Codable, CaseIterable, Sendable {
    case system
    case light
    case dark

    public var displayName: String {
        switch self {
        case .system: return "跟隨系統"
        case .light: return "淺色"
        case .dark: return "深色"
        }
    }
}

public enum CommandSidePreference: String, Codable, CaseIterable, Sendable {
    case left
    case right

    public var keyCode: UInt16 {
        switch self {
        case .left: return 55
        case .right: return 54
        }
    }

    public var oppositeKeyCode: UInt16 {
        switch self {
        case .left: return 54
        case .right: return 55
        }
    }

    public var shortLabel: String {
        switch self {
        case .left: return "⌘ 左側"
        case .right: return "⌘ 右側"
        }
    }

    public var heroSideText: String {
        switch self {
        case .left: return "左"
        case .right: return "右"
        }
    }
}

public struct LocalModelDescriptor: Equatable, Sendable {
    public let recognizer: RecognizerPreference
    public let displayName: String
    public let shortName: String
    public let filename: String
    public let revision: String
    public let downloadURL: URL
    public let expectedBytes: Int64
    public let expectedSHA256: String
    public let requiredFreeBytes: Int64
    public let displaySize: String
    public let verifyingSizeText: String

    public var fileURL: URL {
        AppMetadata.modelsDirectory.appendingPathComponent(filename, isDirectory: false)
    }

    public init(
        recognizer: RecognizerPreference,
        displayName: String,
        shortName: String,
        filename: String,
        revision: String,
        downloadURL: URL,
        expectedBytes: Int64,
        expectedSHA256: String,
        requiredFreeBytes: Int64,
        displaySize: String,
        verifyingSizeText: String
    ) {
        self.recognizer = recognizer
        self.displayName = displayName
        self.shortName = shortName
        self.filename = filename
        self.revision = revision
        self.downloadURL = downloadURL
        self.expectedBytes = expectedBytes
        self.expectedSHA256 = expectedSHA256
        self.requiredFreeBytes = requiredFreeBytes
        self.displaySize = displaySize
        self.verifyingSizeText = verifyingSizeText
    }
}

public enum RecognizerPreference: String, Codable, CaseIterable, Sendable {
    case appleSpeech = "apple-speech"
    case cohereNanoQ8 = "cohere-nano-q8"
    case qwen3Asr17B = "qwen3-asr-1.7b-q8"

    public var displayName: String {
        switch self {
        case .appleSpeech: return "Apple Speech"
        case .cohereNanoQ8: return "Cohere Transcribe 2 Nano"
        case .qwen3Asr17B: return "Qwen3-ASR 1.7B"
        }
    }

    public var segmentTitle: String {
        switch self {
        case .appleSpeech: return "Apple Speech"
        case .cohereNanoQ8: return "Cohere Nano"
        case .qwen3Asr17B: return "Qwen3-ASR 1.7B"
        }
    }

    public var footerName: String {
        switch self {
        case .appleSpeech: return "Apple Speech"
        case .cohereNanoQ8: return "Cohere Nano"
        case .qwen3Asr17B: return "Qwen3-ASR 1.7B"
        }
    }

    public var isLocalGGUF: Bool {
        switch self {
        case .cohereNanoQ8, .qwen3Asr17B:
            return true
        case .appleSpeech:
            return false
        }
    }
}

public enum DictationLocale: String, Codable, CaseIterable, Sendable, Identifiable {
    case zhTW = "zh-TW"
    case enUS = "en-US"
    case jaJP = "ja-JP"
    case zhHK = "zh-HK"
    case koKR = "ko-KR"
    case zhCN = "zh-CN"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .zhTW: return "繁體中文（台灣）"
        case .enUS: return "English (US)"
        case .jaJP: return "日本語"
        case .zhHK: return "廣東話（香港）"
        case .koKR: return "한국어"
        case .zhCN: return "简体中文（中国）"
        }
    }

    /// Cohere Transcribe 2 Nano language hint, nil if unsupported (zh-HK).
    public var cohereLanguageCode: String? {
        switch self {
        case .zhTW, .zhCN: return "zh"
        case .enUS: return "en"
        case .jaJP: return "ja"
        case .koKR: return "ko"
        case .zhHK: return nil
        }
    }

    /// Qwen3-ASR 1.7B language hint (natively supports Cantonese yue as well as zh/en/ja/ko).
    public var qwen3LanguageCode: String {
        switch self {
        case .zhTW, .zhCN: return "zh"
        case .enUS: return "en"
        case .jaJP: return "ja"
        case .koKR: return "ko"
        case .zhHK: return "yue"
        }
    }

    /// Unified local GGUF worker language code for a given recognizer.
    public func localWorkerLanguageCode(for recognizer: RecognizerPreference) -> String? {
        switch recognizer {
        case .cohereNanoQ8:
            return cohereLanguageCode
        case .qwen3Asr17B:
            return qwen3LanguageCode
        case .appleSpeech:
            return nil
        }
    }

    public func isSupported(by recognizer: RecognizerPreference) -> Bool {
        switch recognizer {
        case .appleSpeech, .qwen3Asr17B:
            return true
        case .cohereNanoQ8:
            return supportsCohere
        }
    }

    public var supportsCohere: Bool {
        cohereLanguageCode != nil
    }

    public var appleCandidateIdentifiers: [String] {
        switch self {
        case .zhTW: return ["zh-Hant-TW", "zh-TW"]
        case .enUS: return ["en-US"]
        case .jaJP: return ["ja-JP"]
        case .zhHK: return ["yue-Hant-HK", "yue-HK", "zh-Hant-HK", "zh-HK"]
        case .koKR: return ["ko-KR"]
        case .zhCN: return ["zh-Hans-CN", "zh-CN"]
        }
    }
}

public enum PolisherPreference: String, Codable, CaseIterable, Sendable {
    case off
    case appleIntelligence = "apple-intelligence"
    case openRouter = "openrouter"

    public var displayName: String {
        switch self {
        case .off: return "關閉"
        case .appleIntelligence: return "Apple Intelligence"
        case .openRouter: return "OpenRouter"
        }
    }

    public var subtitle: String {
        switch self {
        case .off: return "保留原始轉錄"
        case .appleIntelligence: return "在 Mac 上潤飾"
        case .openRouter: return "用個人金鑰潤飾"
        }
    }

    public var footerLabel: String {
        switch self {
        case .off: return "AI 潤飾已關閉"
        case .appleIntelligence: return "Apple Intelligence"
        case .openRouter: return "OpenRouter"
        }
    }
}

public enum PolishStyle: String, Codable, CaseIterable, Sendable {
    case punctuation
    case daily
    case formal
    case custom

    public var displayName: String {
        switch self {
        case .punctuation: return "標點校正"
        case .daily: return "日常校對"
        case .formal: return "正式書寫"
        case .custom: return "自訂"
        }
    }

    public var editorTitle: String {
        "\(displayName)規則"
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var appearance: AppearancePreference
    public var commandSide: CommandSidePreference
    public var recognizer: RecognizerPreference
    public var locale: DictationLocale
    public var submitOnEnter: Bool
    public var polisher: PolisherPreference
    public var style: PolishStyle
    public var customRule: String
    public var openRouterModel: String
    public var cloudConsentVersion: Int
    public var openRouterModelConfirmed: Bool

    public static let currentSchemaVersion = 1
    public static let maxCustomRuleCharacters = 4_000

    public init(
        schemaVersion: Int = currentSchemaVersion,
        appearance: AppearancePreference = .system,
        commandSide: CommandSidePreference = .right,
        recognizer: RecognizerPreference = .cohereNanoQ8,
        locale: DictationLocale = .zhTW,
        submitOnEnter: Bool = true,
        polisher: PolisherPreference = .off,
        style: PolishStyle = .daily,
        customRule: String = "",
        openRouterModel: String = "google/gemini-3.1-flash-lite",
        cloudConsentVersion: Int = 0,
        openRouterModelConfirmed: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.appearance = appearance
        self.commandSide = commandSide
        self.recognizer = recognizer
        self.locale = locale
        self.submitOnEnter = submitOnEnter
        self.polisher = polisher
        self.style = style
        self.customRule = customRule
        self.openRouterModel = openRouterModel
        self.cloudConsentVersion = cloudConsentVersion
        self.openRouterModelConfirmed = openRouterModelConfirmed
    }

    public var hasValidCloudConsent: Bool {
        cloudConsentVersion >= AppMetadata.currentCloudConsentVersion
    }

    public var hasUsableCustomRule: Bool {
        let trimmed = customRule.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= Self.maxCustomRuleCharacters
    }

    /// Normalize settings against OS capabilities and engine/locale compatibility.
    /// Never silently switches to cloud (OpenRouter).
    public mutating func normalize(osVersion: OSVersionInfo) -> [String] {
        var notices: [String] = []
        schemaVersion = Self.currentSchemaVersion

        if !osVersion.supportsAppleSpeechAndIntelligence {
            if recognizer == .appleSpeech {
                recognizer = .cohereNanoQ8
                notices.append("此 macOS 版本僅支援本機語音模型，已自動調整。")
            }
            if polisher == .appleIntelligence {
                polisher = .off
                notices.append("此 macOS 版本不支援 Apple Intelligence，已改為關閉潤飾。")
            }
        }

        if recognizer == .cohereNanoQ8 && !locale.supportsCohere {
            locale = .zhTW
            notices.append("Cohere Transcribe 2 Nano 尚未支援廣東話（香港），已切回繁體中文（台灣）。")
        }

        if customRule.count > Self.maxCustomRuleCharacters {
            customRule = String(customRule.prefix(Self.maxCustomRuleCharacters))
        }

        if !Self.isValidOpenRouterModelID(openRouterModel) {
            openRouterModel = "google/gemini-3.1-flash-lite"
            openRouterModelConfirmed = false
        }

        return notices
    }

    public static func isValidOpenRouterModelID(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 160 else { return false }
        guard trimmed == raw else { return false }
        // Must strictly match provider/model or provider/model:variant, no URLs/whitespace/query/control chars.
        let pattern = #"^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*(?::[A-Za-z0-9._-]+)?$"#
        return trimmed.range(of: pattern, options: .regularExpression) != nil
    }
}

public final class SettingsStore: @unchecked Sendable {
    private let lock = NSLock()
    private let fileURL: URL
    private let osVersion: OSVersionInfo
    private var _settings: AppSettings
    private var _migrationNotices: [String] = []

    public init(fileURL: URL? = nil, osVersion: OSVersionInfo = .current) {
        let resolvedURL = fileURL ?? AppMetadata.applicationSupportDirectory.appendingPathComponent("settings.json")
        self.fileURL = resolvedURL
        self.osVersion = osVersion

        var loaded = AppSettings()
        if let data = try? Data(contentsOf: resolvedURL),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            loaded = decoded
        }
        let notices = loaded.normalize(osVersion: osVersion)
        self._settings = loaded
        self._migrationNotices = notices
        if !notices.isEmpty {
            Self.persist(loaded, to: resolvedURL)
        }
    }

    public var current: AppSettings {
        lock.lock()
        defer { lock.unlock() }
        return _settings
    }

    public var migrationNotices: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _migrationNotices
    }

    @discardableResult
    public func update(_ transform: (inout AppSettings) -> Void) -> AppSettings {
        lock.lock()
        var copy = _settings
        transform(&copy)
        _ = copy.normalize(osVersion: osVersion)
        _settings = copy
        let snapshot = copy
        let url = fileURL
        lock.unlock()
        Self.persist(snapshot, to: url)
        return snapshot
    }

    public func snapshot() -> AppSettings {
        current
    }

    private static func persist(_ settings: AppSettings, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(settings) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
