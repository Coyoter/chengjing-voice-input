import SwiftUI
import ChengjingCore

/// Permissions diagnostic & setup tab matching Spec §07 and Screen 04.
struct PermissionsView: View {
    @ObservedObject var controller: AppController
    let palette: ChengjingPalette

    private var isModernScopedOS: Bool {
        controller.osVersion.supportsScopedCrossAppAuthorization
    }

    private var cap: CapabilitySnapshot {
        controller.capabilities
    }

    private var headerTitle: String {
        if !cap.isMicrophoneAuthorized || !cap.hasAnyCrossAppGrant || cap.eventTapHealth == .needsInputMonitoring || cap.eventTapHealth == .failedToCreate {
            return "讓澄境語音輸入法在其他 App 輸入文字"
        }
        if cap.isScopedMode {
            return "請切換到已授權的 App"
        }
        return "可以開始聽寫了"
    }

    private var crossAppTitle: String {
        isModernScopedOS ? "跨 App 輸入" : "輔助使用"
    }

    private var crossAppSubtitle: String {
        switch cap.crossAppScope {
        case .globalAllApps:
            return "已允許澄境語音輸入法跨 App 輸入。"
        case .scopedCurrentAppAllowed, .scopedWaitingForAllowedApp:
            return "僅在你允許的 App 中使用快捷鍵及輸入文字。"
        case .none:
            return isModernScopedOS
                ? "在「覆蓋系統與 App 防護」中加入本應用程式。"
                : "請於系統設定的「輔助使用」中開啟本應用程式。"
        }
    }

    private var shortcutRowTitle: String {
        if cap.eventTapHealth == .needsInputMonitoring {
            return "輸入監控"
        }
        return cap.isScopedMode ? "指定 App 快捷鍵" : "全域快捷鍵"
    }

    private var shortcutRowSubtitle: String {
        if !cap.hasAnyCrossAppGrant {
            return "授權後會自動檢查快捷鍵。"
        }
        switch cap.eventTapHealth {
        case .activeGlobal:
            return "在輸入框雙擊\(controller.settings.commandSide.heroSideText)側 Command 開始聽寫。"
        case .activeForPID:
            return "已對目前授權的 App 啟用快捷鍵。"
        case .inactive:
            return cap.isScopedMode
                ? "切換到已授權的 App 時，才會啟用快捷鍵。"
                : "尚未啟動快捷鍵監聽。"
        case .needsInputMonitoring:
            return "請於系統設定的「輸入監控」允許本應用程式，以監聽全域快捷鍵。"
        case .failedToCreate:
            return "快捷鍵監聽建立失敗，請重試或確認系統授權。"
        }
    }

