import SwiftUI
import ChengjingCore

struct MainWindowView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var loginItemManager: LoginItemManager
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var resolvedScheme: ColorScheme {
        controller.settings.appearance.swiftUIColorScheme ?? systemScheme
    }

    var body: some View {
        let palette = ChengjingPalette.resolved(
            for: resolvedScheme,
            highContrast: contrast == .increased
        )

        ZStack {
            palette.paper
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topNavigationBar(palette: palette)

                // Shared 704×414 content area across all 3 tabs (Spec §04)
                Group {
                    switch controller.selectedTab {
                    case .voiceInput:
                        VoiceInputView(controller: controller, palette: palette)
                    case .aiPolish:
                        AIPolishView(controller: controller, palette: palette)
                    case .permissions:
                        PermissionsView(controller: controller, palette: palette)
                    }
                }
                .frame(width: 704, height: 414, alignment: .top)

                bottomFooterBar(palette: palette)
            }
            .padding(.horizontal, 28)
            .frame(width: 760, height: 546, alignment: .top)

            if controller.showModelPickerSheet {
                ModelPickerSheet(controller: controller, palette: palette)
            }
        }
        .frame(width: 760, height: 546)
        .preferredColorScheme(controller.settings.appearance.swiftUIColorScheme)
    }

    // MARK: - Top Navigation Bar (x28 y0 w704 h78, top padding 12, center y ~45, Spec §04.3)

    private func topNavigationBar(palette: ChengjingPalette) -> some View {
        HStack(spacing: 0) {
            BrandLogoView(palette: palette)

            Spacer(minLength: 12)

            HStack(spacing: 6) {
                navTabButton(
                    tab: .voiceInput,
                    title: "語音輸入",
                    systemImage: nil,
                    showAttentionDot: false,
                    palette: palette
                )
                navTabButton(
                    tab: .aiPolish,
                    title: "AI 潤飾",
                    systemImage: "sparkles",
                    showAttentionDot: false,
                    palette: palette
                )
                navTabButton(
                    tab: .permissions,
                    title: "使用權限",
                    systemImage: nil,
                    showAttentionDot: controller.capabilities.needsPermissionAttentionDot,
                    palette: palette
                )
            }

            Spacer(minLength: 12)

            FixedWidthSegmentedControl(
                items: [
                    .init(id: AppearancePreference.system, title: "", systemImage: "circle.lefthalf.filled", tooltip: "跟隨系統"),
                    .init(id: AppearancePreference.light, title: "", systemImage: "sun.max.fill", tooltip: "淺色"),
                    .init(id: AppearancePreference.dark, title: "", systemImage: "moon.fill", tooltip: "深色")
                ],
                selected: controller.settings.appearance,
                itemWidth: 30,
                palette: palette
            ) { pref in
                controller.updateSettings { $0.appearance = pref }
            }
        }
        .padding(.top, 12)
        .frame(width: 704, height: 78)
    }

    private func navTabButton(
        tab: AppTab,
        title: String,
        systemImage: String?,
        showAttentionDot: Bool,
        palette: ChengjingPalette
    ) -> some View {
        let isSelected = controller.selectedTab == tab
        return Button {
            controller.selectTab(tab)
        } label: {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                }
                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                if showAttentionDot {
                    Circle()
                        .fill(palette.attention)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel("尚有權限未完成設定")
                }
            }
            .foregroundStyle(isSelected ? palette.marine : palette.caption)
            .padding(.horizontal, 13)
            .frame(height: 32)
            .background(
                Capsule(style: .continuous)
                    .fill(isSelected ? palette.soft : Color.clear)
            )
        }
        .buttonStyle(PressFadeButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Bottom Footer Bar (x33 y492 w694 h54, no top hairline, center y519, Spec §04.3.5)

    private func bottomFooterBar(palette: ChengjingPalette) -> some View {
        HStack {
            // Left: Local speech engine indicator
            HStack(spacing: 6) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 12, weight: .medium))
                Text("\(controller.settings.recognizer.footerName) · 本機辨識")
                    .font(.system(size: 12))
            }
            .foregroundStyle(palette.caption)

            Spacer()

            // Center: Login Item checkbox synced with SMAppService.mainApp
            Button {
                loginItemManager.toggleOrApprove()
            } label: {
                HStack(spacing: 6) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(loginItemManager.state.isChecked ? palette.marine : Color.clear)
                            .frame(width: 14, height: 14)
                        if !loginItemManager.state.isChecked {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .strokeBorder(palette.caption, lineWidth: 1.2)
                                .frame(width: 14, height: 14)
                        } else {
                            Image(systemName: "checkmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(palette.paper)
                        }
                    }
                    Text(loginItemManager.state.footerLabel)
                        .font(.system(size: 12))
                        .foregroundStyle(loginItemManager.state == .requiresApproval ? palette.amber : palette.caption)
                }
            }
            .buttonStyle(PressFadeButtonStyle())
            .help(loginItemManager.lastErrorMessage ?? "登入 macOS 時自動在選單列常駐啟動")
            .accessibilityLabel(loginItemManager.state.footerLabel)
            .accessibilityValue(loginItemManager.state.isChecked ? "已勾選" : "未勾選")

            Spacer()

            // Right: AI polish shortcut explicitly naming OpenRouter when cloud is enabled
            Button {
                controller.selectTab(.aiPolish)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 12, weight: .medium))
                    Text(controller.settings.polisher.footerLabel)
                        .font(.system(size: 12))
                    Text("›")
                        .font(.system(size: 16, weight: .regular))
                        .offset(y: -0.5)
                }
                .foregroundStyle(palette.caption)
            }
            .buttonStyle(PressFadeButtonStyle())
            .accessibilityLabel("AI 潤飾：\(controller.settings.polisher.footerLabel)")
        }
        .padding(.horizontal, 5)
        .frame(width: 704, height: 54)
    }
}
