import XCTest
import ApplicationServices
@testable import ChengjingCore

// MARK: - Deterministic Test Doubles for SystemTargetProber

private final class RecordingDiagnosticsLogger: FocusDiagnosticsLogging, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [FocusDiagnosticEvent] = []

    var events: [FocusDiagnosticEvent] {
        lock.withLock { _events }
    }

    func record(_ event: FocusDiagnosticEvent) {
        lock.withLock {
            _events.append(event)
        }
    }
}

private final class AdvancingTestClock: ClockProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var _monotonic: TimeInterval
    private var _sleepCount: Int = 0
    private var _totalSleptMs: UInt64 = 0
    var onSleep: ((Int, TimeInterval) -> Void)?

    init(startMonotonic: TimeInterval = 100.0) {
        self._monotonic = startMonotonic
    }

    var sleepCount: Int { lock.withLock { _sleepCount } }
    var totalSleptMs: UInt64 { lock.withLock { _totalSleptMs } }

    func monotonicSeconds() -> TimeInterval {
        lock.withLock { _monotonic }
    }

    func now() -> Date {
        Date()
    }

    func sleep(nanoseconds: UInt64) async throws {
        try Task.checkCancellation()
        let (count, mono, callback) = lock.withLock { () -> (Int, TimeInterval, ((Int, TimeInterval) -> Void)?) in
            _sleepCount += 1
            _totalSleptMs += nanoseconds / 1_000_000
            _monotonic += Double(nanoseconds) / 1_000_000_000.0
            return (_sleepCount, _monotonic, onSleep)
        }
        callback?(count, mono)
        try Task.checkCancellation()
    }
}

private final class MockAXBackend: AccessibilityBackend, @unchecked Sendable {
    struct ElementSpec: Sendable {
        let handle: AXElementHandle
        let pid: pid_t
        let role: String
        let subrole: String
        let isProtected: Bool
        let editable: Bool?
        let valueSettable: Bool
        let selectedTextSettable: Bool
        let selection: UTF16Range?
        let value: String?
        let selectedText: String?

        init(
            id: String,
            pid: pid_t = 4242,
            role: String = "AXTextArea",
            subrole: String = "",
            isProtected: Bool = false,
            editable: Bool? = true,
            valueSettable: Bool = true,
            selectedTextSettable: Bool = true,
            selection: UTF16Range? = UTF16Range(location: 0, length: 0),
            value: String? = "",
            selectedText: String? = nil
        ) {
            self.handle = AXElementHandle(identity: AnyHashable(id))
            self.pid = pid
            self.role = role
            self.subrole = subrole
            self.isProtected = isProtected
            self.editable = editable
            self.valueSettable = valueSettable
            self.selectedTextSettable = selectedTextSettable
            self.selection = selection
            self.value = value
            self.selectedText = selectedText
        }
    }

    private let lock = NSLock()

    var screenLocked = false
    var secureEventInput = false
    var frontmostApp: FrontmostAppInfo? = FrontmostAppInfo(pid: 4242, bundleID: "com.example.electron.editor")
    var counters = AXInteractionCounters()
    var focusedWindowResult: AXReadResult<AXElementHandle> = AXReadResult(
        value: AXElementHandle(identity: AnyHashable("win-1")),
        errorCode: AXError.success.rawValue
    )

    var focusedElementHandler: ((Int) -> AXReadResult<AXElementHandle>)?
    var systemWideElementHandler: ((Int) -> AXReadResult<AXElementHandle>)?
    var focusedElementProbeCount = 0

    var elements: [AnyHashable: ElementSpec] = [:]

    // App-level AX flags
    var manualAXReadError: Int32 = AXError.attributeUnsupported.rawValue // -25205
    var manualAXValue: Bool? = nil
    var manualAXSetError: Int32 = AXError.attributeUnsupported.rawValue
    var manualAXSetActuallyTakesEffect = false
    var manualAXReadCount = 0
    var manualAXSetCount = 0

    var enhancedUIReadError: Int32 = AXError.success.rawValue
    var enhancedUIValue: Bool? = false
    var enhancedUISetError: Int32 = AXError.notImplemented.rawValue // -25208
    var enhancedUISetActuallyTakesEffect = true
    var enhancedUIReadCount = 0
    var enhancedUISetCount = 0

    var modifiersPressed = false

    func register(_ spec: ElementSpec) {
        lock.withLock {
            elements[spec.handle.identity] = spec
        }
    }

    func mutate(_ block: (MockAXBackend) -> Void) {
        lock.withLock {
            block(self)
        }
    }

    func isScreenLocked() -> Bool { lock.withLock { screenLocked } }
    func isSecureEventInputEnabled() -> Bool { lock.withLock { secureEventInput } }
    func frontmostApplication() -> FrontmostAppInfo? { lock.withLock { frontmostApp } }
    func interactionCounters() -> AXInteractionCounters { lock.withLock { counters } }

