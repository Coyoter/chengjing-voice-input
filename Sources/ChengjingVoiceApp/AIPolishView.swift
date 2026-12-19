import SwiftUI
import AppKit
import ChengjingCore

struct AIPolishView: View {
    @ObservedObject var controller: AppController
    let palette: ChengjingPalette
    @State private var apiKeyInput: String = ""

    var body: some View {
        ZStack {
            if controller.isEditingRule {
                RuleEditorView(controller: controller, palette: palette)
            } else {
                mainContent
            }
        }
        .frame(width: 704, height: 414, alignment: .top)
        .alert("啟用 OpenRouter 雲端潤飾", isPresented: $controller.showCloudConsentAlert) {
            Button("取消", role: .cancel) {
                controller.cancelCloudConsent()
            }
            Button("同意並使用") {
                controller.confirmCloudConsent()
            }
        } message: {
            Text("語音在本機辨識。完整轉錄和潤飾規則會交給 OpenRouter 與所選模型的服務商，可能產生費用。錄音不會上傳。")
        }
    }

    private var mainContent: some View {
        VStack(spacing: 13) {
            // 1. Source radio cards (y78, h82, gap 12; 2 cards on macOS 15, 3 cards on 26+)
            HStack(spacing: 12) {
                sourceCard(.off, icon: "text.alignleft", isAppleLogo: false)
                if controller.osVersion.supportsAppleSpeechAndIntelligence {
                    sourceCard(.appleIntelligence, icon: "apple.logo", isAppleLogo: true)
                }
                sourceCard(.openRouter, icon: "cloud", isAppleLogo: false)
            }
            .frame(height: 82)

            // 2. Detail area per selected polisher
            switch controller.settings.polisher {
            case .off:
                offExplanationCard
                Spacer(minLength: 0)

            case .appleIntelligence:
                appleIntelligenceStatusCard
                polishStyleCard
                Spacer(minLength: 0)
                testPolishFooterRow

            case .openRouter:
                openRouterCredentialsCard
                polishStyleCard
                Spacer(minLength: 0)
                testPolishFooterRow
            }
        }
        .frame(width: 704, height: 414, alignment: .top)
    }

