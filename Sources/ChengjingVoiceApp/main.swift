import Foundation
import AppKit
import SwiftUI
import ChengjingCore

@MainActor
final class ChengjingAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let instanceLock = SingleInstanceLock()
    private var controller: AppController?
    private var settingsWindow: NSWindow?
    private var hudController: DictationHUDPanelController?
    private var menuBarController: MenuBarController?
    private var localKeyMonitor: Any?
    private var hasPositionedWindowOnce = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Optional automated snapshot export mode for visual QA (never active in normal launch).
        if let idx = CommandLine.arguments.firstIndex(of: "--render-snapshots"),
           idx + 1 < CommandLine.arguments.count {
            let outPath = CommandLine.arguments[idx + 1]
            let outURL = URL(fileURLWithPath: outPath, isDirectory: true)
            do {
                try SnapshotRenderer.renderAll(to: outURL)
                print("Rendered snapshots to \(outURL.path)")
                NSApp.terminate(nil)
            } catch {
                fputs("Snapshot render failed: \(error)\n", stderr)
                exit(1)
            }
            return
        }

        // Single-instance atomic lock (Spec §09, OS04): second launch must NOT install event taps.
        guard instanceLock.acquire() else {
            if let existing = NSRunningApplication.runningApplications(withBundleIdentifier: AppMetadata.bundleIdentifier)
                .first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
                existing.activate(options: [])
            }
            NSApp.terminate(nil)
            return
        }

        installMainMenu()

        let ctrl = AppController()
        self.controller = ctrl

        let hud = DictationHUDPanelController(controller: ctrl)
        self.hudController = hud

        let menuBar = MenuBarController(
            controller: ctrl,
            onOpenSettings: { [weak self] in
                self?.showSettingsWindow()
            },
            onQuit: {
                NSApp.terminate(nil)
            }
        )
        self.menuBarController = menuBar

        ctrl.onUpdateHUD = { [weak hud, weak menuBar] state in
            hud?.update(for: state)
            menuBar?.updateIcon()
        }
        ctrl.onAppearanceChanged = { [weak self] pref in
            self?.applyAppearance(pref)
        }
        ctrl.onMenuBarStateChanged = { [weak menuBar] in
            menuBar?.updateIcon()
        }
        ctrl.onShowSettingsWindow = { [weak self] in
            self?.showSettingsWindow()
        }

        applyAppearance(ctrl.settings.appearance)
        installLocalTrialKeyMonitor()

        // Login Item launch stays quiet in menu bar only (Spec §09, OS04).
        if LoginItemManager.isLaunchedAsLoginItem() {
            NSApp.setActivationPolicy(.accessory)
        } else {
            showSettingsWindow()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let controller, controller.shouldSuppressReopen() {
            return false
        }
        showSettingsWindow()
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        controller?.refreshCapabilities(forceTapRecreate: false)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
        controller?.shutdownForTermination()
        instanceLock.release()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Closing settings window returns to menu-bar resident mode without quitting (Spec §09).
        sender.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
        return false
    }

    private func showSettingsWindow() {
        guard let controller else { return }
        NSApp.setActivationPolicy(.regular)

        if settingsWindow == nil {
            let root = MainWindowView(controller: controller, loginItemManager: controller.loginItemManager)
            let hosting = NSHostingView(rootView: root)

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 760, height: 546),
                styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.title = AppMetadata.displayName
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.contentMinSize = NSSize(width: 760, height: 546)
            window.contentMaxSize = NSSize(width: 760, height: 546)
            window.contentView = hosting
            window.delegate = self
            window.appearance = controller.settings.appearance.nsAppearance
            window.center()
            hasPositionedWindowOnce = true

            self.settingsWindow = window
        }

        if let window = settingsWindow {
            ensureWindowOnVisibleScreen(window)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func ensureWindowOnVisibleScreen(_ window: NSWindow) {
        if !hasPositionedWindowOnce {
            window.center()
            hasPositionedWindowOnce = true
            return
        }
        let frame = window.frame
        let isOnAnyScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(frame) }
        if !isOnAnyScreen {
            window.center()
        }
    }

    private func applyAppearance(_ pref: AppearancePreference) {
        NSApp.appearance = pref.nsAppearance
        settingsWindow?.appearance = pref.nsAppearance
        hudController?.applyAppearance(pref)
    }

    /// Handles Enter/Esc inside the main app during Trial dictation or modals (Spec §05.2, §10).
    private func installLocalTrialKeyMonitor() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let controller = self.controller else { return event }
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])

            if keyCode == GestureDetector.keyCodeEscape {
                if controller.dictationState.isTrial && controller.dictationState.phase.isBusy {
                    controller.cancelTrial()
                    return nil
                }
                if controller.showModelPickerSheet {
                    controller.showModelPickerSheet = false
                    return nil
                }
            }

            if (keyCode == GestureDetector.keyCodeReturn || keyCode == GestureDetector.keyCodeKeypadEnter),
               modifiers.isEmpty,
               controller.dictationState.isTrial,
               controller.dictationState.phase == .listening {
                controller.completeTrial()
                return nil
            }

            return event
        }
    }

    /// Standard macOS App + Edit menu enabling Copy/Paste/Cut/Select All/Undo inside SecureField & TextEditor (Spec §09).
    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: AppMetadata.displayName)
        let settingsItem = NSMenuItem(title: "設定…", action: #selector(openSettingsFromMenu), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        let hideItem = NSMenuItem(title: "隱藏\(AppMetadata.displayName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(hideItem)
        appMenu.addItem(.separator())
        let quitItem = NSMenuItem(title: "結束\(AppMetadata.displayName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "編輯")
        editMenu.addItem(NSMenuItem(title: "還原", action: Selector(("undo:")), keyEquivalent: "z"))
        editMenu.addItem(NSMenuItem(title: "重做", action: Selector(("redo:")), keyEquivalent: "Z"))
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: "剪下", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "拷貝", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "貼上", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "全選", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "視窗")
        windowMenu.addItem(NSMenuItem(title: "關閉視窗", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowMenu.addItem(NSMenuItem(title: "縮到最小", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func openSettingsFromMenu() {
        showSettingsWindow()
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = ChengjingAppDelegate()
    app.delegate = delegate
    app.run()
}
