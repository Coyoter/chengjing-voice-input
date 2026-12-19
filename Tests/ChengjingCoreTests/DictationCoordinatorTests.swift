import XCTest
@preconcurrency import AVFoundation
@testable import ChengjingCore

final class FakeNanoWorker: NanoWorkerManaging, @unchecked Sendable {
    var nextResponse = NanoWorkerResponse(requestID: 1, status: .ok, text: "明天十點開會")
    var terminateCount = 0
    var preparedModelURL: URL?
    var preparedLanguageCode: String?

    func prepareSession(modelURL: URL, languageCode: String) async throws -> String {
        preparedModelURL = modelURL
        preparedLanguageCode = languageCode
        return "metal"
    }
    func transcribe(kind: NanoWorkerRequestKind, languageCode: String, samples: [Float], timeoutSeconds: TimeInterval) async throws -> NanoWorkerResponse {
        nextResponse
    }
    func terminateSession() async { terminateCount += 1 }
}

final class FakeAppleSpeech: AppleSpeechRecognizing, @unchecked Sendable {
    var finalText = "蘋果語音測試"
    func checkAvailability(for locale: DictationLocale) async -> AppleSpeechAvailabilityStatus { .ready(resolvedLocaleIdentifier: locale.rawValue) }
    func prepare(locale: DictationLocale, onStatusProgress: @escaping @Sendable (String) -> Void) async throws -> AVAudioFormat {
        AudioCaptureService.makeCohereFormat()
    }
    func startStreaming(onPartial: @escaping @Sendable (String) -> Void) async throws {}
    func appendBuffer(_ buffer: AVAudioPCMBuffer) {}
    func finish(timeoutSeconds: TimeInterval) async throws -> String { finalText }
    func cancel() async {}
}

final class FakeAudioCapture: AudioCapturing, @unchecked Sendable {
    var startCount = 0
    var stopCount = 0
    var samples: [Float] = Array(repeating: 0.1, count: 16_000)

    func start(
        targetFormat: AVAudioFormat,
        onLevel: @escaping @Sendable (Float) -> Void,
        onPCMBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onError: @escaping @Sendable (AudioCaptureError) -> Void
    ) throws {
        startCount += 1
    }

    func stop() { stopCount += 1 }
    func snapshotFloat16kSamples() -> [Float] { samples }
}

final class DelayedPolisher: TextPolishing, @unchecked Sendable {
    let delayNs: UInt64
    let result: PolishResult
    public private(set) var callCount = 0

    init(delayNs: UInt64, result: PolishResult) {
        self.delayNs = delayNs
        self.result = result
    }

    func polish(transcript: String, settings: AppSettings) async -> PolishResult {
        callCount += 1
        if delayNs > 0 {
            try? await Task.sleep(nanoseconds: delayNs)
        }
        return result
    }
}

final class DictationCoordinatorTests: XCTestCase {
    private func makeReadyModelStore() throws -> ModelStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("coord-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("nano.gguf")
        let data = Data("GGUF-FAKE-READY".utf8)
        try data.write(to: fileURL)
        return ModelStore(
            modelFileURL: fileURL,
            expectedBytes: Int64(data.count),
            expectedSHA256: "0",
            diskChecker: MockDiskChecker(bytes: 1_000_000_000)
        )
    }

    // OS01: macOS 15 compatibility migration never crashes and never silently switches to cloud OpenRouter
    func testOS01MacOS15MigrationNeverEnablesCloud() {
        var settings = AppSettings(
            recognizer: .appleSpeech,
            locale: .zhHK,
            polisher: .appleIntelligence
        )
        let notices = settings.normalize(osVersion: OSVersionInfo(major: 15, minor: 4))
        XCTAssertEqual(settings.recognizer, .cohereNanoQ8)
        XCTAssertEqual(settings.polisher, .off)
        XCTAssertEqual(settings.locale, .zhTW)
        XCTAssertFalse(notices.isEmpty)
    }

