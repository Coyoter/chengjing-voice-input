import Foundation
import CoreGraphics

public enum GestureSessionPhase: Equatable, Sendable {
    case idle
    case preparing
    case listening
    case finishing
    case polishing
    case inserting
    case notice

    public var isBusy: Bool {
        switch self {
        case .preparing, .listening, .finishing, .polishing, .inserting:
            return true
        case .idle, .notice:
            return false
        }
    }
}

public enum GestureAction: Equatable, Sendable {
    case startDictation
    case finishAndSubmit
    case finishInsertOnly
    case cancel
}

public struct GestureDecision: Equatable, Sendable {
    public let suppressEvent: Bool
    public let action: GestureAction?

    public static let passThrough = GestureDecision(suppressEvent: false, action: nil)
    public static func suppress(_ action: GestureAction? = nil) -> GestureDecision {
        GestureDecision(suppressEvent: true, action: action)
    }
    public static func emit(_ action: GestureAction) -> GestureDecision {
        GestureDecision(suppressEvent: false, action: action)
    }
}

public struct GestureInputEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case flagsChanged
        case keyDown
        case keyUp
        case mouseDown
        case tapDisabled
    }

    public let kind: Kind
    public let keyCode: UInt16
    public let rawFlags: UInt64
    public let isAutoRepeat: Bool
    public let timestamp: TimeInterval
    public let userData: Int64

    public init(
        kind: Kind,
        keyCode: UInt16 = 0,
        rawFlags: UInt64 = 0,
        isAutoRepeat: Bool = false,
        timestamp: TimeInterval,
        userData: Int64 = 0
    ) {
        self.kind = kind
        self.keyCode = keyCode
        self.rawFlags = rawFlags
        self.isAutoRepeat = isAutoRepeat
        self.timestamp = timestamp
        self.userData = userData
    }
}

/// Deterministic, pure state machine for Command double-tap and Enter/Esc interception (Spec §10).
public final class GestureDetector: @unchecked Sendable {
    public static let maxHoldSeconds: TimeInterval = 0.310
    public static let maxGapSeconds: TimeInterval = 0.360

    public static let keyCodeLeftCommand: UInt16 = 55
    public static let keyCodeRightCommand: UInt16 = 54
    public static let keyCodeReturn: UInt16 = 36
    public static let keyCodeKeypadEnter: UInt16 = 76
    public static let keyCodeEscape: UInt16 = 53

    // Standard CGEventFlags masks
    public static let maskCommand: UInt64 = CGEventFlags.maskCommand.rawValue
    public static let maskShift: UInt64 = CGEventFlags.maskShift.rawValue
    public static let maskAlternate: UInt64 = CGEventFlags.maskAlternate.rawValue
    public static let maskControl: UInt64 = CGEventFlags.maskControl.rawValue
    public static let maskSecondaryFn: UInt64 = CGEventFlags.maskSecondaryFn.rawValue
    public static let maskOtherModifiers: UInt64 = maskShift | maskAlternate | maskControl | maskSecondaryFn

    // Device-dependent left/right Command masks from IOLLEvent.h
    public static let deviceLeftCommandMask: UInt64 = 0x0000_0008
    public static let deviceRightCommandMask: UInt64 = 0x0000_0010

    private enum TapState: Equatable {
        case idle
        case firstDown(downAt: TimeInterval)
        case firstUp(upAt: TimeInterval)
        case secondDown(downAt: TimeInterval)
    }

    private let lock = NSLock()
    private var targetSide: CommandSidePreference
    private var tapState: TapState = .idle
    private var suppressedKeyCodes: Set<UInt16> = []
    private var submittedEnterInCurrentListening = false

    public init(targetSide: CommandSidePreference = .right) {
        self.targetSide = targetSide
    }

    public func setTargetSide(_ side: CommandSidePreference) {
        lock.lock()
        if targetSide != side {
            targetSide = side
            tapState = .idle
        }
        lock.unlock()
    }

    public func resetGestureState(clearSuppressedKeys: Bool = false) {
        lock.lock()
        tapState = .idle
        submittedEnterInCurrentListening = false
        if clearSuppressedKeys {
            suppressedKeyCodes.removeAll()
        }
        lock.unlock()
    }

    public func onPhaseChanged(to phase: GestureSessionPhase) {
        lock.lock()
        if phase == .idle || phase == .notice {
            submittedEnterInCurrentListening = false
            // Keep suppressedKeyCodes until matching keyUp arrives so we don't leak orphan keyUp,
            // or clear only when tap is disabled.
        } else if phase == .listening {
            submittedEnterInCurrentListening = false
        }
        lock.unlock()
    }

