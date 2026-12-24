import Foundation
import AppKit
import ApplicationServices
import Carbon

public struct UTF16Range: Equatable, Sendable {
    public let location: Int
    public let length: Int

    public init(location: Int, length: Int) {
        self.location = location
        self.length = length
    }
}

public enum TargetCaptureFailure: Error, Equatable, Sendable {
    case selfApplication
    case screenLocked
    case secureInputOrPasswordField
    case unauthorizedTarget
    case nonEditableOrMissingElement
    case interruptedByUser
}

public enum TargetCheckState: Equatable, Sendable {
    case same(selection: UTF16Range?)
    case temporarilyUnreadable
    case changed
    case protectedOrUnauthorized
}

/// Immutable snapshot of the exact input element locked when double-tap completes (Spec §18.1).
public struct TargetSnapshot: @unchecked Sendable {
    public let pid: pid_t
    public let bundleID: String
    public let windowIdentity: AnyHashable
    public let hasConcreteWindow: Bool
    public let elementIdentity: AnyHashable
    public let role: String
    public let initialSelection: UTF16Range?
    public let providedSelectionAtStart: Bool
    public let initialValue: String?
    public let initialSelectedText: String?
    public let initialCharacterCount: Int?
    public let initialValueMatchesPlaceholder: Bool
    /// Live AXUIElement handle when captured from real macOS Accessibility.
    public let axWindow: AXUIElement?
    public let axElement: AXUIElement?

    public init(
        pid: pid_t,
        bundleID: String,
        windowIdentity: AnyHashable,
        hasConcreteWindow: Bool = true,
        elementIdentity: AnyHashable,
        role: String,
        initialSelection: UTF16Range?,
        providedSelectionAtStart: Bool,
        initialValue: String?,
        initialSelectedText: String? = nil,
        initialCharacterCount: Int? = nil,
        initialValueMatchesPlaceholder: Bool = false,
        axWindow: AXUIElement? = nil,
        axElement: AXUIElement? = nil
    ) {
        self.pid = pid
        self.bundleID = bundleID
        self.windowIdentity = windowIdentity
        self.hasConcreteWindow = hasConcreteWindow
        self.elementIdentity = elementIdentity
        self.role = role
        self.initialSelection = initialSelection
        self.providedSelectionAtStart = providedSelectionAtStart
        self.initialValue = initialValue
        self.initialSelectedText = initialSelectedText
        self.initialCharacterCount = initialCharacterCount
        self.initialValueMatchesPlaceholder = initialValueMatchesPlaceholder
        self.axWindow = axWindow
        self.axElement = axElement
    }
}

public struct TargetReadbackSample: Equatable, Sendable {
    public let checkState: TargetCheckState
    public let selection: UTF16Range?
    public let stringAtExpectedRange: String?
    public let fullValue: String?
    public let characterCount: Int?

    public init(
        checkState: TargetCheckState,
        selection: UTF16Range?,
        stringAtExpectedRange: String?,
        fullValue: String?,
        characterCount: Int? = nil
    ) {
        self.checkState = checkState
        self.selection = selection
        self.stringAtExpectedRange = stringAtExpectedRange
        self.fullValue = fullValue
        self.characterCount = characterCount
    }
}

public protocol TargetProbing: Sendable {
    func captureInitialTarget() async -> Result<TargetSnapshot, TargetCaptureFailure>
    func captureInitialTarget(
        onWaitingForFocus: @escaping @Sendable () -> Void,
        isInterrupted: @escaping @Sendable () -> Bool
    ) async -> Result<TargetSnapshot, TargetCaptureFailure>
    func verifyFocus(
        against snapshot: TargetSnapshot,
        expectedSelection: UTF16Range?,
        allowUnchangedOriginalSelection: Bool
    ) async -> TargetCheckState
    func verifyFocus(
        against snapshot: TargetSnapshot,
        expectedSelection: UTF16Range?,
        allowUnchangedOriginalSelection: Bool,
        phase: FocusProbePhase
    ) async -> TargetCheckState
    func verifyFocusBeforeSubmit(
        against snapshot: TargetSnapshot,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> TargetCheckState
    func readbackSample(
        for snapshot: TargetSnapshot,
        expectedRange: UTF16Range?
    ) async -> TargetReadbackSample
    func readbackSample(
        for snapshot: TargetSnapshot,
        expectedRange: UTF16Range?,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> TargetReadbackSample
    /// Attempts a single atomic insertion via macOS Accessibility (`kAXSelectedTextAttribute`)
    /// without touching the system pasteboard. Returns `true` ONLY when insertion is confirmed.
    func insertTextAtomicallyViaAccessibility(_ text: String, into snapshot: TargetSnapshot) -> Bool
    func arePhysicalModifiersPressed() -> Bool
    func isTargetStillAuthorized(bundleID: String) -> Bool
}

public extension TargetProbing {
    func captureInitialTarget(
        onWaitingForFocus: @escaping @Sendable () -> Void,
        isInterrupted: @escaping @Sendable () -> Bool
    ) async -> Result<TargetSnapshot, TargetCaptureFailure> {
        await captureInitialTarget()
    }

    func verifyFocus(
        against snapshot: TargetSnapshot,
        expectedSelection: UTF16Range?,
        allowUnchangedOriginalSelection: Bool,
        phase: FocusProbePhase
    ) async -> TargetCheckState {
        await verifyFocus(
            against: snapshot,
            expectedSelection: expectedSelection,
            allowUnchangedOriginalSelection: allowUnchangedOriginalSelection
        )
    }

    func verifyFocusBeforeSubmit(
        against snapshot: TargetSnapshot,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> TargetCheckState {
        let first = await readbackSample(for: snapshot, expectedRange: nil)
        if first.checkState != .temporarilyUnreadable || isCancelled() {
            return first.checkState
        }
        try? await Task.sleep(nanoseconds: 80_000_000)
        guard !isCancelled() else { return .temporarilyUnreadable }
        return await readbackSample(for: snapshot, expectedRange: nil).checkState
    }

    func insertTextAtomicallyViaAccessibility(_ text: String, into snapshot: TargetSnapshot) -> Bool {
        false
    }

    func readbackSample(
        for snapshot: TargetSnapshot,
        expectedRange: UTF16Range?,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> TargetReadbackSample {
        await readbackSample(for: snapshot, expectedRange: expectedRange)
    }
}

/// Wrapper giving AXUIElement Hashable/Equatable semantics via CFEqual / CFHash.
public struct AXElementBox: Hashable, @unchecked Sendable {
    public let element: AXUIElement

    public init(_ element: AXUIElement) {
        self.element = element
    }

    public static func == (lhs: AXElementBox, rhs: AXElementBox) -> Bool {
        CFEqual(lhs.element, rhs.element)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(element))
    }
}

// MARK: - Accessibility Backend Abstraction

public struct FrontmostAppInfo: Equatable, Sendable {
    public let pid: pid_t
    public let bundleID: String

    public init(pid: pid_t, bundleID: String) {
        self.pid = pid
        self.bundleID = bundleID
    }
}

public struct AXInteractionCounters: Equatable, Sendable {
    public let leftMouseDown: UInt32
    public let rightMouseDown: UInt32
    public let otherMouseDown: UInt32
    public let keyDown: UInt32

    public init(
        leftMouseDown: UInt32 = 0,
        rightMouseDown: UInt32 = 0,
        otherMouseDown: UInt32 = 0,
        keyDown: UInt32 = 0
    ) {
        self.leftMouseDown = leftMouseDown
        self.rightMouseDown = rightMouseDown
        self.otherMouseDown = otherMouseDown
        self.keyDown = keyDown
    }
}

public struct AXReadResult<Value: Sendable>: Sendable {
    public let value: Value?
    public let errorCode: Int32

    public init(value: Value?, errorCode: Int32) {
        self.value = value
        self.errorCode = errorCode
    }
}

public struct AXElementHandle: Hashable, @unchecked Sendable {
    public let identity: AnyHashable
    public let rawElement: AXUIElement?

    public init(identity: AnyHashable, rawElement: AXUIElement? = nil) {
        self.identity = identity
        self.rawElement = rawElement
    }

    public init(rawElement: AXUIElement) {
        self.identity = AnyHashable(AXElementBox(rawElement))
        self.rawElement = rawElement
    }

    public static func == (lhs: AXElementHandle, rhs: AXElementHandle) -> Bool {
        lhs.identity == rhs.identity
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(identity)
    }
}

public protocol AccessibilityBackend: Sendable {
    func isScreenLocked() -> Bool
    func isSecureEventInputEnabled() -> Bool
    func frontmostApplication() -> FrontmostAppInfo?
    func interactionCounters() -> AXInteractionCounters
    func makeAppHandle(pid: pid_t, timeoutSeconds: Float) -> AXElementHandle
    func focusedWindow(of app: AXElementHandle) -> AXReadResult<AXElementHandle>
    func focusedElement(of app: AXElementHandle) -> AXReadResult<AXElementHandle>
    func systemWideFocusedElement(timeoutSeconds: Float) -> AXReadResult<AXElementHandle>
    func pid(of element: AXElementHandle) -> pid_t
    func readBoolAttribute(_ name: String, of element: AXElementHandle) -> AXReadResult<Bool>
    func setBoolAttribute(_ name: String, value: Bool, of element: AXElementHandle) -> Int32
    func readStringAttribute(_ name: String, of element: AXElementHandle) -> AXReadResult<String>
    func isAttributeSettable(_ name: String, of element: AXElementHandle) -> Bool
    func readSelectedTextRange(of element: AXElementHandle) -> AXReadResult<UTF16Range>
    func readBoundedValue(of element: AXElementHandle, maxUTF16Units: Int) -> String?
    func readCharacterCount(of element: AXElementHandle) -> Int?
    func readStringForRange(_ range: UTF16Range, of element: AXElementHandle) -> String?
    func setSelectedText(_ text: String, of element: AXElementHandle) -> Bool
    func arePhysicalModifiersPressed() -> Bool
}

public extension AccessibilityBackend {
    func readCharacterCount(of element: AXElementHandle) -> Int? {
        nil
    }
}

public final class MacOSAccessibilityBackend: AccessibilityBackend, @unchecked Sendable {
    public init() {}

    public func isScreenLocked() -> Bool {
        SystemTargetProber.isScreenLocked()
    }

    public func isSecureEventInputEnabled() -> Bool {
        IsSecureEventInputEnabled()
    }

    public func frontmostApplication() -> FrontmostAppInfo? {
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              let bundleID = frontApp.bundleIdentifier else {
            return nil
        }
        return FrontmostAppInfo(pid: frontApp.processIdentifier, bundleID: bundleID)
    }

    public func interactionCounters() -> AXInteractionCounters {
        AXInteractionCounters(
            leftMouseDown: CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown),
            rightMouseDown: CGEventSource.counterForEventType(.combinedSessionState, eventType: .rightMouseDown),
            otherMouseDown: CGEventSource.counterForEventType(.combinedSessionState, eventType: .otherMouseDown),
            keyDown: CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown)
        )
    }

    public func makeAppHandle(pid: pid_t, timeoutSeconds: Float) -> AXElementHandle {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, timeoutSeconds)
        return AXElementHandle(rawElement: appElement)
    }

