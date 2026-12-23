import Foundation
import SwiftUI
import AppKit
import ChengjingCore

public enum AppTab: Int, CaseIterable, Hashable {
    case voiceInput = 0
    case aiPolish = 1
    case permissions = 2
}

@MainActor
public final class AppController: ObservableObject {
    public let settingsStore: SettingsStore
    public let modelStore: ModelStore
    public let qwen3ModelStore: ModelStore
    public let capabilityMonitor: SystemCapabilityMonitor
    public let gestureDetector: GestureDetector
    public let eventTapManager: EventTapManager
    public let recentTextStore: RecentTextStore
    public let keyStore: KeychainStore
    public let catalogService: OpenRouterCatalogService
    public let openRouterClient: OpenRouterPolishClient
    public let applePolisher: AppleIntelligencePolisher
    public let appleSpeech: AppleSpeechRecognizer
    public let nanoWorker: NanoWorkerClient
    public let audioCapture: AudioCaptureService
    public let targetProber: SystemTargetProber
    public let pasteboardController: SystemPasteboardController
    public let textInjector: TextInjector
    public let coordinator: DictationCoordinator
    public let loginItemManager: LoginItemManager
    public let osVersion: OSVersionInfo

    @Published public var selectedTab: AppTab = .voiceInput
    @Published public var settings: AppSettings
    @Published public var modelState: ModelInstallState
    @Published public var qwen3ModelState: ModelInstallState
    @Published public var capabilities: CapabilitySnapshot
    @Published public var dictationState: DictationUIState
    @Published public var appleIntelligenceStatus: AppleIntelligenceStatus
    @Published public var appleSpeechStatus: AppleSpeechAvailabilityStatus = .unavailableOS
    @Published public var catalogStatus: OpenRouterCatalogStatus = .idle
    @Published public var catalogModels: [OpenRouterModelEntry]? = nil
    @Published public var hasStoredOpenRouterKey: Bool = false
    @Published public var keyStatusMessage: String? = nil
    @Published public var polishTestRunning: Bool = false
    @Published public var polishTestMessage: String? = nil
    @Published public var isEditingRule: Bool = false
    @Published public var showModelPickerSheet: Bool = false
    @Published public var showCloudConsentAlert: Bool = false
    @Published public var trialCopiedFeedback: Bool = false
    @Published public var hudCopiedFeedback: Bool = false
    @Published public var recentText: RecentTextEntry? = nil
    @Published public var modelSelectionNotice: String? = nil
    @Published public var pendingSwitchRecognizer: RecognizerPreference? = nil
    @Published public var permissionManualCheckNote: String? = nil

    public var onShowSettingsWindow: (() -> Void)?
    public var onUpdateHUD: ((DictationUIState) -> Void)?
    public var onAppearanceChanged: ((AppearancePreference) -> Void)?
    public var onMenuBarStateChanged: (() -> Void)?

    private var capabilityTimer: Timer?
    private var modelObserverID: UUID?
    private var qwen3ModelObserverID: UUID?
    private var polishTestTask: Task<Void, Never>?
    private var lastGestureMonotonic: TimeInterval = 0
    private var pendingAfterConsent: (() -> Void)?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []

