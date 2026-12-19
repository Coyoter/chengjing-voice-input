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
    public let elementIdentity: AnyHashable
    public let role: String
    public let initialSelection: UTF16Range?
    public let providedSelectionAtStart: Bool
    public let initialValue: String?
    public let initialSelectedText: String?
    /// Live AXUIElement handle when captured from real macOS Accessibility.
    public let axWindow: AXUIElement?
    public let axElement: AXUIElement?

    public init(
        pid: pid_t,
        bundleID: String,
        windowIdentity: AnyHashable,
        elementIdentity: AnyHashable,
        role: String,
        initialSelection: UTF16Range?,
        providedSelectionAtStart: Bool,
        initialValue: String?,
        initialSelectedText: String? = nil,
        axWindow: AXUIElement? = nil,
        axElement: AXUIElement? = nil
    ) {
        self.pid = pid
        self.bundleID = bundleID
        self.windowIdentity = windowIdentity
        self.elementIdentity = elementIdentity
        self.role = role
        self.initialSelection = initialSelection
        self.providedSelectionAtStart = providedSelectionAtStart
        self.initialValue = initialValue
        self.initialSelectedText = initialSelectedText
        self.axWindow = axWindow
        self.axElement = axElement
    }
}

public struct TargetReadbackSample: Equatable, Sendable {
    public let checkState: TargetCheckState
    public let selection: UTF16Range?
    public let stringAtExpectedRange: String?
    public let fullValue: String?

    public init(
        checkState: TargetCheckState,
        selection: UTF16Range?,
        stringAtExpectedRange: String?,
        fullValue: String?
    ) {
        self.checkState = checkState
        self.selection = selection
        self.stringAtExpectedRange = stringAtExpectedRange
        self.fullValue = fullValue
    }
}

public protocol TargetProbing: Sendable {
    func captureInitialTarget() async -> Result<TargetSnapshot, TargetCaptureFailure>
    func verifyFocus(
        against snapshot: TargetSnapshot,
        expectedSelection: UTF16Range?,
        allowUnchangedOriginalSelection: Bool
    ) async -> TargetCheckState
    func readbackSample(
        for snapshot: TargetSnapshot,
        expectedRange: UTF16Range?
    ) async -> TargetReadbackSample
    /// Attempts a single atomic insertion via macOS Accessibility (`kAXSelectedTextAttribute`)
    /// without touching the system pasteboard. Returns `true` ONLY when insertion is confirmed.
    func insertTextAtomicallyViaAccessibility(_ text: String, into snapshot: TargetSnapshot) -> Bool
    func arePhysicalModifiersPressed() -> Bool
    func isTargetStillAuthorized(bundleID: String) -> Bool
}

public extension TargetProbing {
    func insertTextAtomicallyViaAccessibility(_ text: String, into snapshot: TargetSnapshot) -> Bool {
        false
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

/// Real macOS Accessibility target prober implementing Spec §18.1.
public final class SystemTargetProber: TargetProbing, @unchecked Sendable {
    public static let maxReadbackUTF16Units = 16_384
    public static let initialRetryDelaysMs: [UInt64] = [35, 70, 130, 180]
    public static let checkpointRetryDelaysMs: [UInt64] = [40, 80, 140, 200]

    private static let editableRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXWebArea", "AXGroup", "AXDocument"
    ]

    private let capabilityMonitor: SystemCapabilityMonitor
    private let selfBundleID: String
    private let selfPID: pid_t
    private let clock: ClockProviding

    public init(
        capabilityMonitor: SystemCapabilityMonitor,
        selfBundleID: String = AppMetadata.bundleIdentifier,
        selfPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        clock: ClockProviding = SystemClock()
    ) {
        self.capabilityMonitor = capabilityMonitor
        self.selfBundleID = selfBundleID
        self.selfPID = selfPID
        self.clock = clock
    }

    public func isTargetStillAuthorized(bundleID: String) -> Bool {
        capabilityMonitor.isBundleAllowed(bundleID)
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
        var isSettable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &isSettable) == .success,
              isSettable.boolValue else {
            return false
        }
        let status = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef)
        guard status == .success else { return false }