    private func sourceCard(_ option: PolisherPreference, icon: String, isAppleLogo: Bool) -> some View {
        let isSelected = controller.settings.polisher == option
        return Button {
            controller.selectPolisher(option)
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    HStack(spacing: 8) {
                        if isAppleLogo {
                            Image(systemName: "apple.logo")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(palette.marine)
                        } else {
                            Image(systemName: icon)
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(palette.marine)
                        }
                        Text(option.displayName)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(palette.ink)
                    }
                    Spacer()
                    ZStack {
                        if isSelected {
                            Circle()
                                .fill(palette.marine)
                                .frame(width: 15, height: 15)
                            Image(systemName: "checkmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(palette.card)
                        } else {
                            Circle()
                                .strokeBorder(palette.caption, lineWidth: 1)
                                .frame(width: 15, height: 15)
                        }
                    }
                }
                Text(option.subtitle)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(palette.caption)
                    .lineLimit(1)
            }
            .padding(16)
            .frame(maxWidth: .infinity)
            .frame(height: 82)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isSelected ? palette.soft : palette.card)
                    .shadow(color: Color.black.opacity(0.028), radius: 3, x: 0, y: 2)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(isSelected ? palette.marine : palette.edge, lineWidth: isSelected ? 1.5 : 1.0)
            )
        }
        .buttonStyle(PressFadeButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var offExplanationCard: some View {
        SurfaceCard(palette: palette, cornerRadius: 16) {
            VStack(alignment: .leading, spacing: 0) {
                Text("只使用語音辨識")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(palette.ink)

                Text("結束聽寫後，直接輸入完整轉錄。若要調整標點或修正錯字，請選擇上方的潤飾服務。")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(palette.caption)
                    .lineSpacing(3)
                    .padding(.top, 12)
                    .padding(.bottom, 22)

                Rectangle()
                    .fill(palette.edge)
                    .frame(height: 1)
                    .padding(.bottom, 20)

                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(palette.soft)
                        Image(systemName: "lock.shield")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(palette.marine)
                    }
                    .frame(width: 36, height: 36)

                    VStack(alignment: .leading, spacing: 3) {
                        if controller.osVersion.supportsAppleSpeechAndIntelligence {
                            Text("Apple Intelligence 在這台 Mac 上處理文字。")
                        }
                        Text("使用 OpenRouter 時，只會送出轉錄文字和規則。錄音留在本機。")
                    }
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(palette.caption)
                    .lineSpacing(2)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var appleIntelligenceStatusCard: some View {
        let status = controller.appleIntelligenceStatus
        return SurfaceCard(palette: palette, cornerRadius: 16) {
            SettingsRow(
                palette: palette,
                iconName: status.isReady ? "sparkles" : "exclamationmark.triangle",
                title: status.title,
                subtitle: status.subtitle,
                rowHeight: 76
            ) {
                if status.isReady {
                    Text("✓ 可用")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.marine)
                } else {
                    Text("尚未就緒")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.amber)
                }
            }
        }
        .frame(height: 76)
    }

    private var openRouterCredentialsCard: some View {
        let shortModelName = controller.settings.openRouterModel
            .split(separator: "/").last.map(String.init) ?? controller.settings.openRouterModel

        return SurfaceCard(palette: palette, cornerRadius: 16) {
            VStack(spacing: 9) {
                HStack(spacing: 9) {
                    SecureField(
                        controller.hasStoredOpenRouterKey
                            ? "已儲存，輸入新值可替換"
                            : "OpenRouter API Key",
                        text: $apiKeyInput
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.ink)
                    .padding(.horizontal, 10)
                    .frame(height: 31)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(palette.paper)
                    )
                    .onSubmit {
                        saveKeyAction()
                    }
                    .accessibilityLabel("OpenRouter API Key")

                    Button("儲存") {
                        saveKeyAction()
                    }
                    .buttonStyle(PressFadeButtonStyle())
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .padding(.horizontal, 12)
                    .frame(height: 25)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(palette.track)
                    )
                    .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .opacity(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.48 : 1.0)

                    if controller.hasStoredOpenRouterKey {
                        Button {
                            controller.deleteOpenRouterKey()
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.caption)
                                .frame(width: 25, height: 25)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(palette.track)
                                )
                        }
                        .buttonStyle(PressFadeButtonStyle())
                        .help("從鑰匙圈移除金鑰")
                        .accessibilityLabel("移除 OpenRouter 金鑰")
                    }

                    Text("模型")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .padding(.leading, 4)

                    Button {
                        controller.openModelPicker()
                    } label: {
                        HStack(spacing: 6) {
                            Text(shortModelName)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.ink)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(palette.caption)
                        }
                        .padding(.horizontal, 10)
                        .frame(width: 185, height: 25)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(palette.track)
                        )
                    }
                    .buttonStyle(PressFadeButtonStyle())
                    .help(controller.settings.openRouterModel)
                    .accessibilityLabel("選擇模型，目前為 \(controller.settings.openRouterModel)")
                }
                .frame(height: 31)

                HStack {
                    Text(controller.keyStatusMessage ?? "金鑰存於鑰匙圈。僅傳送文字與規則，依模型計費。")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(palette.caption)
                        .lineLimit(1)

                    Spacer()

                    HStack(spacing: 12) {
                        Button {
                            NSWorkspace.shared.open(AppMetadata.openRouterKeysURL)
                        } label: {
                            HStack(spacing: 3) {
                                Text("取得金鑰")
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 10, weight: .medium))
                            }
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.marine)
                        }
                        .buttonStyle(PressFadeButtonStyle())

                        Button {
                            controller.openModelPicker()
                        } label: {
                            Text("三家最新推薦 ›")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.marine)
                        }
                        .buttonStyle(PressFadeButtonStyle())
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .frame(height: 88)
    }

    private var polishStyleCard: some View {
        let currentStyle = controller.settings.style
        let summary = PromptLibrary.summaryText(for: currentStyle, customRule: controller.settings.customRule)

        return SurfaceCard(palette: palette, cornerRadius: 16) {
            VStack(spacing: 13) {
                HStack {
                    Text("潤飾方式")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.ink)
                    Spacer()
                    FixedWidthSegmentedControl(
                        items: PolishStyle.allCases.map { .init(id: $0, title: $0.displayName) },
                        selected: currentStyle,
                        itemWidth: 88,
                        palette: palette
                    ) { style in
                        controller.updateSettings { $0.style = style }
                    }
                }

                HStack(spacing: 14) {
                    Text(summary)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(palette.caption)
                        .lineSpacing(3)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    PillButton(
                        title: currentStyle == .custom ? "編輯規則" : "查看規則",
                        systemImage: "text.alignleft",
                        style: .soft,
                        palette: palette
                    ) {
                        controller.isEditingRule = true
                    }
                }
                .frame(height: 52)
            }
            .padding(16)
        }
    }

    private var testPolishFooterRow: some View {
        let canTest = isTestAvailable
        return HStack(spacing: 14) {
            PillButton(
                title: controller.polishTestRunning ? "測試中…" : "測試潤飾",
                systemImage: "sparkles",
                style: .soft,
                palette: palette,
                isDisabled: !canTest
            ) {
                controller.runPolishTest()
            }

            Text(controller.polishTestMessage ?? "潤飾失敗時會用原文，送出方式不變。")
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(palette.caption)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 36)
    }

    private var isTestAvailable: Bool {
        if controller.polishTestRunning || controller.coordinator.currentPhase.isBusy {
            return false
        }
        if controller.settings.style == .custom && !controller.settings.hasUsableCustomRule {
            return false
        }
        switch controller.settings.polisher {
        case .off:
            return false
        case .appleIntelligence:
            return controller.appleIntelligenceStatus.isReady
        case .openRouter:
            return controller.hasStoredOpenRouterKey &&
                AppSettings.isValidOpenRouterModelID(controller.settings.openRouterModel)
        }
    }

    private func saveKeyAction() {
        if controller.saveOpenRouterKey(apiKeyInput) {
            apiKeyInput = ""
        }
    }
}
