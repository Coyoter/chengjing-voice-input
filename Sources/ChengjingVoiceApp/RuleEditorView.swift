import SwiftUI
import ChengjingCore

/// In-section rule viewer / custom rule editor covering 704×414 while preserving header & footer (Spec §06.7).
struct RuleEditorView: View {
    @ObservedObject var controller: AppController
    let palette: ChengjingPalette

    @State private var draftText: String
    @State private var initialText: String
    @State private var showDiscardAlert: Bool = false

    init(controller: AppController, palette: ChengjingPalette) {
        self.controller = controller
        self.palette = palette
        let currentStyle = controller.settings.style
        let starting = currentStyle == .custom
            ? controller.settings.customRule
            : PromptLibrary.builtInRule(for: currentStyle)
        self._draftText = State(initialValue: starting)
        self._initialText = State(initialValue: starting)
    }

    private var trimmedDraft: String {
        draftText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isOverLimit: Bool {
        draftText.count > AppSettings.maxCustomRuleCharacters
    }

    private var canSave: Bool {
        !trimmedDraft.isEmpty && !isOverLimit
    }

    private var hasUnsavedChanges: Bool {
        draftText != initialText
    }

    var body: some View {
        SurfaceCard(palette: palette, cornerRadius: 16) {
            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    Text(controller.settings.style.editorTitle)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(palette.ink)
                    Spacer()
                    Button("關閉") {
                        attemptClose()
                    }
                    .buttonStyle(PressFadeButtonStyle())
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.marine)
                }

                Text("可在下方調整語氣。系統另會要求保留原意與中英混合用字，並且不回答口述問題。請勿在自訂規則中填入密碼或私人名單。")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.caption)
                    .lineSpacing(3)

                TextEditor(text: $draftText)
                    .font(.system(size: 14))
                    .lineSpacing(4)
                    .foregroundStyle(palette.ink)
                    .scrollContentBackground(.hidden)
                    .padding(11)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(palette.paper)
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("校對規則編輯欄")

                HStack {
                    Button("還原日常校對規則") {
                        draftText = PromptLibrary.dailyRule
                    }
                    .buttonStyle(PressFadeButtonStyle())
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.marine)

                    Spacer()

                    HStack(spacing: 12) {
                        if isOverLimit {
                            Text("已超過 \(AppSettings.maxCustomRuleCharacters) 字元上限（目前 \(draftText.count) 字）")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.amber)
                        } else if trimmedDraft.isEmpty {
                            Text("自訂規則不可為空白。")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.caption)
                        } else {
                            Text("儲存後會取代現有的自訂規則。")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.caption)
                        }

                        PillButton(
                            title: "儲存為自訂",
                            systemImage: "checkmark",
                            style: .soft,
                            palette: palette,
                            isDisabled: !canSave
                        ) {
                            controller.updateSettings {
                                $0.customRule = draftText
                                $0.style = .custom
                            }
                            controller.isEditingRule = false
                        }
                    }
                }
            }
            .padding(21)
        }
        .frame(width: 704, height: 414)
        .onExitCommand {
            attemptClose()
        }
        .alert("放棄尚未儲存的規則變更？", isPresented: $showDiscardAlert) {
            Button("繼續編輯", role: .cancel) {}
            Button("放棄變更", role: .destructive) {
                controller.isEditingRule = false
            }
        } message: {
            Text("目前的編輯內容尚未儲存為自訂規則，關閉後會保留原本已儲存的設定。")
        }
    }

    private func attemptClose() {
        if hasUnsavedChanges {
            showDiscardAlert = true
        } else {
            controller.isEditingRule = false
        }
    }
}