    func makeAppHandle(pid: pid_t, timeoutSeconds: Float) -> AXElementHandle {
        AXElementHandle(identity: AnyHashable("app-\(pid)"))
    }

    func focusedWindow(of app: AXElementHandle) -> AXReadResult<AXElementHandle> {
        lock.withLock { focusedWindowResult }
    }

    func focusedElement(of app: AXElementHandle) -> AXReadResult<AXElementHandle> {
        lock.withLock {
            focusedElementProbeCount += 1
            if let handler = focusedElementHandler {
                return handler(focusedElementProbeCount)
            }
            return AXReadResult(value: nil, errorCode: AXError.noValue.rawValue)
        }
    }

    func systemWideFocusedElement(timeoutSeconds: Float) -> AXReadResult<AXElementHandle> {
        lock.withLock {
            if let handler = systemWideElementHandler {
                return handler(focusedElementProbeCount)
            }
            return AXReadResult(value: nil, errorCode: AXError.cannotComplete.rawValue)
        }
    }

    func pid(of element: AXElementHandle) -> pid_t {
        lock.withLock { elements[element.identity]?.pid ?? 0 }
    }

    func readBoolAttribute(_ name: String, of element: AXElementHandle) -> AXReadResult<Bool> {
        lock.withLock {
            if name == SystemTargetProber.manualAccessibilityAttribute {
                manualAXReadCount += 1
                if manualAXReadError != AXError.success.rawValue {
                    return AXReadResult(value: nil, errorCode: manualAXReadError)
                }
                return AXReadResult(value: manualAXValue, errorCode: AXError.success.rawValue)
            }
            if name == SystemTargetProber.enhancedUserInterfaceAttribute {
                enhancedUIReadCount += 1
                if enhancedUIReadError != AXError.success.rawValue {
                    return AXReadResult(value: nil, errorCode: enhancedUIReadError)
                }
                return AXReadResult(value: enhancedUIValue, errorCode: AXError.success.rawValue)
            }
            guard let spec = elements[element.identity] else {
                return AXReadResult(value: nil, errorCode: AXError.noValue.rawValue)
            }
            if name == "AXProtectedContent" {
                return AXReadResult(value: spec.isProtected, errorCode: AXError.success.rawValue)
            }
            if name == "AXEditable" {
                if let editable = spec.editable {
                    return AXReadResult(value: editable, errorCode: AXError.success.rawValue)
                }
                return AXReadResult(value: nil, errorCode: AXError.attributeUnsupported.rawValue)
            }
            return AXReadResult(value: nil, errorCode: AXError.attributeUnsupported.rawValue)
        }
    }

    func setBoolAttribute(_ name: String, value: Bool, of element: AXElementHandle) -> Int32 {
        lock.withLock {
            if name == SystemTargetProber.manualAccessibilityAttribute {
                manualAXSetCount += 1
                if manualAXSetActuallyTakesEffect {
                    manualAXValue = value
                    manualAXReadError = AXError.success.rawValue
                }
                return manualAXSetError
            }
            if name == SystemTargetProber.enhancedUserInterfaceAttribute {
                enhancedUISetCount += 1
                if enhancedUISetActuallyTakesEffect {
                    enhancedUIValue = value
                    enhancedUIReadError = AXError.success.rawValue
                }
                return enhancedUISetError
            }
            return AXError.attributeUnsupported.rawValue
        }
    }

    func readStringAttribute(_ name: String, of element: AXElementHandle) -> AXReadResult<String> {
        lock.withLock {
            guard let spec = elements[element.identity] else {
                return AXReadResult(value: nil, errorCode: AXError.noValue.rawValue)
            }
            if name == (kAXRoleAttribute as String) {
                return AXReadResult(value: spec.role, errorCode: AXError.success.rawValue)
            }
            if name == (kAXSubroleAttribute as String) {
                return AXReadResult(value: spec.subrole, errorCode: AXError.success.rawValue)
            }
            if name == (kAXSelectedTextAttribute as String), let selText = spec.selectedText {
                return AXReadResult(value: selText, errorCode: AXError.success.rawValue)
            }
            return AXReadResult(value: nil, errorCode: AXError.noValue.rawValue)
        }
    }

    func isAttributeSettable(_ name: String, of element: AXElementHandle) -> Bool {
        lock.withLock {
            guard let spec = elements[element.identity] else { return false }
            if name == (kAXValueAttribute as String) { return spec.valueSettable }
            if name == (kAXSelectedTextAttribute as String) { return spec.selectedTextSettable }
            return false
        }
    }

    func readSelectedTextRange(of element: AXElementHandle) -> AXReadResult<UTF16Range> {
        lock.withLock {
            guard let spec = elements[element.identity], let sel = spec.selection else {
                return AXReadResult(value: nil, errorCode: AXError.noValue.rawValue)
            }
            return AXReadResult(value: sel, errorCode: AXError.success.rawValue)
        }
    }

