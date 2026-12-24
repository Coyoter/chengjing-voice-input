import XCTest
import Darwin
@preconcurrency import AVFoundation
@testable import ChengjingCore

private final class TrackingAudioCapture: AudioCapturing, @unchecked Sendable {
    private let lock = NSLock()
    var startCount = 0
    var stopCount = 0
    var clearCount = 0
    var samples: [Float] = Array(repeating: 0.1, count: 16_000)

    func start(
        targetFormat: AVAudioFormat,
        onLevel: @escaping @Sendable (Float) -> Void,
        onPCMBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onError: @escaping @Sendable (AudioCaptureError) -> Void
    ) throws {
        lock.withLock { startCount += 1 }
    }

    func stop() {
        lock.withLock { stopCount += 1 }
    }

    func snapshotFloat16kSamples() -> [Float] {
        lock.withLock { samples }
    }

    func clearRecordedSamples() {
        lock.withLock { clearCount += 1 }
    }
}

private final class DelayedFlagClock: ClockProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var mono: TimeInterval = 1000.0
    func monotonicSeconds() -> TimeInterval { lock.withLock { mono } }
    func now() -> Date { Date() }
    func sleep(nanoseconds: UInt64) async throws {
        if nanoseconds >= 500_000_000 {
            try await Task.sleep(nanoseconds: 5_000_000_000)
        } else {
            lock.withLock { mono += Double(nanoseconds) / 1_000_000_000.0 }
            try Task.checkCancellation()
        }
    }
}

final class StabilityRegressionTests: XCTestCase {

    private func openFileDescriptorCount() -> Int {
        var count = 0
        var rl = rlimit()
        let maxFD = getrlimit(RLIMIT_NOFILE, &rl) == 0 ? min(Int(rl.rlim_cur), 4096) : 1024
        for fd in 0..<maxFD {
            if fcntl(Int32(fd), F_GETFD) != -1 {
                count += 1
            }
        }
        return count
    }