    public func focusedWindow(of app: AXElementHandle) -> AXReadResult<AXElementHandle> {
        guard let raw = app.rawElement else {
            return AXReadResult(value: nil, errorCode: AXError.invalidUIElement.rawValue)
        }
        return copyAXElement(raw, attribute: kAXFocusedWindowAttribute as CFString)
    }

    public func focusedElement(of app: AXElementHandle) -> AXReadResult<AXElementHandle> {
        guard let raw = app.rawElement else {
            return AXReadResult(value: nil, errorCode: AXError.invalidUIElement.rawValue)
        }
        return copyAXElement(raw, attribute: kAXFocusedUIElementAttribute as CFString)
    }

    public func systemWideFocusedElement(timeoutSeconds: Float) -> AXReadResult<AXElementHandle> {
        let sysWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sysWide, timeoutSeconds)
        return copyAXElement(sysWide, attribute: kAXFocusedUIElementAttribute as CFString)
    }

    public func pid(of element: AXElementHandle) -> pid_t {
        guard let raw = element.rawElement else { return 0 }
        var pid: pid_t = 0
        AXUIElementGetPid(raw, &pid)
        return pid
    }

    public func readBoolAttribute(_ name: String, of element: AXElementHandle) -> AXReadResult<Bool> {
        guard let raw = element.rawElement else {
            return AXReadResult(value: nil, errorCode: AXError.invalidUIElement.rawValue)
        }
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(raw, name as CFString, &ref)
        guard status == .success else {
            return AXReadResult(value: nil, errorCode: status.rawValue)
        }
        if let boolVal = ref as? Bool {
            return AXReadResult(value: boolVal, errorCode: status.rawValue)
        }
        if let numVal = ref as? NSNumber {
            return AXReadResult(value: numVal.boolValue, errorCode: status.rawValue)
        }
        return AXReadResult(value: nil, errorCode: AXError.illegalArgument.rawValue)
    }

    public func setBoolAttribute(_ name: String, value: Bool, of element: AXElementHandle) -> Int32 {
        guard let raw = element.rawElement else {
            return AXError.invalidUIElement.rawValue
        }
        let cfBool: CFBoolean = value ? kCFBooleanTrue : kCFBooleanFalse
        return AXUIElementSetAttributeValue(raw, name as CFString, cfBool).rawValue
    }

    public func readStringAttribute(_ name: String, of element: AXElementHandle) -> AXReadResult<String> {
        guard let raw = element.rawElement else {
            return AXReadResult(value: nil, errorCode: AXError.invalidUIElement.rawValue)
        }
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(raw, name as CFString, &ref)
        guard status == .success, let str = ref as? String else {
            return AXReadResult(value: nil, errorCode: status.rawValue)
        }
        return AXReadResult(value: str, errorCode: status.rawValue)
    }

    public func isAttributeSettable(_ name: String, of element: AXElementHandle) -> Bool {
        guard let raw = element.rawElement else { return false }
        var isSettable: DarwinBoolean = false
        let status = AXUIElementIsAttributeSettable(raw, name as CFString, &isSettable)
        return status == .success && isSettable.boolValue
    }

    public func readSelectedTextRange(of element: AXElementHandle) -> AXReadResult<UTF16Range> {
        guard let raw = element.rawElement else {
            return AXReadResult(value: nil, errorCode: AXError.invalidUIElement.rawValue)
        }
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(raw, kAXSelectedTextRangeAttribute as CFString, &ref)
        guard status == .success, let val = ref, CFGetTypeID(val) == AXValueGetTypeID() else {
            return AXReadResult(value: nil, errorCode: status.rawValue)
        }
        let axValue = val as! AXValue
        var cfRange = CFRange(location: 0, length: 0)
        guard AXValueGetValue(axValue, .cfRange, &cfRange), cfRange.location >= 0, cfRange.length >= 0 else {
            return AXReadResult(value: nil, errorCode: AXError.illegalArgument.rawValue)
        }
        return AXReadResult(value: UTF16Range(location: cfRange.location, length: cfRange.length), errorCode: status.rawValue)
    }

    public func readBoundedValue(of element: AXElementHandle, maxUTF16Units: Int) -> String? {
        guard let raw = element.rawElement else { return nil }
        var countRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(raw, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
           let countNum = countRef as? NSNumber,
           countNum.intValue > maxUTF16Units {
            return nil
        }
        guard let str = readStringAttribute(kAXValueAttribute as String, of: element).value,
              str.utf16.count <= maxUTF16Units else {
            return nil
        }
        return str
    }

    public func readCharacterCount(of element: AXElementHandle) -> Int? {
        guard let raw = element.rawElement else { return nil }
        var countRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(raw, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
              let countNum = countRef as? NSNumber,
              countNum.intValue >= 0 else {
            return nil
        }
        return countNum.intValue
    }

    public func readStringForRange(_ range: UTF16Range, of element: AXElementHandle) -> String? {
        guard let raw = element.rawElement else { return nil }
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let param = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var ref: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(
            raw,
            kAXStringForRangeParameterizedAttribute as CFString,
            param,
            &ref
        )
        guard status == .success, let str = ref as? String else { return nil }
        return str
    }

    public func setSelectedText(_ text: String, of element: AXElementHandle) -> Bool {
        guard let raw = element.rawElement else { return false }
        return AXUIElementSetAttributeValue(raw, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success
    }

    public func arePhysicalModifiersPressed() -> Bool {
        let flags = CGEventSource.flagsState(.combinedSessionState)
        let relevant: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn]
        return !flags.intersection(relevant).isEmpty
    }

    private func copyAXElement(_ element: AXUIElement, attribute: CFString) -> AXReadResult<AXElementHandle> {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &ref)
        guard status == .success, let value = ref, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return AXReadResult(value: nil, errorCode: status.rawValue)
        }
        let el = (value as! AXUIElement)
        return AXReadResult(value: AXElementHandle(rawElement: el), errorCode: status.rawValue)
    }
}