    func readBoundedValue(of element: AXElementHandle, maxUTF16Units: Int) -> String? {
        lock.withLock { elements[element.identity]?.value }
    }

    func readStringForRange(_ range: UTF16Range, of element: AXElementHandle) -> String? { nil }
    func setSelectedText(_ text: String, of element: AXElementHandle) -> Bool { false }
    func arePhysicalModifiersPressed() -> Bool { lock.withLock { modifiersPressed } }
}

private final class AtomicIntBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Int = 0
    var value: Int { lock.withLock { _value } }
    func increment() { lock.withLock { _value += 1 } }
}

// MARK: - Focus Recovery Test Suite

final class TargetProberFocusRecoveryTests: XCTestCase {
    private func assertCaptureFailure(
        _ result: Result<TargetSnapshot, TargetCaptureFailure>,
        equals expected: TargetCaptureFailure,
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        switch result {
        case .success:
            XCTFail("Expected failure \(expected), got success. \(message)", file: file, line: line)
        case .failure(let actual):
            XCTAssertEqual(actual, expected, message, file: file, line: line)
        }
    }

    // Requirement 1: Fast path immediately captures valid input box with 0 extra delay and never shows waiting notice.
    func testFastPathImmediateCaptureZeroExtraDelay() async {
        let clock = AdvancingTestClock()
        let backend = MockAXBackend()
        let logger = RecordingDiagnosticsLogger()

        let textArea = MockAXBackend.ElementSpec(
            id: "native-textarea-1",
            pid: 4242,
            role: "AXTextArea",
            selection: UTF16Range(location: 5, length: 0),
            value: "Hello"
        )
        backend.register(textArea)
        backend.focusedElementHandler = { _ in
            AXReadResult(value: textArea.handle, errorCode: AXError.success.rawValue)
        }

        let prober = SystemTargetProber(
            isBundleAllowed: { _ in true },
            clock: clock,
            backend: backend,
            diagnostics: logger
        )

        let waitingCalls = AtomicIntBox()
        let result = await prober.captureInitialTarget(
            onWaitingForFocus: { waitingCalls.increment() },
            isInterrupted: { false }
        )

        guard case .success(let snapshot) = result else {
            return XCTFail("Expected fast-path success, got \(result)")
        }
        XCTAssertEqual(snapshot.pid, 4242)
        XCTAssertEqual(snapshot.role, "AXTextArea")
        XCTAssertEqual(snapshot.initialSelection, UTF16Range(location: 5, length: 0))
        XCTAssertEqual(clock.sleepCount, 0, "Fast path must add ZERO retry delay")
        XCTAssertEqual(waitingCalls.value, 0, "Fast path must not trigger waiting UI")
        XCTAssertEqual(backend.manualAXReadCount, 0)
        XCTAssertEqual(backend.enhancedUIReadCount, 0)
        XCTAssertEqual(logger.events.last?.outcome, "fast_hit")
        XCTAssertEqual(logger.events.last?.attempts, 1)
        XCTAssertEqual(logger.events.last?.elapsedMs, 0)
    }

