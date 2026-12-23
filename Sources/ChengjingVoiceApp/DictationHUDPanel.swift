import SwiftUI
import AppKit
import ChengjingCore

/// Non-activating, borderless transparent NSPanel for the dictation HUD (Spec §08).
/// Always floats above regular, floating, Dock, pop-up menu, and full-screen app windows,
/// never becomes key/main, never steals focus, and passes through mouse events except the notice Copy button.
@MainActor
public final class DictationHUDPanelController {
    private final class NonActivatingHUDPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private let panel: NonActivatingHUDPanel
    private let hostingView: NSHostingView<DictationHUDRootView>
    private weak var controller: AppController?
    private var lockedScreenID: CGDirectDisplayID?
    private var lastOrderedPhase: GestureSessionPhase?
    private var spaceObserver: NSObjectProtocol?

    public init(controller: AppController) {
        self.controller = controller
        let rootView = DictationHUDRootView(controller: controller)
        self.hostingView = NSHostingView(rootView: rootView)

        let p = NonActivatingHUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 225),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.worksWhenModal = true
        p.canHide = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false // Inner card draws its own shadow (Spec §08).
        // Set level AFTER isFloatingPanel so AppKit does not reset it back to .floating.
        // Using .screenSaver keeps the HUD above normal, floating, Dock, menu, and full-screen windows.
        p.level = .screenSaver
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        p.isRestorable = false
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = true
        p.contentView = hostingView

        self.panel = p

        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let phase = self.lastOrderedPhase, phase != .idle else { return }
                self.bringToFrontRegardless()
            }
        }
    }

    deinit {
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
        }
    }

    public func applyAppearance(_ pref: AppearancePreference) {
        panel.appearance = pref.nsAppearance
    }

    public func update(for state: DictationUIState) {
        // Trial dictation displays solely inside the Main Window Hero, never the external HUD.
        guard !state.isTrial else {
            lastOrderedPhase = nil
            hide()
            return
        }

        switch state.phase {
        case .idle:
            lockedScreenID = nil
            lastOrderedPhase = nil
            hide()

        case .preparing, .listening, .finishing, .polishing, .inserting:
            panel.ignoresMouseEvents = true
            let phaseChanged = (lastOrderedPhase != state.phase)
            lastOrderedPhase = state.phase
            positionPanel(recomputeScreenIfMissing: true)
            if phaseChanged || !panel.isVisible || !panel.isOnActiveSpace {
                bringToFrontRegardless()
            }

        case .notice:
            // Only clickable when preserved text exposes the Copy button; never activates the app (Spec §08).
            let hasCopyableText = !(state.noticePreservedText ?? "").isEmpty
            panel.ignoresMouseEvents = !hasCopyableText
            let phaseChanged = (lastOrderedPhase != state.phase)
            lastOrderedPhase = state.phase
            positionPanel(recomputeScreenIfMissing: true)
            if phaseChanged || !panel.isVisible || !panel.isOnActiveSpace {
                bringToFrontRegardless()
            }
        }
    }

    private func bringToFrontRegardless() {
        panel.level = .screenSaver
        panel.orderFrontRegardless()
    }

    public func hide() {
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }

    private func positionPanel(recomputeScreenIfMissing: Bool) {
        let targetScreen: NSScreen
        if let lockedID = lockedScreenID,
           let matched = NSScreen.screens.first(where: { Self.displayID(for: $0) == lockedID }) {
            targetScreen = matched
        } else if recomputeScreenIfMissing {
            let mouseLoc = NSEvent.mouseLocation
            targetScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) })
                ?? NSScreen.main
                ?? NSScreen.screens[0]
            lockedScreenID = Self.displayID(for: targetScreen)
        } else {
            targetScreen = NSScreen.main ?? NSScreen.screens[0]
        }

        let visible = targetScreen.visibleFrame
        let origin = NSPoint(
            x: round(visible.midX - 210),
            y: round(visible.minY + 14)
        )
        panel.setFrameOrigin(origin)
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
    }
}