    // ASR02: Apple SpeechSegmentMerger replaces overlapping volatile segments & preserves finalized segments
    func testASR02AppleSpeechSegmentMergerReplacesVolatileAndKeepsFinalized() {
        var merger = SpeechSegmentMerger()
        XCTAssertEqual(merger.apply(.init(startSeconds: 0.0, endSeconds: 1.0, text: "明天", isFinal: false)), "明天")
        XCTAssertEqual(merger.apply(.init(startSeconds: 0.0, endSeconds: 1.5, text: "明天十點", isFinal: true)), "明天十點")
        XCTAssertEqual(merger.apply(.init(startSeconds: 1.5, endSeconds: 2.2, text: "開", isFinal: false)), "明天十點開")
        // Empty hypothesis clears volatile segment cleanly
        XCTAssertEqual(merger.apply(.init(startSeconds: 1.5, endSeconds: 2.2, text: "", isFinal: false)), "明天十點")
        XCTAssertEqual(merger.apply(.init(startSeconds: 1.5, endSeconds: 2.5, text: "開會", isFinal: true)), "明天十點開會")
        XCTAssertEqual(merger.finalizedOnlyText, "明天十點開會")

        // English words join with single space
        var enMerger = SpeechSegmentMerger()
        _ = enMerger.apply(.init(startSeconds: 0.0, endSeconds: 1.0, text: "Hello", isFinal: true))
        _ = enMerger.apply(.init(startSeconds: 1.0, endSeconds: 2.0, text: "Jeff", isFinal: true))
        XCTAssertEqual(enMerger.finalizedOnlyText, "Hello Jeff")
    }

    // AX06: Secure/password field -> zero audio capture, zero polish calls, clear notice
    @MainActor
    func testAX06SecureFieldZeroRecordingZeroCloud() async throws {
        let tmpSettings = FileManager.default.temporaryDirectory.appendingPathComponent("s-\(UUID().uuidString).json")
        let settingsStore = SettingsStore(fileURL: tmpSettings)
        let modelStore = try makeReadyModelStore()
        let audio = FakeAudioCapture()
        let prober = FakeTargetProber()
        prober.captureResult = .failure(.secureInputOrPasswordField)
        let polisher = DelayedPolisher(delayNs: 0, result: PolishResult(adoptedCandidate: true, text: "nope"))
        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
        let poster = FakeEventPoster()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster)

        let coord = DictationCoordinator(
            settingsStore: settingsStore,
            modelStore: modelStore,
            nanoWorker: FakeNanoWorker(),
            appleSpeech: FakeAppleSpeech(),
            audioCapture: audio,
            targetProber: prober,
            textInjector: injector,
            openRouterPolisher: polisher,
            applePolisher: polisher,
            recentTextStore: RecentTextStore()
        )

