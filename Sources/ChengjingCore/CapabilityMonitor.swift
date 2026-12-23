import Foundation
import AppKit
import AVFoundation
import ApplicationServices
import Darwin

public enum MicrophonePermissionStatus: String, Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case restricted
}

public enum CrossAppAuthorizationScope: Equatable, Sendable {
    case none
    case globalAllApps
    case scopedCurrentAppAllowed(bundleID: String, pid: pid_t)
    case scopedWaitingForAllowedApp(currentBundleID: String?)
}

public enum EventTapHealth: Equatable, Sendable {
    case inactive
    case activeGlobal
    case activeForPID(pid_t)
    case needsInputMonitoring
    case failedToCreate
}

public struct CapabilitySnapshot: Equatable, Sendable {
    public let osVersion: OSVersionInfo
    public let microphone: MicrophonePermissionStatus
    public let crossAppScope: CrossAppAuthorizationScope
    public let hasAnyCrossAppGrant: Bool
    public let currentTargetAllowed: Bool
    public let eventTapHealth: EventTapHealth
    public let inputMonitoringGranted: Bool
    public let frontmostBundleID: String?
    public let frontmostPID: pid_t?
    public let frontmostIsSelf: Bool
    public let checkedAt: Date

    public init(
        osVersion: OSVersionInfo,
        microphone: MicrophonePermissionStatus,
        crossAppScope: CrossAppAuthorizationScope,
        hasAnyCrossAppGrant: Bool,
        currentTargetAllowed: Bool,
        eventTapHealth: EventTapHealth,
        inputMonitoringGranted: Bool,
        frontmostBundleID: String?,
        frontmostPID: pid_t?,
        frontmostIsSelf: Bool,
        checkedAt: Date
    ) {
        self.osVersion = osVersion
        self.microphone = microphone
        self.crossAppScope = crossAppScope
        self.hasAnyCrossAppGrant = hasAnyCrossAppGrant
        self.currentTargetAllowed = currentTargetAllowed
        self.eventTapHealth = eventTapHealth
        self.inputMonitoringGranted = inputMonitoringGranted
        self.frontmostBundleID = frontmostBundleID
        self.frontmostPID = frontmostPID
        self.frontmostIsSelf = frontmostIsSelf
        self.checkedAt = checkedAt
    }

    public var isMicrophoneAuthorized: Bool {
        microphone == .authorized
    }

    public var isFullyReadyForCrossApp: Bool {
        isMicrophoneAuthorized && hasAnyCrossAppGrant && {
            switch eventTapHealth {
            case .activeGlobal, .activeForPID:
                return true
            case .inactive:
                // When scoped and currently staying in our own app, waiting for user to switch to allowed app is NOT missing permission.
                if case .scopedWaitingForAllowedApp = crossAppScope {
                    return true
                }
                return false
            case .needsInputMonitoring, .failedToCreate:
                return false
            }
        }()
    }

    public var needsPermissionAttentionDot: Bool {
        !isMicrophoneAuthorized || !hasAnyCrossAppGrant || eventTapHealth == .needsInputMonitoring || eventTapHealth == .failedToCreate
    }

    public var isScopedMode: Bool {
        switch crossAppScope {
        case .scopedCurrentAppAllowed, .scopedWaitingForAllowedApp:
            return true
        case .none, .globalAllApps:
            return false
        }
    }

    /// Compares all semantic capability fields excluding `checkedAt` so polling timers
    /// avoid triggering redundant SwiftUI view invalidations when nothing changed.
    public func hasSameState(as other: CapabilitySnapshot) -> Bool {
        osVersion == other.osVersion &&
        microphone == other.microphone &&
        crossAppScope == other.crossAppScope &&
        hasAnyCrossAppGrant == other.hasAnyCrossAppGrant &&
        currentTargetAllowed == other.currentTargetAllowed &&
        eventTapHealth == other.eventTapHealth &&
        inputMonitoringGranted == other.inputMonitoringGranted &&
        frontmostBundleID == other.frontmostBundleID &&
        frontmostPID == other.frontmostPID &&
        frontmostIsSelf == other.frontmostIsSelf
    }
}

public protocol CapabilityChecking: Sendable {
    func checkCapabilities(eventTapHealth: EventTapHealth) -> CapabilitySnapshot
    func requestMicrophoneAccess() async -> Bool
    func openMicrophoneSettings()
    func openAccessibilitySettings(promptSystemIfLegacy: Bool)
    func openInputMonitoringSettings(requestAccess: Bool)
    func revealRunningAppInFinder()
}

/// Dynamic loader for macOS 27.3+ scoped Accessibility trust options.
/// Uses dlsym so deployment target remains macOS 15.0 without crashing on older systems.
private enum ScopedAXSymbols {
    static let targetBundleIDKey: CFString? = loadCFString("kAXTrustedCheckOptionTargetBundleIdentifier")
    static let targetAllAppsValue: CFString? = loadCFString("kAXTrustedCheckTargetAllApplications")

    private static func loadCFString(_ symbol: String) -> CFString? {
        guard let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY) else {
            return nil
        }
        guard let sym = dlsym(handle, symbol) else { return nil }
        return sym.assumingMemoryBound(to: Unmanaged<CFString>.self).pointee.takeUnretainedValue()
    }
}

