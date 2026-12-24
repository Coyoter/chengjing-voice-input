import Foundation
import Darwin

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

        let sampleBytes = samples.count * MemoryLayout<Float>.size
        var data = Data()
        data.reserveCapacity(18 + langData.count + sampleBytes)
        appendLE(protocolVersion, to: &data)
        appendLE(requestID, to: &data)
        data.append(kind.rawValue)
        data.append(UInt8(langData.count))
        appendLE(UInt32(samples.count), to: &data)
        data.append(langData)

        if !samples.isEmpty {
            samples.withUnsafeBytes { rawBuf in
                #if _endian(little)
                data.append(rawBuf.bindMemory(to: UInt8.self))
                #else
                for sample in samples {
                    let bits = sample.bitPattern.littleEndian
                    withUnsafeBytes(of: bits) { data.append(contentsOf: $0) }
                }
                #endif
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
    func prepareSession(modelURL: URL, languageCode: String, timeoutSeconds: TimeInterval) async throws -> String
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
    func prepareSession(modelURL: URL, languageCode: String, timeoutSeconds: TimeInterval) async throws -> String {
        try await prepareSession(modelURL: modelURL, languageCode: languageCode)
    }

    func invalidateActiveSession() {
        Task { await terminateSession() }
    }
}

/// Process supervisor for the bundled arm64 ChengjingNanoWorker executable (Spec §13).
/// Guarantees:
/// - `F_SETNOSIGPIPE` + `EPIPE` handling so sudden worker crashes NEVER terminate the host app with SIGPIPE (-13).
/// - Non-blocking `poll()` with a dedicated cancel wakeup pipe so timeouts abort immediately (never wait on blocked read/write).
/// - Owned `/dev/null` stderr redirection (with EOF-safe fallback pipe) so zero `fd_monitoring` spin threads leak.
/// - Monotonic `sessionGeneration` so stale teardowns or cancelled final requests can never kill a newer round's worker.
public actor NanoWorkerClient: NanoWorkerManaging {
    public static let defaultHandshakeTimeoutSeconds: TimeInterval = 30.0
    private static let writeChunkBytes: Int = 65_536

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

    /// Reference-counted POSIX pipe owner preventing FD reuse races while enabling instant poll() wakeup.
    private final class SessionTransport: @unchecked Sendable {
        let generation: UInt64
        let process: Process
        let stdinWriteFd: Int32
        let stdoutReadFd: Int32
        let wakeReadFd: Int32
        private var wakeWriteFd: Int32
        private var stdinPipe: Pipe?
        private var stdoutPipe: Pipe?
        private var fallbackStderrPipe: Pipe?

        private let lock = NSLock()
        private var activeIOCount: Int = 0
        private var cancelled: Bool = false
        private var closed: Bool = false
        private var terminationStarted: Bool = false

        init(
            generation: UInt64,
            process: Process,
            stdinPipe: Pipe,
            stdoutPipe: Pipe,
            fallbackStderrPipe: Pipe?
        ) {
            self.generation = generation
            self.process = process
            self.stdinPipe = stdinPipe
            self.stdoutPipe = stdoutPipe
            self.fallbackStderrPipe = fallbackStderrPipe
            self.stdinWriteFd = stdinPipe.fileHandleForWriting.fileDescriptor
            self.stdoutReadFd = stdoutPipe.fileHandleForReading.fileDescriptor

            // Prevent fatal SIGPIPE on writes to a dead worker and make pipe I/O non-blocking for poll().
            Self.configurePipeDescriptor(self.stdinWriteFd, noSigPipe: true)
            Self.configurePipeDescriptor(self.stdoutReadFd, noSigPipe: false)

            var wakeFds: [Int32] = [-1, -1]
            if Darwin.pipe(&wakeFds) == 0 {
                self.wakeReadFd = wakeFds[0]
                self.wakeWriteFd = wakeFds[1]
                Self.configurePipeDescriptor(self.wakeReadFd, noSigPipe: false)
                Self.configurePipeDescriptor(self.wakeWriteFd, noSigPipe: true)
            } else {
                self.wakeReadFd = -1
                self.wakeWriteFd = -1
            }
        }

        deinit {
            closeResourcesIfNeeded()
        }

        var isCancelled: Bool {
            lock.withLock { cancelled }
        }

        func beginIO() -> Bool {
            lock.withLock {
                guard !cancelled && !closed else { return false }
                activeIOCount += 1
                return true
            }
        }

        func endIO() {
            let shouldClose = lock.withLock { () -> Bool in
                activeIOCount = max(0, activeIOCount - 1)
                return cancelled && activeIOCount == 0 && !closed
            }
            if shouldClose {
                closeResourcesIfNeeded()
            }
        }

        func requestCancelAndTerminate() {
            let (shouldStartKill, shouldCloseNow, wFd) = lock.withLock { () -> (Bool, Bool, Int32) in
                cancelled = true
                let startKill = !terminationStarted
                terminationStarted = true
                let closeNow = (activeIOCount == 0 && !closed)
                return (startKill, closeNow, wakeWriteFd)
            }

            // Wake any thread currently blocked inside poll() in < 0.1 ms.
            if wFd >= 0 {
                var byte: UInt8 = 1
                _ = Darwin.write(wFd, &byte, 1)
            }

            if shouldCloseNow {
                closeResourcesIfNeeded()
            }

            if shouldStartKill {
                let proc = process
                if proc.isRunning {
                    proc.terminate()
                    let pid = proc.processIdentifier
                    Task.detached(priority: .utility) {
                        try? await Task.sleep(nanoseconds: 120_000_000)
                        if proc.isRunning {
                            Darwin.kill(pid, SIGKILL)
                        }
                    }
                }
            }
        }

        private func closeResourcesIfNeeded() {
            let (inP, outP, errP, wR, wW) = lock.withLock { () -> (Pipe?, Pipe?, Pipe?, Int32, Int32) in
                guard !closed else { return (nil, nil, nil, -1, -1) }
                closed = true
                let i = stdinPipe
                let o = stdoutPipe
                let e = fallbackStderrPipe
                let rFd = wakeReadFd
                let wrFd = wakeWriteFd
                stdinPipe = nil
                stdoutPipe = nil
                fallbackStderrPipe = nil
                wakeWriteFd = -1
                return (i, o, e, rFd, wrFd)
            }
            errP?.fileHandleForReading.readabilityHandler = nil
            try? inP?.fileHandleForWriting.close()
            try? outP?.fileHandleForReading.close()
            try? errP?.fileHandleForReading.close()
            if wR >= 0 { Darwin.close(wR) }
            if wW >= 0 { Darwin.close(wW) }
        }

        private static func configurePipeDescriptor(_ fd: Int32, noSigPipe: Bool) {
            guard fd >= 0 else { return }
            let flags = Darwin.fcntl(fd, F_GETFL, 0)
            if flags >= 0 {
                _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }
            if noSigPipe {
                _ = Darwin.fcntl(fd, F_SETNOSIGPIPE, 1)
            }
        }
    }

    private let helperURLProvider: @Sendable () -> URL?
    private let clock: ClockProviding
    private let ioQueue = DispatchQueue(label: "local.chengjing.nanoworker.io", qos: .userInitiated)
    private let generationState = GenerationState()

    private var activeTransport: SessionTransport?
    private var nextRequestID: UInt64 = 0
    private var activeBackend: String = ""

    public init(
        helperURLProvider: (@Sendable () -> URL?)? = nil,
        clock: ClockProviding = SystemClock()
    ) {
        self.helperURLProvider = helperURLProvider ?? { Self.defaultBundledHelperURL() }
        self.clock = clock
    }

    public static func defaultBundledHelperURL() -> URL? {
        let fm = FileManager.default
        let bundleHelper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/ChengjingNanoWorker")
        if fm.isExecutableFile(atPath: bundleHelper.path) {
            return bundleHelper
        }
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
        try await prepareSession(
            modelURL: modelURL,
            languageCode: languageCode,
            timeoutSeconds: Self.defaultHandshakeTimeoutSeconds
        )
    }

    public func prepareSession(
        modelURL: URL,
        languageCode: String,
        timeoutSeconds: TimeInterval
    ) async throws -> String {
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

        // Redirect stderr to an owned /dev/null handle instead of an unclosed readabilityHandler,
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
        // Child holds its own duplicated descriptor for /dev/null.
        try? ownedNullStderr?.close()

        let transport = SessionTransport(
            generation: myGeneration,
            process: proc,
            stdinPipe: inPipe,
            stdoutPipe: outPipe,
            fallbackStderrPipe: fallbackErrPipe
        )

        guard generationState.current == myGeneration else {
            transport.requestCancelAndTerminate()
            throw NanoWorkerError.cancelled
        }

        self.activeTransport = transport

        do {
            let backend = try await AsyncTimeout.run(
                seconds: timeoutSeconds,
                clock: clock,
                timeoutError: { NanoWorkerError.timedOut },
                onTimeout: {
                    transport.requestCancelAndTerminate()
                },
                onCancel: {
                    transport.requestCancelAndTerminate()
                },
                operation: { [ioQueue] in
                    try await Self.readHandshake(queue: ioQueue, transport: transport)
                }
            )
            guard self.activeTransport?.generation == myGeneration,
                  generationState.current == myGeneration,
                  !transport.isCancelled else {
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
        guard let transport = activeTransport,
              transport.process.isRunning,
              !transport.isCancelled else {
            throw NanoWorkerError.processCrashed
        }

        let capturedGeneration = transport.generation
        nextRequestID += 1
        let reqID = nextRequestID
        let payload = try NanoWorkerWireCodec.encodeRequest(
            requestID: reqID,
            kind: kind,
            language: languageCode,
            samples: samples
        )

        let shouldTerminateOnCancel = (kind == .final)
        do {
            return try await AsyncTimeout.run(
                seconds: max(0.05, timeoutSeconds),
                clock: clock,
                timeoutError: { NanoWorkerError.timedOut },
                onTimeout: {
                    // Always wake & tear down a hung worker so ioQueue unblocks immediately
                    // while leaving any newer generation completely untouched.
                    transport.requestCancelAndTerminate()
                },
                onCancel: {
                    // NEVER kill the warm worker when a `.preview` request is cancelled upon Enter/finish;
                    // let ioQueue drain the preview frame cleanly so `.final` reuses the live worker!
                    if shouldTerminateOnCancel {
                        transport.requestCancelAndTerminate()
                    }
                },
                operation: { [ioQueue] in
                    try await Self.exchangeFrame(
                        queue: ioQueue,
                        transport: transport,
                        payload: payload,
                        expectedRequestID: reqID
                    )
                }
            )
        } catch NanoWorkerError.timedOut {
            await terminateSession(ifGenerationAtMost: capturedGeneration)
            throw NanoWorkerError.timedOut
        } catch NanoWorkerError.processCrashed {
            await terminateSession(ifGenerationAtMost: capturedGeneration)
            throw NanoWorkerError.processCrashed
        } catch is CancellationError {
            // Never kill the warm worker when a preview loop cancels upon Enter/finish;
            // only terminate when cancelling a `.final` request, capped to capturedGeneration.
            if shouldTerminateOnCancel {
                await terminateSession(ifGenerationAtMost: capturedGeneration)
            }
            throw NanoWorkerError.cancelled
        }
    }

    public func terminateSession() async {
        _ = generationState.advance()
        await terminateSession(ifGenerationAtMost: nil)
    }

    public func terminateSession(ifGenerationAtMost maxGeneration: UInt64?) async {
        guard let transport = activeTransport else { return }
        if let maxGeneration, transport.generation > maxGeneration {
            return
        }
        activeTransport = nil
        activeBackend = ""
        transport.requestCancelAndTerminate()
    }

    // MARK: - Non-Blocking Poll I/O

    private static func readHandshake(
        queue: DispatchQueue,
        transport: SessionTransport
    ) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard transport.beginIO() else {
                    continuation.resume(throwing: NanoWorkerError.cancelled)
                    return
                }
                defer { transport.endIO() }

                do {
                    let header = try readExact(transport: transport, count: 12)
                    let (status, msgLen) = try NanoWorkerWireCodec.decodeHandshakeHeader(header)
                    let msgData = msgLen > 0 ? try readExact(transport: transport, count: msgLen) : Data()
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
        transport: SessionTransport,
        payload: Data,
        expectedRequestID: UInt64
    ) async throws -> NanoWorkerResponse {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard transport.beginIO() else {
                    continuation.resume(throwing: NanoWorkerError.cancelled)
                    return
                }
                defer { transport.endIO() }

                do {
                    try writeExact(transport: transport, data: payload)
                    let header = try readExact(transport: transport, count: 17)
                    let decoded = try NanoWorkerWireCodec.decodeResponseHeader(header)
                    guard decoded.requestID == expectedRequestID else {
                        throw NanoWorkerError.protocolViolation("request_id_mismatch")
                    }
                    let textData = decoded.byteLength > 0
                        ? try readExact(transport: transport, count: decoded.byteLength)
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

    private static func waitForDescriptor(
        fd: Int32,
        events: Int16,
        transport: SessionTransport
    ) throws {
        var fds: [pollfd] = [
            pollfd(fd: fd, events: events, revents: 0),
            pollfd(fd: transport.wakeReadFd, events: Int16(POLLIN), revents: 0)
        ]
        let nfds: nfds_t = transport.wakeReadFd >= 0 ? 2 : 1
        while true {
            if transport.isCancelled {
                throw NanoWorkerError.cancelled
            }
            let rc = Darwin.poll(&fds, nfds, transport.wakeReadFd >= 0 ? -1 : 50)
            if rc < 0 {
                if errno == EINTR { continue }
                throw NanoWorkerError.processCrashed
            }
            if rc == 0 {
                continue
            }
            if transport.isCancelled {
                throw NanoWorkerError.cancelled
            }
            if nfds == 2 && (fds[1].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                throw NanoWorkerError.cancelled
            }
            if (fds[0].revents & Int16(POLLERR | POLLNVAL)) != 0 {
                throw NanoWorkerError.processCrashed
            }
            if events == Int16(POLLOUT) && (fds[0].revents & Int16(POLLHUP)) != 0 {
                throw NanoWorkerError.processCrashed
            }
            if (fds[0].revents & (events | Int16(POLLHUP))) != 0 {
                return
            }
        }
    }

    private static func writeExact(transport: SessionTransport, data: Data) throws {
        let fd = transport.stdinWriteFd
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                if transport.isCancelled {
                    throw NanoWorkerError.cancelled
                }
                let remaining = data.count - offset
                let chunk = min(remaining, writeChunkBytes)
                let written = Darwin.write(fd, base.advanced(by: offset), chunk)
                if written < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        try waitForDescriptor(fd: fd, events: Int16(POLLOUT), transport: transport)
                        continue
                    }
                    // EPIPE / EBADF / EIO -> clean error, never SIGPIPE crash.
                    throw NanoWorkerError.processCrashed
                }
                if written == 0 {
                    throw NanoWorkerError.processCrashed
                }
                offset += written
            }
        }
    }

    private static func readExact(transport: SessionTransport, count: Int) throws -> Data {
        if count == 0 { return Data() }
        let fd = transport.stdoutReadFd
        var buffer = Data(count: count)
        var offset = 0
        try buffer.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while offset < count {
                if transport.isCancelled {
                    throw NanoWorkerError.cancelled
                }
                let n = Darwin.read(fd, base.advanced(by: offset), count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        try waitForDescriptor(fd: fd, events: Int16(POLLIN), transport: transport)
                        continue
                    }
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
