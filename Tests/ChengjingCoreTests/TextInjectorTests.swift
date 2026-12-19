import XCTest
@testable import ChengjingCore

final class FakeTargetProber: TargetProbing, @unchecked Sendable {
    var captureResult: Result<TargetSnapshot, TargetCaptureFailure> = .failure(.nonEditableOrMissingElement)
    var focusSequence: [TargetCheckState] = []
    var defaultFocus: TargetCheckState = .same(selection: nil)
    var readbackHandler: ((TargetSnapshot, UTF16Range?, Int) -> TargetReadbackSample)?
    var modifiersPressed: Bool = false
    var authorized: Bool = true

    private let lock = NSLock()
    private var focusIndex = 0
    private var readbackIndex = 0

    func captureInitialTarget() async -> Result<TargetSnapshot, TargetCaptureFailure> {
        captureResult
    }

    func verifyFocus(
        against snapshot: TargetSnapshot,
        expectedSelection: UTF16Range?,
        allowUnchangedOriginalSelection: Bool
    ) async -> TargetCheckState {
        lock.withLock {
            if focusIndex < focusSequence.count {
                let v = focusSequence[focusIndex]
                focusIndex += 1
                return v
            }
            return defaultFocus
        }
    }

    func readbackSample(for snapshot: TargetSnapshot, expectedRange: UTF16Range?) async -> TargetReadbackSample {
        let (idx, handler) = lock.withLock { () -> (Int, ((TargetSnapshot, UTF16Range?, Int) -> TargetReadbackSample)?) in
            let current = readbackIndex
            readbackIndex += 1
            return (current, readbackHandler)
        }
        if let handler {
            return handler(snapshot, expectedRange, idx)
        }
        return TargetReadbackSample(checkState: .same(selection: nil), selection: nil, stringAtExpectedRange: nil, fullValue: nil)
    }

    func arePhysicalModifiersPressed() -> Bool { modifiersPressed }
    func isTargetStillAuthorized(bundleID: String) -> Bool { authorized }
}

final class FakePasteboardController: PasteboardControlling, @unchecked Sendable {
    var eligibility: PasteboardSnapshotEligibility
    var changeCount: Int
    var simulateUserCopyAfterWrite = false
    public private(set) var writeTemporaryCalls = 0
    public private(set) var restoreCalls = 0
    public private(set) var lastWrittenText: String?
    public private(set) var restoredSnapshot: PasteboardSnapshot?
    public private(set) var explicitCopiedText: String?

    init(eligibility: PasteboardSnapshotEligibility, changeCount: Int = 10) {
        self.eligibility = eligibility
        self.changeCount = changeCount
    }

    func currentChangeCount() -> Int { changeCount }

    func capturePlainTextSnapshotIfEligible(maxBytes: Int, timeoutSeconds: TimeInterval) async -> PasteboardSnapshotEligibility {
        eligibility
    }

    func writeTemporaryPlainText(_ text: String, expectedChangeCount: Int) -> Int? {
        guard changeCount == expectedChangeCount else { return nil }
        writeTemporaryCalls += 1
        lastWrittenText = text
        changeCount += 1
        let held = changeCount
        return held
    }

    func restoreIfStillHolding(_ snapshot: PasteboardSnapshot, heldChangeCount: Int) -> Bool {
        if simulateUserCopyAfterWrite {
            changeCount += 1
        }
        guard changeCount == heldChangeCount else { return false }
        restoreCalls += 1
        restoredSnapshot = snapshot
        changeCount += 1
        return true
    }

    func copyExplicitUserText(_ text: String) {
        explicitCopiedText = text
        changeCount += 1
    }
}

final class FakeEventPoster: EventPosting, @unchecked Sendable {
    public private(set) var commandVCount = 0
    public private(set) var unicodeBatches: [[UniChar]] = []
    public private(set) var returnCount = 0
    var onUnicodeBatch: ((Int) -> Void)?

    func postCommandV(to pid: pid_t) -> Bool {
        commandVCount += 1
        return true
    }

    func postUnicodeBatch(_ utf16Units: [UniChar], to pid: pid_t) -> Bool {
        unicodeBatches.append(utf16Units)
        onUnicodeBatch?(unicodeBatches.count)
        return true
    }

    func postReturnKey(to pid: pid_t) -> Bool {
        returnCount += 1
        return true
    }
}