    // Requirements 2, 3, 4: Generic Chromium/Electron delayed recovery (-25212/-25204, AXManualAccessibility -25205,
    // AXEnhancedUserInterface false -> set returns -25208 -> re-read confirms true -> delayed AXTextArea + selection).
    func testGenericChromiumDelayedAXEnhancedUIRecoveryDespiteMinus25208() async {
        let clock = AdvancingTestClock(startMonotonic: 500.0)
        let backend = MockAXBackend()
        let logger = RecordingDiagnosticsLogger()

        let textArea = MockAXBackend.ElementSpec(
            id: "electron-textarea-1",
            pid: 4242,
            role: "AXTextArea",
            selection: UTF16Range(location: 12, length: 0),
            value: "Existing draft"
        )
        backend.register(textArea)
        backend.manualAXReadError = AXError.attributeUnsupported.rawValue // -25205
        backend.enhancedUIReadError = AXError.success.rawValue
        backend.enhancedUIValue = false
        backend.enhancedUISetError = AXError.notImplemented.rawValue // -25208
        backend.enhancedUISetActuallyTakesEffect = true

        // Stay unreadable (-25212 / -25204) until >= 2.2 seconds after AXEnhancedUserInterface becomes true!
        backend.focusedElementHandler = { [weak backend] _ in
            guard let backend else { return AXReadResult(value: nil, errorCode: AXError.noValue.rawValue) }
            if backend.enhancedUIValue == true && (clock.monotonicSeconds() - 500.0) >= 2.2 {
                return AXReadResult(value: textArea.handle, errorCode: AXError.success.rawValue)
            }
            return AXReadResult(value: nil, errorCode: AXError.noValue.rawValue) // -25212
        }
        backend.systemWideElementHandler = { _ in
            AXReadResult(value: nil, errorCode: AXError.cannotComplete.rawValue) // -25204
        }

        let prober = SystemTargetProber(
            isBundleAllowed: { _ in true },
            clock: clock,
            backend: backend,
            diagnostics: logger
        )

        let waitTriggered = AtomicIntBox()
        let result = await prober.captureInitialTarget(
            onWaitingForFocus: { waitTriggered.increment() },
            isInterrupted: { false }
        )

        guard case .success(let snapshot) = result else {
            return XCTFail("Expected delayed recovery to succeed, got \(result)")
        }
        XCTAssertEqual(snapshot.role, "AXTextArea")
        XCTAssertEqual(snapshot.initialSelection, UTF16Range(location: 12, length: 0))
        XCTAssertEqual(waitTriggered.value, 1, "Waiting callback must fire once so HUD shows 正在確認輸入框")
        XCTAssertEqual(backend.manualAXReadCount, 1)
        XCTAssertEqual(backend.manualAXSetCount, 0, "Unsupported AXManualAccessibility (-25205) should not be written")
        XCTAssertEqual(backend.enhancedUISetCount, 1)
        XCTAssertGreaterThanOrEqual(backend.enhancedUIReadCount, 2, "Must re-read AXEnhancedUserInterface even after -25208")
        XCTAssertGreaterThanOrEqual(clock.totalSleptMs, 2200)
        XCTAssertLessThanOrEqual(clock.totalSleptMs, 6000)

        let event = try? XCTUnwrap(logger.events.last)
        XCTAssertEqual(event?.phase, .initial)
        XCTAssertEqual(event?.outcome, "recovered")
        XCTAssertEqual(event?.manualAXReadErr, -25205)
        XCTAssertEqual(event?.enhancedUIBefore, false)
        XCTAssertEqual(event?.enhancedUISetErr, -25208)
        XCTAssertEqual(event?.enhancedUIAfter, true)
        XCTAssertEqual(event?.role, "AXTextArea")
        XCTAssertEqual(event?.hasSelection, true)
    }

    // Requirement 2: When AXManualAccessibility IS supported and brings focus back, succeed without needing AXEnhancedUserInterface.
    func testAXManualAccessibilitySupportedRecoversCleanly() async {
        let clock = AdvancingTestClock(startMonotonic: 200.0)
        let backend = MockAXBackend()
        let logger = RecordingDiagnosticsLogger()

        let textField = MockAXBackend.ElementSpec(
            id: "manual-ax-field",
            pid: 4242,
            role: "AXTextField",
            selection: UTF16Range(location: 0, length: 0)
        )
        backend.register(textField)
        backend.manualAXReadError = AXError.success.rawValue
        backend.manualAXValue = false
        backend.manualAXSetError = AXError.success.rawValue
        backend.manualAXSetActuallyTakesEffect = true

        backend.focusedElementHandler = { [weak backend] _ in
            guard let backend else { return AXReadResult(value: nil, errorCode: AXError.noValue.rawValue) }
            if backend.manualAXValue == true && (clock.monotonicSeconds() - 200.0) >= 0.06 {
                return AXReadResult(value: textField.handle, errorCode: AXError.success.rawValue)
            }
            return AXReadResult(value: nil, errorCode: AXError.noValue.rawValue)
        }

        let prober = SystemTargetProber(
            isBundleAllowed: { _ in true },
            clock: clock,
            backend: backend,
            diagnostics: logger
        )

        let result = await prober.captureInitialTarget(onWaitingForFocus: {}, isInterrupted: { false })
        guard case .success(let snap) = result else {
            return XCTFail("Expected recovery via AXManualAccessibility, got \(result)")
        }
        XCTAssertEqual(snap.role, "AXTextField")
        XCTAssertEqual(backend.manualAXSetCount, 1)
        XCTAssertEqual(backend.enhancedUISetCount, 0, "Should not need AXEnhancedUserInterface when AXManualAccessibility already recovered focus")
        XCTAssertEqual(logger.events.last?.manualAXBefore, false)
        XCTAssertEqual(logger.events.last?.manualAXAfter, true)
    }

    // Requirement 6: Window existence alone MUST NEVER succeed even after full ~6s progressive retry.
    func testWindowExistsOnlyNeverGuessesAndTimesOutAfterSixSeconds() async {
        let clock = AdvancingTestClock(startMonotonic: 100.0)
        let backend = MockAXBackend()
        let logger = RecordingDiagnosticsLogger()

        backend.enhancedUIValue = false
        backend.enhancedUISetError = AXError.notImplemented.rawValue
        backend.enhancedUISetActuallyTakesEffect = true
        backend.focusedElementHandler = { _ in
            AXReadResult(value: nil, errorCode: AXError.noValue.rawValue)
        }

        let prober = SystemTargetProber(
            isBundleAllowed: { _ in true },
            clock: clock,
            backend: backend,
            diagnostics: logger
        )

        let result = await prober.captureInitialTarget(onWaitingForFocus: {}, isInterrupted: { false })
        assertCaptureFailure(result, equals: .nonEditableOrMissingElement, "Must NEVER guess or succeed when only AXFocusedWindow exists")
        XCTAssertEqual(clock.totalSleptMs, 6000, "Progressive retry schedule should wait up to ~6 seconds")
        XCTAssertEqual(logger.events.last?.outcome, "timeout_missing_element")
    }

