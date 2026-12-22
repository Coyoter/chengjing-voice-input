import Foundation

public enum AppMetadata {
    public static let displayName = "澄境語音輸入法"
    public static let internalName = "ChengjingVoice"
    public static let defaultBundleIdentifier = "local.chengjing.voiceinput"
    public static let version = "1.2.2"
    public static let build = "10"
    public static let currentCloudConsentVersion = 1

    /// Unique 64-bit tag attached to CGEventSource.userData on self-posted events.
    public static let selfEventMarker: Int64 = 0x434A_564F_4943_4531

    // Pinned Cohere Transcribe 2 Nano Q8_0 GGUF artifact (Spec §13)
    public static let cohereModelFilename = "cohere-transcribe-2.0-nano-Q8_0.gguf"
    public static let cohereModelRevision = "e964315c3683c5c767418452ccce0819f455ac11"
    public static let cohereDownloadURL = URL(
        string: "https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/e964315c3683c5c767418452ccce0819f455ac11/cohere-transcribe-2.0-nano-Q8_0.gguf"
    )!
    public static let cohereExpectedBytes: Int64 = 527_797_280
    public static let cohereExpectedSHA256 = "2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89"
    public static let cohereDiskSafetyMarginBytes: Int64 = 32_000_000
    public static let cohereRequiredFreeBytes: Int64 = cohereExpectedBytes + cohereDiskSafetyMarginBytes
    public static let cohereDisplaySizeMB = "527.8"
    public static let cohereDisplayRoundedMB = "528 MB"

    // Pinned Qwen3-ASR 1.7B Q8_0 GGUF artifact (Apache-2.0, handy-computer/Qwen3-ASR-1.7B-gguf)
    public static let qwen3Asr17BFilename = "Qwen3-ASR-1.7B-Q8_0.gguf"
    public static let qwen3Asr17BRevision = "0e0a596e3959c3f3f2ab7d443a5b6f0f4a4bba6f"
    public static let qwen3Asr17BDownloadURL = URL(
        string: "https://huggingface.co/handy-computer/Qwen3-ASR-1.7B-gguf/resolve/0e0a596e3959c3f3f2ab7d443a5b6f0f4a4bba6f/Qwen3-ASR-1.7B-Q8_0.gguf"
    )!
    public static let qwen3Asr17BExpectedBytes: Int64 = 2_185_030_624
    public static let qwen3Asr17BExpectedSHA256 = "9a0d81792dfea2d5f278b8a63deb3ea6e02139ce42c2301f32ea19c4f77526b7"
    public static let qwen3Asr17BDiskSafetyMarginBytes: Int64 = 64_000_000
    public static let qwen3Asr17BRequiredFreeBytes: Int64 = qwen3Asr17BExpectedBytes + qwen3Asr17BDiskSafetyMarginBytes
    public static let qwen3Asr17BDisplaySize = "2.19 GB"

    public static func formatRequiredSize(_ bytes: Int64) -> String {
        if bytes >= 1_000_000_000 {
            return String(format: "%.2f GB", Double(bytes) / 1_000_000_000.0)
        }
        let mb = Int(ceil(Double(bytes) / 1_000_000.0))
        return "\(mb) MB"
    }

    public static func formatDownloadProgress(written: Int64, total: Int64) -> String {
        if total >= 1_000_000_000 {
            let wGB = String(format: "%.2f", Double(written) / 1_000_000_000.0)
            let tGB = String(format: "%.2f", Double(total) / 1_000_000_000.0)
            return "\(wGB) / \(tGB) GB"
        }
        let wMB = String(format: "%.1f", Double(written) / 1_000_000.0)
        let tMB = String(format: "%.1f", Double(total) / 1_000_000.0)
        return "\(wMB) / \(tMB) MB"
    }

    // OpenRouter endpoints (Spec §15)
    public static let openRouterModelsURL = URL(string: "https://openrouter.ai/api/v1/models")!
    public static let openRouterChatCompletionsURL = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    public static let openRouterKeysURL = URL(string: "https://openrouter.ai/settings/keys")!
    public static let openRouterPrivacyURL = URL(string: "https://openrouter.ai/settings/privacy")!

