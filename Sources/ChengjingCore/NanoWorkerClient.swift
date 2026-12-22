import Foundation

public enum NanoWorkerRequestKind: UInt8, Sendable {
    case preview = 1
    case final = 2
    case shutdown = 3
}

public enum NanoWorkerResponseStatus: UInt8, Equatable, Sendable {
    case ok = 0
    case truncated = 1
    case failed = 2
}

public struct NanoWorkerResponse: Equatable, Sendable {
    public let requestID: UInt64
    public let status: NanoWorkerResponseStatus
    public let text: String

    public init(requestID: UInt64, status: NanoWorkerResponseStatus, text: String) {
        self.requestID = requestID
        self.status = status
        self.text = text
    }
}

public enum NanoWorkerError: Error, Equatable, Sendable {
    case helperBinaryMissing
    case modelFileMissing
    case handshakeFailed(String)
    case protocolViolation(String)
    case processCrashed
    case outputTruncated
    case inferenceFailed(String)
    case timedOut
    case cancelled
}

/// Pure wire codec for the ChengjingNanoWorker binary pipe protocol (Spec §13).
public enum NanoWorkerWireCodec {
    public static let handshakeMagic: UInt32 = 0x434A_5631 // "CJV1"
    public static let protocolVersion: UInt32 = 1
    public static let maxSamples: Int = 305 * 16_000
    public static let maxTextBytes: Int = 1_000_000
    public static let maxLanguageBytes: Int = 16

    public static func encodeRequest(
        requestID: UInt64,
        kind: NanoWorkerRequestKind,
        language: String,
        samples: [Float]
    ) throws -> Data {
        let langData = Data(language.utf8)
        guard langData.count <= maxLanguageBytes else {
            throw NanoWorkerError.protocolViolation("language_too_long")
        }
        guard samples.count <= maxSamples else {
            throw NanoWorkerError.protocolViolation("samples_exceed_limit")
        }

        var data = Data()
        data.reserveCapacity(18 + langData.count + samples.count * MemoryLayout<Float>.size)
        appendLE(protocolVersion, to: &data)
        appendLE(requestID, to: &data)
        data.append(kind.rawValue)
        data.append(UInt8(langData.count))
        appendLE(UInt32(samples.count), to: &data)
        data.append(langData)

        if !samples.isEmpty {
            samples.withUnsafeBufferPointer { ptr in
                for sample in ptr {
                    let bits = sample.bitPattern.littleEndian
                    withUnsafeBytes(of: bits) { data.append(contentsOf: $0) }
                }
            }
        }
        return data
    }

    public static func decodeHandshakeHeader(_ header: Data) throws -> (status: UInt16, msgLen: Int) {
        guard header.count == 12 else {
            throw NanoWorkerError.protocolViolation("short_handshake_header")
        }
        let magic = readUInt32LE(header, offset: 0)
        let version = readUInt16LE(header, offset: 4)
        let status = readUInt16LE(header, offset: 6)
        let msgLen = Int(readUInt32LE(header, offset: 8))
        guard magic == handshakeMagic, version == UInt16(protocolVersion), msgLen <= 1024 else {
            throw NanoWorkerError.protocolViolation("invalid_handshake")
        }
        return (status, msgLen)
    }

    public static func decodeResponseHeader(_ header: Data) throws -> (requestID: UInt64, status: NanoWorkerResponseStatus, byteLength: Int) {
        guard header.count == 17 else {
            throw NanoWorkerError.protocolViolation("short_response_header")
        }
        let version = readUInt32LE(header, offset: 0)
        guard version == protocolVersion else {
            throw NanoWorkerError.protocolViolation("version_mismatch")
        }
        let requestID = readUInt64LE(header, offset: 4)
        guard let status = NanoWorkerResponseStatus(rawValue: header[12]) else {
            throw NanoWorkerError.protocolViolation("unknown_status")
        }
        let byteLen = Int(readUInt32LE(header, offset: 13))
        guard byteLen <= maxTextBytes else {
            throw NanoWorkerError.protocolViolation("response_too_large")
        }
        return (requestID, status, byteLen)
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        UInt32(data[offset]) |
        (UInt32(data[offset + 1]) << 8) |
        (UInt32(data[offset + 2]) << 16) |
        (UInt32(data[offset + 3]) << 24)
    }

    private static func readUInt64LE(_ data: Data, offset: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 {
            v |= UInt64(data[offset + i]) << (i * 8)
        }
        return v
    }
}

public protocol NanoWorkerManaging: Sendable {
    func prepareSession(modelURL: URL, languageCode: String) async throws -> String
    func transcribe(
        kind: NanoWorkerRequestKind,
        languageCode: String,
        samples: [Float],
        timeoutSeconds: TimeInterval
    ) async throws -> NanoWorkerResponse
    func terminateSession() async
    /// Synchronously invalidates the currently active worker session so a stale teardown
    /// can never race ahead and kill a newer round's worker during handshake.
    func invalidateActiveSession()
}

