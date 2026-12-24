import Foundation
@preconcurrency import AVFoundation

public enum DictationFinishIntent: Equatable, Sendable {
    case submitIfEnabled
    case insertOnly
    case trialComplete
    case maxDurationReached // Never auto-submits (Spec §12).
}

public struct DictationUIState: Equatable, Sendable {
    public let roundID: UUID?
    public let isTrial: Bool
    public let phase: GestureSessionPhase
    public let recognizer: RecognizerPreference
    public let submitOnEnter: Bool
    public let statusTitle: String
    public let previewText: String
    public let trialFinalText: String?
    public let audioLevel: Float
    public let elapsedSeconds: Int
    public let noticeMessage: String?
    public let noticePreservedText: String?

    public init(
        roundID: UUID? = nil,
        isTrial: Bool = false,
        phase: GestureSessionPhase = .idle,
        recognizer: RecognizerPreference = .cohereNanoQ8,
        submitOnEnter: Bool = true,
        statusTitle: String = "",
        previewText: String = "",
        trialFinalText: String? = nil,
        audioLevel: Float = 0,
        elapsedSeconds: Int = 0,
        noticeMessage: String? = nil,
        noticePreservedText: String? = nil
    ) {
        self.roundID = roundID
        self.isTrial = isTrial
        self.phase = phase
        self.recognizer = recognizer
        self.submitOnEnter = submitOnEnter
        self.statusTitle = statusTitle
        self.previewText = previewText
        self.trialFinalText = trialFinalText
        self.audioLevel = audioLevel
        self.elapsedSeconds = elapsedSeconds
        self.noticeMessage = noticeMessage
        self.noticePreservedText = noticePreservedText
    }
}

/// Single authoritative serialized coordinator for every dictation round (Spec §12).
/// Enforces UUID + phase atomic transitions so late previews, timeouts, cancellations,
/// or delayed polish responses can NEVER double-insert or double-submit.
@MainActor
public final class DictationCoordinator {
    public static let preparingTimeoutSeconds: TimeInterval = 150.0
    public static let maxListeningSeconds: TimeInterval = 300.0
    public static let cohereFinalTimeoutSeconds: TimeInterval = 120.0
    public static let appleFinalTimeoutSeconds: TimeInterval = 9.0
    public static let openRouterPolishTimeoutSeconds: TimeInterval = 10.0
    public static let applePolishTimeoutSeconds: TimeInterval = 21.0
    public static let insertingTimeoutSeconds: TimeInterval = 10.0
    public static let noticeAutoHideSeconds: TimeInterval = 4.8
    public static let cohereFirstPreviewDelaySeconds: TimeInterval = 0.45
    public static let coherePreviewIntervalSeconds: TimeInterval = 0.55
    public static let qwen3FirstPreviewDelaySeconds: TimeInterval = 0.60
    public static let qwen3PreviewIntervalSeconds: TimeInterval = 0.85
    public static let coherePreviewMaxWindowSamples: Int = 16 * 16_000

    private let settingsStore: SettingsStore
    private let modelStore: ModelStore
    private let qwen3ModelStore: ModelStore?
    private let nanoWorker: NanoWorkerManaging
    private let appleSpeech: AppleSpeechRecognizing
    private let audioCapture: AudioCapturing
    private let targetProber: TargetProbing
    private let textInjector: TextInjector
    private let openRouterPolisher: TextPolishing
    private let applePolisher: TextPolishing
    private let recentTextStore: RecentTextStore
    private let clock: ClockProviding

    public private(set) var uiState: DictationUIState
    public var onUIStateChanged: ((DictationUIState) -> Void)?
    public var onPhaseChanged: ((GestureSessionPhase) -> Void)?
    public var onModelMissingPrompt: (() -> Void)?

    // Round-scoped state
    private var activeRoundID: UUID?
    private var activeRoundSettings: AppSettings?
    private var activeTarget: TargetSnapshot?
    private var activeIsTrial: Bool = false
    private var listeningStartMonotonic: TimeInterval?

    private var roundTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var noticeHideTask: Task<Void, Never>?
    private final class AtomicBoolFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func set(_ newValue: Bool) {
            lock.lock()
            value = newValue
            lock.unlock()
        }

        func get() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private var isPreviewInFlight = false
    private var lastSubmittedRoundID: UUID?
    private var isWaitingForInitialFocus = false
    private let focusWaitInterruptFlag = AtomicBoolFlag()
    private var activeInsertionCancelToken: AtomicBoolFlag?

    public init(
        settingsStore: SettingsStore,
        modelStore: ModelStore,
        qwen3ModelStore: ModelStore? = nil,
        nanoWorker: NanoWorkerManaging,
        appleSpeech: AppleSpeechRecognizing,
        audioCapture: AudioCapturing,
        targetProber: TargetProbing,
        textInjector: TextInjector,
        openRouterPolisher: TextPolishing,
        applePolisher: TextPolishing,
        recentTextStore: RecentTextStore,
        clock: ClockProviding = SystemClock()
    ) {
        self.settingsStore = settingsStore
        self.modelStore = modelStore
        self.qwen3ModelStore = qwen3ModelStore
        self.nanoWorker = nanoWorker
        self.appleSpeech = appleSpeech
        self.audioCapture = audioCapture
        self.targetProber = targetProber
        self.textInjector = textInjector
        self.openRouterPolisher = openRouterPolisher
        self.applePolisher = applePolisher
        self.recentTextStore = recentTextStore
        self.clock = clock
        let s = settingsStore.snapshot()
        self.uiState = DictationUIState(recognizer: s.recognizer, submitOnEnter: s.submitOnEnter)
    }

