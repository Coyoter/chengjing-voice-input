import Foundation
import AppKit
import CoreGraphics
import ApplicationServices

public enum PasteboardSnapshotEligibility: Equatable, Sendable {
    case eligible(PasteboardSnapshot)
    case bypassToDirectTyping(reason: String)
}

public struct PasteboardSnapshot: Equatable, Sendable {
    public let changeCount: Int
    public let isEmpty: Bool
    /// Preserves raw bytes for every allowed plain-text pasteboard type (Spec §18.2).
    public let rawEntries: [String: Data]

    public init(changeCount: Int, isEmpty: Bool, rawEntries: [String: Data]) {
        self.changeCount = changeCount
        self.isEmpty = isEmpty
        self.rawEntries = rawEntries
    }
}

public protocol PasteboardControlling: Sendable {
    func currentChangeCount() -> Int
    func capturePlainTextSnapshotIfEligible(
        maxBytes: Int,
        timeoutSeconds: TimeInterval
    ) async -> PasteboardSnapshotEligibility
    /// Writes string once with currentHostOnly if changeCount hasn't moved; returns new held changeCount.
    func writeTemporaryPlainText(_ text: String, expectedChangeCount: Int) -> Int?
    /// Overwrites general pasteboard with plain text WITHOUT reading existing contents (used when clipboard
    /// holds un-snapshotable Office/image data so zero bytes of old payload are ever read into memory).
    func writePlainTextWithoutSnapshot(_ text: String) -> Int?
    /// Same as above, but refuses to overwrite when `expectedChangeCount` is provided and no longer matches.
    func writePlainTextWithoutSnapshot(_ text: String, expectedChangeCount: Int?) -> Int?
    /// Restores previous snapshot ONLY if pasteboard changeCount still equals heldChangeCount.
    func restoreIfStillHolding(_ snapshot: PasteboardSnapshot, heldChangeCount: Int) -> Bool
    /// Explicit user copy action (e.g. menu bar or HUD Copy button): replaces pasteboard with no auto-restore.
    func copyExplicitUserText(_ text: String)
}

public extension PasteboardControlling {
    func writePlainTextWithoutSnapshot(_ text: String) -> Int? {
        writeTemporaryPlainText(text, expectedChangeCount: currentChangeCount())
    }

    func writePlainTextWithoutSnapshot(_ text: String, expectedChangeCount: Int?) -> Int? {
        if let expectedChangeCount, currentChangeCount() != expectedChangeCount {
            return nil
        }
        return writePlainTextWithoutSnapshot(text)
    }
}

public protocol EventPosting: Sendable {
    func postCommandV(to pid: pid_t) -> Bool
    func postUnicodeBatch(_ utf16Units: [UniChar], to pid: pid_t) -> Bool
    func postReturnKey(to pid: pid_t) -> Bool
}

public enum InsertionOutcome: Equatable, Sendable {
    case insertedAndSubmitted
    case insertedOnly
    case focusChanged(preservedText: String)
    case targetRejectedOrProtected(preservedText: String)
    case modifiersHeld(preservedText: String)
    case clipboardChanged(preservedText: String)
    case textNotReceived(preservedText: String)
    case textDisappeared(preservedText: String)
    case partialOrUnconfirmed(preservedText: String)
    case cancelled
}

/// Real macOS NSPasteboard adapter implementing strict lightweight UTI allowlist snapshotting.
/// NEVER calls `data(forType:)` on images, videos, Office (`com.microsoft.*`), Adobe, iWork, or unknown
/// lazy-promise types so 500 MB Office / 20 GB image clipboards can never freeze or bloat memory.
public final class SystemPasteboardController: PasteboardControlling, @unchecked Sendable {
    public static let allowedPlainTextTypes: Set<String> = [
        NSPasteboard.PasteboardType.string.rawValue,
        "public.utf16-plain-text",
        "public.utf16-external-plain-text",
        NSPasteboard.PasteboardType.html.rawValue,
        NSPasteboard.PasteboardType.rtf.rawValue,
        NSPasteboard.PasteboardType.URL.rawValue,
        "public.url-name",
        NSPasteboard.PasteboardType.fileURL.rawValue,
        "org.chromium.web-custom-data",
        "org.chromium.source-url"
    ]

    private let readQueue = DispatchQueue(label: "local.chengjing.pasteboard.read", qos: .userInitiated)
    private let lock = NSLock()
    private var skippedChangeCounts: Set<Int> = []
    private var isReadInFlight = false
    private let osVersion: OSVersionInfo

    public init(osVersion: OSVersionInfo = .current) {
        self.osVersion = osVersion
    }

    public func currentChangeCount() -> Int {
        NSPasteboard.general.changeCount
    }

    public func capturePlainTextSnapshotIfEligible(
        maxBytes: Int = 24_000_000,
        timeoutSeconds: TimeInterval = 0.180
    ) async -> PasteboardSnapshotEligibility {
        let pb = NSPasteboard.general

        // macOS 15.4+: skip Path A immediately if pasteboard accessBehavior is ask or alwaysDeny (Spec §18.2).
        if osVersion.supportsPasteboardAccessBehavior {
            if #available(macOS 15.4, *) {
                let behavior = pb.accessBehavior
                if behavior == .ask || behavior == .alwaysDeny {
                    return .bypassToDirectTyping(reason: "access_behavior_restricted")
                }
            }
        }

        let initialChangeCount = pb.changeCount
        let alreadySkipped = lock.withLock { skippedChangeCounts.contains(initialChangeCount) }
        if alreadySkipped {
            return .bypassToDirectTyping(reason: "previously_skipped_changecount")
        }

        // Prevent piling up unbounded blocked reads on readQueue if a prior source stalled.
        let acquiredReader = lock.withLock { () -> Bool in
            if isReadInFlight { return false }
            isReadInFlight = true
            return true
        }
        guard acquiredReader else {
            markSkipped(initialChangeCount)
            return .bypassToDirectTyping(reason: "snapshot_reader_busy")
        }

        // Fast inspection of item count and UTI types WITHOUT resolving data payloads.
        let items = pb.pasteboardItems ?? []
        if items.isEmpty {
            lock.withLock { isReadInFlight = false }
            return .eligible(PasteboardSnapshot(changeCount: initialChangeCount, isEmpty: true, rawEntries: [:]))
        }
        if items.count > 1 {
            lock.withLock { isReadInFlight = false }
            markSkipped(initialChangeCount)
            return .bypassToDirectTyping(reason: "multiple_items")
        }
        let itemTypes = Set(items[0].types.map(\.rawValue))
        if itemTypes.isEmpty {
            lock.withLock { isReadInFlight = false }
            return .eligible(PasteboardSnapshot(changeCount: initialChangeCount, isEmpty: true, rawEntries: [:]))
        }
        if !itemTypes.isSubset(of: Self.allowedPlainTextTypes) {
            lock.withLock { isReadInFlight = false }
            markSkipped(initialChangeCount)
            return .bypassToDirectTyping(reason: "composite_or_non_plain_text")
        }