    private var checkedTimeLabel: String {
        if let note = controller.permissionManualCheckNote {
            return note
        }
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return "已檢查 \(fmt.string(from: cap.checkedAt))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(headerTitle)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(palette.ink)
                .padding(.top, 5)

            Text("切回澄境語音輸入法時會自動檢查。也能從 Dock 回到這裡。")
                .font(.system(size: 13))
                .foregroundStyle(palette.caption)
                .padding(.top, 6)
                .padding(.bottom, 14)

            // 3-row permissions card (3×66 + 2×1 = 200pt)
            SurfaceCard(palette: palette, cornerRadius: 16) {
                VStack(spacing: 0) {
                    SettingsRow(
                        palette: palette,
                        iconName: "mic",
                        title: "麥克風",
                        subtitle: micSubtitle,
                        rowHeight: 66
                    ) {
                        micControl
                    }

                    RowDivider(palette: palette)

                    SettingsRow(
                        palette: palette,
                        iconName: "accessibility",
                        title: crossAppTitle,
                        subtitle: crossAppSubtitle,
                        rowHeight: 66
                    ) {
                        crossAppControl
                    }

                    RowDivider(palette: palette)

                    SettingsRow(
                        palette: palette,
                        iconName: "keyboard",
                        title: shortcutRowTitle,
                        subtitle: shortcutRowSubtitle,
                        rowHeight: 66
                    ) {
                        shortcutControl
                    }
                }
            }
            .frame(width: 704, height: 200)

            // Guidance note + Reveal in Finder
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "info.circle")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.caption)
                    .padding(.top, 2)

                Text(
                    isModernScopedOS
                        ? "可用「選擇 App」限定範圍。「控制整部 Mac 和所有 App」會給予廣泛權限，請依需要選擇。設定後回來按「重新檢查」。"
                        : "若已開啟卻沒有生效，請在「輔助使用」移除舊版本，再按「＋」重新加入「應用程式」中的版本。"
                )
                .font(.system(size: 12))
                .foregroundStyle(palette.caption)
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    controller.revealCurrentAppInFinder()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "folder")
                            .font(.system(size: 12, weight: .medium))
                        Text("顯示目前版本")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(palette.marine)
                }
                .buttonStyle(PressFadeButtonStyle())
            }
            .padding(.top, 15)
            .padding(.horizontal, 3)

            Spacer(minLength: 0)

            // Bottom action bar (y460 inside full window)
            HStack {
                HStack(spacing: 12) {
                    PillButton(title: "←　回到語音輸入", style: .soft, palette: palette) {
                        controller.selectTab(.voiceInput)
                    }
                    Text(AppMetadata.displayVersion)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.caption)
                }

                Spacer()

                HStack(spacing: 12) {
                    Text(checkedTimeLabel)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(palette.caption)

                    Button {
                        controller.manualRecheckPermissions()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12, weight: .medium))
                            Text("重新檢查")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .foregroundStyle(palette.marine)
                    }
                    .buttonStyle(PressFadeButtonStyle())
                }
            }
            .frame(height: 32)
        }
        .frame(width: 704, height: 414, alignment: .top)
    }

    private var micSubtitle: String {
        switch cap.microphone {
        case .restricted:
            return "系統原則限制了麥克風存取，目前無法使用。"
        case .denied:
            return "已拒絕麥克風存取，請在系統設定重新開啟。"
        case .notDetermined, .authorized:
            return "在本機辨識，不儲存錄音檔。"
        }
    }

    @ViewBuilder
    private var micControl: some View {
        switch cap.microphone {
        case .authorized:
            Text("✓ 已允許")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.marine)
        case .notDetermined:
            PillButton(title: "允許麥克風", systemImage: "mic", style: .soft, palette: palette) {
                controller.requestMicrophonePermission()
            }
        case .denied:
            PillButton(title: "前往系統設定", systemImage: "arrow.up.right", style: .soft, palette: palette) {
                controller.requestMicrophonePermission()
            }
        case .restricted:
            Text("受系統限制")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(palette.amber)
        }
    }

    @ViewBuilder
    private var crossAppControl: some View {
        switch cap.crossAppScope {
        case .globalAllApps:
            Text("✓ 已允許")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.marine)
        case .scopedCurrentAppAllowed, .scopedWaitingForAllowedApp:
            PillButton(title: "開啟系統設定", systemImage: "arrow.up.right", style: .soft, palette: palette) {
                controller.openAccessibilitySettings()
            }
        case .none:
            PillButton(title: "開啟系統設定", systemImage: "arrow.up.right", style: .soft, palette: palette) {
                controller.openAccessibilitySettings()
            }
        }
    }

    @ViewBuilder
    private var shortcutControl: some View {
        if !cap.hasAnyCrossAppGrant {
            Text("等待授權")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(palette.caption)
        } else {
            switch cap.eventTapHealth {
            case .activeGlobal, .activeForPID:
                Text("✓ 已啟用")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.marine)
            case .inactive:
                Text(cap.isScopedMode ? "依 App 啟用" : "待命")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.caption)
            case .needsInputMonitoring:
                PillButton(title: "開啟輸入監控", systemImage: "arrow.up.right", style: .soft, palette: palette) {
                    controller.openInputMonitoringSettings()
                }
            case .failedToCreate:
                PillButton(title: "重試快捷鍵", systemImage: "arrow.clockwise", style: .soft, palette: palette) {
                    controller.manualRecheckPermissions()
                }
            }
        }
    }
}