public extension NanoWorkerManaging {
    func invalidateActiveSession() {
        Task { await terminateSession() }
    }
}

/// Process supervisor for the bundled arm64 ChengjingNanoWorker executable (Spec §13).
/// Loads once per round, reuses the same session across previews and final,
/// and forcefully tears down on cancellation or exit so zero orphan workers remain.
public actor NanoWorkerClient: NanoWorkerManaging {
    private final class GenerationState: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64 = 0

        var current: UInt64 {
            lock.withLock { value }
        }

        func advance() -> UInt64 {
            lock.withLock {
                value &+= 1
                return value
            }
        }
    }

    private let helperURLProvider: @Sendable () -> URL?
    private let ioQueue = DispatchQueue(label: "local.chengjing.nanoworker.io", qos: .userInitiated)
    private let generationState = GenerationState()

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var sessionGeneration: UInt64 = 0
    private var nextRequestID: UInt64 = 0
    private var activeBackend: String = ""

    public init(helperURLProvider: (@Sendable () -> URL?)? = nil) {
        self.helperURLProvider = helperURLProvider ?? { Self.defaultBundledHelperURL() }
    }

    public static func defaultBundledHelperURL() -> URL? {
        let fm = FileManager.default
        // Primary: inside .app bundle Contents/Helpers/ChengjingNanoWorker
        let bundleHelper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/ChengjingNanoWorker")
        if fm.isExecutableFile(atPath: bundleHelper.path) {
            return bundleHelper
        }
        // Secondary: sibling of executable (for SwiftPM dev runs)
        if let execURL = Bundle.main.executableURL {
            let sibling = execURL.deletingLastPathComponent().appendingPathComponent("ChengjingNanoWorker")
            if fm.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }
        return nil
    }

    public nonisolated func invalidateActiveSession() {
        let invalidatedGen = generationState.advance()
        Task { [weak self] in
            await self?.terminateSession(ifGenerationAtMost: invalidatedGen)
        }
    }

    public func prepareSession(modelURL: URL, languageCode: String) async throws -> String {
        let myGeneration = generationState.advance()
        await terminateSession(ifGenerationAtMost: myGeneration - 1)

        guard generationState.current == myGeneration else {
            throw NanoWorkerError.cancelled
        }

        guard let helperURL = helperURLProvider(),
              FileManager.default.isExecutableFile(atPath: helperURL.path) else {
            throw NanoWorkerError.helperBinaryMissing
        }
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw NanoWorkerError.modelFileMissing
        }

        let proc = Process()
        proc.executableURL = helperURL
        proc.arguments = ["--model", modelURL.path, "--language", languageCode]

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe

        // Redirect stderr to /dev/null instead of an unclosed NSFileHandle readabilityHandler,
        // preventing EOF busy-spin threads (100% CPU per finished dictation round).
        let ownedNullStderr = FileHandle(forWritingAtPath: "/dev/null")
        var fallbackErrPipe: Pipe?
        if let ownedNullStderr {
            proc.standardError = ownedNullStderr
        } else {
            let errPipe = Pipe()
            proc.standardError = errPipe
            errPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                }
            }
            fallbackErrPipe = errPipe
        }

        do {
            try proc.run()
        } catch {
            try? ownedNullStderr?.close()
            fallbackErrPipe?.fileHandleForReading.readabilityHandler = nil
            try? fallbackErrPipe?.fileHandleForReading.close()
            throw NanoWorkerError.handshakeFailed(error.localizedDescription)
        }
        // The child process now holds its own duplicated descriptor for /dev/null.
        try? ownedNullStderr?.close()

        guard generationState.current == myGeneration else {
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            fallbackErrPipe?.fileHandleForReading.readabilityHandler = nil
            try? fallbackErrPipe?.fileHandleForReading.close()
            if proc.isRunning {
                proc.terminate()
                let pid = proc.processIdentifier
                try? await Task.sleep(nanoseconds: 120_000_000)
                if proc.isRunning {
                    kill(pid, SIGKILL)
                }
            }
            throw NanoWorkerError.cancelled
        }

        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        self.stderrPipe = fallbackErrPipe
        self.sessionGeneration = myGeneration

        do {
            let backend = try await readHandshake(from: outPipe.fileHandleForReading)
            guard self.sessionGeneration == myGeneration,
                  generationState.current == myGeneration else {
                await terminateSession(ifGenerationAtMost: myGeneration)
                throw NanoWorkerError.cancelled
            }
            self.activeBackend = backend
            return backend
        } catch {
            await terminateSession(ifGenerationAtMost: myGeneration)
            throw error
        }
    }

    public func transcribe(
        kind: NanoWorkerRequestKind,
        languageCode: String,
        samples: [Float],
        timeoutSeconds: TimeInterval
    ) async throws -> NanoWorkerResponse {
        guard let proc = process, proc.isRunning,
              let inHandle = stdinPipe?.fileHandleForWriting,
              let outHandle = stdoutPipe?.fileHandleForReading else {
            throw NanoWorkerError.processCrashed
        }

        let capturedGeneration = sessionGeneration
        nextRequestID += 1
        let reqID = nextRequestID
        let payload = try NanoWorkerWireCodec.encodeRequest(
            requestID: reqID,
            kind: kind,
            language: languageCode,
            samples: samples
        )

        let shouldTerminateOnCancel = (kind == .final)
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: NanoWorkerResponse.self) { group in
                group.addTask { [ioQueue] in
                    try await Self.exchangeFrame(
                        queue: ioQueue,
                        inHandle: inHandle,
                        outHandle: outHandle,
                        payload: payload,
                        expectedRequestID: reqID
                    )
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(max(0.1, timeoutSeconds) * 1_000_000_000))
                    throw NanoWorkerError.timedOut
                }
                guard let first = try await group.next() else {
                    throw NanoWorkerError.processCrashed
                }
                group.cancelAll()
                return first
            }
        } onCancel: {
            // Never kill the warm worker process when a preview loop cancels upon Enter/finish;
            // the serial ioQueue lets any ~40ms in-flight preview drain cleanly before `.final` runs!
            // Cap termination to capturedGeneration so a cancelled final request cannot kill a newer round.
            if shouldTerminateOnCancel {
                Task { await self.terminateSession(ifGenerationAtMost: capturedGeneration) }
            }
        }
    }

    public func terminateSession() async {
        _ = generationState.advance()
        await terminateSession(ifGenerationAtMost: nil)
    }

    public func terminateSession(ifGenerationAtMost maxGeneration: UInt64?) async {
        if let maxGeneration, sessionGeneration > maxGeneration {
            return
        }

        let proc = process
        let inPipe = stdinPipe
        let outPipe = stdoutPipe
        let errPipe = stderrPipe
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
        activeBackend = ""

        errPipe?.fileHandleForReading.readabilityHandler = nil
        try? inPipe?.fileHandleForWriting.close()
        try? outPipe?.fileHandleForReading.close()
        try? errPipe?.fileHandleForReading.close()

        if let proc, proc.isRunning {
            proc.terminate()
            let pid = proc.processIdentifier
            // Give child brief graceful exit window, then ensure no zombie remains.
            try? await Task.sleep(nanoseconds: 120_000_000)
            if proc.isRunning {
                kill(pid, SIGKILL)
            }
        }
    }

    private func readHandshake(from handle: FileHandle) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    let header = try Self.readExact(from: handle, count: 12)
                    let (status, msgLen) = try NanoWorkerWireCodec.decodeHandshakeHeader(header)
                    let msgData = msgLen > 0 ? try Self.readExact(from: handle, count: msgLen) : Data()
                    let msg = String(data: msgData, encoding: .utf8) ?? ""
                    if status != 0 {
                        continuation.resume(throwing: NanoWorkerError.handshakeFailed(msg))
                    } else {
                        continuation.resume(returning: msg)
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func exchangeFrame(
        queue: DispatchQueue,
        inHandle: FileHandle,
        outHandle: FileHandle,
        payload: Data,
        expectedRequestID: UInt64
    ) async throws -> NanoWorkerResponse {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    try writeExact(to: inHandle, data: payload)
                    let header = try readExact(from: outHandle, count: 17)
                    let decoded = try NanoWorkerWireCodec.decodeResponseHeader(header)
                    guard decoded.requestID == expectedRequestID else {
                        throw NanoWorkerError.protocolViolation("request_id_mismatch")
                    }
                    let textData = decoded.byteLength > 0
                        ? try readExact(from: outHandle, count: decoded.byteLength)
                        : Data()
                    guard let text = String(data: textData, encoding: .utf8) else {
                        throw NanoWorkerError.protocolViolation("invalid_utf8")
                    }
                    continuation.resume(returning: NanoWorkerResponse(
                        requestID: decoded.requestID,
                        status: decoded.status,
                        text: text
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func writeExact(to handle: FileHandle, data: Data) throws {
        let fd = handle.fileDescriptor
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw NanoWorkerError.processCrashed
                }
                if written == 0 {
                    throw NanoWorkerError.processCrashed
                }
                offset += written
            }
        }
    }

    private static func readExact(from handle: FileHandle, count: Int) throws -> Data {
        if count == 0 { return Data() }
        let fd = handle.fileDescriptor
        var buffer = Data(count: count)
        var offset = 0
        try buffer.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while offset < count {
                let n = Darwin.read(fd, base.advanced(by: offset), count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw NanoWorkerError.processCrashed
                }
                if n == 0 {
                    throw NanoWorkerError.processCrashed
                }
                offset += n
            }
        }
        return buffer
    }
}