final class TextInjectorTests: XCTestCase {
    private func makeSnapshot(
        initialValue: String? = "你好世界",
        selection: UTF16Range? = UTF16Range(location: 2, length: 0),
        role: String = "AXTextArea"
    ) -> TargetSnapshot {
        TargetSnapshot(
            pid: 1234,
            bundleID: "com.example.editor",
            windowIdentity: AnyHashable("win-1"),
            elementIdentity: AnyHashable("el-1"),
            role: role,
            initialSelection: selection,
            providedSelectionAtStart: selection != nil,
            initialValue: initialValue
        )
    }

    // IN01 & IN04 & IN11: plain clipboard Path A, middle insertion, continuous >=180ms presence -> 1 paste, 1 Return, clipboard restored
    func testIN01IN04IN11PathAInsertStablePresenceAndSingleReturn() async {
        let clock = ManualClock()
        let snap = makeSnapshot(initialValue: "你好世界", selection: UTF16Range(location: 2, length: 0))
        let prober = FakeTargetProber()
        prober.defaultFocus = .same(selection: snap.initialSelection)

        let text = "澄境"
        let expectedEndSel = UTF16Range(location: 2 + text.utf16.count, length: 0)
        prober.readbackHandler = { _, _, idx in
            // Advance clock by 60ms on each sample so by sample 4, continuous span >= 180ms!
            clock.advance(seconds: 0.060)
            return TargetReadbackSample(
                checkState: .same(selection: expectedEndSel),
                selection: expectedEndSel,
                stringAtExpectedRange: text,
                fullValue: "你好澄境世界"
            )
        }

        let pbSnap = PasteboardSnapshot(changeCount: 10, isEmpty: false, rawEntries: ["public.utf8-plain-text": Data("old".utf8)])
        let pb = FakePasteboardController(eligibility: .eligible(pbSnap), changeCount: 10)
        let poster = FakeEventPoster()

        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: clock)
        let outcome = await injector.deliver(text: text, to: snap, submitReturn: true, isCancelled: { false })

        XCTAssertEqual(outcome, .insertedAndSubmitted)
        XCTAssertEqual(poster.commandVCount, 1)
        XCTAssertEqual(poster.unicodeBatches.count, 0)
        XCTAssertEqual(poster.returnCount, 1)