        // Confirm the value actually updated so apps that return .success without mutating text fall through to atomic ⌘V.
        guard let afterVal = copyBoundedValue(element) else { return false }
        if afterVal != origVal {
            return true
        }
        // Replacing an already-selected span with identical text leaves full value unchanged.
        return snapshot.initialSelectedText == text
    }

    public func arePhysicalModifiersPressed() -> Bool {
        let flags = CGEventSource.flagsState(.combinedSessionState)
        let relevant: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn]
        return !flags.intersection(relevant).isEmpty
    }

    public func captureInitialTarget() async -> Result<TargetSnapshot, TargetCaptureFailure> {
        if Self.isScreenLocked() {
            return .failure(.screenLocked)
        }
        if IsSecureEventInputEnabled() {
            return .failure(.secureInputOrPasswordField)
        }
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              let bundleID = frontApp.bundleIdentifier else {
            return .failure(.nonEditableOrMissingElement)
        }
        let pid = frontApp.processIdentifier
        if pid == selfPID || bundleID == selfBundleID {
            return .failure(.selfApplication)
        }
        guard capabilityMonitor.isBundleAllowed(bundleID) else {
            return .failure(.unauthorizedTarget)
        }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.25)

        // Retry schedule when initial element is briefly missing: 0, 35, 70, 130, 180 ms (Spec §18.1).
        let delays: [UInt64] = [0] + Self.initialRetryDelaysMs
        var capturedWindow: AXUIElement?

        for delayMs in delays {
            if delayMs > 0 {
                try? await clock.sleep(nanoseconds: delayMs * 1_000_000)
                if Task.isCancelled { return .failure(.nonEditableOrMissingElement) }
            }

            // Re-verify frontmost PID & authorization before each probe.
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                return .failure(.nonEditableOrMissingElement)
            }
            if IsSecureEventInputEnabled() {
                return .failure(.secureInputOrPasswordField)
            }

            let focusedWindow = copyAXElement(appElement, attribute: kAXFocusedWindowAttribute as CFString)
            if let prev = capturedWindow, let curr = focusedWindow, !CFEqual(prev, curr) {
                return .failure(.nonEditableOrMissingElement)
            }
            if capturedWindow == nil {
                capturedWindow = focusedWindow
            }

            let focusedEl = copyAXElement(appElement, attribute: kAXFocusedUIElementAttribute as CFString)
                ?? copyAXElement(AXUIElementCreateSystemWide(), attribute: kAXFocusedUIElementAttribute as CFString)

            guard let element = focusedEl else {
                continue
            }

            var elementPID: pid_t = 0
            AXUIElementGetPid(element, &elementPID)
            if elementPID != 0 && elementPID != pid {
                continue
            }

            let role = copyString(element, attribute: kAXRoleAttribute as CFString) ?? ""
            let subrole = copyString(element, attribute: kAXSubroleAttribute as CFString) ?? ""
            if isProtectedElement(element: element, role: role, subrole: subrole) {
                return .failure(.secureInputOrPasswordField)
            }

            guard isEditableTextElement(element: element, role: role) else {
                return .failure(.nonEditableOrMissingElement)
            }

            let selection = copySelectedTextRange(element)
            let initialValue = copyBoundedValue(element)
            let selectedText = copyString(element, attribute: kAXSelectedTextAttribute as CFString)
            let windowObj = focusedWindow ?? appElement

            return .success(TargetSnapshot(
                pid: pid,
                bundleID: bundleID,
                windowIdentity: AnyHashable(AXElementBox(windowObj)),
                elementIdentity: AnyHashable(AXElementBox(element)),
                role: role,
                initialSelection: selection,
                providedSelectionAtStart: selection != nil,
                initialValue: initialValue,
                initialSelectedText: selectedText,
                axWindow: windowObj,
                axElement: element
            ))
        }

        return .failure(.nonEditableOrMissingElement)
    }

    public func verifyFocus(
        against snapshot: TargetSnapshot,
        expectedSelection: UTF16Range?,
        allowUnchangedOriginalSelection: Bool
    ) async -> TargetCheckState {
        let delays: [UInt64] = [0] + Self.checkpointRetryDelaysMs
        var lastState: TargetCheckState = .temporarilyUnreadable

        for delayMs in delays {
            if delayMs > 0 {
                try? await clock.sleep(nanoseconds: delayMs * 1_000_000)
                if Task.isCancelled { return .temporarilyUnreadable }
            }
            let state = probeFocusOnce(
                against: snapshot,
                expectedSelection: expectedSelection,
                allowUnchangedOriginalSelection: allowUnchangedOriginalSelection
            )
            lastState = state
            switch state {
            case .same, .changed, .protectedOrUnauthorized:
                return state
            case .temporarilyUnreadable:
                continue
            }
        }
        return lastState
    }

    public func readbackSample(
        for snapshot: TargetSnapshot,
        expectedRange: UTF16Range?
    ) async -> TargetReadbackSample {
        let state = probeFocusOnce(
            against: snapshot,
            expectedSelection: nil,
            allowUnchangedOriginalSelection: true,
            ignoreSelectionDrift: true
        )
        guard case .same(let currentSelection) = state,
              let element = snapshot.axElement else {
            return TargetReadbackSample(
                checkState: state,
                selection: nil,
                stringAtExpectedRange: nil,
                fullValue: nil
            )
        }

        let rangeString: String?
        if let expectedRange {
            rangeString = copyStringForRange(element, range: expectedRange)
        } else {
            rangeString = nil
        }
        let fullValue = copyBoundedValue(element)

        return TargetReadbackSample(
            checkState: .same(selection: currentSelection),
            selection: currentSelection,
            stringAtExpectedRange: rangeString,
            fullValue: fullValue
        )
    }

    private func probeFocusOnce(
        against snapshot: TargetSnapshot,
        expectedSelection: UTF16Range?,
        allowUnchangedOriginalSelection: Bool,
        ignoreSelectionDrift: Bool = false
    ) -> TargetCheckState {
        if Self.isScreenLocked() || IsSecureEventInputEnabled() {
            return .protectedOrUnauthorized
        }
        guard capabilityMonitor.isBundleAllowed(snapshot.bundleID) else {
            return .protectedOrUnauthorized
        }
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            return .temporarilyUnreadable
        }
        guard frontApp.processIdentifier == snapshot.pid else {
            return .changed
        }

        let appElement = AXUIElementCreateApplication(snapshot.pid)
        AXUIElementSetMessagingTimeout(appElement, 0.15)

        if let expectedWindow = snapshot.axWindow,
           let currentWindow = copyAXElement(appElement, attribute: kAXFocusedWindowAttribute as CFString) {
            if !CFEqual(expectedWindow, currentWindow) {
                return .changed
            }
        }

        guard let currentElement = copyAXElement(appElement, attribute: kAXFocusedUIElementAttribute as CFString) else {
            return .temporarilyUnreadable
        }

        let role = copyString(currentElement, attribute: kAXRoleAttribute as CFString) ?? ""
        let subrole = copyString(currentElement, attribute: kAXSubroleAttribute as CFString) ?? ""
        if isProtectedElement(element: currentElement, role: role, subrole: subrole) {
            return .protectedOrUnauthorized
        }

        if let originalElement = snapshot.axElement, !CFEqual(originalElement, currentElement) {
            return .changed
        }

        let currentSelection = copySelectedTextRange(currentElement)

        if !ignoreSelectionDrift {
            if snapshot.providedSelectionAtStart {
                guard let currentSelection else {
                    // Range briefly unreadable when originally available -> temporarilyUnreadable, never silent downgrade.
                    return .temporarilyUnreadable
                }
                if let expectedSelection {
                    let matchesExpected = currentSelection == expectedSelection
                    let matchesOriginal = allowUnchangedOriginalSelection && (currentSelection == snapshot.initialSelection)
                    if !matchesExpected && !matchesOriginal {
                        return .changed
                    }
                } else if let initial = snapshot.initialSelection, currentSelection != initial {
                    return .changed
                }
            }
        }

        return .same(selection: currentSelection)
    }

    private func isProtectedElement(element: AXUIElement, role: String, subrole: String) -> Bool {
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
            return true
        }
        var protectedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXProtectedContent" as CFString, &protectedRef) == .success,
           let b = protectedRef as? Bool, b {
            return true
        }
        return false
    }

    private func isEditableTextElement(element: AXUIElement, role: String) -> Bool {
        var editableRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXEditable" as CFString, &editableRef) == .success,
           let editable = editableRef as? Bool {
            return editable
        }

        var isSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &isSettable) == .success,
           isSettable.boolValue {
            return true
        }
        if AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &isSettable) == .success,
           isSettable.boolValue {
            return true
        }
        if Self.editableRoles.contains(role) {
            return copySelectedTextRange(element) != nil || role == "AXTextField" || role == "AXTextArea" || role == "AXComboBox" || role == "AXSearchField"
        }
        return false
    }

    private func copyAXElement(_ element: AXUIElement, attribute: CFString) -> AXUIElement? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &ref)
        guard status == .success, let value = ref, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    private func copyString(_ element: AXUIElement, attribute: CFString) -> String? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &ref)
        guard status == .success, let str = ref as? String else { return nil }
        return str
    }

    private func copySelectedTextRange(_ element: AXUIElement) -> UTF16Range? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &ref)
        guard status == .success, let val = ref, CFGetTypeID(val) == AXValueGetTypeID() else {
            return nil
        }
        let axValue = val as! AXValue
        var cfRange = CFRange(location: 0, length: 0)
        guard AXValueGetValue(axValue, .cfRange, &cfRange), cfRange.location >= 0, cfRange.length >= 0 else {
            return nil
        }
        return UTF16Range(location: cfRange.location, length: cfRange.length)
    }

    private func copyStringForRange(_ element: AXUIElement, range: UTF16Range) -> String? {
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let param = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var ref: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            param,
            &ref
        )
        guard status == .success, let str = ref as? String else { return nil }
        return str
    }

    private func copyBoundedValue(_ element: AXUIElement) -> String? {
        var countRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
           let countNum = countRef as? NSNumber,
           countNum.intValue > Self.maxReadbackUTF16Units {
            return nil
        }
        guard let str = copyString(element, attribute: kAXValueAttribute as CFString),
              str.utf16.count <= Self.maxReadbackUTF16Units else {
            return nil
        }
        return str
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