        // Reject lazy/promised/sender-only flavors before calling `data(forType:)` so deferred
        // payloads (large editors, remote/cross-device clipboards, Office bridges) never materialize.
        if Self.clipboardHasPromisedOrSenderOnlyFlavors() {
            lock.withLock { isReadInFlight = false }
            markSkipped(initialChangeCount)
            return .bypassToDirectTyping(reason: "promised_or_deferred_flavor")
        }

        // Hard 180 ms timeout: returns IMMEDIATELY when deadline fires even if readQueue is still stalled.
        let readResult: PasteboardSnapshotEligibility = await AsyncTimeout.runValue(
            seconds: timeoutSeconds,
            timeoutFallback: {
                .bypassToDirectTyping(reason: "snapshot_timeout")
            },
            onTimeout: { [weak self] in
                self?.markSkipped(initialChangeCount)
            },
            operation: { [weak self, readQueue] in
                await withCheckedContinuation { continuation in
                    readQueue.async {
                        defer {
                            self?.lock.withLock {
                                self?.isReadInFlight = false
                            }
                        }
                        let result: PasteboardSnapshotEligibility = autoreleasepool {
                            let pbInner = NSPasteboard.general
                            guard pbInner.changeCount == initialChangeCount,
                                  let currentItems = pbInner.pasteboardItems,
                                  currentItems.count == 1 else {
                                return .bypassToDirectTyping(reason: "changed_during_read")
                            }
                            if Self.clipboardHasPromisedOrSenderOnlyFlavors() {
                                return .bypassToDirectTyping(reason: "promised_or_deferred_flavor")
                            }
                            let item = currentItems[0]
                            var entries: [String: Data] = [:]
                            var totalBytes = 0
                            for t in item.types {
                                if !Self.allowedPlainTextTypes.contains(t.rawValue) {
                                    return .bypassToDirectTyping(reason: "unexpected_type")
                                }
                                let chunkOpt: Data? = autoreleasepool { item.data(forType: t) }
                                if let data = chunkOpt {
                                    totalBytes += data.count
                                    if totalBytes > maxBytes {
                                        return .bypassToDirectTyping(reason: "exceeded_max_bytes")
                                    }
                                    entries[t.rawValue] = data
                                }
                            }
                            guard pbInner.changeCount == initialChangeCount else {
                                return .bypassToDirectTyping(reason: "changed_after_read")
                            }
                            return .eligible(PasteboardSnapshot(
                                changeCount: initialChangeCount,
                                isEmpty: entries.isEmpty,
                                rawEntries: entries
                            ))
                        }
                        continuation.resume(returning: result)
                    }
                }
            }
        )

        if case .bypassToDirectTyping = readResult {
            markSkipped(initialChangeCount)
        }
        return readResult
    }

    /// Uses Carbon Pasteboard flavor flags (metadata only, zero data read) to detect lazy/promised
    /// or sender-only representations that could stall or allocate hundreds of MB when read.
    private static func clipboardHasPromisedOrSenderOnlyFlavors() -> Bool {
        var pbRef: Pasteboard?
        let createErr = PasteboardCreate("com.apple.pasteboard.clipboard" as CFString, &pbRef)
        guard createErr == noErr, let pb = pbRef else {
            return false
        }
        _ = PasteboardSynchronize(pb)
        var itemCount: Int = 0
        guard PasteboardGetItemCount(pb, &itemCount) == noErr, itemCount == 1 else {
            return itemCount > 1
        }
        var itemID: PasteboardItemID?
        guard PasteboardGetItemIdentifier(pb, 1, &itemID) == noErr, let itemID else {
            return false
        }
        var flavorsRef: CFArray?
        guard PasteboardCopyItemFlavors(pb, itemID, &flavorsRef) == noErr,
              let flavors = flavorsRef as? [CFString] else {
            return false
        }
        // kPasteboardFlavorSenderOnly = (1 << 0), kPasteboardFlavorPromised = (1 << 9)
        let riskyMask: PasteboardFlavorFlags = [
            PasteboardFlavorFlags(rawValue: 1 << 0),
            PasteboardFlavorFlags(rawValue: 1 << 9)
        ]
        for flavor in flavors {
            var flags: PasteboardFlavorFlags = []
            if PasteboardGetItemFlavorFlags(pb, itemID, flavor, &flags) == noErr {
                if !flags.intersection(riskyMask).isEmpty {
                    return true
                }
            }
        }
        return false
    }

    public func writeTemporaryPlainText(_ text: String, expectedChangeCount: Int) -> Int? {
        let pb = NSPasteboard.general
        guard pb.changeCount == expectedChangeCount else { return nil }
        _ = pb.prepareForNewContents(with: .currentHostOnly)
        guard pb.setString(text, forType: .string) else { return nil }
        return pb.changeCount
    }

    public func writePlainTextWithoutSnapshot(_ text: String) -> Int? {
        let pb = NSPasteboard.general
        _ = pb.prepareForNewContents(with: .currentHostOnly)
        guard pb.setString(text, forType: .string) else { return nil }
        return pb.changeCount
    }

    public func writePlainTextWithoutSnapshot(_ text: String, expectedChangeCount: Int?) -> Int? {
        let pb = NSPasteboard.general
        if let expectedChangeCount, pb.changeCount != expectedChangeCount {
            return nil
        }
        _ = pb.prepareForNewContents(with: .currentHostOnly)
        guard pb.setString(text, forType: .string) else { return nil }
        return pb.changeCount
    }

    public func restoreIfStillHolding(_ snapshot: PasteboardSnapshot, heldChangeCount: Int) -> Bool {
        let pb = NSPasteboard.general
        // User's newer copy ALWAYS wins (IN05).
        guard pb.changeCount == heldChangeCount else { return false }
        if snapshot.isEmpty {
            pb.clearContents()
            return true
        }
        _ = pb.prepareForNewContents(with: .currentHostOnly)
        let item = NSPasteboardItem()
        for (typeRaw, data) in snapshot.rawEntries {
            item.setData(data, forType: NSPasteboard.PasteboardType(typeRaw))
        }
        return pb.writeObjects([item])
    }

    public func copyExplicitUserText(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    private func markSkipped(_ changeCount: Int) {
        lock.lock()
        if skippedChangeCounts.count > 64 {
            skippedChangeCounts.removeAll()
        }
        skippedChangeCounts.insert(changeCount)
        lock.unlock()
    }
}

