import Foundation
import AppKit
import ServiceManagement

public enum LoginItemState: Equatable, Sendable {
    case enabled
    case disabled
    case requiresApproval
    case notFound

    public var isChecked: Bool {
        self == .enabled
    }

    public var footerLabel: String {
        switch self {
        case .requiresApproval:
            return "核准登入項目"
        case .enabled, .disabled, .notFound:
            return "登入時自動啟動"
        }
    }
}

/// Manages SMAppService.mainApp with strict system-truth synchronization (Spec §09, OS03).
@MainActor
public final class LoginItemManager: ObservableObject {
    @Published public private(set) var state: LoginItemState = .disabled
    @Published public private(set) var lastErrorMessage: String?

    public init() {
        refresh()
    }

    public func refresh() {
        let nextState: LoginItemState
        var clearError = false
        switch SMAppService.mainApp.status {
        case .enabled:
            nextState = .enabled
            clearError = true
        case .requiresApproval:
            nextState = .requiresApproval
        case .notRegistered:
            nextState = .disabled
        case .notFound:
            nextState = .notFound
        @unknown default:
            nextState = .disabled
        }
        if state != nextState {
            state = nextState
        }
        if clearError && lastErrorMessage != nil {
            lastErrorMessage = nil
        }
    }

    public func toggleOrApprove() {
        refresh()
        lastErrorMessage = nil

        switch state {
        case .requiresApproval:
            SMAppService.openSystemSettingsLoginItems()
            return

        case .enabled:
            do {
                try SMAppService.mainApp.unregister()
            } catch {
                lastErrorMessage = "無法取消登入項目，請至「系統設定 → 一般 → 登入項目」調整。"
            }
            refresh()

        case .disabled, .notFound:
            do {
                try SMAppService.mainApp.register()
            } catch {
                lastErrorMessage = "無法啟用登入啟動，請先將「澄境語音輸入法」移至「應用程式」資料夾後再試。"
            }
            refresh()
            if state == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            }
        }
    }

    /// Detects whether this launch was triggered by macOS Login Item rather than manual user launch (Spec §09).
    public static func isLaunchedAsLoginItem() -> Bool {
        if ProcessInfo.processInfo.arguments.contains("--login-item") {
            return true
        }
        guard let event = NSAppleEventManager.shared().currentAppleEvent else {
            return false
        }
        guard event.eventID == kAEOpenApplication else { return false }
        let prop = event.paramDescriptor(forKeyword: keyAEPropData)
        return prop?.enumCodeValue == keyAELaunchedAsLogInItem
    }
}
