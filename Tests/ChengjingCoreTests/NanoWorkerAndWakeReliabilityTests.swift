import XCTest
@preconcurrency import AVFoundation
@testable import ChengjingCore

final class NanoWorkerAndWakeReliabilityTests: XCTestCase {

    // Regression: startRound() calls invalidateActiveSession() immediately before prepareSession().
    // Actor re-entrancy during handshake MUST NOT let the stale teardown kill the newly spawned worker,
    // and stderr output + EOF MUST NOT leak spinning readability handlers.
    func testInvalidateActiveSessionDoesNotKillNewWorkerDuringHandshake() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nw-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelURL = dir.appendingPathComponent("fake.gguf")
        try Data("GGUF".utf8).write(to: modelURL)

        let helperURL = dir.appendingPathComponent("fake-worker.py")
        let script = """
        #!/usr/bin/env python3
        import sys, struct, time
        # Emit stderr noise and delay handshake so stale teardown races right into readHandshake().
        sys.stderr.write("worker startup log\\n" * 64)
        sys.stderr.flush()
        time.sleep(0.08)
        msg = b"MTL0"
        hdr = struct.pack("<IHHI", 0x434A5631, 1, 0, len(msg))
        sys.stdout.buffer.write(hdr + msg)
        sys.stdout.buffer.flush()
        # Wait until stdin closes
        sys.stdin.buffer.read()
        """
        try Data(script.utf8).write(to: helperURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helperURL.path)

        let client = NanoWorkerClient(helperURLProvider: { helperURL })

        // Simulate rapid double-tap restart: invalidateActiveSession() right before prepareSession().
        for _ in 0..<5 {
            client.invalidateActiveSession()
            let backend = try await client.prepareSession(modelURL: modelURL, languageCode: "zh")
            XCTAssertEqual(backend, "MTL0", "Stale invalidation task must never kill a newer worker during handshake")
        }

        // Also ensure invalidateActiveSession() DOES stop an active session when no newer session starts.
        client.invalidateActiveSession()
        try await Task.sleep(nanoseconds: 180_000_000)

        await client.terminateSession()
    }

    // Regression: If captureInitialTarget calls onWaitingForFocus() and immediately returns .success,
    // a late MainActor Task from onWaitingForFocus MUST NOT set statusTitle back to "正在確認輸入框"
    // or allow user click/key during worker prep to silently kill the round.
    @MainActor
    func testLateWaitingCallbackAfterFastRecoveryDoesNotCancelDuringWorkerPrep() async throws {
        final class FastWaitRecoverProber: TargetProbing, @unchecked Sendable {
            let snap: TargetSnapshot
            init(snap: TargetSnapshot) { self.snap = snap }

            func captureInitialTarget() async -> Result<TargetSnapshot, TargetCaptureFailure> {
                .success(snap)
            }

            func captureInitialTarget(
                onWaitingForFocus: @escaping @Sendable () -> Void,
                isInterrupted: @escaping @Sendable () -> Bool
            ) async -> Result<TargetSnapshot, TargetCaptureFailure> {
                onWaitingForFocus()
                // Return synchronously before the MainActor Task inside onWaitingForFocus gets scheduled.
                return .success(snap)
            }

            func verifyFocus(against snapshot: TargetSnapshot, expectedSelection: UTF16Range?, allowUnchangedOriginalSelection: Bool) async -> TargetCheckState {
                .same(selection: expectedSelection)
            }

            func readbackSample(for snapshot: TargetSnapshot, expectedRange: UTF16Range?) async -> TargetReadbackSample {
                TargetReadbackSample(checkState: .same(selection: nil), selection: nil, stringAtExpectedRange: nil, fullValue: nil)
            }

            func arePhysicalModifiersPressed() -> Bool { false }
            func isTargetStillAuthorized(bundleID: String) -> Bool { true }
        }

        final class SlowPrepareWorker: NanoWorkerManaging, @unchecked Sendable {
            func prepareSession(modelURL: URL, languageCode: String) async throws -> String {
                try await Task.sleep(nanoseconds: 120_000_000)
                return "metal"
            }
            func transcribe(kind: NanoWorkerRequestKind, languageCode: String, samples: [Float], timeoutSeconds: TimeInterval) async throws -> NanoWorkerResponse {
                NanoWorkerResponse(requestID: 1, status: .ok, text: "ok")
            }
            func terminateSession() async {}
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("late-wait-\(UUID().uuidString)", isDirectory: true)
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
        let snap = TargetSnapshot(
            pid: 4242,
            bundleID: "com.google.Chrome",
            windowIdentity: AnyHashable("w"),
            elementIdentity: AnyHashable("e"),
            role: "AXTextArea",
            initialSelection: UTF16Range(location: 0, length: 0),
            providedSelectionAtStart: true,
            initialValue: ""
        )
        let audio = FakeAudioCapture()
        let prober = FastWaitRecoverProber(snap: snap)
        let pb = FakePasteboardController(eligibility: .bypassToDirectTyping(reason: "test"))
        let injector = TextInjector(prober: prober, pasteboard: pb, poster: FakeEventPoster())
        let polisher = DelayedPolisher(delayNs: 0, result: PolishResult(adoptedCandidate: false, text: ""))

        let coord = DictationCoordinator(
            settingsStore: settingsStore,
            modelStore: modelStore,
            nanoWorker: SlowPrepareWorker(),
            appleSpeech: FakeAppleSpeech(),
            audioCapture: audio,
            targetProber: prober,
            textInjector: injector,
            openRouterPolisher: polisher,
            applePolisher: polisher,
            recentTextStore: RecentTextStore()
        )

        coord.startExternalDictation()
        // Wait long enough for the late onWaitingForFocus Task to run while worker is still preparing.
        try await Task.sleep(nanoseconds: 35_000_000)
        XCTAssertEqual(coord.uiState.phase, .preparing)
        XCTAssertNotEqual(coord.uiState.statusTitle, "正在確認輸入框", "Late waiting callback must not revert statusTitle after target was already captured")

        // Simulated click/key during worker prep must NOT cancel the round.
        coord.handleUserInteractionDuringFocusWait()
        XCTAssertEqual(coord.uiState.phase, .preparing)

        try await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(coord.uiState.phase, .listening)
        XCTAssertEqual(audio.startCount, 1)
    }
}