/// Real macOS CGEvent poster attaching AppMetadata.selfEventMarker and targeting exact PID (Spec §10, §18).
public final class SystemEventPoster: EventPosting, @unchecked Sendable {
    public init() {}

    public func postCommandV(to pid: pid_t) -> Bool {
        guard let source = CGEventSource(stateID: .privateState) else { return false }
        source.userData = AppMetadata.selfEventMarker

        // Virtual keyCode 9 is ANSI 'V'.
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else {
            return false
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.setIntegerValueField(.eventSourceUserData, value: AppMetadata.selfEventMarker)
        up.setIntegerValueField(.eventSourceUserData, value: AppMetadata.selfEventMarker)

        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }

    public func postUnicodeBatch(_ utf16Units: [UniChar], to pid: pid_t) -> Bool {
        guard !utf16Units.isEmpty, utf16Units.count <= 20 else { return false }
        guard let source = CGEventSource(stateID: .privateState) else { return false }
        source.userData = AppMetadata.selfEventMarker

        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
            return false
        }
        down.flags = []
        up.flags = []
        down.setIntegerValueField(.eventSourceUserData, value: AppMetadata.selfEventMarker)
        up.setIntegerValueField(.eventSourceUserData, value: AppMetadata.selfEventMarker)

        utf16Units.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: base)
            up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: base)
        }

        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }

    public func postReturnKey(to pid: pid_t) -> Bool {
        guard let source = CGEventSource(stateID: .privateState) else { return false }
        source.userData = AppMetadata.selfEventMarker

        guard let down = CGEvent(keyboardEventSource: source, virtualKey: GestureDetector.keyCodeReturn, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: GestureDetector.keyCodeReturn, keyDown: false) else {
            return false
        }
        down.flags = []
        up.flags = []
        down.setIntegerValueField(.eventSourceUserData, value: AppMetadata.selfEventMarker)
        up.setIntegerValueField(.eventSourceUserData, value: AppMetadata.selfEventMarker)

        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }
}

/// Orchestrates single-path text insertion (Path A pasteboard OR Path B Unicode batches),
/// post-write continuous stability readback (>= 180 ms), and single-use Return submission (Spec §18).
public final class TextInjector: @unchecked Sendable {
    public static let maxClipboardSnapshotBytes = 24_000_000
    public static let clipboardSnapshotTimeoutSeconds: TimeInterval = 0.180
    public static let clipboardRestoreDelaySeconds: TimeInterval = 0.600
    public static let maxUnicodeUnitsPerBatch = 20
    public static let unicodeBatchSpacingNs: UInt64 = 8_000_000 // 8 ms
    public static let modifierWaitAttempts = 10
    public static let modifierWaitStepNs: UInt64 = 50_000_000 // 50 ms

    public static let readbackScheduleMs: [UInt64] = [55, 80, 110, 145, 220, 280, 350, 400, 450]
    public static let requiredContinuousPresenceSeconds: TimeInterval = 0.180
    public static let submitSettleDelayShortNs: UInt64 = 120_000_000 // 120 ms
    public static let submitSettleDelayLongNs: UInt64 = 200_000_000 // 200 ms for >80 UTF-16 units
    public static let submitSettleDelayVeryLongNs: UInt64 = 260_000_000 // 260 ms for >500 UTF-16 units
    public static let pasteConfirmPollDelaysMs: [UInt64] = [60, 100, 160, 240]

    private struct ActiveClipboardSession {
        let originalSnapshot: PasteboardSnapshot
        let heldChangeCount: Int
        let generation: UInt64
        var restoreTask: Task<Void, Never>?
    }

    private let prober: TargetProbing
    private let pasteboard: PasteboardControlling
    private let poster: EventPosting
    private let clock: ClockProviding
    private let diagnostics: FocusDiagnosticsLogging

    private let restoreLock = NSLock()
    private var nextClipboardGeneration: UInt64 = 0
    private var activeClipboardSession: ActiveClipboardSession?

    public init(
        prober: TargetProbing,
        pasteboard: PasteboardControlling,
        poster: EventPosting,
        clock: ClockProviding = SystemClock(),
        diagnostics: FocusDiagnosticsLogging = FocusDiagnosticsLogger.shared
    ) {
        self.prober = prober
        self.pasteboard = pasteboard
        self.poster = poster
        self.clock = clock
        self.diagnostics = diagnostics
    }

    /// Immediately restores any still-owned temporary clipboard snapshot (e.g. on app quit, Spec §09).
    public func flushPendingClipboardRestoresImmediately() {
        let session = restoreLock.withLock { () -> ActiveClipboardSession? in
            let s = activeClipboardSession
            activeClipboardSession = nil
            return s
        }
        guard let session else { return }
        session.restoreTask?.cancel()
        _ = pasteboard.restoreIfStillHolding(session.originalSnapshot, heldChangeCount: session.heldChangeCount)
    }

    private func claimInheritedClipboardSessionIfStillHeld() -> (snapshot: PasteboardSnapshot, heldChangeCount: Int)? {
        let currentCC = pasteboard.currentChangeCount()
        let result = restoreLock.withLock { () -> (ActiveClipboardSession?, Bool) in
            guard let s = activeClipboardSession else { return (nil, false) }
            if currentCC == s.heldChangeCount {
                activeClipboardSession = nil
                return (s, true)
            } else {
                // User copied something newer; abandon old restore permanently.
                activeClipboardSession = nil
                return (s, false)
            }
        }
        result.0?.restoreTask?.cancel()
        if result.1, let session = result.0 {
            return (session.originalSnapshot, session.heldChangeCount)
        }
        return nil
    }

    /// Pure grapheme-safe UTF-16 batch splitter (Spec §18.2, IN08).
    /// Returns nil if any single grapheme cluster exceeds 20 UTF-16 code units.
    public static func splitGraphemeSafeUTF16Batches(_ text: String, maxUnitsPerBatch: Int = maxUnicodeUnitsPerBatch) -> [[UniChar]]? {
        var batches: [[UniChar]] = []
        var current: [UniChar] = []

        for ch in text {
            let units = Array(String(ch).utf16)
            if units.count > maxUnitsPerBatch {
                return nil
            }
            if !current.isEmpty && current.count + units.count > maxUnitsPerBatch {
                batches.append(current)
                current = []
            }
            current.append(contentsOf: units)
        }
        if !current.isEmpty {
            batches.append(current)
        }
        return batches
    }

