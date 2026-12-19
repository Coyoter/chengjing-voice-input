import SwiftUI
import ChengjingCore

struct VoiceInputView: View {
    @ObservedObject var controller: AppController
    let palette: ChengjingPalette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var heroMode: HeroMode {
        if controller.dictationState.isTrial {
            if controller.dictationState.phase == .listening || controller.dictationState.phase == .preparing || controller.dictationState.phase == .finishing || controller.dictationState.phase == .polishing {
                return .trialListening
            }
            if controller.dictationState.trialFinalText != nil {
                return .trialResult
            }
        }

        if let dlRec = controller.heroDownloadRecognizer,
           let desc = AppMetadata.localModelDescriptor(for: dlRec) {
            switch controller.modelState(for: dlRec) {
            case .missing:
                return .firstSetup(desc)
            case .connecting:
                return .connecting(desc)
            case .downloading(let written, let total):
                return .downloading(desc, written: written, total: total)
            case .verifying:
                return .verifying(desc)
            case .failed(let err):
                return .downloadFailed(desc, err)
            case .ready:
                break
            }
        }

        if controller.capabilities.needsPermissionAttentionDot {
            return .waitingPermissions
        }
        return .ready
    }

    private enum HeroMode {
        case firstSetup(LocalModelDescriptor)
        case connecting(LocalModelDescriptor)
        case downloading(LocalModelDescriptor, written: Int64, total: Int64)
        case verifying(LocalModelDescriptor)
        case downloadFailed(LocalModelDescriptor, ModelStoreError)
        case waitingPermissions
        case ready
        case trialListening
        case trialResult
    }

    private var artworkOpacity: Double {
        switch heroMode {
        case .trialListening, .trialResult:
            return 0.35
        case .firstSetup, .connecting, .downloading, .verifying, .downloadFailed:
            return 0.62
        case .waitingPermissions, .ready:
            return 1.0
        }
    }

    var body: some View {
        VStack(spacing: 14) {
            heroBanner
            settingsCard
        }
        .frame(width: 704, height: 414, alignment: .top)
    }

    // MARK: - Hero Banner (704×169, corner 18, Spec §05.1 & §05.2)