        coord.startExternalDictation()
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(audio.startCount, 0, "Secure field must never start microphone")
        XCTAssertEqual(polisher.callCount, 0, "Secure field must never send to cloud")
        XCTAssertEqual(coord.uiState.phase, .notice)
        XCTAssertEqual(coord.uiState.noticeMessage, "此欄位受保護，無法聽寫。")
    }

    // UI06: Trial mode completes in-app only, zero external insertion, zero Return, clear empties result
    @MainActor
    func testUI06TrialModeNeverWritesExternal() async throws {
        let tmpSettings = FileManager.default.temporaryDirectory.appendingPathComponent("s-\(UUID().uuidString).json")
        let settingsStore = SettingsStore(fileURL: tmpSettings)
        let modelStore = try makeReadyModelStore()
        let audio = FakeAudioCapture()
        let worker = FakeNanoWorker()
        worker.nextResponse = NanoWorkerResponse(requestID: 1, status: .ok, text: "試說一句繁體中文")
        let prober = FakeTargetProber()
        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
        let poster = FakeEventPoster()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster)
        let polisher = DelayedPolisher(delayNs: 0, result: PolishResult(adoptedCandidate: false, text: ""))

        let coord = DictationCoordinator(
            settingsStore: settingsStore,
            modelStore: modelStore,
            nanoWorker: worker,
            appleSpeech: FakeAppleSpeech(),
            audioCapture: audio,
            targetProber: prober,
            textInjector: injector,
            openRouterPolisher: polisher,
            applePolisher: polisher,
            recentTextStore: RecentTextStore()
        )

        coord.startTrialDictation()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(coord.uiState.phase, .listening)

        coord.completeTrial()
        try await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertEqual(coord.uiState.trialFinalText, "試說一句繁體中文")
        XCTAssertEqual(poster.commandVCount, 0)
        XCTAssertEqual(poster.unicodeBatches.count, 0)
        XCTAssertEqual(poster.returnCount, 0)

        coord.clearTrialResult()
        XCTAssertNil(coord.uiState.trialFinalText)
    }

    // ASR03: Truncated Cohere final MUST error and NEVER deliver half-sentence
    @MainActor
    func testASR03TruncatedFinalNeverDelivered() async throws {
        let tmpSettings = FileManager.default.temporaryDirectory.appendingPathComponent("s-\(UUID().uuidString).json")
        let settingsStore = SettingsStore(fileURL: tmpSettings)
        let modelStore = try makeReadyModelStore()
        let audio = FakeAudioCapture()
        let worker = FakeNanoWorker()
        worker.nextResponse = NanoWorkerResponse(requestID: 1, status: .truncated, text: "被截斷的半句")

        let snap = TargetSnapshot(
            pid: 99, bundleID: "com.example.chat",
            windowIdentity: AnyHashable("w"), elementIdentity: AnyHashable("e"),
            role: "AXTextArea", initialSelection: UTF16Range(location: 0, length: 0),
            providedSelectionAtStart: true, initialValue: ""
        )
        let prober = FakeTargetProber()
        prober.captureResult = .success(snap)
        prober.defaultFocus = .same(selection: snap.initialSelection)
        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
        let poster = FakeEventPoster()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster)
        let polisher = DelayedPolisher(delayNs: 0, result: PolishResult(adoptedCandidate: false, text: ""))

        let coord = DictationCoordinator(
            settingsStore: settingsStore,
            modelStore: modelStore,
            nanoWorker: worker,
            appleSpeech: FakeAppleSpeech(),
            audioCapture: audio,
            targetProber: prober,
            textInjector: injector,
            openRouterPolisher: polisher,
            applePolisher: polisher,
            recentTextStore: RecentTextStore()
        )

        coord.startExternalDictation()
        try await Task.sleep(nanoseconds: 80_000_000)
        coord.handleGestureAction(.finishAndSubmit)
        try await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertEqual(poster.commandVCount, 0)
        XCTAssertEqual(poster.unicodeBatches.count, 0)
        XCTAssertEqual(poster.returnCount, 0)
        XCTAssertEqual(coord.uiState.phase, .notice)
        XCTAssertNil(coord.uiState.noticePreservedText)
    }

    // OS05: System sleep/lock stops mic and clears recent text
    @MainActor
    func testOS05SystemSleepStopsMicAndClearsRecentText() async throws {
        let tmpSettings = FileManager.default.temporaryDirectory.appendingPathComponent("s-\(UUID().uuidString).json")
        let settingsStore = SettingsStore(fileURL: tmpSettings)
        let modelStore = try makeReadyModelStore()
        let audio = FakeAudioCapture()
        let recent = RecentTextStore()
        _ = recent.store("私密文字", scheduleAutoExpiry: false)
        let prober = FakeTargetProber()
        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
        let poster = FakeEventPoster()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster)
        let polisher = DelayedPolisher(delayNs: 0, result: PolishResult(adoptedCandidate: false, text: ""))

        let coord = DictationCoordinator(
            settingsStore: settingsStore,
            modelStore: modelStore,
            nanoWorker: FakeNanoWorker(),
            appleSpeech: FakeAppleSpeech(),
            audioCapture: audio,
            targetProber: prober,
            textInjector: injector,
            openRouterPolisher: polisher,
            applePolisher: polisher,
            recentTextStore: recent
        )

        coord.startTrialDictation()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(coord.uiState.phase, .listening)

        coord.handleSystemInterruption(clearRecentText: true)
        XCTAssertEqual(coord.uiState.phase, .idle)
        XCTAssertNil(recent.current)
        XCTAssertGreaterThan(audio.stopCount, 0)
    }

    // AX05: Permission revoked mid-round stops cleanly with zero insertion/Return
    @MainActor
    func testAX05PermissionRevokedMidRoundStopsCleanly() async throws {
        let tmpSettings = FileManager.default.temporaryDirectory.appendingPathComponent("s-\(UUID().uuidString).json")
        let settingsStore = SettingsStore(fileURL: tmpSettings)
        let modelStore = try makeReadyModelStore()
        let audio = FakeAudioCapture()
        let snap = TargetSnapshot(
            pid: 99, bundleID: "com.example.chat",
            windowIdentity: AnyHashable("w"), elementIdentity: AnyHashable("e"),
            role: "AXTextArea", initialSelection: UTF16Range(location: 0, length: 0),
            providedSelectionAtStart: true, initialValue: ""
        )
        let prober = FakeTargetProber()
        prober.captureResult = .success(snap)
        prober.defaultFocus = .same(selection: snap.initialSelection)
        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
        let poster = FakeEventPoster()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster)
        let polisher = DelayedPolisher(delayNs: 0, result: PolishResult(adoptedCandidate: false, text: ""))

        let coord = DictationCoordinator(
            settingsStore: settingsStore,
            modelStore: modelStore,
            nanoWorker: FakeNanoWorker(),
            appleSpeech: FakeAppleSpeech(),
            audioCapture: audio,
            targetProber: prober,
            textInjector: injector,
            openRouterPolisher: polisher,
            applePolisher: polisher,
            recentTextStore: RecentTextStore()
        )

        coord.startExternalDictation()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(coord.uiState.phase, .listening)

        coord.handlePermissionRevoked()
        XCTAssertEqual(coord.uiState.phase, .notice)
        XCTAssertEqual(poster.commandVCount, 0)
        XCTAssertEqual(poster.unicodeBatches.count, 0)
        XCTAssertEqual(poster.returnCount, 0)
    }

    // OR10: Polisher timeout racing with delayed reply produces AT MOST 1 insertion and 1 Return, zero overwrite
    @MainActor
    func testOR10TimeoutRaceWithLatePolishReplyNeverDoubleInserts() async throws {
        final class FastPolishTimeoutClock: ClockProviding, @unchecked Sendable {
            private let lock = NSLock()
            private var mono: TimeInterval = 1000.0
            func monotonicSeconds() -> TimeInterval { lock.withLock { mono } }
            func now() -> Date { Date() }
            func advance(_ dt: TimeInterval) { lock.withLock { mono += dt } }
            func sleep(nanoseconds: UInt64) async throws {
                // Compress 10s polish timeout to 40ms, keep preparing (150s) long, and run readback/short sleeps fast.
                if nanoseconds == 10_000_000_000 {
                    try await Task.sleep(nanoseconds: 40_000_000)
                } else if nanoseconds >= 100_000_000_000 {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } else {
                    try await Task.sleep(nanoseconds: min(nanoseconds, 5_000_000))
                }
            }
        }

        let clock = FastPolishTimeoutClock()
        let tmpSettings = FileManager.default.temporaryDirectory.appendingPathComponent("s-\(UUID().uuidString).json")
        let settingsStore = SettingsStore(fileURL: tmpSettings)
        settingsStore.update {
            $0.polisher = .openRouter
            $0.cloudConsentVersion = AppMetadata.currentCloudConsentVersion
            $0.openRouterModelConfirmed = true
            $0.submitOnEnter = true
        }
        let modelStore = try makeReadyModelStore()
        let audio = FakeAudioCapture()
        let worker = FakeNanoWorker()
        worker.nextResponse = NanoWorkerResponse(requestID: 1, status: .ok, text: "而且就我所知，Jeff也沒有。")

        let snap = TargetSnapshot(
            pid: 99, bundleID: "com.example.chat",
            windowIdentity: AnyHashable("w"), elementIdentity: AnyHashable("e"),
            role: "AXTextArea", initialSelection: UTF16Range(location: 0, length: 0),
            providedSelectionAtStart: true, initialValue: ""
        )
        let prober = FakeTargetProber()
        prober.captureResult = .success(snap)
        prober.defaultFocus = .same(selection: snap.initialSelection)
        let src = "而且就我所知，Jeff也沒有。"
        let endSel = UTF16Range(location: src.utf16.count, length: 0)
        prober.readbackHandler = { _, _, _ in
            clock.advance(0.070)
            return TargetReadbackSample(checkState: .same(selection: endSel), selection: endSel, stringAtExpectedRange: src, fullValue: src)
        }

        let pbSnap = PasteboardSnapshot(changeCount: 1, isEmpty: true, rawEntries: [:])
        let pb = FakePasteboardController(eligibility: .eligible(pbSnap), changeCount: 1)
        let poster = FakeEventPoster()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: clock)

        // Polish timeout fires at ~40ms while DelayedPolisher returns at 150ms (late reply!).
        let slowPolisher = DelayedPolisher(
            delayNs: 150_000_000,
            result: PolishResult(adoptedCandidate: true, text: "而且就我所知，Jeff 也沒有。")
        )

        let coord = DictationCoordinator(
            settingsStore: settingsStore,
            modelStore: modelStore,
            nanoWorker: worker,
            appleSpeech: FakeAppleSpeech(),
            audioCapture: audio,
            targetProber: prober,
            textInjector: injector,
            openRouterPolisher: slowPolisher,
            applePolisher: slowPolisher,
            recentTextStore: RecentTextStore(clock: clock),
            clock: clock
        )

        coord.startExternalDictation()
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(coord.uiState.phase, .listening)
        coord.handleGestureAction(.finishAndSubmit)
        try await Task.sleep(nanoseconds: 280_000_000)

        // Late reply arrived after timeout fallback -> strictly 1 insertion (with source) and 1 Return, HUD hidden (.idle)
        XCTAssertEqual(poster.commandVCount, 1)
        XCTAssertEqual(poster.returnCount, 1)
        XCTAssertEqual(pb.lastWrittenText, src)
        XCTAssertEqual(coord.uiState.phase, .idle)
    }

    // AI06: Built-in rules remain immutable after saving custom rule
    func testAI06CustomRuleNeverMutatesBuiltInRules() {
        let origDaily = PromptLibrary.dailyRule
        let origFormal = PromptLibrary.formalRule
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ai06-\(UUID().uuidString).json")
        let store = SettingsStore(fileURL: tmp)
        store.update {
            $0.customRule = "保持最精簡句子。"
            $0.style = .custom
        }
        XCTAssertEqual(PromptLibrary.dailyRule, origDaily)
        XCTAssertEqual(PromptLibrary.formalRule, origFormal)
        XCTAssertEqual(PromptLibrary.activeStyleRule(style: .custom, customRule: store.current.customRule), "保持最精簡句子。")
        XCTAssertNil(PromptLibrary.activeStyleRule(style: .custom, customRule: "   "))
    }

    func testQwen3Asr17BDescriptorAndLanguageCompatibility() {
        let desc = AppMetadata.qwen3Asr17BModelDescriptor
        XCTAssertEqual(desc.recognizer, .qwen3Asr17B)
        XCTAssertEqual(desc.filename, "Qwen3-ASR-1.7B-Q8_0.gguf")
        XCTAssertEqual(desc.expectedBytes, 2_185_030_624)
        XCTAssertTrue(ModelStore.isTrustedDownloadURL(desc.downloadURL))
        XCTAssertEqual(AppMetadata.formatDownloadProgress(written: 852_161_943, total: desc.expectedBytes), "0.85 / 2.19 GB")
        XCTAssertEqual(AppMetadata.formatRequiredSize(desc.requiredFreeBytes), "2.25 GB")

        // Qwen3-ASR 1.7B natively supports Cantonese (yue), while Cohere Nano does not.
        XCTAssertEqual(DictationLocale.zhHK.localWorkerLanguageCode(for: .qwen3Asr17B), "yue")
        XCTAssertNil(DictationLocale.zhHK.localWorkerLanguageCode(for: .cohereNanoQ8))
        XCTAssertTrue(DictationLocale.zhHK.isSupported(by: .qwen3Asr17B))
        XCTAssertFalse(DictationLocale.zhHK.isSupported(by: .cohereNanoQ8))

        // On macOS 15, Qwen3-ASR 1.7B + Cantonese remains valid without fallback.
        var settings = AppSettings(recognizer: .qwen3Asr17B, locale: .zhHK, polisher: .off)
        let notices = settings.normalize(osVersion: OSVersionInfo(major: 15, minor: 4))
        XCTAssertTrue(notices.isEmpty)
        XCTAssertEqual(settings.recognizer, .qwen3Asr17B)
        XCTAssertEqual(settings.locale, .zhHK)
    }

    @MainActor
    func testQwen3Asr17BCantoneseTrialUsesQwen3ModelStoreAndYueHint() async throws {
        let clock = SystemClock()
        let settingsURL = FileManager.default.temporaryDirectory.appendingPathComponent("qwen3-trial-\(UUID().uuidString).json")
        let settingsStore = SettingsStore(fileURL: settingsURL)
        settingsStore.update {
            $0.recognizer = .qwen3Asr17B
            $0.locale = .zhHK
        }
        let cohereStore = try makeReadyModelStore()
        let qwen3Store = try makeReadyModelStore()
        let audio = FakeAudioCapture()
        let worker = FakeNanoWorker()
        worker.nextResponse = NanoWorkerResponse(requestID: 1, status: .ok, text: "今日天氣幾好")

        let pbSnap = PasteboardSnapshot(changeCount: 1, isEmpty: true, rawEntries: [:])
        let coord = DictationCoordinator(
            settingsStore: settingsStore,
            modelStore: cohereStore,
            qwen3ModelStore: qwen3Store,
            nanoWorker: worker,
            appleSpeech: FakeAppleSpeech(),
            audioCapture: audio,
            targetProber: FakeTargetProber(),
            textInjector: TextInjector(
                prober: FakeTargetProber(),
                pasteboard: FakePasteboardController(eligibility: .eligible(pbSnap), changeCount: 1),
                poster: FakeEventPoster(),
                clock: clock
            ),
            openRouterPolisher: DelayedPolisher(delayNs: 0, result: PolishResult(adoptedCandidate: false, text: "")),
            applePolisher: DelayedPolisher(delayNs: 0, result: PolishResult(adoptedCandidate: false, text: "")),
            recentTextStore: RecentTextStore(clock: clock),
            clock: clock
        )

        coord.startTrialDictation()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(coord.uiState.phase, .listening)
        XCTAssertEqual(coord.uiState.statusTitle, "聆聽中 · Qwen3-ASR 1.7B")
        XCTAssertEqual(worker.preparedModelURL, qwen3Store.installedModelURL)
        XCTAssertEqual(worker.preparedLanguageCode, "yue")

        coord.completeTrial()
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(coord.uiState.trialFinalText, "今日天氣幾好")
    }
}