    public var currentPhase: GestureSessionPhase {
        uiState.phase
    }

    public func handleGestureAction(_ action: GestureAction) {
        switch action {
        case .startDictation:
            startExternalDictation()
        case .finishAndSubmit:
            finishActiveRound(intent: .submitIfEnabled)
        case .finishInsertOnly:
            finishActiveRound(intent: .insertOnly)
        case .cancel:
            cancelActiveRound()
        }
    }

    public func startTrialDictation() {
        guard uiState.phase == .idle || uiState.phase == .notice else { return }
        startRound(isTrial: true)
    }

    public func startExternalDictation() {
        guard uiState.phase == .idle || uiState.phase == .notice else { return }
        startRound(isTrial: false)
    }

    public func completeTrial() {
        guard activeIsTrial, uiState.phase == .listening else { return }
        finishActiveRound(intent: .trialComplete)
    }

    public func clearTrialResult() {
        if activeIsTrial && uiState.trialFinalText != nil {
            activeIsTrial = false
            let snap = settingsStore.snapshot()
            emitUIState(DictationUIState(recognizer: snap.recognizer, submitOnEnter: snap.submitOnEnter))
        }
    }

    public func dismissNotice() {
        noticeHideTask?.cancel()
        noticeHideTask = nil
        if uiState.phase == .notice {
            let snap = settingsStore.snapshot()
            emitUIState(DictationUIState(recognizer: snap.recognizer, submitOnEnter: snap.submitOnEnter))
        }
    }

    /// Cancels any active dictation immediately, invalidates UUID, stops mic/workers, never delivers text (Spec §12).
    public func cancelActiveRound() {
        noticeHideTask?.cancel()
        noticeHideTask = nil

        let wasBusy = uiState.phase.isBusy
        invalidateCurrentRoundResources()

        let snap = settingsStore.snapshot()
        activeIsTrial = false
        emitUIState(DictationUIState(recognizer: snap.recognizer, submitOnEnter: snap.submitOnEnter))
        _ = wasBusy
    }

    /// Handles system sleep, screen lock, user switch, or permission revocation (Spec §09, §12).
    public func handleSystemInterruption(clearRecentText: Bool) {
        cancelActiveRound()
        if clearRecentText {
            recentTextStore.clear()
        }
    }

    /// Handles authorization revocation mid-round (AX05).
    public func handlePermissionRevoked() {
        guard uiState.phase.isBusy && !activeIsTrial else { return }
        invalidateCurrentRoundResources()
        showNotice(message: "跨 App 權限已變更，已停止聽寫。", preservedText: nil)
    }

    /// Stops initial focus confirmation immediately when the user clicks elsewhere or presses a key while waiting.
    public func handleUserInteractionDuringFocusWait() {
        guard uiState.phase == .preparing, isWaitingForInitialFocus else { return }
        setFocusWaitInterrupted(true)
        invalidateCurrentRoundResources()
        activeIsTrial = false
        emitIdle()
    }

    private nonisolated func setFocusWaitInterrupted(_ interrupted: Bool) {
        focusWaitInterruptFlag.set(interrupted)
    }

    private nonisolated func isFocusWaitInterrupted() -> Bool {
        focusWaitInterruptFlag.get()
    }

    // MARK: - Round Lifecycle

    private nonisolated func store(for recognizer: RecognizerPreference) -> ModelStore? {
        switch recognizer {
        case .cohereNanoQ8:
            return modelStore
        case .qwen3Asr17B:
            return qwen3ModelStore
        case .appleSpeech:
            return nil
        }
    }

    private func startRound(isTrial: Bool) {
        noticeHideTask?.cancel()
        noticeHideTask = nil
        invalidateCurrentRoundResources()

        let snapshot = settingsStore.snapshot()
        let roundID = UUID()

        // Check local GGUF model readiness before opening mic (Spec §12).
        if snapshot.recognizer.isLocalGGUF {
            let activeStore = store(for: snapshot.recognizer)
            if activeStore?.isReady != true {
                if isTrial {
                    showNotice(message: "請先下載 \(snapshot.recognizer.footerName) 模型再試說。", preservedText: nil)
                    onModelMissingPrompt?()
                } else {
                    // In external mode, guide via HUD notice without stealing focus by popping main window!
                    showNotice(message: "尚未下載語音模型，請先從選單列開啟設定完成下載。", preservedText: nil)
                }
                return
            }

            if !snapshot.locale.isSupported(by: snapshot.recognizer) {
                showNotice(message: "\(snapshot.recognizer.footerName) 尚未支援廣東話，請改用 Qwen3-ASR 1.7B、Apple Speech 或更換語言。", preservedText: nil)
                return
            }
        }

        activeRoundID = roundID
        activeRoundSettings = snapshot
        activeIsTrial = isTrial
        activeTarget = nil
        listeningStartMonotonic = nil

        let prepTitle = "正在準備 \(snapshot.recognizer.footerName)"
        emitUIState(DictationUIState(
            roundID: roundID,
            isTrial: isTrial,
            phase: .preparing,
            recognizer: snapshot.recognizer,
            submitOnEnter: snapshot.submitOnEnter,
            statusTitle: prepTitle,
            previewText: "",
            trialFinalText: nil,
            audioLevel: 0,
            elapsedSeconds: 0
        ))

        roundTask = Task { [weak self] in
            await self?.runPrepareAndListen(roundID: roundID, settings: snapshot, isTrial: isTrial)
        }
    }