    public func deliver(
        text: String,
        to snapshot: TargetSnapshot,
        submitReturn: Bool,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> InsertionOutcome {
        guard !isCancelled() else { return .cancelled }

        // 1. Pre-insert focus verification against initial selection.
        let preFocus = await prober.verifyFocus(
            against: snapshot,
            expectedSelection: snapshot.initialSelection,
            allowUnchangedOriginalSelection: true,
            phase: .beforePaste
        )
        guard !isCancelled() else { return .cancelled }
        switch preFocus {
        case .same:
            break
        case .changed:
            return .focusChanged(preservedText: text)
        case .protectedOrUnauthorized:
            return .targetRejectedOrProtected(preservedText: text)
        case .temporarilyUnreadable:
            return .partialOrUnconfirmed(preservedText: text)
        }

        // 2. Wait up to 10 × 50 ms for physical modifiers to be released (Spec §18.1).
        if !(await waitForModifiersReleased(isCancelled: isCancelled)) {
            return isCancelled() ? .cancelled : .modifiersHeld(preservedText: text)
        }
        guard !isCancelled() else { return .cancelled }

        // 3. Atomic single-shot delivery (NEVER fragments long dictations into 20-char fake keystrokes):
        //    - Inherit pending original clipboard snapshot across rapid consecutive dictations (P1-6).
        //    - Tier 1: Lightweight allowlisted clipboard -> snapshot -> write -> single ⌘V -> restore after 600 ms.
        //              If user copies newer content in the snapshot->write gap, NEVER overwrite it (P1-5).
        //    - Tier 2: Un-snapshotable clipboard (500 MB Office, screenshots/images, promised, .ask) ->
        //              NEVER read old payload; re-check focus/modifiers/cancel, then try atomic kAXSelectedTextAttribute (P1-9).
        //    - Tier 3: If target doesn't support AX direct write -> overwrite ONLY if changeCount didn't move
        //              during our checks -> single atomic ⌘V.
        var deliveredAtomically = false
        var deliveredViaConfirmedAXWrite = false
        var baselineChangeCountForNoSnapshot: Int?

        if let inherited = claimInheritedClipboardSessionIfStillHeld() {
            let postSnapFocus = await prober.verifyFocus(
                against: snapshot,
                expectedSelection: snapshot.initialSelection,
                allowUnchangedOriginalSelection: true,
                phase: .beforePaste
            )
            guard !isCancelled() else {
                // Re-arm restore for inherited original snapshot since we didn't paste.
                scheduleClipboardRestore(snapshot: inherited.snapshot, heldChangeCount: inherited.heldChangeCount)
                return .cancelled
            }
            guard case .same = postSnapFocus else {
                scheduleClipboardRestore(snapshot: inherited.snapshot, heldChangeCount: inherited.heldChangeCount)
                return mapFocusFailure(postSnapFocus, text: text)
            }
            guard !prober.arePhysicalModifiersPressed() else {
                scheduleClipboardRestore(snapshot: inherited.snapshot, heldChangeCount: inherited.heldChangeCount)
                return .modifiersHeld(preservedText: text)
            }

            if let heldChangeCount = pasteboard.writeTemporaryPlainText(text, expectedChangeCount: inherited.heldChangeCount) {
                guard !isCancelled() else {
                    _ = pasteboard.restoreIfStillHolding(inherited.snapshot, heldChangeCount: heldChangeCount)
                    return .cancelled
                }
                if pasteboard.currentChangeCount() == heldChangeCount && poster.postCommandV(to: snapshot.pid) {
                    scheduleClipboardRestore(snapshot: inherited.snapshot, heldChangeCount: heldChangeCount)
                    deliveredAtomically = true
                } else {
                    _ = pasteboard.restoreIfStillHolding(inherited.snapshot, heldChangeCount: heldChangeCount)
                    return .partialOrUnconfirmed(preservedText: text)
                }
            } else {
                // User copied new content right as we tried to reuse the previous session -> NEVER overwrite it!
                return tryAXOrStopForChangedClipboard(text: text, snapshot: snapshot, isCancelled: isCancelled)
            }
        } else {
            let preCheckChangeCount = pasteboard.currentChangeCount()
            let eligibility = await pasteboard.capturePlainTextSnapshotIfEligible(
                maxBytes: Self.maxClipboardSnapshotBytes,
                timeoutSeconds: Self.clipboardSnapshotTimeoutSeconds
            )
            guard !isCancelled() else { return .cancelled }

            switch eligibility {
            case .eligible(let pbSnapshot):
                let postSnapFocus = await prober.verifyFocus(
                    against: snapshot,
                    expectedSelection: snapshot.initialSelection,
                    allowUnchangedOriginalSelection: true,
                    phase: .beforePaste
                )
                guard !isCancelled() else { return .cancelled }
                guard case .same = postSnapFocus else {
                    return mapFocusFailure(postSnapFocus, text: text)
                }
                guard !prober.arePhysicalModifiersPressed() else {
                    return .modifiersHeld(preservedText: text)
                }

                if let heldChangeCount = pasteboard.writeTemporaryPlainText(text, expectedChangeCount: pbSnapshot.changeCount) {
                    guard !isCancelled() else {
                        _ = pasteboard.restoreIfStillHolding(pbSnapshot, heldChangeCount: heldChangeCount)
                        return .cancelled
                    }
                    if pasteboard.currentChangeCount() == heldChangeCount && poster.postCommandV(to: snapshot.pid) {
                        scheduleClipboardRestore(snapshot: pbSnapshot, heldChangeCount: heldChangeCount)
                        deliveredAtomically = true
                    } else {
                        _ = pasteboard.restoreIfStillHolding(pbSnapshot, heldChangeCount: heldChangeCount)
                        return .partialOrUnconfirmed(preservedText: text)
                    }
                } else {
                    // User copied newer content after snapshot -> NEVER fall back to writePlainTextWithoutSnapshot!
                    return await tryAXOrStopForChangedClipboardAsync(text: text, snapshot: snapshot, isCancelled: isCancelled)
                }

            case .bypassToDirectTyping:
                baselineChangeCountForNoSnapshot = preCheckChangeCount
                // Re-verify focus, modifiers, and cancellation right before AX direct write (P1-9).
                let axPreFocus = await prober.verifyFocus(
                    against: snapshot,
                    expectedSelection: snapshot.initialSelection,
                    allowUnchangedOriginalSelection: true,
                    phase: .beforePaste
                )
                guard !isCancelled() else { return .cancelled }
                guard case .same = axPreFocus else {
                    return mapFocusFailure(axPreFocus, text: text)
                }
                guard !prober.arePhysicalModifiersPressed() else {
                    return .modifiersHeld(preservedText: text)
                }

                if prober.insertTextAtomicallyViaAccessibility(text, into: snapshot) {
                    deliveredAtomically = true
                    deliveredViaConfirmedAXWrite = true
                }
            }
        }

        if !deliveredAtomically {
            // Re-verify focus, modifiers, cancel, AND clipboard changeCount before un-snapshotted overwrite.
            let preOverwriteFocus = await prober.verifyFocus(
                against: snapshot,
                expectedSelection: snapshot.initialSelection,
                allowUnchangedOriginalSelection: true,
                phase: .beforePaste
            )
            guard !isCancelled() else { return .cancelled }
            guard case .same = preOverwriteFocus else {
                return mapFocusFailure(preOverwriteFocus, text: text)
            }
            guard !prober.arePhysicalModifiersPressed() else {
                return .modifiersHeld(preservedText: text)
            }
            if let expectedCC = baselineChangeCountForNoSnapshot, pasteboard.currentChangeCount() != expectedCC {
                return .clipboardChanged(preservedText: text)
            }

            guard let heldChangeCount = pasteboard.writePlainTextWithoutSnapshot(text, expectedChangeCount: baselineChangeCountForNoSnapshot) else {
                return .clipboardChanged(preservedText: text)
            }
            guard !isCancelled() else { return .cancelled }
            guard pasteboard.currentChangeCount() == heldChangeCount,
                  !prober.arePhysicalModifiersPressed(),
                  poster.postCommandV(to: snapshot.pid) else {
                return .partialOrUnconfirmed(preservedText: text)
            }
        }

        // 4. Insert completed atomically. If Return is not requested, finish immediately.
        if !submitReturn {
            return .insertedOnly
        }

        // 5. Wait a brief settle window, verify focus, modifiers, cancellation, AND confirm paste wasn't
        //    ignored before pressing Return (P0-3). Never retry paste or press Return blindly on failure!
        let settleNs: UInt64
        if text.utf16.count > 500 {
            settleNs = Self.submitSettleDelayVeryLongNs
        } else if text.utf16.count > 80 {
            settleNs = Self.submitSettleDelayLongNs
        } else {
            settleNs = Self.submitSettleDelayShortNs
        }
        try? await clock.sleep(nanoseconds: settleNs)
        guard !isCancelled() else { return .cancelled }
        guard !prober.arePhysicalModifiersPressed() else {
            return .modifiersHeld(preservedText: text)
        }

        if deliveredViaConfirmedAXWrite {
            let finalCheck = await prober.verifyFocusBeforeSubmit(against: snapshot, isCancelled: isCancelled)
            guard !isCancelled() else { return .cancelled }
            switch finalCheck {
            case .same:
                guard !prober.arePhysicalModifiersPressed() else {
                    return .modifiersHeld(preservedText: text)
                }
                let posted = poster.postReturnKey(to: snapshot.pid)
                return posted ? .insertedAndSubmitted : .partialOrUnconfirmed(preservedText: text)
            case .changed:
                return .focusChanged(preservedText: text)
            case .protectedOrUnauthorized:
                return .targetRejectedOrProtected(preservedText: text)
            case .temporarilyUnreadable:
                return .partialOrUnconfirmed(preservedText: text)
            }
        }

        let expectedRange = expectedInsertedRange(for: text, snapshot: snapshot)
        let firstSample = await prober.readbackSample(for: snapshot, expectedRange: expectedRange, isCancelled: isCancelled)
        guard !isCancelled() else { return .cancelled }
        switch firstSample.checkState {
        case .same:
            break
        case .changed:
            return .focusChanged(preservedText: text)
        case .protectedOrUnauthorized:
            return .targetRejectedOrProtected(preservedText: text)
        case .temporarilyUnreadable:
            return .partialOrUnconfirmed(preservedText: text)
        }

        var lastSample = firstSample
        var pollAttempts = 1
        let verifyStartMono = clock.monotonicSeconds()
        var verdict = evaluatePostPasteEvidence(text: text, snapshot: snapshot, sample: firstSample)
        if verdict != .confirmed {
            // Poll briefly in case an Electron/Web editor applies large pastes asynchronously.
            for pollMs in Self.pasteConfirmPollDelaysMs {
                try? await clock.sleep(nanoseconds: pollMs * 1_000_000)
                guard !isCancelled() else { return .cancelled }
                guard !prober.arePhysicalModifiersPressed() else {
                    return .modifiersHeld(preservedText: text)
                }
                let sample = await prober.readbackSample(for: snapshot, expectedRange: expectedRange, isCancelled: isCancelled)
                guard !isCancelled() else { return .cancelled }
                switch sample.checkState {
                case .same:
                    break
                case .changed:
                    return .focusChanged(preservedText: text)
                case .protectedOrUnauthorized:
                    return .targetRejectedOrProtected(preservedText: text)
                case .temporarilyUnreadable:
                    return .partialOrUnconfirmed(preservedText: text)
                }
                lastSample = sample
                pollAttempts += 1
                verdict = evaluatePostPasteEvidence(text: text, snapshot: snapshot, sample: sample)
                if verdict == .confirmed {
                    break
                }
            }
        }

        if verdict != .confirmed || pollAttempts > 1 {
            recordPostPasteDiagnostic(
                snapshot: snapshot,
                sample: lastSample,
                verdict: verdict,
                attempts: pollAttempts,
                startMono: verifyStartMono
            )
        }

        switch verdict {
        case .confirmed:
            guard !isCancelled() else { return .cancelled }
            guard !prober.arePhysicalModifiersPressed() else {
                return .modifiersHeld(preservedText: text)
            }
            let posted = poster.postReturnKey(to: snapshot.pid)
            return posted ? .insertedAndSubmitted : .partialOrUnconfirmed(preservedText: text)
        case .definitelyNotReceived:
            return .textNotReceived(preservedText: text)
        case .ambiguous:
            return .partialOrUnconfirmed(preservedText: text)
        }
    }

    private enum PostPasteVerdict: Equatable {
        case confirmed
        case definitelyNotReceived
        case ambiguous
    }

    /// Balances strict anti-mis-send protection with Electron/Chromium/Antigravity/Slack/LINE/ChatGPT compatibility:
    /// - Positive evidence across ANY observable signal (full value, range string, character count, or forward cursor move) -> `confirmed`.
    /// - When nothing changed and there IS an existing non-empty non-placeholder draft (`AXValue`, `charCount > 0`, or cursor `location > 0`)
    ///   or a native single-line field -> `definitelyNotReceived` (NO Return, prevents mis-sending an incomplete draft).
    /// - When an Electron/Chromium/Web `AXTextArea`/`AXWebArea` composer was empty (or only showed placeholder text) and reports
    ///   stale `""` / placeholder / `0` / empty range string -> `confirmed` on identical focus (no false warnings, no draft at risk).
    private func evaluatePostPasteEvidence(
        text: String,
        snapshot: TargetSnapshot,
        sample: TargetReadbackSample
    ) -> PostPasteVerdict {
        let insertedNorm = Self.normalizeWebValue(text)

        // 1. Check ALL positive evidence first across every observable attribute.
        if snapshot.initialValue != nil && sample.fullValue != nil {
            let cls = classifySample(sample, insertedText: text, snapshot: snapshot)
            if cls == .present {
                return .confirmed
            }
            let currNorm = Self.normalizeWebValue(sample.fullValue ?? "")
            let origNorm = Self.normalizeWebValue(snapshot.initialValue ?? "")
            if !insertedNorm.isEmpty && currNorm != origNorm && currNorm.contains(insertedNorm) {
                return .confirmed
            }
            if (origNorm.isEmpty || snapshot.initialValueMatchesPlaceholder) && !currNorm.isEmpty && currNorm != origNorm {
                return .confirmed
            }
        }

        if let initCount = snapshot.initialCharacterCount,
           let currCount = sample.characterCount,
           currCount != initCount {
            return .confirmed
        }

        if let rangeText = sample.stringAtExpectedRange, !insertedNorm.isEmpty {
            let normRange = Self.normalizeWebValue(rangeText)
            if normRange == insertedNorm || normRange.contains(insertedNorm) {
                return .confirmed
            }
        }

        if let initSel = snapshot.initialSelection,
           let currSel = sample.selection,
           currSel.location > initSel.location {
            return .confirmed
        }

        // 2. If observable full value DID change to something unrecognized, stay cautious.
        if let origRaw = snapshot.initialValue,
           let currRaw = sample.fullValue,
           Self.normalizeWebValue(origRaw) != Self.normalizeWebValue(currRaw) {
            return .ambiguous
        }

        // 2b. If zero post-paste attributes were readable at all (e.g. opaque handle with no
        //     value, count, range, or selection), stay compatible on strictly identical focus.
        let hasAnyPostPasteObservation = (sample.fullValue != nil) ||
            (sample.characterCount != nil) ||
            (sample.stringAtExpectedRange != nil) ||
            (sample.selection != nil)
        guard hasAnyPostPasteObservation else {
            return .confirmed
        }

        // 3. Nothing changed yet: only treat unchanged state as `definitelyNotReceived` when either
        //    (a) a real non-empty non-placeholder draft/document/cursor could be mis-sent, OR
        //    (b) the target is a native single-line field whose AX state updates reliably.
        let isNativeSingleLine = (snapshot.role == "AXTextField" || snapshot.role == "AXSearchField" || snapshot.role == "AXComboBox")
        let origNorm = snapshot.initialValue.map(Self.normalizeWebValue)
        let hasNonEmptyObservableDraft: Bool = {
            if let origNorm, !origNorm.isEmpty, !snapshot.initialValueMatchesPlaceholder {
                return true
            }
            if let initCount = snapshot.initialCharacterCount, initCount > 0, !snapshot.initialValueMatchesPlaceholder {
                return true
            }
            if let initSel = snapshot.initialSelection, initSel.location > 0 {
                return true
            }
            return false
        }()

        if (hasNonEmptyObservableDraft || isNativeSingleLine) && !text.isEmpty && snapshot.initialSelectedText != text {
            return .definitelyNotReceived
        }

        // 4. Empty or placeholder-only Chromium/Electron/Web editor (or completely opaque editor)
        //    with strictly identical focus -> confirmed (avoids false "原輸入框沒有收到文字" warnings).
        return .confirmed
    }

    private func recordPostPasteDiagnostic(
        snapshot: TargetSnapshot,
        sample: TargetReadbackSample,
        verdict: PostPasteVerdict,
        attempts: Int,
        startMono: TimeInterval
    ) {
        let outcomeTag: String
        switch verdict {
        case .confirmed: outcomeTag = "post_paste_confirmed"
        case .definitelyNotReceived: outcomeTag = "post_paste_not_received"
        case .ambiguous: outcomeTag = "post_paste_ambiguous"
        }
        let elapsedMs = max(0, Int(((clock.monotonicSeconds() - startMono) * 1000.0).rounded()))
        diagnostics.record(FocusDiagnosticEvent(
            phase: .beforeSubmit,
            bundleID: snapshot.bundleID,
            pid: snapshot.pid,
            outcome: outcomeTag,
            attempts: attempts,
            elapsedMs: elapsedMs,
            role: snapshot.role,
            hasSelection: snapshot.initialSelection != nil,
            selectionLocation: snapshot.initialSelection?.location,
            selectionLength: snapshot.initialSelection?.length,
            hasInitialValue: snapshot.initialValue != nil,
            initialValueLength: snapshot.initialValue?.utf16.count,
            initialValueMatchesPlaceholder: snapshot.initialValueMatchesPlaceholder,
            hasAfterValue: sample.fullValue != nil,
            afterValueLength: sample.fullValue?.utf16.count,
            initialCharacterCount: snapshot.initialCharacterCount,
            afterCharacterCount: sample.characterCount,
            hasRangeString: sample.stringAtExpectedRange != nil,
            rangeStringLength: sample.stringAtExpectedRange?.utf16.count,
            afterSelectionLocation: sample.selection?.location,
            afterSelectionLength: sample.selection?.length
        ))
    }

    private func mapFocusFailure(_ state: TargetCheckState, text: String) -> InsertionOutcome {
        switch state {
        case .changed:
            return .focusChanged(preservedText: text)
        case .protectedOrUnauthorized:
            return .targetRejectedOrProtected(preservedText: text)
        case .temporarilyUnreadable, .same:
            return .partialOrUnconfirmed(preservedText: text)
        }
    }

    private func tryAXOrStopForChangedClipboard(
        text: String,
        snapshot: TargetSnapshot,
        isCancelled: @Sendable () -> Bool
    ) -> InsertionOutcome {
        guard !isCancelled() else { return .cancelled }
        guard !prober.arePhysicalModifiersPressed() else { return .modifiersHeld(preservedText: text) }
        if prober.insertTextAtomicallyViaAccessibility(text, into: snapshot) {
            return .insertedOnly
        }
        return .clipboardChanged(preservedText: text)
    }

    private func tryAXOrStopForChangedClipboardAsync(
        text: String,
        snapshot: TargetSnapshot,
        isCancelled: @Sendable () -> Bool
    ) async -> InsertionOutcome {
        guard !isCancelled() else { return .cancelled }
        let focus = await prober.verifyFocus(
            against: snapshot,
            expectedSelection: snapshot.initialSelection,
            allowUnchangedOriginalSelection: true,
            phase: .beforePaste
        )
        guard !isCancelled() else { return .cancelled }
        guard case .same = focus else {
            return mapFocusFailure(focus, text: text)
        }
        guard !prober.arePhysicalModifiersPressed() else {
            return .modifiersHeld(preservedText: text)
        }
        if prober.insertTextAtomicallyViaAccessibility(text, into: snapshot) {
            return .insertedOnly
        }
        return .clipboardChanged(preservedText: text)
    }

    private func waitForModifiersReleased(isCancelled: @Sendable () -> Bool) async -> Bool {
        for attempt in 0..<Self.modifierWaitAttempts {
            if isCancelled() { return false }
            if !prober.arePhysicalModifiersPressed() { return true }
            if attempt + 1 < Self.modifierWaitAttempts {
                try? await clock.sleep(nanoseconds: Self.modifierWaitStepNs)
            }
        }
        return !prober.arePhysicalModifiersPressed()
    }

    private func deliverViaDirectUnicodeBatches(
        text: String,
        snapshot: TargetSnapshot,
        isCancelled: @Sendable () -> Bool
    ) async -> InsertionOutcome? {
        // Multi-line text in single-line text fields should not accidentally trigger bare submits;
        // AXTextField typically cannot safely take raw multiline direct batches if it submits on newline.
        if text.contains("\n") && snapshot.role == "AXTextField" {
            return .partialOrUnconfirmed(preservedText: text)
        }

        guard let batches = Self.splitGraphemeSafeUTF16Batches(text) else {
            return .partialOrUnconfirmed(preservedText: text)
        }

        var sentUTF16Count = 0
        for (idx, batch) in batches.enumerated() {
            if isCancelled() { return .cancelled }
            if prober.arePhysicalModifiersPressed() {
                return sentUTF16Count == 0
                    ? .modifiersHeld(preservedText: text)
                    : .partialOrUnconfirmed(preservedText: text)
            }

            let check: TargetCheckState
            if sentUTF16Count == 0 {
                check = await prober.verifyFocus(
                    against: snapshot,
                    expectedSelection: snapshot.initialSelection,
                    allowUnchangedOriginalSelection: true
                )
            } else {
                // Mid-batch: verify ONLY app/window/element identity & security (ignore selection drift).
                // Electron/Web editors update AXSelectedTextRange asynchronously after synthetic events,
                // so asserting exact `initSel + sentUTF16Count` falsely aborts long dictations mid-sentence.
                check = await prober.readbackSample(for: snapshot, expectedRange: nil).checkState
            }
            switch check {
            case .same:
                break
            case .changed:
                return sentUTF16Count == 0
                    ? .focusChanged(preservedText: text)
                    : .partialOrUnconfirmed(preservedText: text)
            case .protectedOrUnauthorized:
                return .targetRejectedOrProtected(preservedText: text)
            case .temporarilyUnreadable:
                // Allow brief AX lag mid-batch if we haven't detected focus change, unless first batch is unreadable.
                if sentUTF16Count == 0 {
                    return .partialOrUnconfirmed(preservedText: text)
                }
            }

            guard poster.postUnicodeBatch(batch, to: snapshot.pid) else {
                return .partialOrUnconfirmed(preservedText: text)
            }
            sentUTF16Count += batch.count

            if idx + 1 < batches.count {
                try? await clock.sleep(nanoseconds: Self.unicodeBatchSpacingNs)
            }
        }
        return nil
    }

    private enum SampleClassification: Equatable {
        case present
        case stillOriginal
        case unknown
    }

    private enum StabilityResult: Equatable {
        case confirmed(selection: UTF16Range?, fullValue: String?)
        case notReceived
        case disappeared
        case unconfirmed
        case focusChanged
        case protectedOrUnauthorized
        case cancelled
    }

    private func verifyStablePresence(
        text: String,
        snapshot: TargetSnapshot,
        isCancelled: @Sendable () -> Bool
    ) async -> StabilityResult {
        let expectedRange = expectedInsertedRange(for: text, snapshot: snapshot)

        var presentSince: TimeInterval?
        var everObservedPresent = false
        var sawOnlyOriginal = true
        var sawAnySample = false
        var sawAnyObservableText = (snapshot.initialValue != nil)
        var lastStableSelection: UTF16Range?
        var lastStableFullValue: String?

        for delayMs in Self.readbackScheduleMs {
            if isCancelled() { return .cancelled }
            try? await clock.sleep(nanoseconds: delayMs * 1_000_000)
            if isCancelled() { return .cancelled }

            let sample = await prober.readbackSample(for: snapshot, expectedRange: expectedRange)
            switch sample.checkState {
            case .changed:
                return .focusChanged
            case .protectedOrUnauthorized:
                return .protectedOrUnauthorized
            case .temporarilyUnreadable:
                presentSince = nil
                sawOnlyOriginal = false
                continue
            case .same:
                break
            }

            sawAnySample = true
            if sample.fullValue != nil || sample.stringAtExpectedRange != nil {
                sawAnyObservableText = true
            }
            let classification = classifySample(sample, insertedText: text, snapshot: snapshot)
            let now = clock.monotonicSeconds()

            switch classification {
            case .present:
                everObservedPresent = true
                sawOnlyOriginal = false
                lastStableSelection = sample.selection
                lastStableFullValue = sample.fullValue
                if let start = presentSince {
                    if now - start >= Self.requiredContinuousPresenceSeconds - 1e-6 {
                        return .confirmed(selection: lastStableSelection, fullValue: lastStableFullValue)
                    }
                } else {
                    presentSince = now
                }

            case .stillOriginal:
                presentSince = nil
                if everObservedPresent {
                    // Was present, then reverted to original -> "文字消失" (IN10)!
                    return .disappeared
                }

            case .unknown:
                presentSince = nil
                sawOnlyOriginal = false
            }
        }

        if everObservedPresent {
            return .unconfirmed
        }
        if sawAnySample && sawOnlyOriginal {
            return .notReceived
        }
        // Electron / custom Web editors may expose no AXValue or AXStringForRange at all.
        // If focus stayed strictly identical (same PID, window, element) for every sample,
        // treat the delivery as confirmed rather than blocking with an unconfirmed warning.
        if sawAnySample && !sawAnyObservableText {
            return .confirmed(selection: nil, fullValue: nil)
        }
        return .unconfirmed
    }

    private func expectedInsertedRange(for text: String, snapshot: TargetSnapshot) -> UTF16Range? {
        guard let initial = snapshot.initialSelection else { return nil }
        return UTF16Range(location: initial.location, length: text.utf16.count)
    }

    /// Evaluates whether a readback sample proves the inserted text is present (Spec §18.3.2 & §18.3.3).
    private func classifySample(
        _ sample: TargetReadbackSample,
        insertedText: String,
        snapshot: TargetSnapshot
    ) -> SampleClassification {
        let insertedUTF16Len = insertedText.utf16.count

        // Case 1: Range-capable target (Spec §18.3.2).
        if let initialSel = snapshot.initialSelection {
            // If observable full value is still identical to original (when inserting non-empty text not equal to replaced text),
            // NEVER claim success based on cursor movement alone!
            if let origVal = snapshot.initialValue, let currVal = sample.fullValue, origVal == currVal {
                if initialSel.length == 0 || snapshot.initialSelectedText != insertedText {
                    return .stillOriginal
                }
            }

            let expectedCursorLoc = initialSel.location + insertedUTF16Len
            if let rangeText = sample.stringAtExpectedRange,
               let currSel = sample.selection {
                if rangeText == insertedText && currSel.location == expectedCursorLoc && currSel.length == 0 {
                    return .present
                }
                if let origVal = snapshot.initialValue, let currVal = sample.fullValue, origVal == currVal {
                    return .stillOriginal
                }
                // Fall through to Case 2 (full-value diff) instead of failing immediately,
                // because Electron / Chromium rich-text editors often report shifted UTF-16 ranges.
            }
        }

        // Case 2: Web / Electron target without AXSelectedTextRange (Spec §18.3.3).
        guard let currRaw = sample.fullValue else {
            return .unknown
        }
        let currNorm = Self.normalizeWebValue(currRaw)
        let insertedRawNorm = Self.normalizeWebCharactersOnly(insertedText)
        let insertedTrimNorm = Self.normalizeWebValue(insertedText)

        guard let origRaw = snapshot.initialValue else {
            // Both before & after cannot be diffed reliably -> never claim present blindly (IN09, IN13).
            return .unknown
        }
        let origNorm = Self.normalizeWebValue(origRaw)

        if currNorm == origNorm {
            if let selected = snapshot.initialSelectedText,
               Self.normalizeWebValue(selected) == insertedTrimNorm {
                return .present
            }
            return .stillOriginal
        }

        // Originally empty -> new value must equal inserted text.
        if origNorm.isEmpty {
            return currNorm == insertedTrimNorm ? .present : .unknown
        }

        // With original selection -> verify exact replacement at that span if range known,
        // or exact single-occurrence substitution of original selected text.
        if let sel = snapshot.initialSelection, sel.length > 0 {
            let origNS = origRaw as NSString
            if sel.location + sel.length <= origNS.length {
                let replaced = origNS.replacingCharacters(
                    in: NSRange(location: sel.location, length: sel.length),
                    with: insertedText
                )
                return Self.normalizeWebValue(replaced) == currNorm ? .present : .unknown
            }
        }

        // Without original selection -> removing one contiguous occurrence of inserted text from currNorm
        // must yield exact origNorm (Spec §18.3.3: matching suffix or similar length does NOT count!).
        // Also tolerate a single auto-inserted separating space/newline around the pasted span.
        if Self.removingSingleContiguousOccurrence(of: insertedRawNorm, from: currNorm, yields: origNorm) ||
           Self.removingSingleContiguousOccurrence(of: insertedTrimNorm, from: currNorm, yields: origNorm) ||
           Self.removingSingleContiguousOccurrenceIgnoringEdgeSpace(of: insertedTrimNorm, from: currNorm, yields: origNorm) {
            return .present
        }

        return .unknown
    }

    public static func normalizeWebCharactersOnly(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
    }

    public static func normalizeWebValue(_ text: String) -> String {
        normalizeWebCharactersOnly(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func removingSingleContiguousOccurrence(of needle: String, from haystack: String, yields expected: String) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }
        var searchStart = haystack.startIndex
        while let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            var candidate = haystack
            candidate.removeSubrange(range)
            if candidate == expected {
                return true
            }
            searchStart = haystack.index(after: range.lowerBound)
            if searchStart >= haystack.endIndex { break }
        }
        return false
    }