    public init(osVersion: OSVersionInfo = .current, isHeadlessPreview: Bool = false) {
        self.osVersion = osVersion
        self.settingsStore = SettingsStore(osVersion: osVersion)
        let initialSettings = settingsStore.current
        self.settings = initialSettings

        self.modelStore = ModelStore(descriptor: AppMetadata.cohereModelDescriptor)
        self.modelState = modelStore.state
        self.qwen3ModelStore = ModelStore(descriptor: AppMetadata.qwen3Asr17BModelDescriptor)
        self.qwen3ModelState = qwen3ModelStore.state

        self.capabilityMonitor = SystemCapabilityMonitor(osVersion: osVersion)
        self.gestureDetector = GestureDetector(targetSide: initialSettings.commandSide)
        self.eventTapManager = EventTapManager(detector: gestureDetector)
        self.recentTextStore = RecentTextStore()
        self.keyStore = KeychainStore()
        self.catalogService = OpenRouterCatalogService()
        self.openRouterClient = OpenRouterPolishClient(keyStore: keyStore, catalog: catalogService)
        self.applePolisher = AppleIntelligencePolisher()
        self.appleSpeech = AppleSpeechRecognizer()
        self.nanoWorker = NanoWorkerClient()
        self.audioCapture = AudioCaptureService()
        self.targetProber = SystemTargetProber(capabilityMonitor: capabilityMonitor)
        self.pasteboardController = SystemPasteboardController(osVersion: osVersion)
        self.textInjector = TextInjector(
            prober: targetProber,
            pasteboard: pasteboardController,
            poster: SystemEventPoster()
        )
        self.coordinator = DictationCoordinator(
            settingsStore: settingsStore,
            modelStore: modelStore,
            qwen3ModelStore: qwen3ModelStore,
            nanoWorker: nanoWorker,
            appleSpeech: appleSpeech,
            audioCapture: audioCapture,
            targetProber: targetProber,
            textInjector: textInjector,
            openRouterPolisher: openRouterClient,
            applePolisher: applePolisher,
            recentTextStore: recentTextStore
        )
        self.loginItemManager = LoginItemManager()

        self.capabilities = capabilityMonitor.checkCapabilities(eventTapHealth: .inactive)
        self.dictationState = coordinator.uiState
        self.appleIntelligenceStatus = applePolisher.checkStatus(for: initialSettings.locale)
        self.catalogModels = catalogService.currentCache?.models
        if let cachedAt = catalogService.currentCache?.fetchedAt {
            self.catalogStatus = .updated(cachedAt)
        }
        self.hasStoredOpenRouterKey = keyStore.hasKey()

        if !isHeadlessPreview {
            wireLiveServices()
        }
    }

    private func wireLiveServices() {
        recentTextStore.setOnChange { [weak self] entry in
            Task { @MainActor [weak self] in
                self?.recentText = entry
                self?.onMenuBarStateChanged?()
            }
        }

        modelObserverID = modelStore.addObserver { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let oldBusy = self.modelState.isBusy
                self.modelState = newState
                self.handleLocalModelStateTransition(recognizer: .cohereNanoQ8, newState: newState, oldBusy: oldBusy)
            }
        }