public final class SystemCapabilityMonitor: CapabilityChecking, @unchecked Sendable {
    private let osVersion: OSVersionInfo
    private let selfBundleID: String
    private let clock: ClockProviding

    public init(
        osVersion: OSVersionInfo = .current,
        selfBundleID: String = AppMetadata.bundleIdentifier,
        clock: ClockProviding = SystemClock()
    ) {
        self.osVersion = osVersion
        self.selfBundleID = selfBundleID
        self.clock = clock
    }

    public func checkCapabilities(eventTapHealth: EventTapHealth) -> CapabilitySnapshot {
        let mic = readMicrophoneStatus()
        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontBundleID = frontApp?.bundleIdentifier
        let frontPID = frontApp?.processIdentifier
        let isSelf = (frontBundleID == selfBundleID) || (frontPID == ProcessInfo.processInfo.processIdentifier)

        let inputMonitoring = CGPreflightListenEventAccess()
        let (scope, hasAnyGrant, targetAllowed) = evaluateCrossAppScope(
            frontBundleID: frontBundleID,
            frontPID: frontPID,
            frontIsSelf: isSelf
        )

        return CapabilitySnapshot(
            osVersion: osVersion,
            microphone: mic,
            crossAppScope: scope,
            hasAnyCrossAppGrant: hasAnyGrant,
            currentTargetAllowed: targetAllowed,
            eventTapHealth: eventTapHealth,
            inputMonitoringGranted: inputMonitoring,
            frontmostBundleID: frontBundleID,
            frontmostPID: frontPID,
            frontmostIsSelf: isSelf,
            checkedAt: clock.now()
        )
    }

    public func isBundleAllowed(_ bundleID: String) -> Bool {
        if osVersion.supportsScopedCrossAppAuthorization,
           let targetKey = ScopedAXSymbols.targetBundleIDKey {
            let options: CFDictionary = [targetKey: bundleID as CFString] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    public func requestMicrophoneAccess() async -> Bool {
        await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    public func openMicrophoneSettings() {
        openSystemSettings(
            primary: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
            fallback: "x-apple.systempreferences:com.apple.preference.security"
        )
    }

    public func openAccessibilitySettings(promptSystemIfLegacy: Bool) {
        // On legacy macOS (< 27.3), explicitly clicking "Open System Settings" may pass kAXTrustedCheckOptionPrompt.
        // On macOS 27.3+, never pass prompt requesting blanket all-apps access during check/open.
        if promptSystemIfLegacy && !osVersion.supportsScopedCrossAppAuthorization {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let opts = [key: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        openSystemSettings(
            primary: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
            fallback: "x-apple.systempreferences:com.apple.preference.security"
        )
    }

    public func openInputMonitoringSettings(requestAccess: Bool) {
        if requestAccess {
            _ = CGRequestListenEventAccess()
        }
        openSystemSettings(
            primary: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent",
            fallback: "x-apple.systempreferences:com.apple.preference.security"
        )
    }

    public func revealRunningAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    private func readMicrophoneStatus() -> MicrophonePermissionStatus {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .authorized
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .denied
        }
    }

    private func evaluateCrossAppScope(
        frontBundleID: String?,
        frontPID: pid_t?,
        frontIsSelf: Bool
    ) -> (CrossAppAuthorizationScope, Bool, Bool) {
        if osVersion.supportsScopedCrossAppAuthorization,
           let targetKey = ScopedAXSymbols.targetBundleIDKey,
           let allAppsValue = ScopedAXSymbols.targetAllAppsValue {
            // Query global all-apps trust explicitly WITHOUT prompt option.
            let allOptions: CFDictionary = [targetKey: allAppsValue] as CFDictionary
            if AXIsProcessTrustedWithOptions(allOptions) {
                return (.globalAllApps, true, !frontIsSelf)
            }

            // General AXIsProcessTrusted() without target indicates whether at least partial grant exists.
            let hasPartial = AXIsProcessTrusted()
            if !hasPartial {
                return (.none, false, false)
            }

            if frontIsSelf {
                return (.scopedWaitingForAllowedApp(currentBundleID: frontBundleID), true, false)
            }

            if let bundleID = frontBundleID, let pid = frontPID {
                let targetOptions: CFDictionary = [targetKey: bundleID as CFString] as CFDictionary
                if AXIsProcessTrustedWithOptions(targetOptions) {
                    return (.scopedCurrentAppAllowed(bundleID: bundleID, pid: pid), true, true)
                }
            }
            return (.scopedWaitingForAllowedApp(currentBundleID: frontBundleID), true, false)
        } else {
            // Legacy macOS (< 27.3): AXIsProcessTrusted() is binary all-or-nothing.
            if AXIsProcessTrusted() {
                return (.globalAllApps, true, !frontIsSelf)
            }
            return (.none, false, false)
        }
    }

    private func openSystemSettings(primary: String, fallback: String) {
        if let url = URL(string: primary), NSWorkspace.shared.open(url) {
            return
        }
        if let url = URL(string: fallback) {
            NSWorkspace.shared.open(url)
        }
    }
}