    // Requirement 5: Mouse click, key press, window switch, or app switch during wait stops confirmation immediately.
    func testUserInteractionWindowSwitchAndAppSwitchAbortImmediately() async {
        // (a) Mouse click during wait
        do {
            let clock = AdvancingTestClock()
            let backend = MockAXBackend()
            let logger = RecordingDiagnosticsLogger()
            clock.onSleep = { sleepIdx, _ in
                if sleepIdx == 2 {
                    backend.mutate { $0.counters = AXInteractionCounters(leftMouseDown: 1) }
                }
            }
            let prober = SystemTargetProber(isBundleAllowed: { _ in true }, clock: clock, backend: backend, diagnostics: logger)
            let res = await prober.captureInitialTarget(onWaitingForFocus: {}, isInterrupted: { false })
            assertCaptureFailure(res, equals: .interruptedByUser)
            XCTAssertLessThan(clock.totalSleptMs, 500, "Mouse click must abort immediately instead of waiting 6s")
            XCTAssertEqual(logger.events.last?.userInterruptReason, "mouse_or_key")
        }

        // (b) Key press during wait
        do {
            let clock = AdvancingTestClock()
            let backend = MockAXBackend()
            let logger = RecordingDiagnosticsLogger()
            clock.onSleep = { sleepIdx, _ in
                if sleepIdx == 1 {
                    backend.mutate { $0.counters = AXInteractionCounters(keyDown: 1) }
                }
            }
            let prober = SystemTargetProber(isBundleAllowed: { _ in true }, clock: clock, backend: backend, diagnostics: logger)
            let res = await prober.captureInitialTarget(onWaitingForFocus: {}, isInterrupted: { false })
            assertCaptureFailure(res, equals: .interruptedByUser)
            XCTAssertLessThan(clock.totalSleptMs, 200)
        }

        // (c) Window switch during wait
        do {
            let clock = AdvancingTestClock()
            let backend = MockAXBackend()
            let logger = RecordingDiagnosticsLogger()
            clock.onSleep = { sleepIdx, _ in
                if sleepIdx == 2 {
                    backend.mutate {
                        $0.focusedWindowResult = AXReadResult(
                            value: AXElementHandle(identity: AnyHashable("win-2")),
                            errorCode: AXError.success.rawValue
                        )
                    }
                }
            }
            let prober = SystemTargetProber(isBundleAllowed: { _ in true }, clock: clock, backend: backend, diagnostics: logger)
            let res = await prober.captureInitialTarget(onWaitingForFocus: {}, isInterrupted: { false })
            assertCaptureFailure(res, equals: .interruptedByUser)
            XCTAssertEqual(logger.events.last?.userInterruptReason, "window_changed")
        }

        // (d) App switch during wait
        do {
            let clock = AdvancingTestClock()
            let backend = MockAXBackend()
            let logger = RecordingDiagnosticsLogger()
            clock.onSleep = { sleepIdx, _ in
                if sleepIdx == 2 {
                    backend.mutate {
                        $0.frontmostApp = FrontmostAppInfo(pid: 9999, bundleID: "com.apple.TextEdit")
                    }
                }
            }
            let prober = SystemTargetProber(isBundleAllowed: { _ in true }, clock: clock, backend: backend, diagnostics: logger)
            let res = await prober.captureInitialTarget(onWaitingForFocus: {}, isInterrupted: { false })
            assertCaptureFailure(res, equals: .interruptedByUser)
            XCTAssertEqual(logger.events.last?.userInterruptReason, "pid_changed")
        }
    }

    // Requirement 6: Password / secure input fields are NEVER allowed — even if revealed after AX hydration!
    func testPasswordFieldRevealedAfterHydrationIsStrictlyRejected() async {
        let clock = AdvancingTestClock(startMonotonic: 300.0)
        let backend = MockAXBackend()
        let logger = RecordingDiagnosticsLogger()

        let passwordField = MockAXBackend.ElementSpec(
            id: "pwd-1",
            pid: 4242,
            role: "AXSecureTextField",
            isProtected: true,
            selection: UTF16Range(location: 0, length: 0)
        )
        backend.register(passwordField)
        backend.focusedElementHandler = { [weak backend] _ in
            guard let backend else { return AXReadResult(value: nil, errorCode: AXError.noValue.rawValue) }
            if backend.enhancedUIValue == true {
                return AXReadResult(value: passwordField.handle, errorCode: AXError.success.rawValue)
            }
            return AXReadResult(value: nil, errorCode: AXError.noValue.rawValue)
        }

        let prober = SystemTargetProber(isBundleAllowed: { _ in true }, clock: clock, backend: backend, diagnostics: logger)
        let res = await prober.captureInitialTarget(onWaitingForFocus: {}, isInterrupted: { false })
        assertCaptureFailure(res, equals: .secureInputOrPasswordField)
        XCTAssertEqual(logger.events.last?.outcome, "protected_element")
    }