    private var heroBanner: some View {
        ZStack(alignment: .leading) {
            HeroWaveArtworkView(artworkOpacity: artworkOpacity)

            Group {
                switch heroMode {
                case .firstSetup(let desc):
                    downloadHeroContent(
                        modelTitle: desc.displayName,
                        statusIcon: "arrow.down.to.line",
                        isSpinner: false,
                        statusText: "首次設定",
                        detailText: "首次下載後即可離線辨識。",
                        primaryTitle: "下載模型 · \(desc.displaySize)",
                        primaryAction: { controller.startLocalModelDownload(for: desc.recognizer) },
                        showReturnButton: controller.pendingSwitchRecognizer != nil,
                        isAlert: false
                    )

                case .connecting(let desc):
                    busyDownloadHero(
                        modelTitle: desc.displayName,
                        statusText: "正在連線…",
                        writtenText: "正在連線至模型來源…",
                        percentText: "",
                        fraction: 0,
                        footnote: "可關閉視窗，下載會在背景繼續。",
                        showCancel: true
                    )

                case .downloading(let desc, let written, let total):
                    let dlState = controller.modelState(for: desc.recognizer)
                    busyDownloadHero(
                        modelTitle: desc.displayName,
                        statusText: "正在下載",
                        writtenText: AppMetadata.formatDownloadProgress(written: written, total: total),
                        percentText: "\(dlState.floorPercent)%",
                        fraction: dlState.progressFraction,
                        footnote: "可關閉視窗，下載會在背景繼續。",
                        showCancel: true
                    )

                case .verifying(let desc):
                    busyDownloadHero(
                        modelTitle: desc.displayName,
                        statusText: "驗證模型",
                        writtenText: desc.verifyingSizeText,
                        percentText: "100%",
                        fraction: 1.0,
                        footnote: "檔案驗證完成後即可使用。",
                        showCancel: false
                    )

                case .downloadFailed(let desc, let error):
                    downloadHeroContent(
                        modelTitle: desc.displayName,
                        statusIcon: "exclamationmark.triangle.fill",
                        isSpinner: false,
                        statusText: "下載未完成",
                        detailText: error.userMessage,
                        primaryTitle: "重新下載",
                        primaryAction: { controller.startLocalModelDownload(for: desc.recognizer) },
                        showReturnButton: controller.pendingSwitchRecognizer != nil,
                        isAlert: true
                    )

                case .waitingPermissions:
                    readyHeroContent(isWaitingPermissions: true)

                case .ready:
                    readyHeroContent(isWaitingPermissions: false)

                case .trialListening:
                    trialListeningHero

                case .trialResult:
                    trialResultHero
                }
            }
            .padding(.horizontal, 28)
        }
        .frame(width: 704, height: 169)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func readyHeroContent(isWaitingPermissions: Bool) -> some View {
        let dotColor: Color = isWaitingPermissions ? palette.onHeroAlert : palette.mint
        let statusText: String
        if isWaitingPermissions {
            statusText = "設定完成後即可使用"
        } else if controller.capabilities.isScopedMode {
            statusText = "僅限已授權的 App"
        } else {
            statusText = "已就緒"
        }

        let subtitle = controller.settings.submitOnEnter
            ? "Enter 輸入並送出，Esc 取消。"
            : "Enter 只輸入文字，Esc 取消。"

        let canTrial = controller.capabilities.isMicrophoneAuthorized && controller.isCurrentRecognizerReady

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                Text(statusText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.heroText)
            }

            HStack(spacing: 9) {
                Text("雙擊\(controller.settings.commandSide.heroSideText)側")
                    .font(.system(size: 25, weight: .semibold))
                    .foregroundStyle(Color.white)

                Text("⌘")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .frame(width: 35, height: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.white.opacity(0.12))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.48), lineWidth: 1)
                    )

                Text("開始說話")
                    .font(.system(size: 25, weight: .semibold))
                    .foregroundStyle(Color.white)
            }
            .padding(.top, 11)

            Text(subtitle)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(palette.heroText)
                .padding(.top, 7)

            HStack(spacing: 18) {
                if isWaitingPermissions {
                    PillButton(title: "設定權限", style: .mint, palette: palette) {
                        controller.selectTab(.permissions)
                    }
                    Button {
                        if !controller.capabilities.isMicrophoneAuthorized {
                            controller.requestMicrophonePermission()
                        } else {
                            controller.startTrial()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 12.5, weight: .medium))
                            Text("試說一句")
                                .font(.system(size: 13, weight: .medium))
                        }
                        .foregroundStyle(Color.white.opacity(canTrial ? 0.92 : 0.55))
                    }
                    .buttonStyle(PressFadeButtonStyle())
                } else {
                    PillButton(title: "試說一句", systemImage: "mic.fill", style: .mint, palette: palette) {
                        controller.startTrial()
                    }
                }
            }
            .padding(.top, 18)
        }
    }

    private func downloadHeroContent(
        modelTitle: String,
        statusIcon: String,
        isSpinner: Bool,
        statusText: String,
        detailText: String,
        primaryTitle: String,
        primaryAction: @escaping () -> Void,
        showReturnButton: Bool,
        isAlert: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                if isSpinner {
                    DottedSpinnerView(color: palette.mint, size: 13)
                } else {
                    Image(systemName: statusIcon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isAlert ? palette.onHeroAlert : palette.mint)
                }
                Text(statusText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isAlert ? palette.onHeroAlert : palette.mint)
            }

            Text(modelTitle)
                .font(.system(size: 23, weight: .semibold, design: .rounded))
                .tracking(-0.25)
                .foregroundStyle(Color.white)

            Text(detailText)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(palette.heroText)
                .lineLimit(2)

            HStack(spacing: 18) {
                PillButton(title: primaryTitle, systemImage: "arrow.down.to.line", style: .mint, palette: palette, action: primaryAction)
                if showReturnButton {
                    Button {
                        controller.dismissPendingDownloadFailure()
                    } label: {
                        Text("取消")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.9))
                    }
                    .buttonStyle(PressFadeButtonStyle())
                } else if controller.osVersion.supportsAppleSpeechAndIntelligence {
                    Button {
                        controller.selectRecognizer(.appleSpeech)
                    } label: {
                        Text("使用 Apple Speech")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.9))
                    }
                    .buttonStyle(PressFadeButtonStyle())
                }
            }
            .padding(.top, 5)
        }
        .frame(width: 420, alignment: .leading)
    }

    private func busyDownloadHero(
        modelTitle: String,
        statusText: String,
        writtenText: String,
        percentText: String,
        fraction: Double,
        footnote: String,
        showCancel: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                DottedSpinnerView(color: palette.mint, size: 14)
                Text(statusText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.mint)
            }

            Text(modelTitle)
                .font(.system(size: 23, weight: .semibold, design: .rounded))
                .tracking(-0.25)
                .foregroundStyle(Color.white)

            HStack {
                Text(writtenText)
                    .font(.system(size: 13, weight: .regular).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.92))
                Spacer()
                if !percentText.isEmpty {
                    Text(percentText)
                        .font(.system(size: 13, weight: .semibold).monospacedDigit())
                        .foregroundStyle(palette.mint)
                }
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(0.20))
                    Capsule(style: .continuous)
                        .fill(palette.mint)
                        .frame(width: max(0, geo.size.width * CGFloat(min(1.0, max(0.0, fraction)))))
                        .animation(reduceMotion ? nil : .linear(duration: 0.12), value: fraction)
                }
            }
            .frame(height: 6)

            HStack {
                Text(footnote)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(palette.heroText)
                Spacer()
                if showCancel {
                    Button {
                        controller.cancelLocalModelDownload()
                    } label: {
                        Text("取消下載")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.mint)
                    }
                    .buttonStyle(PressFadeButtonStyle())
                }
            }
            .frame(height: 21)
        }
        .frame(width: 390, alignment: .leading)
    }

    private var trialListeningHero: some View {
        let isListening = controller.dictationState.phase == .listening
        let displayTranscript = controller.dictationState.previewText.isEmpty
            ? "請開始說話…"
            : controller.dictationState.previewText

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if isListening {
                    LiveWaveformMeter(level: controller.dictationState.audioLevel, color: palette.mint, width: 40, height: 18)
                } else {
                    DottedSpinnerView(color: palette.mint, size: 14)
                }
                Text(controller.dictationState.statusTitle.isEmpty ? "聆聽中" : controller.dictationState.statusTitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.mint)
            }

            Text(displayTranscript)
                .font(.system(size: 18, weight: .medium))
                .lineSpacing(3)
                .foregroundStyle(controller.dictationState.previewText.isEmpty ? palette.heroText.opacity(0.8) : Color.white)
                .lineLimit(3)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                .padding(.top, 11)

            HStack(spacing: 18) {
                PillButton(
                    title: "完成試說",
                    style: .mint,
                    palette: palette,
                    isDisabled: !isListening
                ) {
                    controller.completeTrial()
                }
                Button {
                    controller.cancelTrial()
                } label: {
                    Text("取消")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.88))
                }
                .buttonStyle(PressFadeButtonStyle())
            }
            .padding(.top, 14)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var trialResultHero: some View {
        let text = controller.dictationState.trialFinalText ?? ""
        return VStack(alignment: .leading, spacing: 0) {
            Text("試說結果")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.mint)

            Text(text)
                .font(.system(size: 18, weight: .medium))
                .lineSpacing(3)
                .foregroundStyle(Color.white)
                .lineLimit(3)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                .padding(.top, 11)

            HStack(spacing: 18) {
                PillButton(title: "再試一次", systemImage: "mic.fill", style: .mint, palette: palette) {
                    controller.startTrial()
                }
                Button {
                    controller.copyTrialResult()
                } label: {
                    Text(controller.trialCopiedFeedback ? "已複製" : "複製文字")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.9))
                }
                .buttonStyle(PressFadeButtonStyle())

                Button {
                    controller.closeTrialResult()
                } label: {
                    Text("關閉")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.75))
                }
                .buttonStyle(PressFadeButtonStyle())
            }
            .padding(.top, 14)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Settings Card (704×231, 4 rows × 57pt + 3 × 1pt lines, Spec §05.3)

    private var settingsCard: some View {
        SurfaceCard(palette: palette, cornerRadius: 16) {
            VStack(spacing: 0) {
                // Row 1: Speech Model
                SettingsRow(
                    palette: palette,
                    iconName: "waveform",
                    title: "語音模型",
                    subtitle: speechModelSubtitle
                ) {
                    speechModelSegmentedControl
                }

                RowDivider(palette: palette)

                // Row 2: Trigger Shortcut
                SettingsRow(
                    palette: palette,
                    iconName: "command",
                    title: "啟動快捷鍵",
                    subtitle: "再次雙擊會結束聽寫，只輸入文字。"
                ) {
                    FixedWidthSegmentedControl(
                        items: [
                            .init(id: CommandSidePreference.left, title: "⌘ 左側"),
                            .init(id: CommandSidePreference.right, title: "⌘ 右側")
                        ],
                        selected: controller.settings.commandSide,
                        itemWidth: 79,
                        palette: palette
                    ) { side in
                        controller.updateSettings { $0.commandSide = side }
                    }
                }

                RowDivider(palette: palette)

                // Row 3: Dictation Language
                SettingsRow(
                    palette: palette,
                    iconName: "globe.asia.australia",
                    title: "辨識語言",
                    subtitle: languageSubtitle
                ) {
                    languagePicker
                }

                RowDivider(palette: palette)

                // Row 4: Submit on Enter
                SettingsRow(
                    palette: palette,
                    iconName: "return",
                    title: "按 Enter 送出",
                    subtitle: controller.settings.submitOnEnter
                        ? "自動輸入並送出。在文件裡，Enter 通常會換行。"
                        : "只將文字放入輸入框，讓你先確認內容。"
                ) {
                    ChengjingToggleSwitch(
                        isOn: Binding(
                            get: { controller.settings.submitOnEnter },
                            set: { val in controller.updateSettings { $0.submitOnEnter = val } }
                        ),
                        palette: palette,
                        accessibilityLabelText: "按 Enter 送出"
                    )
                }
            }
        }
        .frame(width: 704, height: 231)
    }

    private var speechModelSubtitle: String {
        if let notice = controller.modelSelectionNotice {
            return notice
        }
        if controller.isAnyLocalModelBusy {
            return "模型準備中，請稍候。"
        }
        if let desc = AppMetadata.localModelDescriptor(for: controller.settings.recognizer),
           controller.modelState(for: controller.settings.recognizer) != .ready {
            return "\(desc.shortName) 首次下載約 \(desc.displaySize)。"
        }
        return controller.settings.recognizer.isLocalGGUF
            ? "分段預覽，結束時辨識完整語音。"
            : "即時顯示辨識結果。"
    }

    private var languageSubtitle: String {
        if controller.settings.recognizer.isLocalGGUF {
            return "選擇說話時使用的語言。"
        }
        return "首次使用部分語言時，Mac 會下載語音模型。"
    }

    private var speechModelSegmentedControl: some View {
        let isBusy = controller.isAnyLocalModelBusy
        let cohereNeedsDownload = controller.modelState != .ready
        let qwen3NeedsDownload = controller.qwen3ModelState != .ready
        let cantoneseActive = !controller.settings.locale.supportsCohere

        return HStack(spacing: 2) {
            if controller.osVersion.supportsAppleSpeechAndIntelligence {
                modelSegmentButton(
                    title: RecognizerPreference.appleSpeech.segmentTitle,
                    isSelected: controller.settings.recognizer == .appleSpeech,
                    prefixIcon: controller.settings.recognizer == .appleSpeech ? "checkmark" : nil,
                    isDisabled: isBusy,
                    helpText: "使用 macOS 內建 Apple Speech 即時辨識"
                ) {
                    controller.selectRecognizer(.appleSpeech)
                }
            }

            modelSegmentButton(
                title: RecognizerPreference.cohereNanoQ8.segmentTitle,
                isSelected: controller.settings.recognizer == .cohereNanoQ8,
                prefixIcon: cohereNeedsDownload
                    ? "arrow.down.circle"
                    : (controller.settings.recognizer == .cohereNanoQ8 ? "checkmark" : nil),
                isDisabled: isBusy || cantoneseActive,
                helpText: cantoneseActive
                    ? "Cohere 尚未支援廣東話（香港），請改用 Qwen3-ASR 1.7B 或切換辨識語言。"
                    : "Cohere Transcribe 2 Nano（輕量快速，約 \(AppMetadata.cohereDisplayRoundedMB)）"
            ) {
                controller.selectRecognizer(.cohereNanoQ8)
            }

            modelSegmentButton(
                title: RecognizerPreference.qwen3Asr17B.segmentTitle,
                isSelected: controller.settings.recognizer == .qwen3Asr17B,
                prefixIcon: qwen3NeedsDownload
                    ? "arrow.down.circle"
                    : (controller.settings.recognizer == .qwen3Asr17B ? "checkmark" : nil),
                isDisabled: isBusy,
                helpText: "Qwen3-ASR 1.7B（高準確度，支援中英日韓與廣東話，約 \(AppMetadata.qwen3Asr17BDisplaySize)）"
            ) {
                controller.selectRecognizer(.qwen3Asr17B)
            }
        }
        .padding(3)
        .frame(height: 34)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.track)
        )
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(1)
    }

    private func modelSegmentButton(
        title: String,
        isSelected: Bool,
        prefixIcon: String?,
        isDisabled: Bool,
        helpText: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let prefixIcon {
                    Image(systemName: prefixIcon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isSelected ? palette.marine : palette.caption)
                }
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSelected ? palette.ink : palette.caption)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(
                Group {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            .fill(palette.selected)
                            .shadow(color: Color.black.opacity(0.065), radius: 1.4, x: 0, y: 0.7)
                    }
                }
            )
            .opacity(isDisabled ? 0.45 : 1.0)
        }
        .buttonStyle(PressFadeButtonStyle())
        .disabled(isDisabled)
        .help(helpText ?? "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var languagePicker: some View {
        Menu {
            ForEach(DictationLocale.allCases) { loc in
                let disabledByModel = !loc.isSupported(by: controller.settings.recognizer)
                Button {
                    controller.updateSettings { $0.locale = loc }
                } label: {
                    HStack {
                        if controller.settings.locale == loc {
                            Image(systemName: "checkmark")
                        }
                        Text(disabledByModel ? "\(loc.displayName)（Cohere 不支援）" : loc.displayName)
                    }
                }
                .disabled(disabledByModel)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.marine)
                Text(controller.settings.locale.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.marine)
                    .lineLimit(1)
            }
            .frame(height: 33)
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(height: 33, alignment: .trailing)
        .accessibilityLabel("辨識語言：\(controller.settings.locale.displayName)")
    }
}