    /// Tolerates one editor-inserted space/newline right before or after `needle`, while still requiring
    /// the entire `needle` to appear contiguously and the remaining text to match `expected` exactly.
    public static func removingSingleContiguousOccurrenceIgnoringEdgeSpace(of needle: String, from haystack: String, yields expected: String) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }
        var searchStart = haystack.startIndex
        while let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            let prefix = String(haystack[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = String(haystack[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let joined: String
            if prefix.isEmpty {
                joined = suffix
            } else if suffix.isEmpty {
                joined = prefix
            } else {
                joined = prefix + " " + suffix
            }
            let expectedTrimmed = expected.trimmingCharacters(in: .whitespacesAndNewlines)
            if joined == expectedTrimmed || (prefix + suffix) == expectedTrimmed {
                return true
            }
            searchStart = haystack.index(after: range.lowerBound)
            if searchStart >= haystack.endIndex { break }
        }
        return false
    }

    private func scheduleClipboardRestore(snapshot: PasteboardSnapshot, heldChangeCount: Int) {
        let delayNs = UInt64(Self.clipboardRestoreDelaySeconds * 1_000_000_000)
        let clk = clock
        let pb = pasteboard

        let generation = restoreLock.withLock { () -> UInt64 in
            activeClipboardSession?.restoreTask?.cancel()
            nextClipboardGeneration &+= 1
            return nextClipboardGeneration
        }

        let task = Task { [weak self] in
            do {
                try await clk.sleep(nanoseconds: delayNs)
            } catch {
                return
            }
            guard let self else { return }
            let shouldRestore = self.restoreLock.withLock { () -> Bool in
                guard let current = self.activeClipboardSession,
                      current.generation == generation,
                      current.heldChangeCount == heldChangeCount else {
                    return false
                }
                self.activeClipboardSession = nil
                return true
            }
            if shouldRestore {
                _ = pb.restoreIfStillHolding(snapshot, heldChangeCount: heldChangeCount)
            }
        }

        restoreLock.withLock {
            activeClipboardSession = ActiveClipboardSession(
                originalSnapshot: snapshot,
                heldChangeCount: heldChangeCount,
                generation: generation,
                restoreTask: task
            )
        }
    }
}