    // Requirement 7: Transient unreadable focus recovers at all checkpoints, while persistent unreadable or cursor drift refuses paste/Return.
    func testCheckpointTransientRecoveryAndPersistentUnreadableRefusal() async {
        let clock = AdvancingTestClock(startMonotonic: 400.0)
        let backend = MockAXBackend()
        let logger = RecordingDiagnosticsLogger()

        let textArea = MockAXBackend.ElementSpec(
            id: "textarea-cp",
            pid: 4242,
            role: "AXTextArea",
            selection: UTF16Range(location: 4, length: 0),
            value: "測試"
        )
        backend.register(textArea)

        let snap = TargetSnapshot(
            pid: 4242,
            bundleID: "com.example.electron.editor",
            windowIdentity: AnyHashable("win-1"),
            hasConcreteWindow: true,
            elementIdentity: textArea.handle.identity,
            role: "AXTextArea",
            initialSelection: UTF16Range(location: 4, length: 0),
            providedSelectionAtStart: true,
            initialValue: "測試"
        )

        // (a) Transient -25212 for 2 attempts then recovers -> .same!
        var callCounter = 0
        backend.focusedElementHandler = { _ in
            callCounter += 1
            if callCounter <= 2 {
                return AXReadResult(value: nil, errorCode: AXError.noValue.rawValue)
            }
            return AXReadResult(value: textArea.handle, errorCode: AXError.success.rawValue)
        }

        let prober = SystemTargetProber(isBundleAllowed: { _ in true }, clock: clock, backend: backend, diagnostics: logger)
        let afterAsr = await prober.verifyFocus(
            against: snap,
            expectedSelection: snap.initialSelection,
            allowUnchangedOriginalSelection: true,
            phase: .afterTranscription
        )
        XCTAssertEqual(afterAsr, .same(selection: UTF16Range(location: 4, length: 0)))
        XCTAssertEqual(logger.events.last?.phase, .afterTranscription)
        XCTAssertEqual(logger.events.last?.outcome, "recovered")

        // (b) Persistent unreadable before submit -> NEVER guesses Return!
        backend.focusedElementHandler = { _ in
            AXReadResult(value: nil, errorCode: AXError.noValue.rawValue)
        }
        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
        let poster = FakeEventPoster()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: clock)

        let beforePasteOutcome = await injector.deliver(text: "不會誤貼的文字", to: snap, submitReturn: true, isCancelled: { false })
        XCTAssertEqual(beforePasteOutcome, .partialOrUnconfirmed(preservedText: "不會誤貼的文字"))
        XCTAssertEqual(poster.commandVCount, 0, "Must never paste when focus remains unreadable")
        XCTAssertEqual(poster.returnCount, 0, "Must never press Return when focus remains unreadable")

        // (c) Readable before paste, transient unreadable before Return -> recovers and submits once!
        var submitPhaseCalls = 0
        backend.focusedElementHandler = { _ in
            submitPhaseCalls += 1
            // Calls 1..2: pre-paste & pre-overwrite checks (succeed immediately)
            // Calls 3..4: beforeSubmit transient unreadable (-25212)
            // Call 5+: recovered!
            if submitPhaseCalls == 3 || submitPhaseCalls == 4 {
                return AXReadResult(value: nil, errorCode: AXError.noValue.rawValue)
            }
            return AXReadResult(value: textArea.handle, errorCode: AXError.success.rawValue)
        }
        let recoveredSubmit = await injector.deliver(text: "送出前短暫重試恢復", to: snap, submitReturn: true, isCancelled: { false })
        XCTAssertEqual(recoveredSubmit, .insertedAndSubmitted)
        XCTAssertEqual(poster.commandVCount, 1)
        XCTAssertEqual(poster.returnCount, 1)

