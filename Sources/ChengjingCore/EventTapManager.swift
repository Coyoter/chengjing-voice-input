import Foundation
import CoreGraphics

/// Manages macOS CGEventTap lifecycle for either global session scope or scoped PID scope (Spec §10, §11).
public final class EventTapManager: @unchecked Sendable {
    public enum TapMode: Equatable, Sendable {
        case none
        case global
        case pid(pid_t)
    }

    private let lock = NSLock()
    private let detector: GestureDetector
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var currentMode: TapMode = .none
    private var currentHealth: EventTapHealth = .inactive
    private var phaseProvider: () -> GestureSessionPhase = { .idle }
    private var actionHandler: (GestureAction) -> Void = { _ in }
    private var tapDisabledHandler: () -> Void = {}
    private var userInteractionHandler: () -> Void = {}
    private var consecutiveDisableCount = 0

    public init(detector: GestureDetector) {
        self.detector = detector
    }

    deinit {
        tearDown()
    }

    public func configure(
        phaseProvider: @escaping () -> GestureSessionPhase,
        actionHandler: @escaping (GestureAction) -> Void,
        tapDisabledHandler: @escaping () -> Void,
        userInteractionHandler: @escaping () -> Void = {}
    ) {
        lock.lock()
        self.phaseProvider = phaseProvider
        self.actionHandler = actionHandler
        self.tapDisabledHandler = tapDisabledHandler
        self.userInteractionHandler = userInteractionHandler
        lock.unlock()
    }

    public var health: EventTapHealth {
        lock.lock()
        defer { lock.unlock() }
        return currentHealth
    }

    public var mode: TapMode {
        lock.lock()
        defer { lock.unlock() }
        return currentMode
    }

    /// Reconciles active event tap against current cross-app authorization scope.
    /// Does not recreate tap if desired mode already matches and tap is enabled (Spec §11.6).
    @discardableResult
    public func reconcile(
        scope: CrossAppAuthorizationScope,
        forceRecreate: Bool = false
    ) -> EventTapHealth {
        let desiredMode: TapMode
        switch scope {
        case .none, .scopedWaitingForAllowedApp:
            desiredMode = .none
        case .globalAllApps:
            desiredMode = .global
        case .scopedCurrentAppAllowed(_, let pid):
            desiredMode = .pid(pid)
        }

        lock.lock()
        if !forceRecreate && currentMode == desiredMode {
            if desiredMode == .none {
                let h = currentHealth
                lock.unlock()
                return h
            }
            if let existingTap = tap, CGEvent.tapIsEnabled(tap: existingTap) {
                let h = currentHealth
                lock.unlock()
                return h
            }
        }
        lock.unlock()

        tearDown()
        detector.resetGestureState(clearSuppressedKeys: true)

        guard desiredMode != .none else {
            lock.lock()
            currentMode = .none
            currentHealth = .inactive
            lock.unlock()
            return .inactive
        }

        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let createdTap: CFMachPort?
        switch desiredMode {
        case .global:
            createdTap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: Self.eventTapCallback,
                userInfo: userInfo
            )
        case .pid(let pid):
            createdTap = CGEvent.tapCreateForPid(
                pid: pid,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: Self.eventTapCallback,
                userInfo: userInfo
            )
        case .none:
            createdTap = nil
        }

        guard let port = createdTap,
              let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            // Distinguish missing Input Monitoring (global only) from general tap failure.
            // Never escalate scoped denial into global input monitoring request (Spec §11).
            let failedHealth: EventTapHealth
            if desiredMode == .global && !CGPreflightListenEventAccess() {
                failedHealth = .needsInputMonitoring
            } else {
                failedHealth = .failedToCreate
            }
            lock.lock()
            currentMode = .none
            currentHealth = failedHealth
            lock.unlock()
            return failedHealth
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)

        let verifiedEnabled = CGEvent.tapIsEnabled(tap: port)
        guard verifiedEnabled else {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFMachPortInvalidate(port)
            lock.lock()
            currentMode = .none
            currentHealth = .failedToCreate
            lock.unlock()
            return .failedToCreate
        }

        let newHealth: EventTapHealth
        switch desiredMode {
        case .global: newHealth = .activeGlobal
        case .pid(let pid): newHealth = .activeForPID(pid)
        case .none: newHealth = .inactive
        }

        lock.lock()
        tap = port
        runLoopSource = source
        currentMode = desiredMode
        currentHealth = newHealth
        consecutiveDisableCount = 0
        lock.unlock()

        return newHealth
    }

    public func tearDown() {
        lock.lock()
        let port = tap
        let source = runLoopSource
        tap = nil
        runLoopSource = nil
        currentMode = .none
        currentHealth = .inactive
        lock.unlock()

        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
    }

    private func handleEvent(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            _ = detector.process(
                GestureInputEvent(kind: .tapDisabled, timestamp: ProcessInfo.processInfo.systemUptime),
                phase: phaseProvider()
            )
            lock.lock()
            consecutiveDisableCount += 1
            let shouldReenable = consecutiveDisableCount <= 3 && type == .tapDisabledByTimeout
            let activePort = tap
            let handler = tapDisabledHandler
            lock.unlock()

            if shouldReenable, let activePort {
                CGEvent.tapEnable(tap: activePort, enable: true)
            } else {
                DispatchQueue.main.async {
                    handler()
                }
            }
            return Unmanaged.passUnretained(event)
        }

        let userData = event.getIntegerValueField(.eventSourceUserData)
        if userData == AppMetadata.selfEventMarker {
            return Unmanaged.passUnretained(event)
        }

        let inputKind: GestureInputEvent.Kind
        switch type {
        case .flagsChanged:
            inputKind = .flagsChanged
        case .keyDown:
            inputKind = .keyDown
        case .keyUp:
            inputKind = .keyUp
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            inputKind = .mouseDown
        default:
            return Unmanaged.passUnretained(event)
        }

        // Healthy events flowing again reset the transient timeout counter so sporadic
        // timeouts spread across hours do not falsely trigger permission-revoked handling.
        lock.lock()
        if consecutiveDisableCount != 0 {
            consecutiveDisableCount = 0
        }
        lock.unlock()

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let rawFlags = event.flags.rawValue
        let timestamp = ProcessInfo.processInfo.systemUptime

        let phase = phaseProvider()
        let decision = detector.process(
            GestureInputEvent(
                kind: inputKind,
                keyCode: keyCode,
                rawFlags: rawFlags,
                isAutoRepeat: isRepeat,
                timestamp: timestamp,
                userData: userData
            ),
            phase: phase
        )

        if let action = decision.action {
            let callback = actionHandler
            DispatchQueue.main.async {
                callback(action)
            }
        } else if phase == .preparing && (inputKind == .mouseDown || inputKind == .keyDown) {
            lock.lock()
            let interactionCallback = userInteractionHandler
            lock.unlock()
            DispatchQueue.main.async {
                interactionCallback()
            }
        }

        return decision.suppressEvent ? nil : Unmanaged.passUnretained(event)
    }

    private static let eventTapCallback: CGEventTapCallBack = { proxy, type, event, userInfo in
        guard let userInfo else {
            return Unmanaged.passUnretained(event)
        }
        let manager = Unmanaged<EventTapManager>.fromOpaque(userInfo).takeUnretainedValue()
        return manager.handleEvent(proxy: proxy, type: type, event: event)
    }
}