    public func process(_ event: GestureInputEvent, phase: GestureSessionPhase) -> GestureDecision {
        lock.lock()
        defer { lock.unlock() }

        // Always pass through self-generated events (e.g. Command+V or Return from TextInjector).
        if event.userData == AppMetadata.selfEventMarker {
            return .passThrough
        }

        switch event.kind {
        case .tapDisabled:
            tapState = .idle
            suppressedKeyCodes.removeAll()
            submittedEnterInCurrentListening = false
            return .passThrough

        case .mouseDown:
            tapState = .idle
            return .passThrough

        case .keyDown:
            tapState = .idle
            return handleKeyDown(event, phase: phase)

        case .keyUp:
            if suppressedKeyCodes.remove(event.keyCode) != nil {
                return .suppress()
            }
            // During post-listening busy phases, suppress stray unmodified Enter keyUp too.
            if (event.keyCode == Self.keyCodeReturn || event.keyCode == Self.keyCodeKeypadEnter),
               (phase == .finishing || phase == .polishing || phase == .inserting),
               (event.rawFlags & (Self.maskCommand | Self.maskOtherModifiers)) == 0 {
                return .suppress()
            }
            return .passThrough

        case .flagsChanged:
            return handleFlagsChanged(event, phase: phase)
        }
    }

    private func handleKeyDown(_ event: GestureInputEvent, phase: GestureSessionPhase) -> GestureDecision {
        let hasAnyModifier = (event.rawFlags & (Self.maskCommand | Self.maskOtherModifiers)) != 0

        if event.keyCode == Self.keyCodeEscape {
            if phase.isBusy {
                suppressedKeyCodes.insert(event.keyCode)
                if event.isAutoRepeat {
                    return .suppress()
                }
                return .suppress(.cancel)
            }
            return .passThrough
        }

        let isEnter = event.keyCode == Self.keyCodeReturn || event.keyCode == Self.keyCodeKeypadEnter
        if isEnter && !hasAnyModifier {
            switch phase {
            case .idle, .notice:
                return .passThrough

            case .preparing:
                suppressedKeyCodes.insert(event.keyCode)
                if event.isAutoRepeat {
                    return .suppress()
                }
                return .suppress(.cancel)

            case .listening:
                suppressedKeyCodes.insert(event.keyCode)
                if event.isAutoRepeat || submittedEnterInCurrentListening {
                    return .suppress()
                }
                submittedEnterInCurrentListening = true
                return .suppress(.finishAndSubmit)

            case .finishing, .polishing, .inserting:
                suppressedKeyCodes.insert(event.keyCode)
                return .suppress()
            }
        }

        return .passThrough
    }

    private func handleFlagsChanged(_ event: GestureInputEvent, phase: GestureSessionPhase) -> GestureDecision {
        let otherModifiersActive = (event.rawFlags & Self.maskOtherModifiers) != 0
        if otherModifiersActive {
            tapState = .idle
            return .passThrough
        }

        // Check simultaneous left+right Command via device-dependent flags if present.
        let bothCommandsDown =
            (event.rawFlags & Self.deviceLeftCommandMask) != 0 &&
            (event.rawFlags & Self.deviceRightCommandMask) != 0
        if bothCommandsDown {
            tapState = .idle
            return .passThrough
        }

        // Any other modifier key (opposite Command, Shift, Option, Control, Fn) interrupts partial tap state.
        if event.keyCode != targetSide.keyCode {
            tapState = .idle
            return .passThrough
        }

        let isCommandPressed = isTargetCommandDown(flags: event.rawFlags, side: targetSide)
        let now = event.timestamp

        switch tapState {
        case .idle:
            if isCommandPressed {
                tapState = .firstDown(downAt: now)
            }
            return .passThrough

        case .firstDown(let downAt):
            let dt = now - downAt
            if isCommandPressed {
                // Duplicate press anomaly -> reset.
                tapState = .idle
                return .passThrough
            }
            // Key released.
            if dt >= 0 && dt <= Self.maxHoldSeconds + 1e-9 {
                tapState = .firstUp(upAt: now)
            } else {
                tapState = .idle
            }
            return .passThrough

        case .firstUp(let upAt):
            let gap = now - upAt
            if !isCommandPressed {
                tapState = .idle
                return .passThrough
            }
            if gap >= 0 && gap <= Self.maxGapSeconds + 1e-9 {
                tapState = .secondDown(downAt: now)
            } else {
                // Gap exceeded -> treat as fresh firstDown of a new attempt.
                tapState = .firstDown(downAt: now)
            }
            return .passThrough

        case .secondDown(let downAt):
            let dt = now - downAt
            tapState = .idle
            if isCommandPressed {
                // Duplicate press anomaly -> reset.
                return .passThrough
            }
            guard dt >= 0 && dt <= Self.maxHoldSeconds + 1e-9 else {
                return .passThrough
            }

            switch phase {
            case .idle, .notice:
                return .emit(.startDictation)
            case .listening:
                return .emit(.finishInsertOnly)
            case .preparing, .finishing, .polishing, .inserting:
                // Never re-enter during busy non-listening phases.
                return .passThrough
            }
        }
    }

    private func isTargetCommandDown(flags: UInt64, side: CommandSidePreference) -> Bool {
        let deviceMask = side == .left ? Self.deviceLeftCommandMask : Self.deviceRightCommandMask
        let anyDeviceCmdBit = (flags & (Self.deviceLeftCommandMask | Self.deviceRightCommandMask)) != 0
        if anyDeviceCmdBit {
            return (flags & deviceMask) != 0
        }
        return (flags & Self.maskCommand) != 0
    }
}