// MARK: - SystemTargetProber

/// Real macOS Accessibility target prober implementing Spec §18.1 with generic
/// AXManualAccessibility / AXEnhancedUserInterface recovery, progressive non-blocking retry,
/// user-interaction interruption, and privacy-safe focus diagnostics.
public final class SystemTargetProber: TargetProbing, @unchecked Sendable {
    public static let maxReadbackUTF16Units = 16_384

    /// Progressive retry schedule totaling 6,000 ms (6.0 s) for initial focus confirmation.
    public static let initialRetryDelaysMs: [UInt64] = [
        60, 100, 140, 200, 250, 300, 350, 400, 450,
        500, 500, 500, 500, 500, 500, 500, 250
    ]
    public static let maxInitialWaitSeconds: TimeInterval = 6.0
    public static let unsupportedAXMissingElementWaitSeconds: TimeInterval = 1.5
    public static let unsupportedAXContainerWaitSeconds: TimeInterval = 0.6

    /// Progressive retry schedule totaling 1,500 ms for mid-round checkpoints (post-ASR, post-polish, pre-paste, pre-Return).
    public static let checkpointRetryDelaysMs: [UInt64] = [40, 80, 120, 180, 250, 350, 480]
    public static let maxCheckpointWaitSeconds: TimeInterval = 2.0

    public static let manualAccessibilityAttribute = "AXManualAccessibility"
    public static let enhancedUserInterfaceAttribute = "AXEnhancedUserInterface"