        injector.flushPendingClipboardRestoresImmediately()
        XCTAssertEqual(pb.restoreCalls, 1)
        XCTAssertEqual(pb.restoredSnapshot, pbSnap)
    }

    // IN05: user copies newer content after temporary write -> restore MUST NOT overwrite newer copy
    func testIN05UserNewCopyAlwaysWinsOverRestore() async {
        let clock = ManualClock()
        let snap = makeSnapshot(initialValue: "", selection: UTF16Range(location: 0, length: 0))
        let prober = FakeTargetProber()
        prober.defaultFocus = .same(selection: snap.initialSelection)
        let text = "測試"
        let endSel = UTF16Range(location: text.utf16.count, length: 0)
        prober.readbackHandler = { _, _, _ in
            clock.advance(seconds: 0.070)
            return TargetReadbackSample(checkState: .same(selection: endSel), selection: endSel, stringAtExpectedRange: text, fullValue: text)
        }

        let pbSnap = PasteboardSnapshot(changeCount: 5, isEmpty: true, rawEntries: [:])
        let pb = FakePasteboardController(eligibility: .eligible(pbSnap), changeCount: 5)
        pb.simulateUserCopyAfterWrite = true
        let poster = FakeEventPoster()

        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: clock)
        let outcome = await injector.deliver(text: text, to: snap, submitReturn: false, isCancelled: { false })
        XCTAssertEqual(outcome, .insertedOnly)
        XCTAssertEqual(poster.returnCount, 0)

        injector.flushPendingClipboardRestoresImmediately()
        XCTAssertEqual(pb.restoreCalls, 0, "Must never overwrite user's newer clipboard contents")
    }

    // IN06 & IN07 & IN08: composite/oversized/timeout clipboard bypasses Path A -> Path B grapheme-safe batches without touching clipboard
    func testIN06IN07IN08CompositeClipboardUsesGraphemeSafeDirectUnicode() async {
        // Verify grapheme cluster safety with emoji ZWJ sequence (👨‍👩‍👧‍👦 = 11 UTF-16 code units)
        let tricky = "你好👨‍👩‍👧‍👦測試\n第二行🎉"
        let batches = TextInjector.splitGraphemeSafeUTF16Batches(tricky, maxUnitsPerBatch: 20)
        XCTAssertNotNil(batches)
        let reconstructed = batches!.map { String(utf16CodeUnits: $0, count: $0.count) }.joined()
        XCTAssertEqual(reconstructed, tricky)
        for batch in batches! {
            XCTAssertLessThanOrEqual(batch.count, 20)
        }

        let clock = ManualClock()
        let snap = makeSnapshot(initialValue: "", selection: UTF16Range(location: 0, length: 0))
        let prober = FakeTargetProber()
        prober.defaultFocus = .same(selection: snap.initialSelection)
        let endSel = UTF16Range(location: tricky.utf16.count, length: 0)
        prober.readbackHandler = { _, _, _ in
            clock.advance(seconds: 0.070)
            return TargetReadbackSample(checkState: .same(selection: endSel), selection: endSel, stringAtExpectedRange: tricky, fullValue: tricky)
        }

        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "composite_or_non_plain_text"), changeCount: 20)
        let poster = FakeEventPoster()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: clock)

        let outcome = await injector.deliver(text: tricky, to: snap, submitReturn: false, isCancelled: { false })
        XCTAssertEqual(outcome, .insertedOnly)
        XCTAssertEqual(pb.writeTemporaryCalls, 0, "Composite clipboard must never be touched")
        XCTAssertEqual(poster.commandVCount, 0)
        XCTAssertGreaterThan(poster.unicodeBatches.count, 0)
        XCTAssertEqual(poster.returnCount, 0)
    }

    // Focus change right after paste (before Return) MUST refuse Return and preserve text
    func testIN10TextDisappearedRefusesReturn() async {
        let clock = ManualClock()
        let snap = makeSnapshot(initialValue: "原本", selection: UTF16Range(location: 2, length: 0))
        let prober = FakeTargetProber()
        prober.defaultFocus = .same(selection: snap.initialSelection)
        let text = "新增"

        prober.readbackHandler = { _, _, _ in
            return TargetReadbackSample(checkState: .changed, selection: nil, stringAtExpectedRange: nil, fullValue: nil)
        }

        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
        let poster = FakeEventPoster()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: clock)

        let outcome = await injector.deliver(text: text, to: snap, submitReturn: true, isCancelled: { false })
        XCTAssertEqual(outcome, .focusChanged(preservedText: text))
        XCTAssertEqual(poster.returnCount, 0)
    }

    // IN12: focus changes mid-batch in direct typing -> stops immediately, no remaining batches sent
    func testIN12FocusChangeMidBatchStopsImmediately() async {
        let clock = ManualClock()
        let longText = String(repeating: "測試文字", count: 15) // 60 UTF-16 -> 3 batches
        let snap = makeSnapshot(initialValue: "", selection: UTF16Range(location: 0, length: 0))
        let prober = FakeTargetProber()
        // Pre-insert check (.same), batch 0 (.same), batch 1 reads readbackSample -> .changed!
        prober.focusSequence = [
            .same(selection: snap.initialSelection),
            .same(selection: snap.initialSelection)
        ]
        prober.readbackHandler = { _, _, _ in
            TargetReadbackSample(checkState: .changed, selection: nil, stringAtExpectedRange: nil, fullValue: nil)
        }

        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "composite"))
        let poster = FakeEventPoster()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: clock)

        let outcome = await injector.deliver(text: longText, to: snap, submitReturn: true, isCancelled: { false })
        XCTAssertEqual(outcome, .partialOrUnconfirmed(preservedText: longText))
        XCTAssertEqual(poster.unicodeBatches.count, 1, "Must stop immediately when focus changes after first batch")
        XCTAssertEqual(poster.returnCount, 0)
    }

    func testLongDirectTypingWithAsyncCursorLagCompletesAllBatches() async {
        let clock = ManualClock()
        let longText = String(repeating: "這是一段很長的語音輸入測試文字，", count: 5) // 85 UTF-16 -> 5 batches
        let snap = makeSnapshot(initialValue: "", selection: UTF16Range(location: 0, length: 0))
        let prober = FakeTargetProber()
        prober.defaultFocus = .same(selection: snap.initialSelection)
        // Simulate Electron returning lagging/drifting cursor positions while staying on the SAME element.
        prober.readbackHandler = { _, _, idx in
            let laggingSel = UTF16Range(location: idx * 7, length: 0)
            return TargetReadbackSample(checkState: .same(selection: laggingSel), selection: laggingSel, stringAtExpectedRange: nil, fullValue: nil)
        }

        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "composite"))
        let poster = FakeEventPoster()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: clock)

        let outcome = await injector.deliver(text: longText, to: snap, submitReturn: true, isCancelled: { false })
        XCTAssertEqual(outcome, .insertedAndSubmitted)
        let reconstructed = poster.unicodeBatches.map { String(utf16CodeUnits: $0, count: $0.count) }.joined()
        XCTAssertEqual(reconstructed, longText)
        XCTAssertEqual(poster.returnCount, 1)
    }

    // IN13: Web/Electron without range -> verifies exact single contiguous diff; suffix-only rejected
    func testIN13WebEditorWholeValueDiffWithoutRange() async {
        XCTAssertTrue(TextInjector.removingSingleContiguousOccurrence(of: "澄境", from: "你好澄境世界", yields: "你好世界"))
        XCTAssertFalse(TextInjector.removingSingleContiguousOccurrence(of: "澄境", from: "不同開頭澄境", yields: "你好世界"))

        let clock = ManualClock()
        let snap = makeSnapshot(initialValue: "Hello World", selection: nil, role: "AXWebArea")
        let prober = FakeTargetProber()
        prober.defaultFocus = .same(selection: nil)
        let text = " Swift"
        prober.readbackHandler = { _, _, _ in
            clock.advance(seconds: 0.070)
            return TargetReadbackSample(checkState: .same(selection: nil), selection: nil, stringAtExpectedRange: nil, fullValue: "Hello Swift World")
        }

        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
        let poster = FakeEventPoster()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: clock)

        let outcome = await injector.deliver(text: text, to: snap, submitReturn: true, isCancelled: { false })
        XCTAssertEqual(outcome, .insertedAndSubmitted)
        XCTAssertEqual(poster.returnCount, 1)
    }

    // IN14: RecentTextStore 600s TTL, newer entry immune to old timer, manual clear irrevocable
    func testIN14RecentTextStoreLifecycle() {
        let clock = ManualClock(monotonic: 100)
        let store = RecentTextStore(clock: clock)

        let e1 = store.store("第一句", scheduleAutoExpiry: false)!
        clock.advance(seconds: 500)
        let e2 = store.store("第二句", scheduleAutoExpiry: false)!

        // Old timer fires for e1 -> must NOT delete e2
        store.clearIfMatching(id: e1.id)
        XCTAssertEqual(store.current?.id, e2.id)
        XCTAssertEqual(store.current?.text, "第二句")

        // Advance past e2's 600s TTL -> expires
        clock.advance(seconds: 601)
        XCTAssertNil(store.current)

        // Manual clear removes entry immediately
        _ = store.store("第三句", scheduleAutoExpiry: false)
        XCTAssertNotNil(store.current)
        store.clear()
        XCTAssertNil(store.current)
    }

    func testElectronRangeMismatchFallsBackToFullValueDiff() async {
        let clock = ManualClock()
        let snap = makeSnapshot(initialValue: "你好", selection: UTF16Range(location: 2, length: 0), role: "AXTextArea")
        let prober = FakeTargetProber()
        prober.defaultFocus = .same(selection: snap.initialSelection)
        let text = "測試一下"
        // Simulate Chromium/Electron returning a shifted cursor offset and mismatched range string,
        // while the observable full value clearly contains the exact inserted text with a separating space.
        let shiftedSel = UTF16Range(location: 99, length: 0)
        prober.readbackHandler = { _, _, _ in
            clock.advance(seconds: 0.070)
            return TargetReadbackSample(
                checkState: .same(selection: shiftedSel),
                selection: shiftedSel,
                stringAtExpectedRange: "錯位",
                fullValue: "你好 測試一下"
            )
        }

        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
        let poster = FakeEventPoster()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: clock)

        let outcome = await injector.deliver(text: text, to: snap, submitReturn: true, isCancelled: { false })
        XCTAssertEqual(outcome, .insertedAndSubmitted)
        XCTAssertEqual(poster.returnCount, 1)
    }

    func testUnobservableElectronEditorSubmitsWhenFocusStaysIdentical() async {
        let clock = ManualClock()
        let snap = makeSnapshot(initialValue: nil, selection: nil, role: "AXWebArea")
        let prober = FakeTargetProber()
        prober.defaultFocus = .same(selection: nil)
        prober.readbackHandler = { _, _, _ in
            clock.advance(seconds: 0.070)
            return TargetReadbackSample(checkState: .same(selection: nil), selection: nil, stringAtExpectedRange: nil, fullValue: nil)
        }

        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
        let poster = FakeEventPoster()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: clock)

        let outcome = await injector.deliver(text: "測試一下", to: snap, submitReturn: true, isCancelled: { false })
        XCTAssertEqual(outcome, .insertedAndSubmitted)
        XCTAssertEqual(poster.returnCount, 1)
    }
}