        // (d) Readable before paste, persistent unreadable before Return -> pastes once, ZERO Return!
        // Note: preFocus, axPreFocus, and preOverwriteFocus perform 3 focus checks before posting ⌘V.
        var failSubmitCalls = 0
        backend.focusedElementHandler = { _ in
            failSubmitCalls += 1
            if failSubmitCalls <= 3 {
                return AXReadResult(value: textArea.handle, errorCode: AXError.success.rawValue)
            }
            return AXReadResult(value: nil, errorCode: AXError.noValue.rawValue)
        }
        let poster2 = FakeEventPoster()
        let injector2 = TextInjector(prober: prober, pasteboard: pb, poster: poster2, clock: clock)
        let unconfirmedSubmit = await injector2.deliver(text: "送出前持續讀不到", to: snap, submitReturn: true, isCancelled: { false })
        XCTAssertEqual(unconfirmedSubmit, .partialOrUnconfirmed(preservedText: "送出前持續讀不到"))
        XCTAssertEqual(poster2.commandVCount, 1)
        XCTAssertEqual(poster2.returnCount, 0, "Must NEVER press Return when post-paste focus remains unreadable")
    }

    // Requirements 3, 5, 7: Coordinator displays "正在確認輸入框" while waiting, stops silently on user click/key,
    // and enforces post-polish focus checkpoint preserving polished text when cursor moves during polish.
    @MainActor
    func testCoordinatorShowsWaitingTitleAbortsOnUserInputAndChecksPostPolishFocus() async throws {
        final class WaitingControllableProber: TargetProbing, @unchecked Sendable {
            private let lock = NSLock()
            var waitContinuation: CheckedContinuation<Result<TargetSnapshot, TargetCaptureFailure>, Never>?
            var triggerWaitingCallback = true
            var immediateCapture: Result<TargetSnapshot, TargetCaptureFailure>?
            var focusByPhase: [FocusProbePhase: TargetCheckState] = [:]
            var calledPhases: [FocusProbePhase] = []

            func captureInitialTarget() async -> Result<TargetSnapshot, TargetCaptureFailure> {
                immediateCapture ?? .failure(.nonEditableOrMissingElement)
            }

            func captureInitialTarget(
                onWaitingForFocus: @escaping @Sendable () -> Void,
                isInterrupted: @escaping @Sendable () -> Bool
            ) async -> Result<TargetSnapshot, TargetCaptureFailure> {
                if let immediate = lock.withLock({ immediateCapture }) {
                    return immediate
                }
                if lock.withLock({ triggerWaitingCallback }) {
                    onWaitingForFocus()
                }
                return await withTaskCancellationHandler {
                    await withCheckedContinuation { cont in
                        lock.withLock { waitContinuation = cont }
                    }
                } onCancel: {
                    let cont = lock.withLock { () -> CheckedContinuation<Result<TargetSnapshot, TargetCaptureFailure>, Never>? in
                        let c = waitContinuation
                        waitContinuation = nil
                        return c
                    }
                    cont?.resume(returning: .failure(.interruptedByUser))
                }
            }

            func verifyFocus(
                against snapshot: TargetSnapshot,
                expectedSelection: UTF16Range?,
                allowUnchangedOriginalSelection: Bool
            ) async -> TargetCheckState {
                .same(selection: expectedSelection)
            }

            func verifyFocus(
                against snapshot: TargetSnapshot,
                expectedSelection: UTF16Range?,
                allowUnchangedOriginalSelection: Bool,
                phase: FocusProbePhase
            ) async -> TargetCheckState {
                lock.withLock {
                    calledPhases.append(phase)
                    return focusByPhase[phase] ?? .same(selection: expectedSelection)
                }
            }

            func readbackSample(for snapshot: TargetSnapshot, expectedRange: UTF16Range?) async -> TargetReadbackSample {
                TargetReadbackSample(checkState: .same(selection: nil), selection: nil, stringAtExpectedRange: nil, fullValue: nil)
            }

            func arePhysicalModifiersPressed() -> Bool { false }
            func isTargetStillAuthorized(bundleID: String) -> Bool { true }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("coord-focus-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let modelURL = dir.appendingPathComponent("nano.gguf")
        let data = Data("GGUF-READY".utf8)
        try data.write(to: modelURL)
        let modelStore = ModelStore(
            modelFileURL: modelURL,
            expectedBytes: Int64(data.count),
            expectedSHA256: "0",
            diskChecker: MockDiskChecker(bytes: 1_000_000_000)
        )

        let settingsURL = dir.appendingPathComponent("settings.json")
        let settingsStore = SettingsStore(fileURL: settingsURL)
        settingsStore.update {
            $0.polisher = .openRouter
            $0.cloudConsentVersion = AppMetadata.currentCloudConsentVersion
            $0.openRouterModelConfirmed = true
            $0.submitOnEnter = true
        }

        let audio = FakeAudioCapture()
        let worker = FakeNanoWorker()
        worker.nextResponse = NanoWorkerResponse(requestID: 1, status: .ok, text: "原始語音")
        let polisher = DelayedPolisher(delayNs: 20_000_000, result: PolishResult(adoptedCandidate: true, text: "潤飾後的完整句子。"))
        let prober = WaitingControllableProber()
        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
        let poster = FakeEventPoster()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster)

        let coord = DictationCoordinator(
            settingsStore: settingsStore,
            modelStore: modelStore,
            nanoWorker: worker,
            appleSpeech: FakeAppleSpeech(),
            audioCapture: audio,
            targetProber: prober,
            textInjector: injector,
            openRouterPolisher: polisher,
            applePolisher: polisher,
            recentTextStore: RecentTextStore()
        )

        // Part 1: Waiting shows "正在確認輸入框", and user click/key aborts silently back to .idle!
        coord.startExternalDictation()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(coord.uiState.phase, .preparing)
        XCTAssertEqual(coord.uiState.statusTitle, "正在確認輸入框")
        XCTAssertEqual(audio.startCount, 0)

        coord.handleUserInteractionDuringFocusWait()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(coord.uiState.phase, .idle, "User interaction during wait must stop silently without error toast")
        XCTAssertEqual(audio.startCount, 0)

        // Part 2: Focus changes AFTER AI polish -> preserves polished text and NEVER pastes or submits!
        let snap = TargetSnapshot(
            pid: 4242,
            bundleID: "com.example.electron.editor",
            windowIdentity: AnyHashable("win-1"),
            elementIdentity: AnyHashable("el-1"),
            role: "AXTextArea",
            initialSelection: UTF16Range(location: 0, length: 0),
            providedSelectionAtStart: true,
            initialValue: ""
        )
        prober.immediateCapture = .success(snap)
        prober.focusByPhase = [
            .afterTranscription: .same(selection: snap.initialSelection),
            .afterPolish: .changed
        ]

        coord.startExternalDictation()
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(coord.uiState.phase, .listening)

        coord.handleGestureAction(.finishAndSubmit)
        try await Task.sleep(nanoseconds: 140_000_000)

        XCTAssertTrue(prober.calledPhases.contains(.afterTranscription))
        XCTAssertTrue(prober.calledPhases.contains(.afterPolish))
        XCTAssertEqual(coord.uiState.phase, .notice)
        XCTAssertEqual(coord.uiState.noticeMessage, "輸入位置已變更，文字已保留。")
        XCTAssertEqual(coord.uiState.noticePreservedText, "潤飾後的完整句子。")
        XCTAssertEqual(poster.commandVCount, 0)
        XCTAssertEqual(poster.returnCount, 0)
    }

    // Requirement 9: Diagnostic logger writes valid JSONL metadata and NEVER logs user text contents.
    func testFocusDiagnosticsLoggerNeverLogsUserText() async throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("focus-diag-\(UUID().uuidString)")
            .appendingPathComponent("focus-diagnostics.log")
        let fileLogger = FocusDiagnosticsLogger(logFileURL: logURL)
        let clock = AdvancingTestClock()
        let backend = MockAXBackend()

        let secretValue = "CONFIDENTIAL_DRAFT_TEXT_DO_NOT_LOG_12345"
        let secretSelected = "SECRET_HIGHLIGHTED_PASSWORD_OR_NOTE"
        let textArea = MockAXBackend.ElementSpec(
            id: "secret-el",
            pid: 4242,
            role: "AXTextArea",
            selection: UTF16Range(location: 3, length: 6),
            value: secretValue,
            selectedText: secretSelected
        )
        backend.register(textArea)
        backend.focusedElementHandler = { _ in
            AXReadResult(value: textArea.handle, errorCode: AXError.success.rawValue)
        }

        let prober = SystemTargetProber(
            isBundleAllowed: { _ in true },
            clock: clock,
            backend: backend,
            diagnostics: fileLogger
        )

        let res = await prober.captureInitialTarget(onWaitingForFocus: {}, isInterrupted: { false })
        guard case .success(let snap) = res else {
            return XCTFail("Expected capture success")
        }
        _ = await prober.verifyFocus(
            against: snap,
            expectedSelection: snap.initialSelection,
            allowUnchangedOriginalSelection: true,
            phase: .afterTranscription
        )

        fileLogger.flushSync()
        let rawLog = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertFalse(rawLog.isEmpty)
        XCTAssertFalse(rawLog.contains(secretValue), "Diagnostic log MUST NEVER contain AXValue user text")
        XCTAssertFalse(rawLog.contains(secretSelected), "Diagnostic log MUST NEVER contain AXSelectedText user text")

        let lines = rawLog.split(separator: "\n")
        XCTAssertGreaterThanOrEqual(lines.count, 1)
        let decoded = try JSONDecoder().decode(FocusDiagnosticEvent.self, from: Data(lines[0].utf8))
        XCTAssertEqual(decoded.phase, .initial)
        XCTAssertEqual(decoded.bundleID, "com.example.electron.editor")
        XCTAssertEqual(decoded.outcome, "fast_hit")
        XCTAssertEqual(decoded.role, "AXTextArea")
        XCTAssertEqual(decoded.hasSelection, true)
    }
}