    private func residentMiB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kerr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kerr == KERN_SUCCESS ? Double(info.resident_size) / (1024.0 * 1024.0) : 0
    }

    // P0-1: 20 rounds writing 3.2 MB PCM to a worker that crashes immediately right after handshake.
    func testP0_1_WorkerCrashDuringWriteNeverCausesSIGPIPE() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("p0-1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelURL = dir.appendingPathComponent("fake.gguf")
        try Data("GGUF".utf8).write(to: modelURL)

        let helperURL = dir.appendingPathComponent("crash-worker.py")
        let script = """
        #!/usr/bin/env python3
        import sys, struct, os
        msg = b"MTL0"
        hdr = struct.pack("<IHHI", 0x434A5631, 1, 0, len(msg))
        sys.stdout.buffer.write(hdr + msg)
        sys.stdout.buffer.flush()
        os._exit(42)
        """
        try Data(script.utf8).write(to: helperURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helperURL.path)

        let largeSamples = [Float](repeating: 0.1, count: 800_000) // 3.2 MB (> pipe buffer)
        let client = NanoWorkerClient(helperURLProvider: { helperURL })

        for i in 0..<20 {
            let backend = try await client.prepareSession(modelURL: modelURL, languageCode: "zh")
            XCTAssertEqual(backend, "MTL0", "Round \(i) handshake")
            try await Task.sleep(nanoseconds: 20_000_000)
            do {
                _ = try await client.transcribe(
                    kind: .final,
                    languageCode: "zh",
                    samples: largeSamples,
                    timeoutSeconds: 2.0
                )
                XCTFail("Expected processCrashed on round \(i)")
            } catch let err as NanoWorkerError {
                XCTAssertEqual(err, .processCrashed, "Round \(i) should cleanly throw processCrashed")
            }
            await client.terminateSession()
        }
    }

    // P0-2: Unresponsive worker during handshake and transcribe MUST time out promptly and recover.
    func testP0_2_WorkerTimeoutReturnsPromptlyAndNextRoundRecovers() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("p0-2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelURL = dir.appendingPathComponent("fake.gguf")
        try Data("GGUF".utf8).write(to: modelURL)

        let modeFile = dir.appendingPathComponent("mode.txt")
        let helperURL = dir.appendingPathComponent("hang-worker.py")
        let script = """
        #!/usr/bin/env python3
        import sys, struct, time
        with open(\(String(reflecting: modeFile.path))) as f:
            mode = f.read().strip()
        if mode == "hang_handshake":
            time.sleep(2.0)
            sys.exit(0)
        msg = b"MTL0"
        hdr = struct.pack("<IHHI", 0x434A5631, 1, 0, len(msg))
        sys.stdout.buffer.write(hdr + msg)
        sys.stdout.buffer.flush()
        raw_hdr = sys.stdin.buffer.read(18)
        if len(raw_hdr) < 18:
            sys.exit(0)
        ver, req_id, kind, lang_len, n_samples = struct.unpack("<IQBBI", raw_hdr)
        if lang_len > 0:
            sys.stdin.buffer.read(lang_len)
        if n_samples > 0:
            sys.stdin.buffer.read(n_samples * 4)
        if mode == "hang_transcribe":
            time.sleep(1.6)
        payload = b"recovered"
        resp = struct.pack("<IQBI", 1, req_id, 0, len(payload)) + payload
        sys.stdout.buffer.write(resp)
        sys.stdout.buffer.flush()
        time.sleep(0.05)
        """
        try Data(script.utf8).write(to: helperURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helperURL.path)

        let client = NanoWorkerClient(helperURLProvider: { helperURL })

        // (a) Handshake timeout (0.25s vs 2.0s stall)
        try Data("hang_handshake".utf8).write(to: modeFile)
        let hsStart = CFAbsoluteTimeGetCurrent()
        do {
            _ = try await client.prepareSession(modelURL: modelURL, languageCode: "zh", timeoutSeconds: 0.25)
            XCTFail("Expected handshake timeout")
        } catch let err as NanoWorkerError {
            XCTAssertEqual(err, .timedOut)
        }
        let hsElapsed = CFAbsoluteTimeGetCurrent() - hsStart
        XCTAssertLessThan(hsElapsed, 0.75, "Handshake timeout took \(String(format: "%.3f", hsElapsed))s")

        // (b) 10 consecutive unresponsive transcribe rounds (0.20s vs 1.6s stall)
        try Data("hang_transcribe".utf8).write(to: modeFile)
        let fdBefore = openFileDescriptorCount()
        for i in 0..<10 {
            _ = try await client.prepareSession(modelURL: modelURL, languageCode: "zh", timeoutSeconds: 2.0)
            let start = CFAbsoluteTimeGetCurrent()
            do {
                _ = try await client.transcribe(
                    kind: .final,
                    languageCode: "zh",
                    samples: [Float](repeating: 0.05, count: 1600),
                    timeoutSeconds: 0.20
                )
                XCTFail("Expected timeout on round \(i)")
            } catch let err as NanoWorkerError {
                XCTAssertEqual(err, .timedOut)
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            XCTAssertLessThan(elapsed, 0.70, "Transcribe timeout #\(i) took \(String(format: "%.3f", elapsed))s")
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        let fdAfter = openFileDescriptorCount()
        XCTAssertLessThanOrEqual(fdAfter - fdBefore, 8, "FD leak after 10 timeouts: \(fdBefore) -> \(fdAfter)")

        // (c) Immediate recovery on next valid round
        try Data("ok".utf8).write(to: modeFile)
        _ = try await client.prepareSession(modelURL: modelURL, languageCode: "zh", timeoutSeconds: 2.0)
        let resp = try await client.transcribe(
            kind: .final,
            languageCode: "zh",
            samples: [Float](repeating: 0.05, count: 1600),
            timeoutSeconds: 2.0
        )
        XCTAssertEqual(resp.status, .ok)
        XCTAssertEqual(resp.text, "recovered")
        await client.terminateSession()
    }

    // P0-2: Non-cooperative AsyncTimeout returns right at deadline even when underlying task sleeps longer.
    func testP0_2_AsyncTimeoutReturnsPromptlyForPolisherAndPasteboard() async {
        let start = CFAbsoluteTimeGetCurrent()
        let val = await AsyncTimeout.runValue(
            seconds: 0.18,
            timeoutFallback: { "timed_out" },
            operation: {
                // Simulate uncooperative blocking work
                await withCheckedContinuation { cont in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.90) {
                        cont.resume(returning: "late")
                    }
                }
            }
        )
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertEqual(val, "timed_out")
        XCTAssertLessThan(elapsed, 0.40, "Hard timeout must return near 0.18s, not 0.90s (actual: \(String(format: "%.3f", elapsed))s)")
    }

    // P0-3: Ignored paste MUST NOT press Return (for observable draft, >16KB charCount, and live cursor!).
    func testP0_3_IgnoredPasteNeverPressesReturnAndPreservesText() async {
        // (a) Observable draft unchanged
        do {
            let snap = TargetSnapshot(
                pid: 5555, bundleID: "com.example.chat",
                windowIdentity: AnyHashable("w1"), elementIdentity: AnyHashable("e1"),
                role: "AXTextArea", initialSelection: UTF16Range(location: 4, length: 0),
                providedSelectionAtStart: true, initialValue: "未完成草"
            )
            let prober = FakeTargetProber()
            prober.defaultFocus = .same(selection: snap.initialSelection)
            prober.readbackHandler = { _, _, _ in
                TargetReadbackSample(checkState: .same(selection: snap.initialSelection), selection: snap.initialSelection, stringAtExpectedRange: "", fullValue: "未完成草")
            }
            let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"), changeCount: 10)
            let poster = FakeEventPoster()
            let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: ManualClock())
            let outcome = await injector.deliver(text: "稿件內容", to: snap, submitReturn: true, isCancelled: { false })
            XCTAssertEqual(outcome, .textNotReceived(preservedText: "稿件內容"))
            XCTAssertEqual(poster.commandVCount, 1, "Must never paste twice on failure")
            XCTAssertEqual(poster.returnCount, 0)
        }

        // (b) Document > 16 KB (value nil, characterCount unchanged!)
        do {
            let snap = TargetSnapshot(
                pid: 5555, bundleID: "com.apple.TextEdit",
                windowIdentity: AnyHashable("w1"), elementIdentity: AnyHashable("e1"),
                role: "AXTextArea", initialSelection: UTF16Range(location: 25_000, length: 0),
                providedSelectionAtStart: true, initialValue: nil, initialCharacterCount: 25_000
            )
            let prober = FakeTargetProber()
            prober.defaultFocus = .same(selection: snap.initialSelection)
            prober.readbackHandler = { _, _, _ in
                TargetReadbackSample(checkState: .same(selection: snap.initialSelection), selection: snap.initialSelection, stringAtExpectedRange: nil, fullValue: nil, characterCount: 25_000)
            }
            let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
            let poster = FakeEventPoster()
            let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: ManualClock())
            let outcome = await injector.deliver(text: "長文件追加內容", to: snap, submitReturn: true, isCancelled: { false })
            XCTAssertEqual(outcome, .textNotReceived(preservedText: "長文件追加內容"))
            XCTAssertEqual(poster.returnCount, 0)
        }

        // (c) Unobservable value with live non-zero cursor frozen
        do {
            let snap = TargetSnapshot(
                pid: 5555, bundleID: "com.example.editor",
                windowIdentity: AnyHashable("w1"), elementIdentity: AnyHashable("e1"),
                role: "AXTextArea", initialSelection: UTF16Range(location: 5, length: 0),
                providedSelectionAtStart: true, initialValue: nil
            )
            let prober = FakeTargetProber()
            prober.defaultFocus = .same(selection: snap.initialSelection)
            prober.readbackHandler = { _, _, _ in
                TargetReadbackSample(checkState: .same(selection: snap.initialSelection), selection: snap.initialSelection, stringAtExpectedRange: nil, fullValue: nil)
            }
            let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
            let poster = FakeEventPoster()
            let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: ManualClock())
            let outcome = await injector.deliver(text: "游標沒動", to: snap, submitReturn: true, isCancelled: { false })
            XCTAssertEqual(outcome, .textNotReceived(preservedText: "游標沒動"))
            XCTAssertEqual(poster.returnCount, 0)
        }

        // (d) Rich-text editor that wraps/normalizes pasted content containing inserted text -> submits cleanly!
        do {
            let snap = TargetSnapshot(
                pid: 5555, bundleID: "com.tinyspeck.slackmacgap",
                windowIdentity: AnyHashable("w1"), elementIdentity: AnyHashable("e1"),
                role: "AXTextArea", initialSelection: UTF16Range(location: 3, length: 0),
                providedSelectionAtStart: true, initialValue: "hi "
            )
            let prober = FakeTargetProber()
            prober.defaultFocus = .same(selection: snap.initialSelection)
            prober.readbackHandler = { _, _, _ in
                TargetReadbackSample(
                    checkState: .same(selection: UTF16Range(location: 11, length: 0)),
                    selection: UTF16Range(location: 11, length: 0),
                    stringAtExpectedRange: nil,
                    fullValue: "hi  測試訊息自動排版"
                )
            }
            let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
            let poster = FakeEventPoster()
            let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: ManualClock())
            let outcome = await injector.deliver(text: "測試訊息", to: snap, submitReturn: true, isCancelled: { false })
            XCTAssertEqual(outcome, .insertedAndSubmitted)
            XCTAssertEqual(poster.returnCount, 1)
        }
    }

    // P0-4: Cancelling during 2nd focus check prevents clipboard write and paste; cancelling after paste prevents Return.
    func testP0_4_CancelDuringFocusCheckPreventsClipboardWriteAndPaste() async {
        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var v = false
            func set() { lock.withLock { v = true } }
            func get() -> Bool { lock.withLock { v } }
        }

        // (a) Cancel during 2nd focus verification -> zero write, zero ⌘V, zero Return
        do {
            final class CancellingFocusProber: TargetProbing, @unchecked Sendable {
                private let lock = NSLock()
                var verifyCount = 0
                let onSecondVerify: @Sendable () -> Void
                init(onSecondVerify: @escaping @Sendable () -> Void) { self.onSecondVerify = onSecondVerify }
                func captureInitialTarget() async -> Result<TargetSnapshot, TargetCaptureFailure> { .failure(.nonEditableOrMissingElement) }
                func verifyFocus(against snapshot: TargetSnapshot, expectedSelection: UTF16Range?, allowUnchangedOriginalSelection: Bool) async -> TargetCheckState {
                    let c = lock.withLock { () -> Int in verifyCount += 1; return verifyCount }
                    if c == 2 { onSecondVerify() }
                    return .same(selection: snapshot.initialSelection)
                }
                func readbackSample(for snapshot: TargetSnapshot, expectedRange: UTF16Range?) async -> TargetReadbackSample {
                    TargetReadbackSample(checkState: .same(selection: nil), selection: nil, stringAtExpectedRange: nil, fullValue: nil)
                }
                func arePhysicalModifiersPressed() -> Bool { false }
                func isTargetStillAuthorized(bundleID: String) -> Bool { true }
            }

            let cancelled = FlagBox()
            let prober = CancellingFocusProber(onSecondVerify: { cancelled.set() })
            let pbSnap = PasteboardSnapshot(changeCount: 10, isEmpty: false, rawEntries: ["public.utf8-plain-text": Data("orig".utf8)])
            let pb = FakePasteboardController(eligibility: .eligible(pbSnap), changeCount: 10)
            let poster = FakeEventPoster()
            let snap = TargetSnapshot(
                pid: 5555, bundleID: "com.example.chat",
                windowIdentity: AnyHashable("w"), elementIdentity: AnyHashable("e"),
                role: "AXTextArea", initialSelection: UTF16Range(location: 0, length: 0),
                providedSelectionAtStart: true, initialValue: ""
            )
            let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: ManualClock())
            let outcome = await injector.deliver(text: "取消後不該貼上", to: snap, submitReturn: true, isCancelled: { cancelled.get() })
            XCTAssertEqual(outcome, .cancelled)
            XCTAssertEqual(pb.writeTemporaryCalls, 0)
            XCTAssertEqual(pb.writeWithoutSnapshotCalls, 0)
            XCTAssertEqual(poster.commandVCount, 0)
            XCTAssertEqual(poster.returnCount, 0)
        }

        // (b) Cancel during post-paste readback -> paste happened once, Return NEVER fires!
        do {
            let cancelled = FlagBox()
            let prober = FakeTargetProber()
            prober.defaultFocus = .same(selection: nil)
            prober.readbackHandler = { _, _, _ in
                cancelled.set()
                return TargetReadbackSample(checkState: .same(selection: nil), selection: nil, stringAtExpectedRange: nil, fullValue: nil)
            }
            let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
            let poster = FakeEventPoster()
            let snap = TargetSnapshot(
                pid: 5555, bundleID: "com.example.chat",
                windowIdentity: AnyHashable("w"), elementIdentity: AnyHashable("e"),
                role: "AXWebArea", initialSelection: nil,
                providedSelectionAtStart: false, initialValue: nil
            )
            let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: ManualClock())
            let outcome = await injector.deliver(text: "已貼上後取消", to: snap, submitReturn: true, isCancelled: { cancelled.get() })
            XCTAssertEqual(outcome, .cancelled)
            XCTAssertEqual(poster.commandVCount, 1)
            XCTAssertEqual(poster.returnCount, 0)
        }
    }

    // P1-5: User copying new content between snapshot and write MUST NEVER be overwritten by fallback.
    func testP1_5_NewUserCopyDuringSnapshotGapIsNeverOverwritten() async {
        final class MutatingCopyPasteboard: PasteboardControlling, @unchecked Sendable {
            var changeCount = 10
            let snap: PasteboardSnapshot
            var writeWithoutSnapshotCalls = 0
            var writeTempCalls = 0
            init(snap: PasteboardSnapshot) { self.snap = snap }
            func currentChangeCount() -> Int { changeCount }
            func capturePlainTextSnapshotIfEligible(maxBytes: Int, timeoutSeconds: TimeInterval) async -> PasteboardSnapshotEligibility {
                .eligible(snap)
            }
            func writeTemporaryPlainText(_ text: String, expectedChangeCount: Int) -> Int? {
                changeCount = 99
                guard changeCount == expectedChangeCount else { return nil }
                writeTempCalls += 1
                changeCount += 1
                return changeCount
            }
            func writePlainTextWithoutSnapshot(_ text: String) -> Int? {
                writeWithoutSnapshotCalls += 1
                changeCount += 1
                return changeCount
            }
            func restoreIfStillHolding(_ snapshot: PasteboardSnapshot, heldChangeCount: Int) -> Bool { false }
            func copyExplicitUserText(_ text: String) { changeCount += 1 }
        }

        let pbSnap = PasteboardSnapshot(changeCount: 10, isEmpty: false, rawEntries: ["public.utf8-plain-text": Data("old".utf8)])
        let pb = MutatingCopyPasteboard(snap: pbSnap)
        let prober = FakeTargetProber()
        prober.axAtomicInsertResult = false
        let poster = FakeEventPoster()
        let snap = TargetSnapshot(
            pid: 5555, bundleID: "com.example.electron",
            windowIdentity: AnyHashable("w"), elementIdentity: AnyHashable("e"),
            role: "AXWebArea", initialSelection: nil,
            providedSelectionAtStart: false, initialValue: nil
        )
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: ManualClock())
        let outcome = await injector.deliver(text: "語音文字", to: snap, submitReturn: true, isCancelled: { false })
        XCTAssertEqual(outcome, .clipboardChanged(preservedText: "語音文字"))
        XCTAssertEqual(pb.writeWithoutSnapshotCalls, 0)
        XCTAssertEqual(poster.commandVCount, 0)
        XCTAssertEqual(poster.returnCount, 0)
    }

    // P1-6: Two rapid consecutive dictations BEFORE 600ms restore MUST restore true original clipboard!
    // And if user copies something new in between, their new copy MUST win!
    func testP1_6_RapidConsecutiveDictationsInheritOriginalClipboard() async {
        final class LiveMemoryPasteboard: PasteboardControlling, @unchecked Sendable {
            private let lock = NSLock()
            var changeCount = 10
            var entries: [String: Data] = ["public.utf8-plain-text": Data("原始資料".utf8)]
            var currentText: String {
                lock.withLock {
                    entries["public.utf8-plain-text"].flatMap { String(data: $0, encoding: .utf8) } ?? ""
                }
            }
            func currentChangeCount() -> Int { lock.withLock { changeCount } }
            func capturePlainTextSnapshotIfEligible(maxBytes: Int, timeoutSeconds: TimeInterval) async -> PasteboardSnapshotEligibility {
                lock.withLock {
                    .eligible(PasteboardSnapshot(changeCount: changeCount, isEmpty: entries.isEmpty, rawEntries: entries))
                }
            }
            func writeTemporaryPlainText(_ text: String, expectedChangeCount: Int) -> Int? {
                lock.withLock {
                    guard changeCount == expectedChangeCount else { return nil }
                    entries = ["public.utf8-plain-text": Data(text.utf8)]
                    changeCount += 1
                    return changeCount
                }
            }
            func writePlainTextWithoutSnapshot(_ text: String) -> Int? {
                lock.withLock {
                    entries = ["public.utf8-plain-text": Data(text.utf8)]
                    changeCount += 1
                    return changeCount
                }
            }
            func restoreIfStillHolding(_ snapshot: PasteboardSnapshot, heldChangeCount: Int) -> Bool {
                lock.withLock {
                    guard changeCount == heldChangeCount else { return false }
                    entries = snapshot.rawEntries
                    changeCount += 1
                    return true
                }
            }
            func copyExplicitUserText(_ text: String) {
                lock.withLock {
                    entries = ["public.utf8-plain-text": Data(text.utf8)]
                    changeCount += 1
                }
            }
        }

        let pb = LiveMemoryPasteboard()
        let prober = FakeTargetProber()
        let poster = FakeEventPoster()
        let snap = TargetSnapshot(
            pid: 5555, bundleID: "com.example.web",
            windowIdentity: AnyHashable("w"), elementIdentity: AnyHashable("e"),
            role: "AXWebArea", initialSelection: nil,
            providedSelectionAtStart: false, initialValue: nil
        )
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: DelayedFlagClock())

        let r1 = await injector.deliver(text: "第一段口述", to: snap, submitReturn: false, isCancelled: { false })
        XCTAssertEqual(r1, .insertedOnly)
        XCTAssertEqual(pb.currentText, "第一段口述")

        // Dictation #2 runs while Dictation #1's 600ms restore is still pending!
        let r2 = await injector.deliver(text: "第二段口述", to: snap, submitReturn: false, isCancelled: { false })
        XCTAssertEqual(r2, .insertedOnly)
        XCTAssertEqual(pb.currentText, "第二段口述")

        injector.flushPendingClipboardRestoresImmediately()
        XCTAssertEqual(pb.currentText, "原始資料", "Must restore true original clipboard, NOT dictation #1!")

        // Repeat 50 consecutive cycles: original clipboard is always preserved!
        for i in 0..<50 {
            let res = await injector.deliver(text: "連續測試\(i)", to: snap, submitReturn: false, isCancelled: { false })
            XCTAssertEqual(res, .insertedOnly)
        }
        injector.flushPendingClipboardRestoresImmediately()
        XCTAssertEqual(pb.currentText, "原始資料")

        // User copies newer content mid-window -> restore MUST NOT overwrite it!
        _ = await injector.deliver(text: "第三段", to: snap, submitReturn: false, isCancelled: { false })
        pb.copyExplicitUserText("使用者新複製")
        injector.flushPendingClipboardRestoresImmediately()
        XCTAssertEqual(pb.currentText, "使用者新複製")
    }

    // P1-9: Before AX direct insertion, focus change or held modifiers MUST block write!
    func testP1_9_AXDirectInsertRechecksFocusModifiersAndCancel() async {
        do {
            let prober = FakeTargetProber()
            prober.axAtomicInsertResult = true
            prober.focusSequence = [
                .same(selection: UTF16Range(location: 0, length: 0)),
                .changed
            ]
            let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "office_500mb"))
            let poster = FakeEventPoster()
            let snap = TargetSnapshot(
                pid: 5555, bundleID: "com.apple.TextEdit",
                windowIdentity: AnyHashable("w"), elementIdentity: AnyHashable("e"),
                role: "AXTextArea", initialSelection: UTF16Range(location: 0, length: 0),
                providedSelectionAtStart: true, initialValue: ""
            )
            let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: ManualClock())
            let outcome = await injector.deliver(text: "不該寫入", to: snap, submitReturn: false, isCancelled: { false })
            XCTAssertEqual(outcome, .focusChanged(preservedText: "不該寫入"))
            XCTAssertTrue(prober.axAtomicInsertTexts.isEmpty)
        }

        do {
            final class LateModifierProber: TargetProbing, @unchecked Sendable {
                private let lock = NSLock()
                var verifyCalls = 0
                var insertTexts: [String] = []
                func captureInitialTarget() async -> Result<TargetSnapshot, TargetCaptureFailure> { .failure(.nonEditableOrMissingElement) }
                func verifyFocus(against snapshot: TargetSnapshot, expectedSelection: UTF16Range?, allowUnchangedOriginalSelection: Bool) async -> TargetCheckState {
                    lock.withLock { verifyCalls += 1 }
                    return .same(selection: snapshot.initialSelection)
                }
                func readbackSample(for snapshot: TargetSnapshot, expectedRange: UTF16Range?) async -> TargetReadbackSample {
                    TargetReadbackSample(checkState: .same(selection: nil), selection: nil, stringAtExpectedRange: nil, fullValue: nil)
                }
                func insertTextAtomicallyViaAccessibility(_ text: String, into snapshot: TargetSnapshot) -> Bool {
                    lock.withLock { insertTexts.append(text) }
                    return true
                }
                func arePhysicalModifiersPressed() -> Bool {
                    lock.withLock { verifyCalls >= 2 }
                }
                func isTargetStillAuthorized(bundleID: String) -> Bool { true }
            }
            let prober = LateModifierProber()
            let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "office_500mb"))
            let poster = FakeEventPoster()
            let snap = TargetSnapshot(
                pid: 5555, bundleID: "com.apple.TextEdit",
                windowIdentity: AnyHashable("w"), elementIdentity: AnyHashable("e"),
                role: "AXTextArea", initialSelection: UTF16Range(location: 0, length: 0),
                providedSelectionAtStart: true, initialValue: ""
            )
            let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: ManualClock())
            let outcome = await injector.deliver(text: "按住修飾鍵", to: snap, submitReturn: false, isCancelled: { false })
            XCTAssertEqual(outcome, .modifiersHeld(preservedText: "按住修飾鍵"))
            XCTAssertTrue(prober.insertTexts.isEmpty)
        }
    }

    // P2-10: ModelStore.verifyFile on 64 MiB file stays flat in RAM (~1 MiB reused buffer) and rejects symlinks.
    func testP2_10_ModelStoreVerifyFileUsesBoundedMemory() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("p2-10-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sizeBytes: Int = 64 * 1024 * 1024
        let fileURL = dir.appendingPathComponent("large.gguf")
        let chunk = Data(repeating: 0x41, count: 1024 * 1024)
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        let wh = try FileHandle(forWritingTo: fileURL)
        for _ in 0..<64 {
            try wh.write(contentsOf: chunk)
        }
        try wh.close()

        let before = residentMiB()
        let result = ModelStore.verifyFile(at: fileURL, expectedBytes: Int64(sizeBytes), expectedSHA256: "0000")
        let after = residentMiB()
        if case .failure(.checksumMismatch) = result {
            // Expected
        } else {
            XCTFail("Expected checksumMismatch, got \(result)")
        }
        let deltaMB = max(0, after - before)
        print(String(format: "[P2-10-HASH-64MIB] rss: %.1f -> %.1f MiB (delta: %.2f MiB)", before, after, deltaMB))
        XCTAssertLessThan(deltaMB, 12.0, "64 MiB SHA-256 verification delta should stay minimal (actual: \(String(format: "%.2f", deltaMB)) MiB)")

        // Verify symlink rejected
        let linkURL = dir.appendingPathComponent("link.gguf")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: fileURL)
        if case .failure(.symlinkRejected) = ModelStore.verifyFile(at: linkURL, expectedBytes: Int64(sizeBytes), expectedSHA256: "0000") {
            // Expected
        } else {
            XCTFail("Symlink must be rejected")
        }
    }

    // P2-11: BoundedSpeechStreamPolicy explicitly records overflow rather than silently dropping audio.
    func testP2_11_BoundedSpeechStreamPolicyDetectsOverflow() {
        var policy = BoundedSpeechStreamPolicy(maxBufferedChunks: 4)
        XCTAssertTrue(policy.recordYieldResult(dropped: false))
        XCTAssertFalse(policy.didOverflow)
        XCTAssertFalse(policy.recordYieldResult(dropped: true))
        XCTAssertTrue(policy.didOverflow)
    }

    // P2-12 + Idle capability semantic equality + Soak tests (100 normal + 100 cancel + 100 interleaved!).
    @MainActor
    func testP2_12_AndCoordinatorSoak100NormalCancelInterleaved() async throws {
        // CapabilitySnapshot ignores checkedAt in semantic comparison
        let t1 = Date(timeIntervalSince1970: 100)
        let t2 = Date(timeIntervalSince1970: 200)
        let c1 = CapabilitySnapshot(osVersion: OSVersionInfo(major: 26, minor: 0), microphone: .authorized, crossAppScope: .globalAllApps, hasAnyCrossAppGrant: true, currentTargetAllowed: true, eventTapHealth: .activeGlobal, inputMonitoringGranted: true, frontmostBundleID: "a", frontmostPID: 1, frontmostIsSelf: false, checkedAt: t1)
        let c2 = CapabilitySnapshot(osVersion: OSVersionInfo(major: 26, minor: 0), microphone: .authorized, crossAppScope: .globalAllApps, hasAnyCrossAppGrant: true, currentTargetAllowed: true, eventTapHealth: .activeGlobal, inputMonitoringGranted: true, frontmostBundleID: "a", frontmostPID: 1, frontmostIsSelf: false, checkedAt: t2)
        XCTAssertTrue(c1.hasSameState(as: c2))

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("soak-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelURL = dir.appendingPathComponent("nano.gguf")
        let modelData = Data("GGUF".utf8)
        try modelData.write(to: modelURL)
        let modelStore = ModelStore(
            modelFileURL: modelURL,
            expectedBytes: Int64(modelData.count),
            expectedSHA256: "0",
            diskChecker: MockDiskChecker(bytes: 1_000_000_000)
        )
        let settingsStore = SettingsStore(fileURL: dir.appendingPathComponent("settings.json"))
        settingsStore.update { $0.submitOnEnter = true; $0.polisher = .off }

        let audio = TrackingAudioCapture()
        let worker = FakeNanoWorker()
        worker.nextResponse = NanoWorkerResponse(requestID: 1, status: .ok, text: "測試")
        let snap = TargetSnapshot(
            pid: 7777, bundleID: "com.example.web",
            windowIdentity: AnyHashable("w"), elementIdentity: AnyHashable("e"),
            role: "AXWebArea", initialSelection: nil,
            providedSelectionAtStart: false, initialValue: nil
        )
        let prober = FakeTargetProber()
        prober.captureResult = .success(snap)
        prober.defaultFocus = .same(selection: nil)
        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
        let poster = FakeEventPoster()
        let clock = DelayedFlagClock()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: clock)
        let polisher = DelayedPolisher(delayNs: 0, result: PolishResult(adoptedCandidate: false, text: ""))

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
            recentTextStore: RecentTextStore(clock: clock),
            clock: clock
        )

        let fdBefore = openFileDescriptorCount()
        let rssBefore = residentMiB()

        // 100 normal dictations
        for _ in 0..<100 {
            coord.startExternalDictation()
            for _ in 0..<10 where coord.uiState.phase != .listening { await Task.yield() }
            coord.handleGestureAction(.finishAndSubmit)
            for _ in 0..<40 where coord.uiState.phase != .idle && coord.uiState.phase != .notice {
                try await Task.sleep(nanoseconds: 500_000)
            }
        }
        XCTAssertEqual(poster.commandVCount, 100)
        XCTAssertEqual(poster.returnCount, 100)
        XCTAssertGreaterThanOrEqual(audio.clearCount, 100, "clearRecordedSamples MUST be called after every round")

        // 100 start + cancel
        for _ in 0..<100 {
            coord.startExternalDictation()
            await Task.yield()
            coord.cancelActiveRound()
        }
        XCTAssertEqual(coord.uiState.phase, .idle)

        // 100 rapid interleaved start/cancel
        for i in 0..<100 {
            coord.startExternalDictation()
            if i % 2 == 0 {
                coord.cancelActiveRound()
            } else {
                await Task.yield()
                coord.handleGestureAction(.finishInsertOnly)
                await Task.yield()
                coord.cancelActiveRound()
            }
        }
        coord.cancelActiveRound()
        XCTAssertEqual(coord.uiState.phase, .idle)

        let fdAfter = openFileDescriptorCount()
        let rssAfter = residentMiB()
        print(String(format: "[SOAK-COORD-300] fd: %d -> %d, rss: %.1f -> %.1f MiB, clearCalls: %d", fdBefore, fdAfter, rssBefore, rssAfter, audio.clearCount))
        XCTAssertLessThanOrEqual(fdAfter - fdBefore, 8, "FD leak in 300-round soak: \(fdBefore) -> \(fdAfter)")
        XCTAssertLessThan(rssAfter - rssBefore, 40.0, "RSS growth in 300-round soak: \(String(format: "%.1f", rssBefore)) -> \(String(format: "%.1f", rssAfter)) MiB")
    }

    // Soak: 50 consecutive real NanoWorkerClient rounds (verifies v1.2.2 stderr fix + zero FD/process leak!).
    func testSoak50RealNanoWorkerRoundsNoLeakNoSpin() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nw-soak-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelURL = dir.appendingPathComponent("fake.gguf")
        try Data("GGUF".utf8).write(to: modelURL)

        let helperURL = dir.appendingPathComponent("echo-worker.py")
        let script = """
        #!/usr/bin/env python3
        import sys, struct
        sys.stderr.write("startup-noise\\n" * 32)
        sys.stderr.flush()
        msg = b"MTL0"
        sys.stdout.buffer.write(struct.pack("<IHHI", 0x434A5631, 1, 0, len(msg)) + msg)
        sys.stdout.buffer.flush()
        while True:
            hdr = sys.stdin.buffer.read(18)
            if len(hdr) < 18:
                break
            ver, req_id, kind, lang_len, n_samples = struct.unpack("<IQBBI", hdr)
            if lang_len > 0:
                sys.stdin.buffer.read(lang_len)
            if n_samples > 0:
                sys.stdin.buffer.read(n_samples * 4)
            out = b"ok"
            sys.stdout.buffer.write(struct.pack("<IQBI", 1, req_id, 0, len(out)) + out)
            sys.stdout.buffer.flush()
        """
        try Data(script.utf8).write(to: helperURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helperURL.path)

        let client = NanoWorkerClient(helperURLProvider: { helperURL })
        let fdBefore = openFileDescriptorCount()
        let samples = [Float](repeating: 0.05, count: 1600)

        for _ in 0..<50 {
            _ = try await client.prepareSession(modelURL: modelURL, languageCode: "zh")
            let resp = try await client.transcribe(kind: .final, languageCode: "zh", samples: samples, timeoutSeconds: 2.0)
            XCTAssertEqual(resp.status, .ok)
            XCTAssertEqual(resp.text, "ok")
            await client.terminateSession()
        }

        try await Task.sleep(nanoseconds: 250_000_000)
        let fdAfter = openFileDescriptorCount()
        print(String(format: "[SOAK-WORKER-50] fd: %d -> %d", fdBefore, fdAfter))
        XCTAssertLessThanOrEqual(fdAfter - fdBefore, 6, "FD leak after 50 worker rounds: \(fdBefore) -> \(fdAfter)")
    }

    // v1.2.4 regression: cancelling an in-flight `.preview` MUST NOT kill the warm worker process
    // (AsyncTimeout.run previously invoked `onTimeout` inside `onCancel`), AND a multi-chunk 10s final
    // PCM payload (>64 KB pipe buffer) must succeed immediately afterward on the same worker!
    func testV124_CancelInFlightPreviewDoesNotKillWorkerAndLongFinalSucceeds() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("v124-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelURL = dir.appendingPathComponent("fake.gguf")
        try Data("GGUF".utf8).write(to: modelURL)

        let helperURL = dir.appendingPathComponent("preview-and-final-worker.py")
        let script = """
        #!/usr/bin/env python3
        import sys, struct, time
        msg = b"MTL0"
        sys.stdout.buffer.write(struct.pack("<IHHI", 0x434A5631, 1, 0, len(msg)) + msg)
        sys.stdout.buffer.flush()
        def read_exact(n):
            chunks = []
            got = 0
            while got < n:
                b = sys.stdin.buffer.read(n - got)
                if not b:
                    return None
                chunks.append(b)
                got += len(b)
            return b"".join(chunks)
        while True:
            hdr = read_exact(18)
            if hdr is None:
                break
            ver, req_id, kind, lang_len, n_samples = struct.unpack("<IQBBI", hdr)
            if lang_len > 0:
                if read_exact(lang_len) is None:
                    break
            if n_samples > 0:
                if read_exact(n_samples * 4) is None:
                    break
            if kind == 1: # preview takes ~250ms so caller cancels mid-flight
                time.sleep(0.25)
                out = "預覽".encode("utf-8")
            else: # final
                out = f"完整長句:{n_samples}".encode("utf-8")
            sys.stdout.buffer.write(struct.pack("<IQBI", 1, req_id, 0, len(out)) + out)
            sys.stdout.buffer.flush()
        """
        try Data(script.utf8).write(to: helperURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helperURL.path)

        let client = NanoWorkerClient(helperURLProvider: { helperURL })
        _ = try await client.prepareSession(modelURL: modelURL, languageCode: "zh")

        let previewSamples = [Float](repeating: 0.05, count: 64_000) // 4s = 256 KB
        let previewTask = Task {
            try await client.transcribe(
                kind: .preview,
                languageCode: "zh",
                samples: previewSamples,
                timeoutSeconds: 8.0
            )
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        previewTask.cancel()
        _ = try? await previewTask.value

        // Immediately send 10s (160,000 samples = 640 KB, > pipe buffer) `.final` on the SAME warm worker.
        let tenSecondSamples = [Float](repeating: 0.05, count: 160_000)
        let finalResp = try await client.transcribe(
            kind: .final,
            languageCode: "zh",
            samples: tenSecondSamples,
            timeoutSeconds: 5.0
        )
        XCTAssertEqual(finalResp.status, .ok)
        XCTAssertEqual(finalResp.text, "完整長句:160000")
        await client.terminateSession()
    }

    // v1.2.4 regression: if a genuine preview timeout or transient crash ended the worker before `.final`,
    // DictationCoordinator respawns once and retries `.final` with the captured audio instead of failing.
    @MainActor
    func testV124_CoordinatorRecoversOnceIfFinalHitsProcessCrashed() async throws {
        final class RecoveringOnceWorker: NanoWorkerManaging, @unchecked Sendable {
            private let lock = NSLock()
            var prepareCalls = 0
            var finalCalls = 0
            func prepareSession(modelURL: URL, languageCode: String) async throws -> String {
                lock.withLock { prepareCalls += 1 }
                return "MTL0"
            }
            func transcribe(kind: NanoWorkerRequestKind, languageCode: String, samples: [Float], timeoutSeconds: TimeInterval) async throws -> NanoWorkerResponse {
                if kind == .preview {
                    return NanoWorkerResponse(requestID: 1, status: .ok, text: "預覽")
                }
                let attempt = lock.withLock { () -> Int in
                    finalCalls += 1
                    return finalCalls
                }
                if attempt == 1 {
                    throw NanoWorkerError.processCrashed
                }
                return NanoWorkerResponse(requestID: 2, status: .ok, text: "恢復成功")
            }
            func terminateSession() async {}
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("v124-recover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelURL = dir.appendingPathComponent("nano.gguf")
        let modelData = Data("GGUF".utf8)
        try modelData.write(to: modelURL)
        let modelStore = ModelStore(
            modelFileURL: modelURL,
            expectedBytes: Int64(modelData.count),
            expectedSHA256: "0",
            diskChecker: MockDiskChecker(bytes: 1_000_000_000)
        )
        let settingsStore = SettingsStore(fileURL: dir.appendingPathComponent("settings.json"))
        settingsStore.update { $0.submitOnEnter = true; $0.polisher = .off }

        let audio = TrackingAudioCapture()
        let worker = RecoveringOnceWorker()
        let snap = TargetSnapshot(
            pid: 8888, bundleID: "com.google.antigravity",
            windowIdentity: AnyHashable("w"), elementIdentity: AnyHashable("e"),
            role: "AXTextArea", initialSelection: UTF16Range(location: 0, length: 0),
            providedSelectionAtStart: true, initialValue: ""
        )
        let prober = FakeTargetProber()
        prober.captureResult = .success(snap)
        prober.defaultFocus = .same(selection: snap.initialSelection)
        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
        let poster = FakeEventPoster()
        let clock = DelayedFlagClock()
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: clock)
        let polisher = DelayedPolisher(delayNs: 0, result: PolishResult(adoptedCandidate: false, text: ""))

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
            recentTextStore: RecentTextStore(clock: clock),
            clock: clock
        )

        coord.startExternalDictation()
        for _ in 0..<10 where coord.uiState.phase != .listening { await Task.yield() }
        coord.handleGestureAction(.finishAndSubmit)
        for _ in 0..<50 where coord.uiState.phase != .idle && coord.uiState.phase != .notice {
            try await Task.sleep(nanoseconds: 500_000)
        }
        XCTAssertEqual(worker.prepareCalls, 2)
        XCTAssertEqual(worker.finalCalls, 2)
        XCTAssertEqual(pb.lastWrittenText, "恢復成功")
        XCTAssertEqual(poster.commandVCount, 1)
        XCTAssertEqual(poster.returnCount, 1)
    }

    // v1.2.4 regression: Electron/Chromium empty or placeholder-only AXTextArea composers
    // (like Antigravity) returning stale `""`, placeholder, `0`, or empty range string MUST
    // NOT trigger false "原輸入框沒有收到文字。" warnings, while real non-empty drafts and
    // native single-line fields remain strictly protected against mis-send!
    func testV124_EmptyAndPlaceholderElectronTextAreaCompatibilityAndDiagnostics() async {
        final class MemoryDiagnostics: FocusDiagnosticsLogging, @unchecked Sendable {
            private let lock = NSLock()
            var events: [FocusDiagnosticEvent] = []
            func record(_ event: FocusDiagnosticEvent) { lock.withLock { events.append(event) } }
            func snapshot() -> [FocusDiagnosticEvent] { lock.withLock { events } }
        }

        // (a) Empty Electron AXTextArea with stale `""`, `charCount == 0`, `range == ""`, `(0,0)`
        do {
            let snap = TargetSnapshot(
                pid: 1326, bundleID: "com.google.antigravity",
                windowIdentity: AnyHashable("w1"), elementIdentity: AnyHashable("e1"),
                role: "AXTextArea", initialSelection: UTF16Range(location: 0, length: 0),
                providedSelectionAtStart: true, initialValue: "", initialCharacterCount: 0
            )
            let prober = FakeTargetProber()
            prober.defaultFocus = .same(selection: snap.initialSelection)
            prober.readbackHandler = { _, _, _ in
                TargetReadbackSample(
                    checkState: .same(selection: snap.initialSelection),
                    selection: snap.initialSelection,
                    stringAtExpectedRange: "",
                    fullValue: "",
                    characterCount: 0
                )
            }
            let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
            let poster = FakeEventPoster()
            let diag = MemoryDiagnostics()
            let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: ManualClock(), diagnostics: diag)
            let outcome = await injector.deliver(text: "幫我檢查一下是不是已經發佈了。", to: snap, submitReturn: true, isCancelled: { false })
            XCTAssertEqual(outcome, .insertedAndSubmitted)
            XCTAssertEqual(poster.returnCount, 1)
        }

        // (b) Placeholder-only Electron AXTextArea reporting unchanged placeholder string
        do {
            let placeholder = "Ask anything, @ to mention, / for actions"
            let snap = TargetSnapshot(
                pid: 1326, bundleID: "com.google.antigravity",
                windowIdentity: AnyHashable("w1"), elementIdentity: AnyHashable("e1"),
                role: "AXTextArea", initialSelection: UTF16Range(location: 0, length: 0),
                providedSelectionAtStart: true, initialValue: placeholder,
                initialCharacterCount: placeholder.utf16.count,
                initialValueMatchesPlaceholder: true
            )
            let prober = FakeTargetProber()
            prober.defaultFocus = .same(selection: snap.initialSelection)
            prober.readbackHandler = { _, _, _ in
                TargetReadbackSample(
                    checkState: .same(selection: snap.initialSelection),
                    selection: snap.initialSelection,
                    stringAtExpectedRange: "",
                    fullValue: placeholder,
                    characterCount: placeholder.utf16.count
                )
            }
            let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
            let poster = FakeEventPoster()
            let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: ManualClock(), diagnostics: MemoryDiagnostics())
            let outcome = await injector.deliver(text: "正式發佈出去", to: snap, submitReturn: true, isCancelled: { false })
            XCTAssertEqual(outcome, .insertedAndSubmitted)
            XCTAssertEqual(poster.returnCount, 1)
        }

        // (c) Stale fullValue but positive forward cursor move -> confirmed
        do {
            let snap = TargetSnapshot(
                pid: 1326, bundleID: "com.example.editor",
                windowIdentity: AnyHashable("w1"), elementIdentity: AnyHashable("e1"),
                role: "AXTextArea", initialSelection: UTF16Range(location: 2, length: 0),
                providedSelectionAtStart: true, initialValue: "草稿"
            )
            let prober = FakeTargetProber()
            prober.defaultFocus = .same(selection: snap.initialSelection)
            prober.readbackHandler = { _, _, _ in
                TargetReadbackSample(
                    checkState: .same(selection: UTF16Range(location: 8, length: 0)),
                    selection: UTF16Range(location: 8, length: 0),
                    stringAtExpectedRange: nil,
                    fullValue: "草稿"
                )
            }
            let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
            let poster = FakeEventPoster()
            let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: ManualClock(), diagnostics: MemoryDiagnostics())
            let outcome = await injector.deliver(text: "追加六個字元", to: snap, submitReturn: true, isCancelled: { false })
            XCTAssertEqual(outcome, .insertedAndSubmitted)
            XCTAssertEqual(poster.returnCount, 1)
        }

        // (d) Empty native single-line AXTextField unchanged -> still strictly rejects Return
        do {
            let snap = TargetSnapshot(
                pid: 5555, bundleID: "com.apple.Safari",
                windowIdentity: AnyHashable("w1"), elementIdentity: AnyHashable("e1"),
                role: "AXTextField", initialSelection: UTF16Range(location: 0, length: 0),
                providedSelectionAtStart: true, initialValue: "", initialCharacterCount: 0
            )
            let prober = FakeTargetProber()
            prober.defaultFocus = .same(selection: snap.initialSelection)
            prober.readbackHandler = { _, _, _ in
                TargetReadbackSample(
                    checkState: .same(selection: snap.initialSelection),
                    selection: snap.initialSelection,
                    stringAtExpectedRange: "",
                    fullValue: "",
                    characterCount: 0
                )
            }
            let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
            let poster = FakeEventPoster()
            let diag = MemoryDiagnostics()
            let injector = TextInjector(prober: prober, pasteboard: pb, poster: poster, clock: ManualClock(), diagnostics: diag)
            let secretText = "機密測試文字"
            let outcome = await injector.deliver(text: secretText, to: snap, submitReturn: true, isCancelled: { false })
            XCTAssertEqual(outcome, .textNotReceived(preservedText: secretText))
            XCTAssertEqual(poster.returnCount, 0)

            let events = diag.snapshot()
            XCTAssertEqual(events.count, 1)
            XCTAssertEqual(events[0].outcome, "post_paste_not_received")
            let encoded = String(data: try! JSONEncoder().encode(events[0]), encoding: .utf8) ?? ""
            XCTAssertFalse(encoded.contains(secretText), "Diagnostic log must NEVER contain user text")
        }
    }
}