        qwen3ModelObserverID = qwen3ModelStore.addObserver { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let oldBusy = self.qwen3ModelState.isBusy
                self.qwen3ModelState = newState
                self.handleLocalModelStateTransition(recognizer: .qwen3Asr17B, newState: newState, oldBusy: oldBusy)
            }
        }

        coordinator.onUIStateChanged = { [weak self] state in
            guard let self else { return }
            self.dictationState = state
            self.onUpdateHUD?(state)
            self.onMenuBarStateChanged?()
        }

        coordinator.onPhaseChanged = { [weak self] phase in
            self?.gestureDetector.onPhaseChanged(to: phase)
        }

        coordinator.onModelMissingPrompt = { [weak self] in
            self?.selectedTab = .voiceInput
        }

        eventTapManager.configure(
            phaseProvider: { [weak self] in
                MainActor.assumeIsolated {
                    self?.coordinator.currentPhase ?? .idle
                }
            },
            actionHandler: { [weak self] action in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lastGestureMonotonic = ProcessInfo.processInfo.systemUptime
                    self.coordinator.handleGestureAction(action)
                }
            },
            tapDisabledHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.coordinator.handlePermissionRevoked()
                    self.refreshCapabilities(forceTapRecreate: false)
                }
            },
            userInteractionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.coordinator.handleUserInteractionDuringFocusWait()
                }
            }
        )

        observeSystemLifecycle()
        refreshCapabilities(forceTapRecreate: false)
        startCapabilityTimer()

        // Background startup SHA-256 verification of installed local GGUF models (Spec §13).
        Task { [weak self] in
            guard let self else { return }
            _ = await self.modelStore.verifyInstalledModelOnStartup()
            _ = await self.qwen3ModelStore.verifyInstalledModelOnStartup()
            await self.refreshAppleSpeechAvailability()
        }
    }

    private func handleLocalModelStateTransition(
        recognizer: RecognizerPreference,
        newState: ModelInstallState,
        oldBusy: Bool
    ) {
        if newState == .ready && pendingSwitchRecognizer == recognizer {
            pendingSwitchRecognizer = nil
            if settings.locale.isSupported(by: recognizer) {
                updateSettings { $0.recognizer = recognizer }
            }
        } else if newState == .missing && pendingSwitchRecognizer == recognizer && oldBusy {
            pendingSwitchRecognizer = nil
        }
        onMenuBarStateChanged?()
    }

    public func modelState(for recognizer: RecognizerPreference) -> ModelInstallState {
        switch recognizer {
        case .cohereNanoQ8:
            return modelState
        case .qwen3Asr17B:
            return qwen3ModelState
        case .appleSpeech:
            return .ready
        }
    }

    public func modelStore(for recognizer: RecognizerPreference) -> ModelStore? {
        switch recognizer {
        case .cohereNanoQ8:
            return modelStore
        case .qwen3Asr17B:
            return qwen3ModelStore
        case .appleSpeech:
            return nil
        }
    }

    public var isAnyLocalModelBusy: Bool {
        modelState.isBusy || qwen3ModelState.isBusy
    }

    public var busyDownloadRecognizer: RecognizerPreference? {
        if qwen3ModelState.isBusy { return .qwen3Asr17B }
        if modelState.isBusy { return .cohereNanoQ8 }
        return nil
    }

    /// Which local GGUF recognizer should currently occupy the Hero Banner download card (if any).
    public var heroDownloadRecognizer: RecognizerPreference? {
        if let busy = busyDownloadRecognizer {
            return busy
        }
        if let pending = pendingSwitchRecognizer, modelState(for: pending) != .ready {
            return pending
        }
        if settings.recognizer.isLocalGGUF && modelState(for: settings.recognizer) != .ready {
            return settings.recognizer
        }
        return nil
    }

    public var isCurrentRecognizerReady: Bool {
        !settings.recognizer.isLocalGGUF || modelState(for: settings.recognizer) == .ready
    }

    public func shouldSuppressReopen() -> Bool {
        if coordinator.currentPhase.isBusy { return true }
        let dt = ProcessInfo.processInfo.systemUptime - lastGestureMonotonic
        return dt < 1.0
    }

    public func shutdownForTermination() {
        capabilityTimer?.invalidate()
        capabilityTimer = nil
        polishTestTask?.cancel()
        coordinator.handleSystemInterruption(clearRecentText: true)
        eventTapManager.tearDown()
        textInjector.flushPendingClipboardRestoresImmediately()
        if modelState.isBusy {
            modelStore.cancelDownload()
        }
        if qwen3ModelState.isBusy {
            qwen3ModelStore.cancelDownload()
        }
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        for obs in distributedObservers {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
    }

    // MARK: - Settings & Actions

    public func updateSettings(_ transform: (inout AppSettings) -> Void) {
        let updated = settingsStore.update(transform)
        let oldAppearance = settings.appearance
        let oldSide = settings.commandSide
        let oldLocale = settings.locale
        let oldPolisher = settings.polisher
        settings = updated

        if oldAppearance != updated.appearance {
            onAppearanceChanged?(updated.appearance)
        }
        if oldSide != updated.commandSide {
            gestureDetector.setTargetSide(updated.commandSide)
        }
        if oldLocale != updated.locale {
            appleIntelligenceStatus = applePolisher.checkStatus(for: updated.locale)
            Task { await self.refreshAppleSpeechAvailability() }
        }
        if oldPolisher == .openRouter && updated.polisher != .openRouter {
            // Turning off cloud immediately cancels pending polish test request (Spec §02).
            polishTestTask?.cancel()
            polishTestRunning = false
        }
        onMenuBarStateChanged?()
    }

    public func selectTab(_ tab: AppTab) {
        if isEditingRule && tab != .aiPolish {
            isEditingRule = false
        }
        selectedTab = tab
        if tab == .aiPolish {
            appleIntelligenceStatus = applePolisher.checkStatus(for: settings.locale)
            hasStoredOpenRouterKey = keyStore.hasKey()
            if settings.polisher == .openRouter {
                refreshOpenRouterCatalog()
            }
        } else if tab == .permissions {
            refreshCapabilities(forceTapRecreate: false)
        }
    }

    public func selectRecognizer(_ choice: RecognizerPreference) {
        modelSelectionNotice = nil
        guard !isAnyLocalModelBusy else { return }

        switch choice {
        case .appleSpeech:
            guard osVersion.supportsAppleSpeechAndIntelligence else { return }
            pendingSwitchRecognizer = nil
            updateSettings { $0.recognizer = .appleSpeech }

        case .cohereNanoQ8:
            guard settings.locale.supportsCohere else {
                modelSelectionNotice = "請先將語言切換為繁體中文、英文、日文、韓文或簡體中文，再改用 Cohere 模型。"
                return
            }
            if modelState == .ready {
                pendingSwitchRecognizer = nil
                updateSettings { $0.recognizer = .cohereNanoQ8 }
            } else {
                // Keep active recognizer until download + SHA-256 verification succeeds (MOD05).
                pendingSwitchRecognizer = .cohereNanoQ8
                _ = modelStore.startDownload()
            }

        case .qwen3Asr17B:
            if qwen3ModelState == .ready {
                pendingSwitchRecognizer = nil
                updateSettings { $0.recognizer = .qwen3Asr17B }
            } else {
                pendingSwitchRecognizer = .qwen3Asr17B
                _ = qwen3ModelStore.startDownload()
            }
        }
    }

    public func startLocalModelDownload(for recognizer: RecognizerPreference? = nil) {
        let target = recognizer ?? heroDownloadRecognizer ?? settings.recognizer
        guard target.isLocalGGUF, let store = modelStore(for: target) else { return }
        if target != settings.recognizer {
            pendingSwitchRecognizer = target
        }
        _ = store.startDownload()
    }

    public func cancelLocalModelDownload() {
        if qwen3ModelState.isBusy {
            qwen3ModelStore.cancelDownload()
        }
        if modelState.isBusy {
            modelStore.cancelDownload()
        }
        pendingSwitchRecognizer = nil
    }

    public func dismissPendingDownloadFailure() {
        pendingSwitchRecognizer = nil
    }

    public func startCohereDownload() {
        startLocalModelDownload(for: .cohereNanoQ8)
    }

    public func cancelCohereDownload() {
        cancelLocalModelDownload()
    }

    public func selectPolisher(_ choice: PolisherPreference) {
        polishTestMessage = nil
        switch choice {
        case .off:
            updateSettings { $0.polisher = .off }
        case .appleIntelligence:
            guard osVersion.supportsAppleSpeechAndIntelligence else { return }
            appleIntelligenceStatus = applePolisher.checkStatus(for: settings.locale)
            updateSettings { $0.polisher = .appleIntelligence }
        case .openRouter:
            hasStoredOpenRouterKey = keyStore.hasKey()
            // Always refresh public catalog when entering OpenRouter (Spec §15.1).
            refreshOpenRouterCatalog()
            if !settings.hasValidCloudConsent {
                pendingAfterConsent = { [weak self] in
                    self?.updateSettings {
                        $0.cloudConsentVersion = AppMetadata.currentCloudConsentVersion
                        $0.polisher = .openRouter
                    }
                    // On first enable, open model picker so user sees live 3-brand recommendations & confirms (Spec §15.2).
                    if self?.settings.openRouterModelConfirmed == false {
                        self?.openModelPicker()
                    }
                }
                showCloudConsentAlert = true
            } else {
                updateSettings { $0.polisher = .openRouter }
                if !settings.openRouterModelConfirmed {
                    openModelPicker()
                }
            }
        }
    }

    public func confirmCloudConsent() {
        showCloudConsentAlert = false
        let action = pendingAfterConsent
        pendingAfterConsent = nil
        action?()
    }

    public func cancelCloudConsent() {
        showCloudConsentAlert = false
        pendingAfterConsent = nil
    }

    public func saveOpenRouterKey(_ rawKey: String) -> Bool {
        keyStatusMessage = nil
        do {
            try keyStore.saveKey(rawKey)
            hasStoredOpenRouterKey = true
            keyStatusMessage = "金鑰已安全儲存至鑰匙圈。"
            return true
        } catch KeychainStoreError.invalidKeyFormat {
            keyStatusMessage = "金鑰格式不正確，不可包含換行或空白字元。"
            return false
        } catch {
            keyStatusMessage = "無法寫入鑰匙圈，原有金鑰已保留。"
            return false
        }
    }

    public func deleteOpenRouterKey() {
        polishTestTask?.cancel()
        polishTestRunning = false
        do {
            try keyStore.deleteKey()
            hasStoredOpenRouterKey = false
            keyStatusMessage = "已從鑰匙圈移除金鑰。"
        } catch {
            keyStatusMessage = "無法刪除金鑰，請檢查鑰匙圈存取權限。"
        }
    }

    public func openModelPicker() {
        showModelPickerSheet = true
        refreshOpenRouterCatalog()
    }

    public func confirmOpenRouterModel(_ modelID: String) {
        guard AppSettings.isValidOpenRouterModelID(modelID) else { return }
        updateSettings {
            $0.openRouterModel = modelID
            $0.openRouterModelConfirmed = true
        }
        showModelPickerSheet = false
        polishTestMessage = nil
    }

    public func refreshOpenRouterCatalog(force: Bool = false) {
        catalogStatus = .loading
        Task { [weak self] in
            guard let self else { return }
            let status = await self.catalogService.refresh(forceNewRequest: force)
            self.catalogStatus = status
            if let models = self.catalogService.currentCache?.models {
                self.catalogModels = models
            }
        }
    }

    public func runPolishTest() {
        guard !polishTestRunning, !coordinator.currentPhase.isBusy else { return }
        let snap = settings

        if snap.polisher == .openRouter && !snap.hasValidCloudConsent {
            pendingAfterConsent = { [weak self] in
                self?.updateSettings { $0.cloudConsentVersion = AppMetadata.currentCloudConsentVersion }
                self?.runPolishTest()
            }
            showCloudConsentAlert = true
            return
        }

        polishTestRunning = true
        polishTestMessage = "測試潤飾中…"

        polishTestTask?.cancel()
        polishTestTask = Task { [weak self] in
            guard let self else { return }
            let polisher: TextPolishing = (snap.polisher == .openRouter) ? self.openRouterClient : self.applePolisher
            let result = await polisher.polish(transcript: PromptLibrary.sampleTestTranscript, settings: snap)
            guard !Task.isCancelled else { return }
            self.polishTestRunning = false
            if result.adoptedCandidate {
                self.polishTestMessage = "測試結果（\(result.elapsedMs) ms）· \(result.text)"
            } else {
                let reason = result.error?.userMessage ?? "未通過驗證"
                self.polishTestMessage = "未採用回覆 · \(reason)"
            }
        }
    }

    // MARK: - Trial & Clipboard Actions

    public func startTrial() {
        trialCopiedFeedback = false
        coordinator.startTrialDictation()
    }

    public func completeTrial() {
        coordinator.completeTrial()
    }

    public func cancelTrial() {
        coordinator.cancelActiveRound()
    }

    public func closeTrialResult() {
        trialCopiedFeedback = false
        coordinator.clearTrialResult()
    }

    public func copyTrialResult() {
        guard let text = dictationState.trialFinalText, !text.isEmpty else { return }
        pasteboardController.copyExplicitUserText(text)
        trialCopiedFeedback = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_250_000_000)
            self?.trialCopiedFeedback = false
        }
    }

    public func copyPreservedHUDText() {
        let text = dictationState.noticePreservedText ?? recentText?.text
        guard let text, !text.isEmpty else { return }
        pasteboardController.copyExplicitUserText(text)
        hudCopiedFeedback = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_250_000_000)
            self?.hudCopiedFeedback = false
        }
    }

    public func copyRecentTextFromMenu() {
        guard let text = recentTextStore.current?.text else { return }
        pasteboardController.copyExplicitUserText(text)
    }

    public func clearRecentTextFromMenu() {
        recentTextStore.clear()
    }

    // MARK: - Permissions & Lifecycle

    public func requestMicrophonePermission() {
        Task { [weak self] in
            guard let self else { return }
            if self.capabilities.microphone == .denied {
                self.capabilityMonitor.openMicrophoneSettings()
                return
            }
            _ = await self.capabilityMonitor.requestMicrophoneAccess()
            self.refreshCapabilities(forceTapRecreate: false)
        }
    }

    public func openAccessibilitySettings() {
        capabilityMonitor.openAccessibilitySettings(promptSystemIfLegacy: true)
    }

    public func openInputMonitoringSettings() {
        capabilityMonitor.openInputMonitoringSettings(requestAccess: true)
    }

    public func revealCurrentAppInFinder() {
        capabilityMonitor.revealRunningAppInFinder()
    }

    public func manualRecheckPermissions() {
        // When idle, allow tearing down and cleanly reconnecting tap on manual recheck (Spec §11.6).
        let force = !coordinator.currentPhase.isBusy
        refreshCapabilities(forceTapRecreate: force)
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        permissionManualCheckNote = "已檢查 \(fmt.string(from: Date()))"
    }

    public func refreshCapabilities(forceTapRecreate: Bool) {
        let pre = capabilityMonitor.checkCapabilities(eventTapHealth: eventTapManager.health)
        let tapHealth = eventTapManager.reconcile(scope: pre.crossAppScope, forceRecreate: forceTapRecreate)
        let updated = capabilityMonitor.checkCapabilities(eventTapHealth: tapHealth)

        // Detect mid-round authorization revocation (AX05).
        if coordinator.currentPhase.isBusy && !dictationState.isTrial {
            if !updated.hasAnyCrossAppGrant || (updated.isScopedMode && !updated.currentTargetAllowed && !updated.frontmostIsSelf) {
                coordinator.handlePermissionRevoked()
            }
        }

        let capabilitiesChanged = !capabilities.hasSameState(as: updated)
        if capabilitiesChanged {
            capabilities = updated
        }
        let prevLoginState = loginItemManager.state
        loginItemManager.refresh()
        if capabilitiesChanged || loginItemManager.state != prevLoginState {
            onMenuBarStateChanged?()
        }
    }

    private func refreshAppleSpeechAvailability() async {
        let status = await appleSpeech.checkAvailability(for: settings.locale)
        appleSpeechStatus = status
    }

    private func startCapabilityTimer() {
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshCapabilities(forceTapRecreate: false)
            }
        }
        timer.tolerance = 0.12
        RunLoop.main.add(timer, forMode: .common)
        capabilityTimer = timer
    }

    private func observeSystemLifecycle() {
        let wsCenter = NSWorkspace.shared.notificationCenter

        workspaceObservers.append(wsCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshCapabilities(forceTapRecreate: false)
            }
        })

        workspaceObservers.append(wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.coordinator.handleSystemInterruption(clearRecentText: true)
            }
        })

        workspaceObservers.append(wsCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.coordinator.handleSystemInterruption(clearRecentText: true)
            }
        })

        workspaceObservers.append(wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                // Recheck permissions after wake without auto-restarting dictation (OS05).
                self?.refreshCapabilities(forceTapRecreate: true)
            }
        })

        distributedObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.coordinator.handleSystemInterruption(clearRecentText: true)
            }
        })
    }
}
