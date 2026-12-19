import Foundation
import SwiftUI
import AppKit
import ChengjingCore

/// Renders authentic 2× PNG snapshots of actual SwiftUI production views for automated
/// visual & geometry inspection (Spec §20). Triggered solely by CLI `--render-snapshots <dir>`.
@MainActor
enum SnapshotRenderer {
    static func renderAll(to outputDir: URL) throws {
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        let mockModels: [OpenRouterModelEntry] = [
            OpenRouterModelEntry(
                id: "openai/gpt-5.4-mini",
                name: "OpenAI: GPT-5.4 Mini",
                created: 1_796_000_000,
                inputModalities: ["text"],
                outputModalities: ["text"],
                promptPricePerToken: Decimal(string: "0.0000004"),
                completionPricePerToken: Decimal(string: "0.0000016")
            ),
            OpenRouterModelEntry(
                id: "google/gemini-3.1-flash-lite",
                name: "Google: Gemini 3.1 Flash Lite",
                created: 1_795_500_000,
                inputModalities: ["text"],
                outputModalities: ["text"],
                promptPricePerToken: Decimal(string: "0.0000001"),
                completionPricePerToken: Decimal(string: "0.0000004")
            ),
            OpenRouterModelEntry(
                id: "anthropic/claude-haiku-4.5",
                name: "Anthropic: Claude Haiku 4.5",
                created: 1_795_000_000,
                inputModalities: ["text"],
                outputModalities: ["text"],
                promptPricePerToken: Decimal(string: "0.0000008"),
                completionPricePerToken: Decimal(string: "0.000004")
            )
        ]

        let readyCaps = CapabilitySnapshot(
            osVersion: OSVersionInfo(major: 27, minor: 4),
            microphone: .authorized,
            crossAppScope: .globalAllApps,
            hasAnyCrossAppGrant: true,
            currentTargetAllowed: true,
            eventTapHealth: .activeGlobal,
            inputMonitoringGranted: true,
            frontmostBundleID: "com.apple.TextEdit",
            frontmostPID: 100,
            frontmostIsSelf: false,
            checkedAt: Date()
        )

        let waitingCaps = CapabilitySnapshot(
            osVersion: OSVersionInfo(major: 27, minor: 4),
            microphone: .notDetermined,
            crossAppScope: .none,
            hasAnyCrossAppGrant: false,
            currentTargetAllowed: false,
            eventTapHealth: .inactive,
            inputMonitoringGranted: false,
            frontmostBundleID: AppMetadata.defaultBundleIdentifier,
            frontmostPID: 1,
            frontmostIsSelf: true,
            checkedAt: Date()
        )

        let scopedCaps = CapabilitySnapshot(
            osVersion: OSVersionInfo(major: 27, minor: 4),
            microphone: .authorized,
            crossAppScope: .scopedWaitingForAllowedApp(currentBundleID: AppMetadata.defaultBundleIdentifier),
            hasAnyCrossAppGrant: true,
            currentTargetAllowed: false,
            eventTapHealth: .inactive,
            inputMonitoringGranted: true,
            frontmostBundleID: AppMetadata.defaultBundleIdentifier,
            frontmostPID: 1,
            frontmostIsSelf: true,
            checkedAt: Date()
        )

        // 01 Voice Input Light (Ready)
        try renderMain(
            filename: "01-voice-ready-light.png",
            outputDir: outputDir,
            appearance: .light,
            osVersion: OSVersionInfo(major: 27, minor: 4)
        ) { c in
            c.selectedTab = .voiceInput
            c.modelState = .ready
            c.capabilities = readyCaps
        }

        // 02 Voice Input Dark (Ready)
        try renderMain(
            filename: "02-voice-ready-dark.png",
            outputDir: outputDir,
            appearance: .dark,
            osVersion: OSVersionInfo(major: 27, minor: 4)
        ) { c in
            c.selectedTab = .voiceInput
            c.modelState = .ready
            c.capabilities = readyCaps
        }

        // 03 Cohere Downloading
        try renderMain(
            filename: "03-cohere-downloading-light.png",
            outputDir: outputDir,
            appearance: .light,
            osVersion: OSVersionInfo(major: 27, minor: 4)
        ) { c in
            c.selectedTab = .voiceInput
            c.modelState = .downloading(writtenBytes: 216_394_000, totalBytes: 527_797_280)
            c.capabilities = readyCaps
        }

        // 03b Qwen3-ASR 1.7B Downloading
        try renderMain(
            filename: "12-qwen3-downloading-light.png",
            outputDir: outputDir,
            appearance: .light,
            osVersion: OSVersionInfo(major: 27, minor: 4)
        ) { c in
            c.selectedTab = .voiceInput
            c.modelState = .ready
            c.qwen3ModelState = .downloading(writtenBytes: 852_161_943, totalBytes: 2_185_030_624)
            c.pendingSwitchRecognizer = .qwen3Asr17B
            c.capabilities = readyCaps
        }

        // 04 Permissions Waiting
        try renderMain(
            filename: "04-permissions-waiting-light.png",
            outputDir: outputDir,
            appearance: .light,
            osVersion: OSVersionInfo(major: 27, minor: 4)
        ) { c in
            c.selectedTab = .permissions
            c.modelState = .ready
            c.capabilities = waitingCaps
        }

        // 05 AI Polish OpenRouter (Light)
        try renderMain(
            filename: "05-ai-openrouter-light.png",
            outputDir: outputDir,
            appearance: .light,
            osVersion: OSVersionInfo(major: 27, minor: 4)
        ) { c in
            c.selectedTab = .aiPolish
            c.settings.polisher = .openRouter
            c.settings.style = .daily
            c.modelState = .ready
            c.capabilities = readyCaps
            c.catalogModels = mockModels
            c.catalogStatus = .updated(Date())
        }

        // 06 Three-Provider Model Picker Sheet (Dark)
        try renderMain(
            filename: "06-model-picker-dark.png",
            outputDir: outputDir,
            appearance: .dark,
            osVersion: OSVersionInfo(major: 27, minor: 4)
        ) { c in
            c.selectedTab = .aiPolish
            c.settings.polisher = .openRouter
            c.settings.style = .daily
            c.modelState = .ready
            c.capabilities = readyCaps
            c.catalogModels = mockModels
            c.catalogStatus = .updated(Date())
            c.showModelPickerSheet = true
        }

        // 07 macOS 15 2-card AI layout & Scoped App Permissions
        try renderMain(
            filename: "07-macos15-ai-2cards-light.png",
            outputDir: outputDir,
            appearance: .light,
            osVersion: OSVersionInfo(major: 15, minor: 4)
        ) { c in
            c.selectedTab = .aiPolish
            c.settings.polisher = .off
            c.modelState = .ready
            c.capabilities = readyCaps
        }

        try renderMain(
            filename: "08-permissions-scoped-light.png",
            outputDir: outputDir,
            appearance: .light,
            osVersion: OSVersionInfo(major: 27, minor: 4)
        ) { c in
            c.selectedTab = .permissions
            c.modelState = .ready
            c.capabilities = scopedCaps
        }

        // 09 Rule Editor
        try renderMain(
            filename: "09-rule-editor-light.png",
            outputDir: outputDir,
            appearance: .light,
            osVersion: OSVersionInfo(major: 27, minor: 4)
        ) { c in
            c.selectedTab = .aiPolish
            c.settings.polisher = .openRouter
            c.settings.style = .daily
            c.isEditingRule = true
            c.modelState = .ready
            c.capabilities = readyCaps
        }

        // 10 HUD Listening (Dark) & 11 HUD Position Changed (Dark)
        let listeningState = DictationUIState(
            roundID: UUID(),
            isTrial: false,
            phase: .listening,
            recognizer: .cohereNanoQ8,
            submitOnEnter: true,
            statusTitle: "聆聽中 · Cohere Nano",
            previewText: "明天下午 3 點，我會和 Jeff 一起討論新版的配色。",
            audioLevel: 0.72,
            elapsedSeconds: 8
        )
        try renderHUD(
            filename: "10-hud-listening-dark.png",
            outputDir: outputDir,
            state: listeningState,
            colorScheme: .dark
        )

        let noticeState = DictationUIState(
            roundID: nil,
            isTrial: false,
            phase: .notice,
            recognizer: .cohereNanoQ8,
            submitOnEnter: true,
            statusTitle: "輸入位置已變更，文字已保留。",
            previewText: "",
            noticeMessage: "輸入位置已變更，文字已保留。",
            noticePreservedText: "明天下午 3 點，我會和 Jeff 一起討論新版的配色。"
        )
        try renderHUD(
            filename: "11-hud-position-changed-dark.png",
            outputDir: outputDir,
            state: noticeState,
            colorScheme: .dark
        )
    }