    public static let openRouterSeedModels: [(provider: String, id: String, name: String)] = [
        ("OpenAI", "openai/gpt-5.4-mini", "gpt-5.4-mini"),
        ("Google", "google/gemini-3.1-flash-lite", "gemini-3.1-flash-lite"),
        ("Anthropic", "anthropic/claude-haiku-4.5", "claude-haiku-4.5")
    ]

    public static var bundleIdentifier: String {
        Bundle.main.bundleIdentifier ?? defaultBundleIdentifier
    }

    public static var displayVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return "v\(short ?? version)"
    }

    public static var applicationSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent(internalName, isDirectory: true)
    }

    public static var modelsDirectory: URL {
        applicationSupportDirectory.appendingPathComponent("Models", isDirectory: true)
    }

    public static var cohereModelFileURL: URL {
        modelsDirectory.appendingPathComponent(cohereModelFilename, isDirectory: false)
    }

    public static var qwen3Asr17BModelFileURL: URL {
        modelsDirectory.appendingPathComponent(qwen3Asr17BFilename, isDirectory: false)
    }

    public static var cohereModelDescriptor: LocalModelDescriptor {
        LocalModelDescriptor(
            recognizer: .cohereNanoQ8,
            displayName: "Cohere Transcribe 2 Nano",
            shortName: "Cohere Nano",
            filename: cohereModelFilename,
            revision: cohereModelRevision,
            downloadURL: cohereDownloadURL,
            expectedBytes: cohereExpectedBytes,
            expectedSHA256: cohereExpectedSHA256,
            requiredFreeBytes: cohereRequiredFreeBytes,
            displaySize: cohereDisplayRoundedMB,
            verifyingSizeText: "\(cohereDisplaySizeMB) / \(cohereDisplaySizeMB) MB"
        )
    }

    public static var qwen3Asr17BModelDescriptor: LocalModelDescriptor {
        LocalModelDescriptor(
            recognizer: .qwen3Asr17B,
            displayName: "Qwen3-ASR 1.7B",
            shortName: "Qwen3-ASR 1.7B",
            filename: qwen3Asr17BFilename,
            revision: qwen3Asr17BRevision,
            downloadURL: qwen3Asr17BDownloadURL,
            expectedBytes: qwen3Asr17BExpectedBytes,
            expectedSHA256: qwen3Asr17BExpectedSHA256,
            requiredFreeBytes: qwen3Asr17BRequiredFreeBytes,
            displaySize: qwen3Asr17BDisplaySize,
            verifyingSizeText: "\(qwen3Asr17BDisplaySize) / \(qwen3Asr17BDisplaySize)"
        )
    }

    public static func localModelDescriptor(for recognizer: RecognizerPreference) -> LocalModelDescriptor? {
        switch recognizer {
        case .cohereNanoQ8:
            return cohereModelDescriptor
        case .qwen3Asr17B:
            return qwen3Asr17BModelDescriptor
        case .appleSpeech:
            return nil
        }
    }

    public static var cachesDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches", isDirectory: true)
        return base.appendingPathComponent(internalName, isDirectory: true)
    }

    public static var instanceLockURL: URL {
        applicationSupportDirectory.appendingPathComponent("instance.lock", isDirectory: false)
    }
}

public struct OSVersionInfo: Sendable, Equatable {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int = 0) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public static var current: OSVersionInfo {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return OSVersionInfo(major: v.majorVersion, minor: v.minorVersion, patch: v.patchVersion)
    }

    /// Apple SpeechAnalyzer / FoundationModels require macOS 26.0+.
    public var supportsAppleSpeechAndIntelligence: Bool {
        major >= 26
    }

    /// Scoped per-app cross-app authorization API was introduced in macOS 27.3+.
    public var supportsScopedCrossAppAuthorization: Bool {
        major > 27 || (major == 27 && minor >= 3)
    }

    /// NSPasteboard.accessBehavior was introduced in macOS 15.4+.
    public var supportsPasteboardAccessBehavior: Bool {
        major > 15 || (major == 15 && minor >= 4)
    }
}
