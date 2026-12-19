import XCTest
import CryptoKit
@testable import ChengjingCore

struct MockDiskChecker: DiskSpaceChecking {
    let bytes: Int64?
    func availableBytes(at url: URL) -> Int64? { bytes }
}

final class ModelStoreTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("model-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MOD01: Floor percentage never prematurely rounds to 100%
    func testMOD01ProgressFloorPercentNeverRoundsPrematurely() {
        let st1 = ModelInstallState.downloading(writtenBytes: 216_394_000, totalBytes: 527_797_280)
        XCTAssertEqual(st1.floorPercent, 40) // 40.999...% must floor to 40%, per Spec §05.2!
        XCTAssertEqual(st1.progressFraction, 216_394_000.0 / 527_797_280.0, accuracy: 0.001)

        let stNear = ModelInstallState.downloading(writtenBytes: 527_700_000, totalBytes: 527_797_280)
        XCTAssertEqual(stNear.floorPercent, 99) // Must NOT show 100% before verification!
    }

    // MOD02: Cancelled download invalidates late callback and never overwrites installed model
    func testMOD02CancelledDownloadIgnoresLateInstall() throws {
        let dir = try makeTempDir()
        let modelURL = dir.appendingPathComponent("nano.gguf")
        let payload = Data("GGUF-VALID-BYTES-123456".utf8)
        let hash = sha256Hex(payload)

        let store = ModelStore(
            modelFileURL: modelURL,
            expectedBytes: Int64(payload.count),
            expectedSHA256: hash,
            requiredFreeBytes: Int64(payload.count) + 100,
            diskChecker: MockDiskChecker(bytes: 1_000_000_000)
        )

        let tempFile = dir.appendingPathComponent("late.tmp")
        try payload.write(to: tempFile)

        // Simulate stale download ID (999) when active ID is 0 (cancelled/invalidated)
        let res = store.verifyAndAtomicallyInstall(downloadedTempURL: tempFile, forDownloadID: 999)
        if case .failure = res {} else { XCTFail("Stale download ID must fail") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelURL.path))
    }

    // MOD03: Disk space check, HTML rejection, truncated/tampered checksum rejected while keeping previous valid model
    func testMOD03DiskSpaceSymlinkHTMLAndCorruptionKeepPreviousValidFile() async throws {
        let dir = try makeTempDir()
        let modelURL = dir.appendingPathComponent("nano.gguf")
        let validPayload = Data("GGUF-ORIGINAL-GOOD-MODEL-DATA".utf8)
        let validHash = sha256Hex(validPayload)

        // Insufficient disk space blocks download start
        let lowDiskStore = ModelStore(
            modelFileURL: modelURL,
            expectedBytes: Int64(validPayload.count),
            expectedSHA256: validHash,
            requiredFreeBytes: 600_000_000,
            diskChecker: MockDiskChecker(bytes: 100_000_000)
        )
        XCTAssertNil(lowDiskStore.startDownload())
        if case .failed(.insufficientDiskSpace) = lowDiskStore.state {} else {
            XCTFail("Expected insufficientDiskSpace, got \(lowDiskStore.state)")
        }

        // Write valid installed model first
        try validPayload.write(to: modelURL)

        // Tampered file verification fails
        let badTemp = dir.appendingPathComponent("bad.tmp")
        try Data("GGUF-TAMPERED-BAD-MODEL-DATA!".utf8).write(to: badTemp)
        let badVerify = ModelStore.verifyFile(at: badTemp, expectedBytes: Int64(validPayload.count), expectedSHA256: validHash)
        if case .failure(.checksumMismatch) = badVerify {} else { XCTFail("Expected checksumMismatch, got \(badVerify)") }

        // HTML error page rejected
        let htmlTemp = dir.appendingPathComponent("error.html")
        try Data("<!DOCTYPE html><html><body>502</body></html>".utf8).write(to: htmlTemp)
        let htmlVerify = ModelStore.verifyFile(at: htmlTemp, expectedBytes: Int64(validPayload.count), expectedSHA256: validHash)
        if case .failure(.htmlOrCorruptedPayload) = htmlVerify {} else { XCTFail("Expected htmlOrCorruptedPayload, got \(htmlVerify)") }

        // Symlink rejected
        let linkURL = dir.appendingPathComponent("link.gguf")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: modelURL)
        let linkVerify = ModelStore.verifyFile(at: linkURL, expectedBytes: Int64(validPayload.count), expectedSHA256: validHash)
        if case .failure(.symlinkRejected) = linkVerify {} else { XCTFail("Expected symlinkRejected, got \(linkVerify)") }

        // Original valid file still intact!
        XCTAssertEqual(try Data(contentsOf: modelURL), validPayload)

        // Startup re-verification quarantines a corrupted installed file
        try Data("GGUF-CORRUPTED-ON-DISK-DATA!!".utf8).write(to: modelURL)
        let verifyStore = ModelStore(
            modelFileURL: modelURL,
            expectedBytes: Int64(validPayload.count),
            expectedSHA256: validHash,
            diskChecker: MockDiskChecker(bytes: 1_000_000_000)
        )
        let ok = await verifyStore.verifyInstalledModelOnStartup()
        XCTAssertFalse(ok)
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelURL.path))
    }

    func testTrustedDownloadURLValidation() {
        XCTAssertTrue(ModelStore.isTrustedDownloadURL(AppMetadata.cohereDownloadURL))
        XCTAssertTrue(ModelStore.isTrustedDownloadURL(URL(string: "https://cas-bridge.xethub.hf.co/abc")!))
        XCTAssertFalse(ModelStore.isTrustedDownloadURL(URL(string: "http://huggingface.co/file")!))
        XCTAssertFalse(ModelStore.isTrustedDownloadURL(URL(string: "https://evil.example.com/file")!))
    }

    func testNanoWorkerWireCodecRoundTripAndBounds() throws {
        let encoded = try NanoWorkerWireCodec.encodeRequest(
            requestID: 42,
            kind: .final,
            language: "zh",
            samples: [0.25, -0.5]
        )
        // Header (18) + lang (2) + 2 floats (8) = 28 bytes
        XCTAssertEqual(encoded.count, 28)

        // Oversized sample count rejected before writing to pipe
        XCTAssertThrowsError(try NanoWorkerWireCodec.encodeRequest(
            requestID: 1,
            kind: .preview,
            language: "this-language-is-far-too-long",
            samples: [0.0]
        ))

        // Handshake header decode
        var hs = Data()
        var magic = NanoWorkerWireCodec.handshakeMagic.littleEndian
        var ver = UInt16(1).littleEndian
        var status = UInt16(0).littleEndian
        var msgLen = UInt32(5).littleEndian
        withUnsafeBytes(of: &magic) { hs.append(contentsOf: $0) }
        withUnsafeBytes(of: &ver) { hs.append(contentsOf: $0) }
        withUnsafeBytes(of: &status) { hs.append(contentsOf: $0) }
        withUnsafeBytes(of: &msgLen) { hs.append(contentsOf: $0) }
        let decodedHS = try NanoWorkerWireCodec.decodeHandshakeHeader(hs)
        XCTAssertEqual(decodedHS.status, 0)
        XCTAssertEqual(decodedHS.msgLen, 5)
    }
}