    private static let editableRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXWebArea", "AXGroup", "AXDocument"
    ]

    /// Container roles that Chromium / Electron / webviews may transiently report before AX tree hydration finishes.
    private static let transientContainerRoles: Set<String> = [
        "", "AXApplication", "AXWindow", "AXWebArea", "AXGroup", "AXDocument", "AXScrollArea"
    ]

    private let authorizationCheck: @Sendable (String) -> Bool
    private let selfBundleID: String
    private let selfPID: pid_t
    private let clock: ClockProviding
    private let backend: AccessibilityBackend
    private let diagnostics: FocusDiagnosticsLogging
    private let probeQueue = DispatchQueue(label: "local.chengjing.ax.probe", qos: .userInitiated)

    public init(
        capabilityMonitor: SystemCapabilityMonitor,
        selfBundleID: String = AppMetadata.bundleIdentifier,
        selfPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        clock: ClockProviding = SystemClock(),
        backend: AccessibilityBackend = MacOSAccessibilityBackend(),
        diagnostics: FocusDiagnosticsLogging = FocusDiagnosticsLogger.shared
    ) {
        self.authorizationCheck = { bundleID in
            capabilityMonitor.isBundleAllowed(bundleID)
        }
        self.selfBundleID = selfBundleID
        self.selfPID = selfPID
        self.clock = clock
        self.backend = backend
        self.diagnostics = diagnostics
    }

    /// Testable initializer accepting a direct authorization closure alongside custom `AccessibilityBackend` & `ClockProviding`.
    public init(
        isBundleAllowed: @escaping @Sendable (String) -> Bool,
        selfBundleID: String = AppMetadata.bundleIdentifier,
        selfPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        clock: ClockProviding = SystemClock(),
        backend: AccessibilityBackend,
        diagnostics: FocusDiagnosticsLogging = FocusDiagnosticsLogger.shared
    ) {
        self.authorizationCheck = isBundleAllowed
        self.selfBundleID = selfBundleID
        self.selfPID = selfPID
        self.clock = clock
        self.backend = backend
        self.diagnostics = diagnostics
    }

    public func isTargetStillAuthorized(bundleID: String) -> Bool {
        authorizationCheck(bundleID)
    }

    public func insertTextAtomicallyViaAccessibility(_ text: String, into snapshot: TargetSnapshot) -> Bool {
        guard !text.isEmpty,
              let element = snapshot.axElement,
              let origVal = snapshot.initialValue else {
            return false
        }
        // Restrict to native text controls where AXSelectedText is reliably backed by the text storage.
        guard snapshot.role == "AXTextField" ||
              snapshot.role == "AXTextArea" ||
              snapshot.role == "AXComboBox" ||
              snapshot.role == "AXSearchField" else {
            return false
        }
        let handle = AXElementHandle(rawElement: element)
        guard backend.isAttributeSettable(kAXSelectedTextAttribute as String, of: handle) else {
            return false
        }
        guard backend.setSelectedText(text, of: handle) else { return false }

        // Confirm the value actually updated so apps that return .success without mutating text fall through to atomic ⌘V.
        guard let afterVal = backend.readBoundedValue(of: handle, maxUTF16Units: Self.maxReadbackUTF16Units) else {
            return false
        }
        if afterVal != origVal {
            return true
        }
        // Replacing an already-selected span with identical text leaves full value unchanged.
        return snapshot.initialSelectedText == text
    }

    public func arePhysicalModifiersPressed() -> Bool {
        backend.arePhysicalModifiersPressed()
    }

    public func captureInitialTarget() async -> Result<TargetSnapshot, TargetCaptureFailure> {
        await captureInitialTarget(onWaitingForFocus: {}, isInterrupted: { false })
    }

    public func captureInitialTarget(
        onWaitingForFocus: @escaping @Sendable () -> Void,
        isInterrupted: @escaping @Sendable () -> Bool
    ) async -> Result<TargetSnapshot, TargetCaptureFailure> {
        let startMono = clock.monotonicSeconds()

        // Run initial preflight + attempt 0 off the MainActor so slow AX IPC never freezes UI/Esc.
        let initialCheck: PreflightOutcome = await runOnProbeQueue { [self] in
            if backend.isScreenLocked() {
                return .failure(.screenLocked, bundleID: "", pid: 0, outcomeTag: "screen_locked")
            }
            if backend.isSecureEventInputEnabled() {
                return .failure(.secureInputOrPasswordField, bundleID: "", pid: 0, outcomeTag: "protected_secure_input")
            }
            guard let frontApp = backend.frontmostApplication() else {
                return .failure(.nonEditableOrMissingElement, bundleID: "", pid: 0, outcomeTag: "no_frontmost_app")
            }
            if frontApp.pid == selfPID || frontApp.bundleID == selfBundleID {
                return .failure(.selfApplication, bundleID: frontApp.bundleID, pid: frontApp.pid, outcomeTag: "self_application")
            }
            guard isTargetStillAuthorized(bundleID: frontApp.bundleID) else {
                return .failure(.unauthorizedTarget, bundleID: frontApp.bundleID, pid: frontApp.pid, outcomeTag: "unauthorized")
            }
            let counters = backend.interactionCounters()
            let appHandle = backend.makeAppHandle(pid: frontApp.pid, timeoutSeconds: 0.25)
            let probe = probeInitialOnce(appHandle: appHandle, pid: frontApp.pid, bundleID: frontApp.bundleID, capturedWindow: nil)
            return .ready(frontApp: frontApp, counters: counters, appHandle: appHandle, firstProbe: probe)
        }

        let frontApp: FrontmostAppInfo
        let baselineCounters: AXInteractionCounters
        let appHandle: AXElementHandle
        var capturedWindow: AXElementHandle?
        var lastProbe: InitialProbeStep

        switch initialCheck {
        case .failure(let reason, let bundleID, let pid, let outcomeTag):
            if reason != .selfApplication {
                recordDiagnostic(
                    phase: .initial,
                    bundleID: bundleID,
                    pid: pid,
                    outcome: outcomeTag,
                    attempts: 1,
                    startMono: startMono,
                    tracker: nil,
                    probe: nil,
                    interruptReason: nil
                )
            }
            return .failure(reason)

        case .ready(let app, let counters, let handle, let firstProbe):
            frontApp = app
            baselineCounters = counters
            appHandle = handle
            capturedWindow = firstProbe.focusedWindow
            lastProbe = firstProbe
        }

        // Fast path: attempt 0 found a valid editable text element -> return IMMEDIATELY with 0 ms extra delay!
        switch lastProbe.disposition {
        case .captured(let snapshot):
            recordDiagnostic(
                phase: .initial,
                bundleID: frontApp.bundleID,
                pid: frontApp.pid,
                outcome: "fast_hit",
                attempts: 1,
                startMono: startMono,
                tracker: nil,
                probe: lastProbe,
                interruptReason: nil
            )
            return .success(snapshot)

        case .protected:
            recordDiagnostic(
                phase: .initial,
                bundleID: frontApp.bundleID,
                pid: frontApp.pid,
                outcome: "protected_element",
                attempts: 1,
                startMono: startMono,
                tracker: nil,
                probe: lastProbe,
                interruptReason: nil
            )
            return .failure(.secureInputOrPasswordField)

        case .definiteNonEditable:
            recordDiagnostic(
                phase: .initial,
                bundleID: frontApp.bundleID,
                pid: frontApp.pid,
                outcome: "non_editable",
                attempts: 1,
                startMono: startMono,
                tracker: nil,
                probe: lastProbe,
                interruptReason: nil
            )
            return .failure(.nonEditableOrMissingElement)

        case .windowChanged:
            recordDiagnostic(
                phase: .initial,
                bundleID: frontApp.bundleID,
                pid: frontApp.pid,
                outcome: "interrupted_window_changed",
                attempts: 1,
                startMono: startMono,
                tracker: nil,
                probe: lastProbe,
                interruptReason: "window_changed"
            )
            return .failure(.interruptedByUser)

        case .retryableMissingElement, .retryableContainer:
            break
        }

        // Focus element wasn't immediately available: notify UI to show "正在確認輸入框" and begin generic AX enablement + progressive retry.
        onWaitingForFocus()

        var attempts = 1
        var tracker = AXEnablementTracker()

        // Try enabling AXManualAccessibility / AXEnhancedUserInterface generically based on target app support.
        let initialTrackerSnapshot = tracker
        let initialWindowSnapshot = capturedWindow
        let postEnableStep: EnableAndProbeResult = await runOnProbeQueue { [self] in
            if isInterrupted() || backend.interactionCounters() != baselineCounters {
                return .interrupted("mouse_or_key")
            }
            if backend.isScreenLocked() {
                return .hardFailure(.screenLocked, "screen_locked")
            }
            if backend.isSecureEventInputEnabled() {
                return .hardFailure(.secureInputOrPasswordField, "protected_secure_input")
            }
            guard backend.frontmostApplication()?.pid == frontApp.pid else {
                return .interrupted("pid_changed")
            }
            guard isTargetStillAuthorized(bundleID: frontApp.bundleID) else {
                return .hardFailure(.unauthorizedTarget, "unauthorized")
            }

            var localTracker = initialTrackerSnapshot
            attemptAccessibilityEnablement(on: appHandle, tracker: &localTracker, forceEnhancedUI: false)

            // If we flipped any flag, immediately check once before sleeping so fast apps recover immediately.
            let immediateProbe: InitialProbeStep?
            if localTracker.didFlipAnyFlag {
                immediateProbe = probeInitialOnce(
                    appHandle: appHandle,
                    pid: frontApp.pid,
                    bundleID: frontApp.bundleID,
                    capturedWindow: initialWindowSnapshot
                )
            } else {
                immediateProbe = nil
            }
            return .enabled(localTracker, immediateProbe)
        }

        switch postEnableStep {
        case .interrupted(let reason):
            recordDiagnostic(
                phase: .initial,
                bundleID: frontApp.bundleID,
                pid: frontApp.pid,
                outcome: "interrupted_\(reason)",
                attempts: attempts,
                startMono: startMono,
                tracker: tracker,
                probe: lastProbe,
                interruptReason: reason
            )
            return .failure(.interruptedByUser)

        case .hardFailure(let failure, let tag):
            recordDiagnostic(
                phase: .initial,
                bundleID: frontApp.bundleID,
                pid: frontApp.pid,
                outcome: tag,
                attempts: attempts,
                startMono: startMono,
                tracker: tracker,
                probe: lastProbe,
                interruptReason: nil
            )
            return .failure(failure)

        case .enabled(let updatedTracker, let immediateProbe):
            tracker = updatedTracker
            if let immediateProbe {
                attempts += 1
                lastProbe = immediateProbe
                if capturedWindow == nil {
                    capturedWindow = immediateProbe.focusedWindow
                }
                switch immediateProbe.disposition {
                case .captured(let snapshot):
                    recordDiagnostic(
                        phase: .initial,
                        bundleID: frontApp.bundleID,
                        pid: frontApp.pid,
                        outcome: "recovered",
                        attempts: attempts,
                        startMono: startMono,
                        tracker: tracker,
                        probe: immediateProbe,
                        interruptReason: nil
                    )
                    return .success(snapshot)
                case .protected:
                    recordDiagnostic(
                        phase: .initial,
                        bundleID: frontApp.bundleID,
                        pid: frontApp.pid,
                        outcome: "protected_element",
                        attempts: attempts,
                        startMono: startMono,
                        tracker: tracker,
                        probe: immediateProbe,
                        interruptReason: nil
                    )
                    return .failure(.secureInputOrPasswordField)
                case .windowChanged:
                    recordDiagnostic(
                        phase: .initial,
                        bundleID: frontApp.bundleID,
                        pid: frontApp.pid,
                        outcome: "interrupted_window_changed",
                        attempts: attempts,
                        startMono: startMono,
                        tracker: tracker,
                        probe: immediateProbe,
                        interruptReason: "window_changed"
                    )
                    return .failure(.interruptedByUser)
                case .definiteNonEditable:
                    recordDiagnostic(
                        phase: .initial,
                        bundleID: frontApp.bundleID,
                        pid: frontApp.pid,
                        outcome: "non_editable",
                        attempts: attempts,
                        startMono: startMono,
                        tracker: tracker,
                        probe: immediateProbe,
                        interruptReason: nil
                    )
                    return .failure(.nonEditableOrMissingElement)
                case .retryableMissingElement, .retryableContainer:
                    break
                }
            }
        }

        // Progressive non-blocking retry loop (up to ~6.0 s when AX enablement is supported/active).
        for (retryIndex, delayMs) in Self.initialRetryDelaysMs.enumerated() {
            let maxWait = effectiveInitialMaxWaitSeconds(tracker: tracker, lastProbe: lastProbe, hasWindow: capturedWindow != nil)
            if clock.monotonicSeconds() - startMono >= maxWait {
                break
            }

            do {
                try await clock.sleep(nanoseconds: delayMs * 1_000_000)
            } catch {
                recordDiagnostic(
                    phase: .initial,
                    bundleID: frontApp.bundleID,
                    pid: frontApp.pid,
                    outcome: "interrupted_cancelled",
                    attempts: attempts,
                    startMono: startMono,
                    tracker: tracker,
                    probe: lastProbe,
                    interruptReason: "cancelled"
                )
                return .failure(.interruptedByUser)
            }

            if Task.isCancelled {
                recordDiagnostic(
                    phase: .initial,
                    bundleID: frontApp.bundleID,
                    pid: frontApp.pid,
                    outcome: "interrupted_cancelled",
                    attempts: attempts,
                    startMono: startMono,
                    tracker: tracker,
                    probe: lastProbe,
                    interruptReason: "cancelled"
                )
                return .failure(.interruptedByUser)
            }

            if isInterrupted() {
                recordDiagnostic(
                    phase: .initial,
                    bundleID: frontApp.bundleID,
                    pid: frontApp.pid,
                    outcome: "interrupted_mouse_or_key",
                    attempts: attempts,
                    startMono: startMono,
                    tracker: tracker,
                    probe: lastProbe,
                    interruptReason: "mouse_or_key"
                )
                return .failure(.interruptedByUser)
            }

            // If AXManualAccessibility succeeded earlier without trying AXEnhancedUserInterface,
            // and focus still hasn't appeared by retryIndex == 2, also try AXEnhancedUserInterface.
            let shouldAlsoTryEnhancedUI = (retryIndex == 2 && !tracker.triedEnhancedUI)
            let snapshotTracker = tracker
            let snapshotWindow = capturedWindow

            let stepResult: RetryStepOutcome = await runOnProbeQueue { [self] in
                if isInterrupted() || backend.interactionCounters() != baselineCounters {
                    return .interrupted("mouse_or_key")
                }
                if backend.isScreenLocked() {
                    return .hardFailure(.screenLocked, "screen_locked")
                }
                if backend.isSecureEventInputEnabled() {
                    return .hardFailure(.secureInputOrPasswordField, "protected_secure_input")
                }
                guard backend.frontmostApplication()?.pid == frontApp.pid else {
                    return .interrupted("pid_changed")
                }
                guard isTargetStillAuthorized(bundleID: frontApp.bundleID) else {
                    return .hardFailure(.unauthorizedTarget, "unauthorized")
                }

                var localTracker = snapshotTracker
                if shouldAlsoTryEnhancedUI {
                    attemptAccessibilityEnablement(on: appHandle, tracker: &localTracker, forceEnhancedUI: true)
                }

                let probe = probeInitialOnce(
                    appHandle: appHandle,
                    pid: frontApp.pid,
                    bundleID: frontApp.bundleID,
                    capturedWindow: snapshotWindow
                )
                return .probed(localTracker, probe)
            }

            switch stepResult {
            case .interrupted(let reason):
                recordDiagnostic(
                    phase: .initial,
                    bundleID: frontApp.bundleID,
                    pid: frontApp.pid,
                    outcome: "interrupted_\(reason)",
                    attempts: attempts,
                    startMono: startMono,
                    tracker: tracker,
                    probe: lastProbe,
                    interruptReason: reason
                )
                return .failure(.interruptedByUser)

            case .hardFailure(let failure, let tag):
                recordDiagnostic(
                    phase: .initial,
                    bundleID: frontApp.bundleID,
                    pid: frontApp.pid,
                    outcome: tag,
                    attempts: attempts,
                    startMono: startMono,
                    tracker: tracker,
                    probe: lastProbe,
                    interruptReason: nil
                )
                return .failure(failure)

            case .probed(let updatedTracker, let probe):
                tracker = updatedTracker
                attempts += 1
                lastProbe = probe
                if capturedWindow == nil {
                    capturedWindow = probe.focusedWindow
                }

                switch probe.disposition {
                case .captured(let snapshot):
                    recordDiagnostic(
                        phase: .initial,
                        bundleID: frontApp.bundleID,
                        pid: frontApp.pid,
                        outcome: "recovered",
                        attempts: attempts,
                        startMono: startMono,
                        tracker: tracker,
                        probe: probe,
                        interruptReason: nil
                    )
                    return .success(snapshot)

                case .protected:
                    recordDiagnostic(
                        phase: .initial,
                        bundleID: frontApp.bundleID,
                        pid: frontApp.pid,
                        outcome: "protected_element",
                        attempts: attempts,
                        startMono: startMono,
                        tracker: tracker,
                        probe: probe,
                        interruptReason: nil
                    )
                    return .failure(.secureInputOrPasswordField)

                case .windowChanged:
                    recordDiagnostic(
                        phase: .initial,
                        bundleID: frontApp.bundleID,
                        pid: frontApp.pid,
                        outcome: "interrupted_window_changed",
                        attempts: attempts,
                        startMono: startMono,
                        tracker: tracker,
                        probe: probe,
                        interruptReason: "window_changed"
                    )
                    return .failure(.interruptedByUser)

                case .definiteNonEditable:
                    recordDiagnostic(
                        phase: .initial,
                        bundleID: frontApp.bundleID,
                        pid: frontApp.pid,
                        outcome: "non_editable",
                        attempts: attempts,
                        startMono: startMono,
                        tracker: tracker,
                        probe: probe,
                        interruptReason: nil
                    )
                    return .failure(.nonEditableOrMissingElement)

                case .retryableMissingElement, .retryableContainer:
                    continue
                }
            }
        }

        // Never succeed from AXFocusedWindow existence alone!
        let timeoutTag = (lastProbe.disposition == .retryableContainer)
            ? "timeout_non_editable_container"
            : "timeout_missing_element"
        recordDiagnostic(
            phase: .initial,
            bundleID: frontApp.bundleID,
            pid: frontApp.pid,
            outcome: timeoutTag,
            attempts: attempts,
            startMono: startMono,
            tracker: tracker,
            probe: lastProbe,
            interruptReason: nil
        )
        return .failure(.nonEditableOrMissingElement)
    }

    public func verifyFocus(
        against snapshot: TargetSnapshot,
        expectedSelection: UTF16Range?,
        allowUnchangedOriginalSelection: Bool
    ) async -> TargetCheckState {
        await verifyFocus(
            against: snapshot,
            expectedSelection: expectedSelection,
            allowUnchangedOriginalSelection: allowUnchangedOriginalSelection,
            phase: .beforePaste
        )
    }

    public func verifyFocus(
        against snapshot: TargetSnapshot,
        expectedSelection: UTF16Range?,
        allowUnchangedOriginalSelection: Bool,
        phase: FocusProbePhase
    ) async -> TargetCheckState {
        await verifyFocusInternal(
            against: snapshot,
            expectedSelection: expectedSelection,
            allowUnchangedOriginalSelection: allowUnchangedOriginalSelection,
            ignoreSelectionDrift: false,
            phase: phase,
            isCancelled: { false }
        )
    }

    public func verifyFocusBeforeSubmit(
        against snapshot: TargetSnapshot,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> TargetCheckState {
        await verifyFocusInternal(
            against: snapshot,
            expectedSelection: nil,
            allowUnchangedOriginalSelection: true,
            ignoreSelectionDrift: true,
            phase: .beforeSubmit,
            isCancelled: isCancelled
        )
    }

    public func readbackSample(
        for snapshot: TargetSnapshot,
        expectedRange: UTF16Range?
    ) async -> TargetReadbackSample {
        await readbackSample(for: snapshot, expectedRange: expectedRange, isCancelled: { false })
    }

    public func readbackSample(
        for snapshot: TargetSnapshot,
        expectedRange: UTF16Range?,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> TargetReadbackSample {
        let state = await verifyFocusInternal(
            against: snapshot,
            expectedSelection: nil,
            allowUnchangedOriginalSelection: true,
            ignoreSelectionDrift: true,
            phase: .beforeSubmit,
            isCancelled: isCancelled
        )
        guard !isCancelled(),
              case .same(let currentSelection) = state,
              let element = snapshot.axElement else {
            return TargetReadbackSample(
                checkState: state,
                selection: nil,
                stringAtExpectedRange: nil,
                fullValue: nil,
                characterCount: nil
            )
        }

        let handle = AXElementHandle(rawElement: element)
        let (rangeString, fullValue, charCount): (String?, String?, Int?) = await runOnProbeQueue { [self] in
            let rStr = expectedRange.flatMap { backend.readStringForRange($0, of: handle) }
            let full = backend.readBoundedValue(of: handle, maxUTF16Units: Self.maxReadbackUTF16Units)
            let count = backend.readCharacterCount(of: handle)
            return (rStr, full, count)
        }

        return TargetReadbackSample(
            checkState: .same(selection: currentSelection),
            selection: currentSelection,
            stringAtExpectedRange: rangeString,
            fullValue: fullValue,
            characterCount: charCount
        )
    }

    // MARK: - Checkpoint Verification

    private func verifyFocusInternal(
        against snapshot: TargetSnapshot,
        expectedSelection: UTF16Range?,
        allowUnchangedOriginalSelection: Bool,
        ignoreSelectionDrift: Bool,
        phase: FocusProbePhase,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> TargetCheckState {
        let startMono = clock.monotonicSeconds()
        var attempts = 0
        var tracker = AXEnablementTracker()
        var lastProbe: CheckpointProbeStep?

        let delays: [UInt64] = [0] + Self.checkpointRetryDelaysMs

        for (idx, delayMs) in delays.enumerated() {
            if delayMs > 0 {
                if clock.monotonicSeconds() - startMono >= Self.maxCheckpointWaitSeconds {
                    break
                }
                do {
                    try await clock.sleep(nanoseconds: delayMs * 1_000_000)
                } catch {
                    recordCheckpointDiagnostic(
                        phase: phase,
                        snapshot: snapshot,
                        outcome: "interrupted_cancelled",
                        attempts: attempts,
                        startMono: startMono,
                        tracker: tracker,
                        probe: lastProbe,
                        interruptReason: "cancelled"
                    )
                    return .temporarilyUnreadable
                }
            }

            if Task.isCancelled || isCancelled() {
                recordCheckpointDiagnostic(
                    phase: phase,
                    snapshot: snapshot,
                    outcome: "interrupted_cancelled",
                    attempts: attempts,
                    startMono: startMono,
                    tracker: tracker,
                    probe: lastProbe,
                    interruptReason: "cancelled"
                )
                return .temporarilyUnreadable
            }

            let shouldTryEnableOnMissing = (idx == 1)
            let snapshotTracker = tracker

            let (updatedTracker, step): (AXEnablementTracker, CheckpointProbeStep) = await runOnProbeQueue { [self] in
                var localTracker = snapshotTracker
                var probe = probeCheckpointOnce(
                    against: snapshot,
                    expectedSelection: expectedSelection,
                    allowUnchangedOriginalSelection: allowUnchangedOriginalSelection,
                    ignoreSelectionDrift: ignoreSelectionDrift
                )

                // If AXFocusedUIElement was transiently missing while PID & window still match,
                // try enabling AXManualAccessibility / AXEnhancedUserInterface once.
                if shouldTryEnableOnMissing,
                   probe.state == .temporarilyUnreadable,
                   probe.missingFocusedElement,
                   !localTracker.triedManualAX {
                    let appHandle = backend.makeAppHandle(pid: snapshot.pid, timeoutSeconds: 0.20)
                    attemptAccessibilityEnablement(on: appHandle, tracker: &localTracker, forceEnhancedUI: true)
                    if localTracker.didFlipAnyFlag {
                        probe = probeCheckpointOnce(
                            against: snapshot,
                            expectedSelection: expectedSelection,
                            allowUnchangedOriginalSelection: allowUnchangedOriginalSelection,
                            ignoreSelectionDrift: ignoreSelectionDrift
                        )
                    }
                }
                return (localTracker, probe)
            }

            tracker = updatedTracker
            attempts += 1
            lastProbe = step

            switch step.state {
            case .same:
                if attempts > 1 {
                    recordCheckpointDiagnostic(
                        phase: phase,
                        snapshot: snapshot,
                        outcome: "recovered",
                        attempts: attempts,
                        startMono: startMono,
                        tracker: tracker,
                        probe: step,
                        interruptReason: nil
                    )
                }
                return step.state

            case .changed, .protectedOrUnauthorized:
                recordCheckpointDiagnostic(
                    phase: phase,
                    snapshot: snapshot,
                    outcome: step.outcomeTag,
                    attempts: attempts,
                    startMono: startMono,
                    tracker: tracker,
                    probe: step,
                    interruptReason: nil
                )
                return step.state

            case .temporarilyUnreadable:
                continue
            }
        }

        recordCheckpointDiagnostic(
            phase: phase,
            snapshot: snapshot,
            outcome: "unreadable_exhausted",
            attempts: attempts,
            startMono: startMono,
            tracker: tracker,
            probe: lastProbe,
            interruptReason: nil
        )
        return .temporarilyUnreadable
    }

    // MARK: - Single Probe Steps (Executed on Probe Queue)

    private struct AXEnablementTracker: Sendable {
        var triedManualAX = false
        var manualAXBefore: Bool?
        var manualAXReadErr: Int32?
        var manualAXSetErr: Int32?
        var manualAXAfter: Bool?

        var triedEnhancedUI = false
        var enhancedUIBefore: Bool?
        var enhancedUIReadErr: Int32?
        var enhancedUISetErr: Int32?
        var enhancedUIAfter: Bool?

        var didFlipAnyFlag: Bool {
            (manualAXBefore != true && manualAXAfter == true) ||
            (enhancedUIBefore != true && enhancedUIAfter == true)
        }

        var anyAttributeSupportedOrActive: Bool {
            if manualAXAfter == true || enhancedUIAfter == true || didFlipAnyFlag {
                return true
            }
            let unsupported = AXError.attributeUnsupported.rawValue
            let manualSupported = (manualAXReadErr != nil && manualAXReadErr != unsupported)
            let enhancedSupported = (enhancedUIReadErr != nil && enhancedUIReadErr != unsupported)
            return manualSupported || enhancedSupported
        }
    }

    private enum InitialDisposition: Equatable, Sendable {
        case captured(TargetSnapshot)
        case protected
        case windowChanged
        case definiteNonEditable
        case retryableContainer
        case retryableMissingElement

        static func == (lhs: InitialDisposition, rhs: InitialDisposition) -> Bool {
            switch (lhs, rhs) {
            case (.protected, .protected),
                 (.windowChanged, .windowChanged),
                 (.definiteNonEditable, .definiteNonEditable),
                 (.retryableContainer, .retryableContainer),
                 (.retryableMissingElement, .retryableMissingElement):
                return true
            case (.captured(let a), .captured(let b)):
                return a.pid == b.pid && a.elementIdentity == b.elementIdentity
            default:
                return false
            }
        }
    }

    private struct InitialProbeStep: Sendable {
        let disposition: InitialDisposition
        let focusedWindow: AXElementHandle?
        let focusedWindowErr: Int32?
        let focusedElementErr: Int32?
        let systemWideErr: Int32?
        let role: String?
        let selection: UTF16Range?
    }

    private enum PreflightOutcome: Sendable {
        case failure(TargetCaptureFailure, bundleID: String, pid: pid_t, outcomeTag: String)
        case ready(frontApp: FrontmostAppInfo, counters: AXInteractionCounters, appHandle: AXElementHandle, firstProbe: InitialProbeStep)
    }

    private enum EnableAndProbeResult: Sendable {
        case interrupted(String)
        case hardFailure(TargetCaptureFailure, String)
        case enabled(AXEnablementTracker, InitialProbeStep?)
    }

    private enum RetryStepOutcome: Sendable {
        case interrupted(String)
        case hardFailure(TargetCaptureFailure, String)
        case probed(AXEnablementTracker, InitialProbeStep)
    }

    private struct CheckpointProbeStep: Sendable {
        let state: TargetCheckState
        let outcomeTag: String
        let missingFocusedElement: Bool
        let focusedWindowErr: Int32?
        let focusedElementErr: Int32?
        let systemWideErr: Int32?
        let role: String?
        let selection: UTF16Range?
    }

    private func attemptAccessibilityEnablement(
        on appHandle: AXElementHandle,
        tracker: inout AXEnablementTracker,
        forceEnhancedUI: Bool
    ) {
        let unsupportedCode = AXError.attributeUnsupported.rawValue

        if !tracker.triedManualAX {
            tracker.triedManualAX = true
            let manualRead = backend.readBoolAttribute(Self.manualAccessibilityAttribute, of: appHandle)
            tracker.manualAXReadErr = manualRead.errorCode
            tracker.manualAXBefore = manualRead.value

            if manualRead.value == true {
                tracker.manualAXAfter = true
            } else if manualRead.errorCode != unsupportedCode {
                let setErr = backend.setBoolAttribute(Self.manualAccessibilityAttribute, value: true, of: appHandle)
                tracker.manualAXSetErr = setErr
                // Always re-read to confirm actual state regardless of setter return code.
                let reread = backend.readBoolAttribute(Self.manualAccessibilityAttribute, of: appHandle)
                tracker.manualAXAfter = reread.value
            }
        }

        if !tracker.triedEnhancedUI && (forceEnhancedUI || tracker.manualAXAfter != true) {
            tracker.triedEnhancedUI = true
            let enhancedRead = backend.readBoolAttribute(Self.enhancedUserInterfaceAttribute, of: appHandle)
            tracker.enhancedUIReadErr = enhancedRead.errorCode
            tracker.enhancedUIBefore = enhancedRead.value

            if enhancedRead.value == true {
                tracker.enhancedUIAfter = true
            } else if enhancedRead.errorCode != unsupportedCode {
                let setErr = backend.setBoolAttribute(Self.enhancedUserInterfaceAttribute, value: true, of: appHandle)
                tracker.enhancedUISetErr = setErr
                // CRITICAL: Some Chromium/Electron apps return -25208 (notImplemented) even when
                // AXEnhancedUserInterface actually flips to true, so ALWAYS re-read to confirm!
                let reread = backend.readBoolAttribute(Self.enhancedUserInterfaceAttribute, of: appHandle)
                tracker.enhancedUIAfter = reread.value
            }
        }
    }

    private func effectiveInitialMaxWaitSeconds(
        tracker: AXEnablementTracker,
        lastProbe: InitialProbeStep,
        hasWindow: Bool
    ) -> TimeInterval {
        if tracker.anyAttributeSupportedOrActive {
            return Self.maxInitialWaitSeconds
        }
        if lastProbe.disposition == .retryableContainer {
            return Self.unsupportedAXContainerWaitSeconds
        }
        return hasWindow ? Self.unsupportedAXMissingElementWaitSeconds : 0.8
    }

    private func probeInitialOnce(
        appHandle: AXElementHandle,
        pid: pid_t,
        bundleID: String,
        capturedWindow: AXElementHandle?
    ) -> InitialProbeStep {
        let winResult = backend.focusedWindow(of: appHandle)
        let focusedWindow = winResult.value

        if let prev = capturedWindow, let curr = focusedWindow, prev != curr {
            return InitialProbeStep(
                disposition: .windowChanged,
                focusedWindow: focusedWindow,
                focusedWindowErr: winResult.errorCode,
                focusedElementErr: nil,
                systemWideErr: nil,
                role: nil,
                selection: nil
            )
        }

        let appElResult = backend.focusedElement(of: appHandle)
        var sysElResult: AXReadResult<AXElementHandle>?
        var candidate = appElResult.value

        if candidate == nil {
            let sysRes = backend.systemWideFocusedElement(timeoutSeconds: 0.25)
            sysElResult = sysRes
            candidate = sysRes.value
        }

        guard let element = candidate else {
            return InitialProbeStep(
                disposition: .retryableMissingElement,
                focusedWindow: focusedWindow,
                focusedWindowErr: winResult.errorCode,
                focusedElementErr: appElResult.errorCode,
                systemWideErr: sysElResult?.errorCode,
                role: nil,
                selection: nil
            )
        }

        let elementPID = backend.pid(of: element)
        if elementPID != 0 && elementPID != pid {
            return InitialProbeStep(
                disposition: .retryableMissingElement,
                focusedWindow: focusedWindow,
                focusedWindowErr: winResult.errorCode,
                focusedElementErr: appElResult.errorCode,
                systemWideErr: sysElResult?.errorCode,
                role: nil,
                selection: nil
            )
        }

        let role = backend.readStringAttribute(kAXRoleAttribute as String, of: element).value ?? ""
        let subrole = backend.readStringAttribute(kAXSubroleAttribute as String, of: element).value ?? ""
        if isProtectedElement(element: element, role: role, subrole: subrole) {
            return InitialProbeStep(
                disposition: .protected,
                focusedWindow: focusedWindow,
                focusedWindowErr: winResult.errorCode,
                focusedElementErr: appElResult.errorCode,
                systemWideErr: sysElResult?.errorCode,
                role: role,
                selection: nil
            )
        }

        let selectionResult = backend.readSelectedTextRange(of: element)
        let selection = selectionResult.value

        guard isEditableTextElement(element: element, role: role, selection: selection) else {
            let isContainer = Self.transientContainerRoles.contains(role)
            return InitialProbeStep(
                disposition: isContainer ? .retryableContainer : .definiteNonEditable,
                focusedWindow: focusedWindow,
                focusedWindowErr: winResult.errorCode,
                focusedElementErr: appElResult.errorCode,
                systemWideErr: sysElResult?.errorCode,
                role: role,
                selection: selection
            )
        }

        let initialValue = backend.readBoundedValue(of: element, maxUTF16Units: Self.maxReadbackUTF16Units)
        let placeholderValue = initialValue.flatMap { val -> String? in
            guard !val.isEmpty else { return nil }
            return backend.readStringAttribute(kAXPlaceholderValueAttribute as String, of: element).value
        }
        let initialValueMatchesPlaceholder = (initialValue != nil && placeholderValue != nil && initialValue == placeholderValue)
        let selectedText = backend.readStringAttribute(kAXSelectedTextAttribute as String, of: element).value
        let initialCharCount = backend.readCharacterCount(of: element)
        let effectiveWindow = focusedWindow ?? capturedWindow ?? appHandle
        let hasConcreteWin = (focusedWindow != nil || capturedWindow != nil)

        let snapshot = TargetSnapshot(
            pid: pid,
            bundleID: bundleID,
            windowIdentity: effectiveWindow.identity,
            hasConcreteWindow: hasConcreteWin,
            elementIdentity: element.identity,
            role: role,
            initialSelection: selection,
            providedSelectionAtStart: selection != nil,
            initialValue: initialValue,
            initialSelectedText: selectedText,
            initialCharacterCount: initialCharCount,
            initialValueMatchesPlaceholder: initialValueMatchesPlaceholder,
            axWindow: effectiveWindow.rawElement,
            axElement: element.rawElement
        )

        return InitialProbeStep(
            disposition: .captured(snapshot),
            focusedWindow: focusedWindow,
            focusedWindowErr: winResult.errorCode,
            focusedElementErr: appElResult.errorCode,
            systemWideErr: sysElResult?.errorCode,
            role: role,
            selection: selection
        )
    }

    private func probeCheckpointOnce(
        against snapshot: TargetSnapshot,
        expectedSelection: UTF16Range?,
        allowUnchangedOriginalSelection: Bool,
        ignoreSelectionDrift: Bool
    ) -> CheckpointProbeStep {
        if backend.isScreenLocked() {
            return CheckpointProbeStep(
                state: .protectedOrUnauthorized,
                outcomeTag: "screen_locked",
                missingFocusedElement: false,
                focusedWindowErr: nil,
                focusedElementErr: nil,
                systemWideErr: nil,
                role: nil,
                selection: nil
            )
        }
        if backend.isSecureEventInputEnabled() {
            return CheckpointProbeStep(
                state: .protectedOrUnauthorized,
                outcomeTag: "protected_secure_input",
                missingFocusedElement: false,
                focusedWindowErr: nil,
                focusedElementErr: nil,
                systemWideErr: nil,
                role: nil,
                selection: nil
            )
        }
        guard isTargetStillAuthorized(bundleID: snapshot.bundleID) else {
            return CheckpointProbeStep(
                state: .protectedOrUnauthorized,
                outcomeTag: "unauthorized",
                missingFocusedElement: false,
                focusedWindowErr: nil,
                focusedElementErr: nil,
                systemWideErr: nil,
                role: nil,
                selection: nil
            )
        }
        guard let frontApp = backend.frontmostApplication() else {
            return CheckpointProbeStep(
                state: .temporarilyUnreadable,
                outcomeTag: "no_frontmost_app",
                missingFocusedElement: true,
                focusedWindowErr: nil,
                focusedElementErr: nil,
                systemWideErr: nil,
                role: nil,
                selection: nil
            )
        }
        guard frontApp.pid == snapshot.pid else {
            return CheckpointProbeStep(
                state: .changed,
                outcomeTag: "changed_pid",
                missingFocusedElement: false,
                focusedWindowErr: nil,
                focusedElementErr: nil,
                systemWideErr: nil,
                role: nil,
                selection: nil
            )
        }

        let appHandle = backend.makeAppHandle(pid: snapshot.pid, timeoutSeconds: 0.20)
        let winRes = backend.focusedWindow(of: appHandle)
        if snapshot.hasConcreteWindow, let currentWindow = winRes.value {
            if currentWindow.identity != snapshot.windowIdentity {
                return CheckpointProbeStep(
                    state: .changed,
                    outcomeTag: "changed_window",
                    missingFocusedElement: false,
                    focusedWindowErr: winRes.errorCode,
                    focusedElementErr: nil,
                    systemWideErr: nil,
                    role: nil,
                    selection: nil
                )
            }
        }

        let appElRes = backend.focusedElement(of: appHandle)
        var sysElRes: AXReadResult<AXElementHandle>?
        var currentElement = appElRes.value

        if currentElement == nil {
            let sysRes = backend.systemWideFocusedElement(timeoutSeconds: 0.20)
            sysElRes = sysRes
            if let sysEl = sysRes.value {
                let sysPID = backend.pid(of: sysEl)
                if sysPID == 0 || sysPID == snapshot.pid {
                    currentElement = sysEl
                }
            }
        }

        guard let currentElement else {
            return CheckpointProbeStep(
                state: .temporarilyUnreadable,
                outcomeTag: "missing_focused_element",
                missingFocusedElement: true,
                focusedWindowErr: winRes.errorCode,
                focusedElementErr: appElRes.errorCode,
                systemWideErr: sysElRes?.errorCode,
                role: nil,
                selection: nil
            )
        }

        let role = backend.readStringAttribute(kAXRoleAttribute as String, of: currentElement).value ?? ""
        let subrole = backend.readStringAttribute(kAXSubroleAttribute as String, of: currentElement).value ?? ""
        if isProtectedElement(element: currentElement, role: role, subrole: subrole) {
            return CheckpointProbeStep(
                state: .protectedOrUnauthorized,
                outcomeTag: "protected_element",
                missingFocusedElement: false,
                focusedWindowErr: winRes.errorCode,
                focusedElementErr: appElRes.errorCode,
                systemWideErr: sysElRes?.errorCode,
                role: role,
                selection: nil
            )
        }

        if currentElement.identity != snapshot.elementIdentity {
            return CheckpointProbeStep(
                state: .changed,
                outcomeTag: "changed_element",
                missingFocusedElement: false,
                focusedWindowErr: winRes.errorCode,
                focusedElementErr: appElRes.errorCode,
                systemWideErr: sysElRes?.errorCode,
                role: role,
                selection: nil
            )
        }

        let currentSelection = backend.readSelectedTextRange(of: currentElement).value

        if !ignoreSelectionDrift {
            if snapshot.providedSelectionAtStart {
                guard let currentSelection else {
                    // Range briefly unreadable when originally available -> temporarilyUnreadable, never silent downgrade.
                    return CheckpointProbeStep(
                        state: .temporarilyUnreadable,
                        outcomeTag: "unreadable_selection",
                        missingFocusedElement: false,
                        focusedWindowErr: winRes.errorCode,
                        focusedElementErr: appElRes.errorCode,
                        systemWideErr: sysElRes?.errorCode,
                        role: role,
                        selection: nil
                    )
                }
                if let expectedSelection {
                    let matchesExpected = currentSelection == expectedSelection
                    let matchesOriginal = allowUnchangedOriginalSelection && (currentSelection == snapshot.initialSelection)
                    if !matchesExpected && !matchesOriginal {
                        return CheckpointProbeStep(
                            state: .changed,
                            outcomeTag: "changed_selection",
                            missingFocusedElement: false,
                            focusedWindowErr: winRes.errorCode,
                            focusedElementErr: appElRes.errorCode,
                            systemWideErr: sysElRes?.errorCode,
                            role: role,
                            selection: currentSelection
                        )
                    }
                } else if let initial = snapshot.initialSelection, currentSelection != initial {
                    return CheckpointProbeStep(
                        state: .changed,
                        outcomeTag: "changed_selection",
                        missingFocusedElement: false,
                        focusedWindowErr: winRes.errorCode,
                        focusedElementErr: appElRes.errorCode,
                        systemWideErr: sysElRes?.errorCode,
                        role: role,
                        selection: currentSelection
                    )
                }
            }
        }

        return CheckpointProbeStep(
            state: .same(selection: currentSelection),
            outcomeTag: "same",
            missingFocusedElement: false,
            focusedWindowErr: winRes.errorCode,
            focusedElementErr: appElRes.errorCode,
            systemWideErr: sysElRes?.errorCode,
            role: role,
            selection: currentSelection
        )
    }

    // MARK: - Element Classification

    private func isProtectedElement(element: AXElementHandle, role: String, subrole: String) -> Bool {
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
            return true
        }
        if backend.readBoolAttribute("AXProtectedContent", of: element).value == true {
            return true
        }
        return false
    }

    private func isEditableTextElement(element: AXElementHandle, role: String, selection: UTF16Range?) -> Bool {
        if let editable = backend.readBoolAttribute("AXEditable", of: element).value {
            return editable
        }
        if backend.isAttributeSettable(kAXValueAttribute as String, of: element) {
            return true
        }
        if backend.isAttributeSettable(kAXSelectedTextAttribute as String, of: element) {
            return true
        }
        if Self.editableRoles.contains(role) {
            return selection != nil || role == "AXTextField" || role == "AXTextArea" || role == "AXComboBox" || role == "AXSearchField"
        }
        return false
    }

    // MARK: - Diagnostics & Queue Helpers

    private func runOnProbeQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            probeQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private func recordDiagnostic(
        phase: FocusProbePhase,
        bundleID: String,
        pid: pid_t,
        outcome: String,
        attempts: Int,
        startMono: TimeInterval,
        tracker: AXEnablementTracker?,
        probe: InitialProbeStep?,
        interruptReason: String?
    ) {
        let elapsedMs = max(0, Int(((clock.monotonicSeconds() - startMono) * 1000.0).rounded()))
        diagnostics.record(FocusDiagnosticEvent(
            phase: phase,
            bundleID: bundleID,
            pid: pid,
            outcome: outcome,
            attempts: attempts,
            elapsedMs: elapsedMs,
            focusedWindowErr: probe?.focusedWindowErr,
            focusedElementErr: probe?.focusedElementErr,
            systemWideErr: probe?.systemWideErr,
            manualAXBefore: tracker?.manualAXBefore,
            manualAXReadErr: tracker?.manualAXReadErr,
            manualAXSetErr: tracker?.manualAXSetErr,
            manualAXAfter: tracker?.manualAXAfter,
            enhancedUIBefore: tracker?.enhancedUIBefore,
            enhancedUIReadErr: tracker?.enhancedUIReadErr,
            enhancedUISetErr: tracker?.enhancedUISetErr,
            enhancedUIAfter: tracker?.enhancedUIAfter,
            role: probe?.role,
            hasSelection: probe.map { $0.selection != nil },
            selectionLocation: probe?.selection?.location,
            selectionLength: probe?.selection?.length,
            userInterruptReason: interruptReason
        ))
    }

    private func recordCheckpointDiagnostic(
        phase: FocusProbePhase,
        snapshot: TargetSnapshot,
        outcome: String,
        attempts: Int,
        startMono: TimeInterval,
        tracker: AXEnablementTracker?,
        probe: CheckpointProbeStep?,
        interruptReason: String?
    ) {
        let elapsedMs = max(0, Int(((clock.monotonicSeconds() - startMono) * 1000.0).rounded()))
        diagnostics.record(FocusDiagnosticEvent(
            phase: phase,
            bundleID: snapshot.bundleID,
            pid: snapshot.pid,
            outcome: outcome,
            attempts: attempts,
            elapsedMs: elapsedMs,
            focusedWindowErr: probe?.focusedWindowErr,
            focusedElementErr: probe?.focusedElementErr,
            systemWideErr: probe?.systemWideErr,
            manualAXBefore: tracker?.manualAXBefore,
            manualAXReadErr: tracker?.manualAXReadErr,
            manualAXSetErr: tracker?.manualAXSetErr,
            manualAXAfter: tracker?.manualAXAfter,
            enhancedUIBefore: tracker?.enhancedUIBefore,
            enhancedUIReadErr: tracker?.enhancedUIReadErr,
            enhancedUISetErr: tracker?.enhancedUISetErr,
            enhancedUIAfter: tracker?.enhancedUIAfter,
            role: probe?.role,
            hasSelection: probe.map { $0.selection != nil },
            selectionLocation: probe?.selection?.location,
            selectionLength: probe?.selection?.length,
            userInterruptReason: interruptReason
        ))
    }

    public static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool, locked {
            return true
        }
        return false
    }
}