    private static func renderMain(
        filename: String,
        outputDir: URL,
        appearance: AppearancePreference,
        osVersion: OSVersionInfo,
        configure: (AppController) -> Void
    ) throws {
        let controller = AppController(osVersion: osVersion, isHeadlessPreview: true)
        controller.settings.appearance = appearance
        configure(controller)

        let view = MainWindowView(controller: controller, loginItemManager: controller.loginItemManager)
            .environment(\.colorScheme, appearance == .dark ? .dark : .light)

        let url = outputDir.appendingPathComponent(filename)
        try renderView(view, size: CGSize(width: 760, height: 546), appearance: appearance.nsAppearance, to: url)
    }

    private static func renderHUD(
        filename: String,
        outputDir: URL,
        state: DictationUIState,
        colorScheme: ColorScheme
    ) throws {
        let palette = ChengjingPalette.resolved(for: colorScheme)
        let backdrop = ZStack(alignment: .bottom) {
            LinearGradient(
                colors: [Color(srgbHex: 0x315663), Color(srgbHex: 0x122A38), Color(srgbHex: 0x1B4552)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            DictationHUDCardView(
                state: state,
                copiedFeedback: false,
                palette: palette,
                staticWaveformTime: 0.4,
                onCopy: {}
            )
            .padding(.bottom, 36)
        }
        .frame(width: 760, height: 546)
        .environment(\.colorScheme, colorScheme)

        let url = outputDir.appendingPathComponent(filename)
        try renderView(backdrop, size: CGSize(width: 760, height: 546), appearance: colorScheme == .dark ? NSAppearance(named: .darkAqua) : NSAppearance(named: .aqua), to: url)
    }

    private static func renderView<V: View>(
        _ view: V,
        size: CGSize,
        appearance: NSAppearance?,
        to url: URL
    ) throws {
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = appearance

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.colorSpace = .sRGB
        window.appearance = appearance
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()

        // Force 2x @2x sRGB bitmap representation (1520 × 1092 px for 760 × 546 pt)
        let scale: CGFloat = 2.0
        let pxW = Int(size.width * scale)
        let pxH = Int(size.height * scale)

        let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let cgCtx = CGContext(
            data: nil,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: srgbSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "SnapshotRenderer", code: 1)
        }

        cgCtx.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cgCtx, flipped: false)
        hosting.displayIgnoringOpacity(hosting.bounds, in: NSGraphicsContext.current!)
        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = cgCtx.makeImage() else {
            throw NSError(domain: "SnapshotRenderer", code: 2)
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = size
        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "SnapshotRenderer", code: 3)
        }
        try pngData.write(to: url, options: .atomic)
        window.orderOut(nil)
    }
}