    private func runPrepareAndListen(roundID: UUID, settings: AppSettings, isTrial: Bool) async {
        // 1. Capture external target BEFORE showing HUD / opening microphone (Spec §18.1).
        if !isTrial {
            setFocusWaitInterrupted(false)
            isWaitingForInitialFocus = false
            let captureInFlight = AtomicBoolFlag()
            captureInFlight.set(true)

            let capture = await targetProber.captureInitialTarget(
                onWaitingForFocus: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self,
                              captureInFlight.get(),
                              self.isStillActive(roundID: roundID, expectedPhase: .preparing) else {
                            return
                        }
                        self.isWaitingForInitialFocus = true
                        self.updateUI { state in
                            DictationUIState(
                                roundID: state.roundID,
                                isTrial: state.isTrial,
                                phase: state.phase,
                                recognizer: state.recognizer,
                                submitOnEnter: state.submitOnEnter,
                                statusTitle: "正在確認輸入框",
                                previewText: state.previewText,
                                trialFinalText: nil,
                                audioLevel: 0,
                                elapsedSeconds: 0
                            )
                        }
                    }
                },
                isInterrupted: { [weak self] in
                    guard let self else { return true }
                    return self.isFocusWaitInterrupted()
                }
            )
            captureInFlight.set(false)
            let wasWaiting = isWaitingForInitialFocus
            isWaitingForInitialFocus = false
            guard isStillActive(roundID: roundID, expectedPhase: .preparing) else { return }

