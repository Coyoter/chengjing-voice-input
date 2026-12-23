import Foundation
import AppKit
import ChengjingCore

/// Menu bar resident status item & dynamic menu controller (Spec §09).
/// Rebuilds menu dynamically on open so download progress, dictation status, recent text,
/// and login item status are always live.
@MainActor
public final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private weak var controller: AppController?
    private let onOpenSettings: () -> Void
    private let onQuit: () -> Void

    public init(
        controller: AppController,
        onOpenSettings: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.controller = controller
        self.onOpenSettings = onOpenSettings
        self.onQuit = onQuit
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        menu.delegate = self
        statusItem.menu = menu
        updateIcon()
    }

    private var lastIconSymbolName: String?

    public func updateIcon() {
        guard let button = statusItem.button, let controller else { return }
        let isBusy = controller.dictationState.phase.isBusy || controller.isAnyLocalModelBusy
        let symbolName = isBusy ? "waveform.circle.fill" : "waveform"
        if symbolName == lastIconSymbolName && button.image != nil {
            return
        }
        lastIconSymbolName = symbolName
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: AppMetadata.displayName)
        img?.isTemplate = true
        button.image = img
        button.toolTip = AppMetadata.displayName
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let controller else { return }
        controller.loginItemManager.refresh()
        updateIcon()

        // 1. Download progress (shown only when downloading/verifying)
        if let dlRec = controller.busyDownloadRecognizer {
            let dlState = controller.modelState(for: dlRec)
            let name = dlRec.footerName
            switch dlState {
            case .connecting:
                let item = NSMenuItem(title: "正在連線下載 \(name)…", action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
                menu.addItem(.separator())
            case .downloading(let written, let total):
                let progressStr = AppMetadata.formatDownloadProgress(written: written, total: total)
                let item = NSMenuItem(
                    title: "正在下載 \(name)：\(progressStr)（\(dlState.floorPercent)%）",
                    action: nil,
                    keyEquivalent: ""
                )
                item.isEnabled = false
                menu.addItem(item)
                let cancelDL = NSMenuItem(title: "取消模型下載", action: #selector(cancelDownloadAction), keyEquivalent: "")
                cancelDL.target = self
                menu.addItem(cancelDL)
                menu.addItem(.separator())
            case .verifying:
                let item = NSMenuItem(title: "正在驗證 \(name) 模型…", action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
                menu.addItem(.separator())
            case .missing, .ready, .failed:
                break
            }
        }

        // 2. Non-clickable current status
        let statusLine = currentStatusDescription(controller: controller)
        let statusEntry = NSMenuItem(title: statusLine, action: nil, keyEquivalent: "")
        statusEntry.isEnabled = false
        menu.addItem(statusEntry)

        // 3. Active dictation controls
        if controller.dictationState.phase == .listening {
            let finishInsert = NSMenuItem(title: "完成並只輸入文字", action: #selector(finishInsertOnlyAction), keyEquivalent: "")
            finishInsert.target = self
            menu.addItem(finishInsert)
        }
        if controller.dictationState.phase.isBusy {
            let cancelDict = NSMenuItem(title: "取消聽寫", action: #selector(cancelDictationAction), keyEquivalent: "")
            cancelDict.target = self
            menu.addItem(cancelDict)
        }

        menu.addItem(.separator())

        // 4. Recent preserved text (shown only when non-nil in memory)
        if controller.recentTextStore.current != nil {
            let copyRecent = NSMenuItem(title: "複製上次文字", action: #selector(copyRecentAction), keyEquivalent: "")
            copyRecent.target = self
            menu.addItem(copyRecent)

            let clearRecent = NSMenuItem(title: "清除上次文字", action: #selector(clearRecentAction), keyEquivalent: "")
            clearRecent.target = self
            menu.addItem(clearRecent)

            menu.addItem(.separator())
        }

        // 5. Login item synced with system
        let loginItem = NSMenuItem(
            title: controller.loginItemManager.state.footerLabel,
            action: #selector(toggleLoginItemAction),
            keyEquivalent: ""
        )
        loginItem.target = self
        loginItem.state = controller.loginItemManager.state.isChecked ? .on : .off
        menu.addItem(loginItem)

        // 6. Open Settings (⌘,)
        let openSettings = NSMenuItem(title: "開啟設定…", action: #selector(openSettingsAction), keyEquivalent: ",")
        openSettings.target = self
        menu.addItem(openSettings)

        menu.addItem(.separator())

        // 7. Quit (⌘Q)
        let quitItem = NSMenuItem(title: "結束\(AppMetadata.displayName)", action: #selector(quitAction), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func currentStatusDescription(controller: AppController) -> String {
        if controller.dictationState.phase.isBusy {
            return controller.dictationState.statusTitle
        }
        if !controller.isCurrentRecognizerReady {
            return "狀態：尚未下載語音模型"
        }
        if controller.capabilities.needsPermissionAttentionDot {
            return "狀態：待完成使用權限設定"
        }
        if controller.capabilities.isScopedMode {
            return "狀態：僅限已授權的 App"
        }
        return "狀態：已就緒（雙擊\(controller.settings.commandSide.heroSideText)側 ⌘）"
    }

    @objc private func finishInsertOnlyAction() {
        controller?.coordinator.handleGestureAction(.finishInsertOnly)
    }

    @objc private func cancelDictationAction() {
        controller?.coordinator.cancelActiveRound()
    }

    @objc private func cancelDownloadAction() {
        controller?.cancelLocalModelDownload()
    }

    @objc private func copyRecentAction() {
        controller?.copyRecentTextFromMenu()
    }

    @objc private func clearRecentAction() {
        controller?.clearRecentTextFromMenu()
    }

    @objc private func toggleLoginItemAction() {
        controller?.loginItemManager.toggleOrApprove()
    }

    @objc private func openSettingsAction() {
        onOpenSettings()
    }

    @objc private func quitAction() {
        onQuit()
    }
}