struct DictationHUDRootView: View {
    @ObservedObject var controller: AppController
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var resolvedScheme: ColorScheme {
        controller.settings.appearance.swiftUIColorScheme ?? systemScheme
    }

    var body: some View {
        let palette = ChengjingPalette.resolved(for: resolvedScheme, highContrast: contrast == .increased)
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            // Unmount card & DottedSpinnerView when idle/hidden so repeatForever animation stops completely (0% idle CPU).
            if !controller.dictationState.isTrial && controller.dictationState.phase != .idle {
                DictationHUDCardView(
                    state: controller.dictationState,
                    copiedFeedback: controller.hudCopiedFeedback,
                    palette: palette,
                    onCopy: { controller.copyPreservedHUDText() }
                )
                .padding(.horizontal, 22)
                .padding(.bottom, 22)
            }
        }
        .frame(width: 420, height: 225, alignment: .bottom)
        .background(Color.clear)
    }
}

/// Reusable HUD card (376pt wide, corner 20, pad h19 v15, gap 12, Spec §08).
struct DictationHUDCardView: View {
    let state: DictationUIState
    let copiedFeedback: Bool
    let palette: ChengjingPalette
    var staticWaveformTime: Double? = nil
    let onCopy: () -> Void

    private var formattedElapsed: String {
        let mins = state.elapsedSeconds / 60
        let secs = state.elapsedSeconds % 60
        return String(format: "%d:%02d", mins, secs)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Top status bar
            HStack(spacing: 10) {
                if state.phase == .listening {
                    LiveWaveformMeter(
                        level: state.audioLevel,
                        color: palette.marine,
                        width: 49,
                        height: 23,
                        staticPreviewTime: staticWaveformTime
                    )
                } else if state.phase == .notice {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(palette.amber)
                } else {
                    DottedSpinnerView(color: palette.marine, size: 14)
                }

                Text(state.statusTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(2)

                Spacer(minLength: 4)

                if state.phase == .listening {
                    Text(formattedElapsed)
                        .font(.system(size: 12, weight: .regular).monospacedDigit())
                        .foregroundStyle(palette.caption)
                        .frame(width: 55, alignment: .trailing)
                }
            }

            // Middle content & bottom hints
            if state.phase == .notice {
                if let preserved = state.noticePreservedText, !preserved.isEmpty {
                    HStack(alignment: .center, spacing: 12) {
                        Text(preserved)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.caption)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        PillButton(
                            title: copiedFeedback ? "已複製" : "複製文字",
                            systemImage: "doc.on.doc",
                            style: .soft,
                            palette: palette,
                            action: onCopy
                        )
                    }
                }
            } else {
                let placeholderText = (state.phase == .preparing && state.statusTitle == "正在確認輸入框")
                    ? "請保持游標在輸入框內"
                    : "請開始說話…"
                let bodyText = state.previewText.isEmpty ? placeholderText : state.previewText
                Text(bodyText)
                    .font(.system(size: 16, weight: .medium))
                    .lineSpacing(3)
                    .foregroundStyle(state.previewText.isEmpty ? palette.caption : palette.ink)
                    .lineLimit(3)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)

                // Keycap hints row
                HStack {
                    if state.phase == .listening {
                        HStack(spacing: 5) {
                            KeycapBadge(text: "↵ Enter", palette: palette)
                            Text(state.submitOnEnter ? "送出" : "輸入")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.caption)
                        }

                        if state.submitOnEnter {
                            Spacer()
                            HStack(spacing: 5) {
                                KeycapBadge(text: "⌘ × 2", palette: palette)
                                Text("只輸入")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(palette.caption)
                            }
                        }
                    }

                    Spacer()

                    HStack(spacing: 5) {
                        KeycapBadge(text: "Esc", palette: palette)
                        Text("取消")
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.caption)
                    }
                }
            }
        }
        .padding(.horizontal, 19)
        .padding(.vertical, 15)
        .frame(width: 376, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(palette.card)
                .shadow(color: Color.black.opacity(0.17), radius: 14, x: 0, y: 5)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(palette.edge, lineWidth: 0.85)
        )
    }
}