            switch capture {
            case .success(let target):
                activeTarget = target
                if wasWaiting || uiState.statusTitle == "正在確認輸入框" {
                    let prepTitle = "正在準備 \(settings.recognizer.footerName)"
                    updateUI { state in
                        DictationUIState(
                            roundID: state.roundID,
                            isTrial: state.isTrial,
                            phase: state.phase,
                            recognizer: state.recognizer,
                            submitOnEnter: state.submitOnEnter,
                            statusTitle: prepTitle,
                            previewText: state.previewText,
                            trialFinalText: nil,
                            audioLevel: 0,
                            elapsedSeconds: 0
                        )
                    }
                }
            case .failure(let reason):
                invalidateCurrentRoundResources()
                switch reason {
                case .secureInputOrPasswordField:
                    showNotice(message: "此欄位受保護，無法聽寫。", preservedText: nil)
                case .selfApplication, .screenLocked, .interruptedByUser:
                    // Ignore double-tap inside our own window, locked screen, or user click/key/window switch during wait.
                    emitIdle()
                case .unauthorizedTarget:
                    showNotice(message: "此 App 尚未獲得授權，請先至使用權限設定。", preservedText: nil)
                case .nonEditableOrMissingElement:
                    showNotice(message: "目前沒有可輸入的文字框。", preservedText: nil)
                }
                return
            }
        }

        // 2. Prepare speech recognizer with hard 150s preparing timeout (Spec §12).
        let targetAudioFormat: AVAudioFormat
        do {
            targetAudioFormat = try await AsyncTimeout.run(
                seconds: Self.preparingTimeoutSeconds,
                clock: clock,
                timeoutError: { CancellationError() },
                onTimeout: { [nanoWorker, appleSpeech] in
                    nanoWorker.invalidateActiveSession()
                    Task { await appleSpeech.cancel() }
                },
                onCancel: { [nanoWorker, appleSpeech] in
                    nanoWorker.invalidateActiveSession()
                    Task { await appleSpeech.cancel() }
                },
                operation: { [weak self] in
                    guard let self else { throw CancellationError() }
                    switch settings.recognizer {
                    case .cohereNanoQ8, .qwen3Asr17B:
                        guard let langCode = settings.locale.localWorkerLanguageCode(for: settings.recognizer),
                              let activeStore = self.store(for: settings.recognizer) else {
                            throw NanoWorkerError.inferenceFailed("unsupported_locale_or_model")
                        }
                        _ = try await self.nanoWorker.prepareSession(
                            modelURL: activeStore.installedModelURL,
                            languageCode: langCode,
                            timeoutSeconds: Self.preparingTimeoutSeconds
                        )
                        return AudioCaptureService.makeCohereFormat()

                    case .appleSpeech:
                        return try await self.appleSpeech.prepare(locale: settings.locale) { [weak self] progressMsg in
                            Task { @MainActor [weak self] in
                                guard let self, self.isStillActive(roundID: roundID, expectedPhase: .preparing) else { return }
                                self.updateUI { state in
                                    DictationUIState(
                                        roundID: state.roundID,
                                        isTrial: state.isTrial,
                                        phase: state.phase,
                                        recognizer: state.recognizer,
                                        submitOnEnter: state.submitOnEnter,
                                        statusTitle: progressMsg,
                                        previewText: state.previewText,
                                        trialFinalText: nil,
                                        audioLevel: 0,
                                        elapsedSeconds: 0
                                    )
                                }
                            }
                        }
                    }
                }
            )
        } catch {
            guard isStillActive(roundID: roundID, expectedPhase: .preparing) else { return }
            invalidateCurrentRoundResources()
            showNotice(message: "語音辨識引擎準備失敗，請稍後再試。", preservedText: nil)
            return
        }

        guard isStillActive(roundID: roundID, expectedPhase: .preparing) else { return }

        // 3. Start streaming / audio capture.
        if settings.recognizer == .appleSpeech {
            do {
                try await appleSpeech.startStreaming { [weak self] partial in
                    Task { @MainActor [weak self] in
                        guard let self, self.isStillActive(roundID: roundID, expectedPhase: .listening) else { return }
                        self.setPreviewText(partial)
                    }
                }
            } catch {
                guard isStillActive(roundID: roundID, expectedPhase: .preparing) else { return }
                invalidateCurrentRoundResources()
                showNotice(message: "無法啟動 Apple Speech 語音辨識。", preservedText: nil)
                return
            }
        }

        do {
            try audioCapture.start(
                targetFormat: targetAudioFormat,
                onLevel: { [weak self] level in
                    Task { @MainActor [weak self] in
                        guard let self, self.isStillActive(roundID: roundID, expectedPhase: .listening) else { return }
                        self.setAudioLevel(level)
                    }
                },
                onPCMBuffer: { [weak self] buffer in
                    guard let self else { return }
                    if settings.recognizer == .appleSpeech {
                        self.appleSpeech.appendBuffer(buffer)
                    }
                },
                onError: { [weak self] audioErr in
                    Task { @MainActor [weak self] in
                        guard let self, self.isStillActive(roundID: roundID, expectedPhase: .listening) else { return }
                        self.invalidateCurrentRoundResources()
                        let msg: String
                        switch audioErr {
                        case .routeChangedOrDisconnected:
                            msg = "麥克風已中斷或切換，已停止聽寫。"
                        case .bufferOverflow:
                            msg = "錄音長度已達上限，已停止聽寫。"
                        default:
                            msg = "錄音裝置發生異常，請重試。"
                        }
                        self.showNotice(message: msg, preservedText: nil)
                    }
                }
            )
        } catch AudioCaptureError.microphonePermissionDenied {
            guard isStillActive(roundID: roundID, expectedPhase: .preparing) else { return }
            invalidateCurrentRoundResources()
            showNotice(message: "尚未允許麥克風權限，請至「使用權限」開啟。", preservedText: nil)
            return
        } catch {
            guard isStillActive(roundID: roundID, expectedPhase: .preparing) else { return }
            invalidateCurrentRoundResources()
            showNotice(message: "無法開啟麥克風，請確認音訊裝置與權限。", preservedText: nil)
            return
        }

        // 4. Transition to `.listening` ONLY AFTER audio is genuinely live (Spec §12, §20).
        guard isStillActive(roundID: roundID, expectedPhase: .preparing) else {
            audioCapture.stop()
            return
        }

        listeningStartMonotonic = clock.monotonicSeconds()
        let listenTitle = settings.recognizer.isLocalGGUF ? "聆聽中 · \(settings.recognizer.footerName)" : "聆聽中"
        emitUIState(DictationUIState(
            roundID: roundID,
            isTrial: isTrial,
            phase: .listening,
            recognizer: settings.recognizer,
            submitOnEnter: settings.submitOnEnter,
            statusTitle: listenTitle,
            previewText: "",
            trialFinalText: nil,
            audioLevel: 0,
            elapsedSeconds: 0
        ))

        startListeningTimer(roundID: roundID)
        if settings.recognizer.isLocalGGUF {
            startCoherePreviewLoop(roundID: roundID, settings: settings)
        }
    }

    private func finishActiveRound(intent: DictationFinishIntent) {
        guard let roundID = activeRoundID,
              let settings = activeRoundSettings,
              uiState.phase == .listening else {
            return
        }

        // Immediately stop microphone and preview/elapsed timers upon leaving listening (Spec §14).
        timerTask?.cancel()
        timerTask = nil
        previewTask?.cancel()
        previewTask = nil
        audioCapture.stop()

        let shouldSubmitReturn: Bool
        switch intent {
        case .submitIfEnabled:
            shouldSubmitReturn = !activeIsTrial && settings.submitOnEnter
        case .insertOnly, .trialComplete, .maxDurationReached:
            shouldSubmitReturn = false
        }

        let currentPreview = uiState.previewText
        let isTrial = activeIsTrial
        let lockedTarget = activeTarget

        emitUIState(DictationUIState(
            roundID: roundID,
            isTrial: isTrial,
            phase: .finishing,
            recognizer: settings.recognizer,
            submitOnEnter: settings.submitOnEnter,
            statusTitle: "正在辨識完整語音",
            previewText: currentPreview,
            trialFinalText: nil,
            audioLevel: 0,
            elapsedSeconds: uiState.elapsedSeconds
        ))

        roundTask?.cancel()
        roundTask = Task { [weak self] in
            await self?.runFinishingAndDelivery(
                roundID: roundID,
                settings: settings,
                isTrial: isTrial,
                target: lockedTarget,
                shouldSubmitReturn: shouldSubmitReturn
            )
        }
    }

    private func runFinishingAndDelivery(
        roundID: UUID,
        settings: AppSettings,
        isTrial: Bool,
        target: TargetSnapshot?,
        shouldSubmitReturn: Bool
    ) async {
        // 1. Run authoritative FINAL transcription (partial is NEVER promoted to final, Spec §03, §12).
        let finalSourceText: String
        do {
            switch settings.recognizer {
            case .cohereNanoQ8, .qwen3Asr17B:
                let samples = audioCapture.snapshotFloat16kSamples()
                // Release PCM buffer immediately once snapshotted so ~19 MB audio is never retained through decode/polish/paste (P2-12).
                audioCapture.clearRecordedSamples()
                guard !samples.isEmpty,
                      let langCode = settings.locale.localWorkerLanguageCode(for: settings.recognizer) else {
                    throw NanoWorkerError.inferenceFailed("empty_audio")
                }
                let response: NanoWorkerResponse
                do {
                    response = try await nanoWorker.transcribe(
                        kind: .final,
                        languageCode: langCode,
                        samples: samples,
                        timeoutSeconds: Self.cohereFinalTimeoutSeconds
                    )
                } catch NanoWorkerError.processCrashed {
                    // Recover once if a mid-dictation preview timeout or transient crash ended the worker.
                    guard isStillActive(roundID: roundID, expectedPhase: .finishing),
                          let activeStore = store(for: settings.recognizer) else {
                        throw NanoWorkerError.processCrashed
                    }
                    _ = try await nanoWorker.prepareSession(
                        modelURL: activeStore.installedModelURL,
                        languageCode: langCode,
                        timeoutSeconds: Self.preparingTimeoutSeconds
                    )
                    guard isStillActive(roundID: roundID, expectedPhase: .finishing) else {
                        throw NanoWorkerError.cancelled
                    }
                    response = try await nanoWorker.transcribe(
                        kind: .final,
                        languageCode: langCode,
                        samples: samples,
                        timeoutSeconds: Self.cohereFinalTimeoutSeconds
                    )
                }
                guard isStillActive(roundID: roundID, expectedPhase: .finishing) else { return }
                if response.status == .truncated {
                    throw NanoWorkerError.outputTruncated
                }
                guard response.status == .ok else {
                    throw NanoWorkerError.inferenceFailed(response.text)
                }
                finalSourceText = TranscriptNormalizer.normalize(response.text, locale: settings.locale)

            case .appleSpeech:
                audioCapture.clearRecordedSamples()
                let raw = try await appleSpeech.finish(timeoutSeconds: Self.appleFinalTimeoutSeconds)
                guard isStillActive(roundID: roundID, expectedPhase: .finishing) else { return }
                finalSourceText = TranscriptNormalizer.normalize(raw, locale: settings.locale)
            }
        } catch NanoWorkerError.outputTruncated {
            guard isStillActive(roundID: roundID, expectedPhase: .finishing) else { return }
            invalidateCurrentRoundResources()
            showNotice(message: "語音辨識結果遭截斷，已停止輸入，請再試一次。", preservedText: nil)
            return
        } catch AppleSpeechError.bufferOverflow {
            guard isStillActive(roundID: roundID, expectedPhase: .finishing) else { return }
            invalidateCurrentRoundResources()
            showNotice(message: "語音資料緩衝已滿，已停止輸入，請再試一次。", preservedText: nil)
            return
        } catch {
            guard isStillActive(roundID: roundID, expectedPhase: .finishing) else { return }
            invalidateCurrentRoundResources()
            showNotice(message: "沒有聽到完整語音，請再試一次。", preservedText: nil)
            return
        }

        // Release worker right after final decoding.
        await nanoWorker.terminateSession()

        guard isStillActive(roundID: roundID, expectedPhase: .finishing) else { return }

        guard !finalSourceText.isEmpty else {
            invalidateCurrentRoundResources()
            showNotice(message: "沒有聽到完整語音，請再試一次。", preservedText: nil)
            return
        }

        // Store full source text in recent memory store immediately as safety net.
        if !isTrial {
            recentTextStore.store(finalSourceText)
        }

        // 2. Focus checkpoint AFTER transcription and BEFORE sending to AI polisher (Spec §12, §18.1).
        if !isTrial, let target {
            let focusCheck = await targetProber.verifyFocus(
                against: target,
                expectedSelection: target.initialSelection,
                allowUnchangedOriginalSelection: true,
                phase: .afterTranscription
            )
            guard isStillActive(roundID: roundID, expectedPhase: .finishing) else { return }
            switch focusCheck {
            case .same:
                break
            case .changed:
                invalidateCurrentRoundResources()
                showNotice(message: "輸入位置已變更，文字已保留。", preservedText: finalSourceText)
                return
            case .protectedOrUnauthorized:
                invalidateCurrentRoundResources()
                showNotice(message: "權限或目標狀態已變更，文字已保留。", preservedText: finalSourceText)
                return
            case .temporarilyUnreadable:
                invalidateCurrentRoundResources()
                showNotice(message: "無法確認目前輸入框位置，文字已保留。", preservedText: finalSourceText)
                return
            }
        }

        // 3. Optional AI Polishing with strict timeout & fallback to authoritative source transcript (Spec §12, §15, §17).
        var textToDeliver = finalSourceText
        let shouldPolish = isPolisherActive(settings: settings)

        if shouldPolish {
            emitUIState(DictationUIState(
                roundID: roundID,
                isTrial: isTrial,
                phase: .polishing,
                recognizer: settings.recognizer,
                submitOnEnter: settings.submitOnEnter,
                statusTitle: "正在潤飾文字",
                previewText: finalSourceText,
                trialFinalText: nil,
                audioLevel: 0,
                elapsedSeconds: uiState.elapsedSeconds
            ))

            let polisher: TextPolishing = (settings.polisher == .openRouter) ? openRouterPolisher : applePolisher
            let timeoutSec = (settings.polisher == .openRouter) ? Self.openRouterPolishTimeoutSeconds : Self.applePolishTimeoutSeconds

            let polishResult = await runPolisherWithTimeout(
                polisher: polisher,
                transcript: finalSourceText,
                settings: settings,
                timeoutSeconds: timeoutSec
            )

            // Atomic UUID + phase check BEFORE accepting polish result or transitioning to `.inserting` (Spec §12).
            guard isStillActive(roundID: roundID, expectedPhase: .polishing) else { return }

            if polishResult.adoptedCandidate && !polishResult.text.isEmpty {
                textToDeliver = polishResult.text
                if !isTrial {
                    recentTextStore.store(textToDeliver)
                }
            } else {
                // Fallback silently to full source transcript while preserving submit choice (Spec §19).
                textToDeliver = finalSourceText
            }

            // 3b. Focus checkpoint AFTER AI polish and BEFORE entering `.inserting` so transient focus
            //     glitches recover cleanly and focus changes / unreadable focus never mis-deliver.
            if !isTrial, let target {
                let postPolishFocus = await targetProber.verifyFocus(
                    against: target,
                    expectedSelection: target.initialSelection,
                    allowUnchangedOriginalSelection: true,
                    phase: .afterPolish
                )
                guard isStillActive(roundID: roundID, expectedPhase: .polishing) else { return }
                switch postPolishFocus {
                case .same:
                    break
                case .changed:
                    invalidateCurrentRoundResources()
                    showNotice(message: "輸入位置已變更，文字已保留。", preservedText: textToDeliver)
                    return
                case .protectedOrUnauthorized:
                    invalidateCurrentRoundResources()
                    showNotice(message: "權限或目標狀態已變更，文字已保留。", preservedText: textToDeliver)
                    return
                case .temporarilyUnreadable:
                    invalidateCurrentRoundResources()
                    showNotice(message: "無法確認目前輸入框位置，文字已保留。", preservedText: textToDeliver)
                    return
                }
            }
        } else {
            guard isStillActive(roundID: roundID, expectedPhase: .finishing) else { return }
        }

        // 4. Atomic transition into `.inserting` (prevents any late race from double-delivering).
        guard activeRoundID == roundID,
              lastSubmittedRoundID != roundID,
              (uiState.phase == .finishing || uiState.phase == .polishing) else {
            return
        }
        lastSubmittedRoundID = roundID

        // Trial mode NEVER touches external apps or Return keys (UI06).
        if isTrial {
            activeRoundID = nil
            activeRoundSettings = nil
            activeTarget = nil
            emitUIState(DictationUIState(
                roundID: nil,
                isTrial: true,
                phase: .idle,
                recognizer: settings.recognizer,
                submitOnEnter: settings.submitOnEnter,
                statusTitle: "試說結果",
                previewText: textToDeliver,
                trialFinalText: textToDeliver,
                audioLevel: 0,
                elapsedSeconds: uiState.elapsedSeconds
            ))
            return
        }

        guard let target else {
            invalidateCurrentRoundResources()
            showNotice(message: "輸入位置已變更，文字已保留。", preservedText: textToDeliver)
            return
        }

        emitUIState(DictationUIState(
            roundID: roundID,
            isTrial: false,
            phase: .inserting,
            recognizer: settings.recognizer,
            submitOnEnter: settings.submitOnEnter,
            statusTitle: "正在輸入文字",
            previewText: textToDeliver,
            trialFinalText: nil,
            audioLevel: 0,
            elapsedSeconds: uiState.elapsedSeconds
        ))

        let outcome = await runInsertionWithTimeout(
            roundID: roundID,
            text: textToDeliver,
            target: target,
            submitReturn: shouldSubmitReturn
        )

        guard isStillActive(roundID: roundID, expectedPhase: .inserting) else { return }
        invalidateCurrentRoundResources()

        switch outcome {
        case .insertedAndSubmitted, .insertedOnly:
            // Success hides HUD immediately without "已輸入"/"已送出" toast (UI05, Spec §08).
            emitIdle()
        case .cancelled:
            emitIdle()
        case .focusChanged(let preserved):
            showNotice(message: "輸入位置已變更，文字已保留。", preservedText: preserved)
        case .targetRejectedOrProtected(let preserved):
            showNotice(message: "此欄位受保護，無法聽寫。", preservedText: preserved)
        case .modifiersHeld(let preserved):
            showNotice(message: "按鍵尚未放開，已停止自動輸入。", preservedText: preserved)
        case .clipboardChanged(let preserved):
            showNotice(message: "剪貼簿內容已變更，文字已保留。", preservedText: preserved)
        case .textNotReceived(let preserved):
            showNotice(message: "原輸入框沒有收到文字。", preservedText: preserved)
        case .textDisappeared(let preserved):
            showNotice(message: "輸入的文字消失了，已保留結果。", preservedText: preserved)
        case .partialOrUnconfirmed(let preserved):
            showNotice(message: "無法確認完整內容，請先查看原輸入框。", preservedText: preserved)
        }
    }

    // MARK: - Helpers

    private func isPolisherActive(settings: AppSettings) -> Bool {
        switch settings.polisher {
        case .off:
            return false
        case .appleIntelligence:
            return settings.style != .custom || settings.hasUsableCustomRule
        case .openRouter:
            guard settings.hasValidCloudConsent,
                  settings.openRouterModelConfirmed,
                  AppSettings.isValidOpenRouterModelID(settings.openRouterModel) else {
                return false
            }
            return settings.style != .custom || settings.hasUsableCustomRule
        }
    }

    private func runPolisherWithTimeout(
        polisher: TextPolishing,
        transcript: String,
        settings: AppSettings,
        timeoutSeconds: TimeInterval
    ) async -> PolishResult {
        await AsyncTimeout.runValue(
            seconds: timeoutSeconds,
            clock: clock,
            timeoutFallback: {
                PolishResult(adoptedCandidate: false, text: transcript, error: .networkOrTimeout)
            },
            operation: {
                await polisher.polish(transcript: transcript, settings: settings)
            }
        )
    }

    private func runInsertionWithTimeout(
        roundID: UUID,
        text: String,
        target: TargetSnapshot,
        submitReturn: Bool
    ) async -> InsertionOutcome {
        let cancelToken = AtomicBoolFlag()
        activeInsertionCancelToken = cancelToken
        let isRoundCancelled: @Sendable () -> Bool = { [weak self] in
            cancelToken.get() || Task.isCancelled || self == nil
        }

        let outcome = await AsyncTimeout.runValue(
            seconds: Self.insertingTimeoutSeconds,
            clock: clock,
            timeoutFallback: {
                .partialOrUnconfirmed(preservedText: text)
            },
            onTimeout: {
                cancelToken.set(true)
            },
            onCancel: {
                cancelToken.set(true)
            },
            operation: { [textInjector] in
                await textInjector.deliver(
                    text: text,
                    to: target,
                    submitReturn: submitReturn,
                    isCancelled: isRoundCancelled
                )
            }
        )
        if activeInsertionCancelToken === cancelToken {
            activeInsertionCancelToken = nil
        }
        return outcome
    }

    private func startListeningTimer(roundID: UUID) {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isStillActive(roundID: roundID, expectedPhase: .listening) else { return }
                let elapsed = Int(max(0, self.clock.monotonicSeconds() - (self.listeningStartMonotonic ?? self.clock.monotonicSeconds())))
                if elapsed >= Int(Self.maxListeningSeconds) {
                    // Auto-stop at 300s, NEVER auto-submit (Spec §12, ASR03).
                    self.finishActiveRound(intent: .maxDurationReached)
                    return
                }
                if self.uiState.elapsedSeconds != elapsed {
                    self.updateUI { st in
                        DictationUIState(
                            roundID: st.roundID,
                            isTrial: st.isTrial,
                            phase: st.phase,
                            recognizer: st.recognizer,
                            submitOnEnter: st.submitOnEnter,
                            statusTitle: st.statusTitle,
                            previewText: st.previewText,
                            trialFinalText: st.trialFinalText,
                            audioLevel: st.audioLevel,
                            elapsedSeconds: elapsed
                        )
                    }
                }
                try? await self.clock.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    private func startCoherePreviewLoop(roundID: UUID, settings: AppSettings) {
        previewTask?.cancel()
        isPreviewInFlight = false
        guard let langCode = settings.locale.localWorkerLanguageCode(for: settings.recognizer) else { return }
        let firstDelay = settings.recognizer == .qwen3Asr17B ? Self.qwen3FirstPreviewDelaySeconds : Self.cohereFirstPreviewDelaySeconds
        let interval = settings.recognizer == .qwen3Asr17B ? Self.qwen3PreviewIntervalSeconds : Self.coherePreviewIntervalSeconds
        let previewTimeout: TimeInterval = settings.recognizer == .qwen3Asr17B ? 12.0 : 8.0

        previewTask = Task { [weak self] in
            var isFirstTick = true
            var lastDecodedSampleCount = 0
            while !Task.isCancelled {
                guard let self else { return }
                let delaySec = isFirstTick ? firstDelay : interval
                isFirstTick = false
                try? await self.clock.sleep(nanoseconds: UInt64(delaySec * 1_000_000_000))
                guard !Task.isCancelled, self.isStillActive(roundID: roundID, expectedPhase: .listening) else { return }
                if self.isPreviewInFlight { continue }

                let allSamples = self.audioCapture.snapshotFloat16kSamples()
                // Skip redundant decode if fewer than 0.15s of new audio arrived since last preview.
                if allSamples.count - lastDecodedSampleCount < 2_400 { continue }

                let windowSlice: ArraySlice<Float>
                if allSamples.count > Self.coherePreviewMaxWindowSamples {
                    windowSlice = allSamples[(allSamples.count - Self.coherePreviewMaxWindowSamples)...]
                } else {
                    windowSlice = allSamples[...]
                }
                guard AudioCaptureService.hasPreviewSpeechEnergy(windowSlice) else { continue }

                self.isPreviewInFlight = true
                lastDecodedSampleCount = allSamples.count
                let windowArray = Array(windowSlice)
                do {
                    let resp = try await self.nanoWorker.transcribe(
                        kind: .preview,
                        languageCode: langCode,
                        samples: windowArray,
                        timeoutSeconds: previewTimeout
                    )
                    self.isPreviewInFlight = false
                    guard !Task.isCancelled, self.isStillActive(roundID: roundID, expectedPhase: .listening) else { return }
                    if resp.status == .ok || resp.status == .truncated {
                        let normalized = TranscriptNormalizer.normalize(resp.text, locale: settings.locale)
                        if !normalized.isEmpty {
                            self.setPreviewText(normalized)
                        }
                    }
                } catch {
                    self.isPreviewInFlight = false
                }
            }
        }
    }

    private func isStillActive(roundID: UUID, expectedPhase: GestureSessionPhase) -> Bool {
        activeRoundID == roundID && uiState.phase == expectedPhase
    }

    private func invalidateCurrentRoundResources() {
        activeRoundID = nil
        activeRoundSettings = nil
        activeTarget = nil
        listeningStartMonotonic = nil
        isPreviewInFlight = false
        isWaitingForInitialFocus = false
        setFocusWaitInterrupted(true)
        activeInsertionCancelToken?.set(true)
        activeInsertionCancelToken = nil

        roundTask?.cancel()
        roundTask = nil
        timerTask?.cancel()
        timerTask = nil
        previewTask?.cancel()
        previewTask = nil

        audioCapture.stop()
        audioCapture.clearRecordedSamples()
        nanoWorker.invalidateActiveSession()
        Task { [appleSpeech] in
            await appleSpeech.cancel()
        }
    }

    private func showNotice(message: String, preservedText: String?) {
        let snap = settingsStore.snapshot()
        emitUIState(DictationUIState(
            roundID: nil,
            isTrial: false,
            phase: .notice,
            recognizer: snap.recognizer,
            submitOnEnter: snap.submitOnEnter,
            statusTitle: message,
            previewText: "",
            trialFinalText: nil,
            audioLevel: 0,
            elapsedSeconds: 0,
            noticeMessage: message,
            noticePreservedText: preservedText
        ))

        noticeHideTask?.cancel()
        noticeHideTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.clock.sleep(nanoseconds: UInt64(Self.noticeAutoHideSeconds * 1_000_000_000))
            } catch {
                return
            }
            guard self.uiState.phase == .notice else { return }
            self.emitIdle()
        }
    }

    private func emitIdle() {
        let snap = settingsStore.snapshot()
        emitUIState(DictationUIState(
            roundID: nil,
            isTrial: false,
            phase: .idle,
            recognizer: snap.recognizer,
            submitOnEnter: snap.submitOnEnter
        ))
    }

    private func setPreviewText(_ text: String) {
        updateUI { st in
            DictationUIState(
                roundID: st.roundID,
                isTrial: st.isTrial,
                phase: st.phase,
                recognizer: st.recognizer,
                submitOnEnter: st.submitOnEnter,
                statusTitle: st.statusTitle,
                previewText: text,
                trialFinalText: st.trialFinalText,
                audioLevel: st.audioLevel,
                elapsedSeconds: st.elapsedSeconds
            )
        }
    }

    private func setAudioLevel(_ level: Float) {
        updateUI { st in
            DictationUIState(
                roundID: st.roundID,
                isTrial: st.isTrial,
                phase: st.phase,
                recognizer: st.recognizer,
                submitOnEnter: st.submitOnEnter,
                statusTitle: st.statusTitle,
                previewText: st.previewText,
                trialFinalText: st.trialFinalText,
                audioLevel: level,
                elapsedSeconds: st.elapsedSeconds
            )
        }
    }

    private func updateUI(_ transform: (DictationUIState) -> DictationUIState) {
        emitUIState(transform(uiState))
    }

    private func emitUIState(_ newState: DictationUIState) {
        let oldPhase = uiState.phase
        uiState = newState
        if oldPhase != newState.phase {
            onPhaseChanged?(newState.phase)
        }
        onUIStateChanged?(newState)
    }
}
