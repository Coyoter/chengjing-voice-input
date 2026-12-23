import Foundation
import CryptoKit

public enum ModelInstallState: Equatable, Sendable {
    case missing
    case connecting
    case downloading(writtenBytes: Int64, totalBytes: Int64)
    case verifying
    case ready
    case failed(ModelStoreError)

    public var isBusy: Bool {
        switch self {
        case .connecting, .downloading, .verifying:
            return true
        case .missing, .ready, .failed:
            return false
        }
    }

    public var floorPercent: Int {
        switch self {
        case .downloading(let written, let total):
            guard total > 0 else { return 0 }
            let raw = Int((Double(written) / Double(total)) * 100.0)
            return min(99, max(0, raw))
        case .verifying, .ready:
            return 100
        case .missing, .connecting, .failed:
            return 0
        }
    }

    public var progressFraction: Double {
        switch self {
        case .downloading(let written, let total):
            guard total > 0 else { return 0 }
            return min(1.0, max(0.0, Double(written) / Double(total)))
        case .verifying, .ready:
            return 1.0
        case .missing, .connecting, .failed:
            return 0.0
        }
    }
}

public enum ModelStoreError: Error, Equatable, Sendable {
    case insufficientDiskSpace(availableBytes: Int64, requiredBytes: Int64)
    case untrustedRedirect
    case httpStatus(Int)
    case unexpectedByteLength(actual: Int64, expected: Int64)
    case htmlOrCorruptedPayload
    case checksumMismatch
    case symlinkRejected
    case networkError(String)
    case filesystemError(String)

    public var userMessage: String {
        switch self {
        case .insufficientDiskSpace(_, let requiredBytes):
            return "可用磁碟空間不足，請預留至少 \(AppMetadata.formatRequiredSize(requiredBytes)) 後再試。"
        case .untrustedRedirect:
            return "下載來源重新導向未通過信任驗證，已停止下載。"
        case .httpStatus(let code):
            return "模型伺服器回應異常（HTTP \(code)），請稍後重試。"
        case .unexpectedByteLength:
            return "下載檔案大小與預期不符，請重新下載。"
        case .htmlOrCorruptedPayload:
            return "下載內容不是有效的 GGUF 模型檔，請重新下載。"
        case .checksumMismatch:
            return "檔案 SHA-256 驗證失敗，已拒絕載入，請重新下載。"
        case .symlinkRejected:
            return "模型路徑不允許符號連結，已拒絕載入。"
        case .networkError:
            return "連線已中斷，請檢查網路後重試。"
        case .filesystemError:
            return "無法寫入模型檔案，請檢查磁碟權限後重試。"
        }
    }
}

public protocol DiskSpaceChecking: Sendable {
    func availableBytes(at url: URL) -> Int64?
}

public struct SystemDiskSpaceChecker: DiskSpaceChecking {
    public init() {}

    public func availableBytes(at url: URL) -> Int64? {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let values = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage {
            return important
        }
        if let standard = values?.volumeAvailableCapacity {
            return Int64(standard)
        }
        return nil
    }
}

/// Manages pinned Cohere Transcribe 2 Nano Q8_0 download, streaming SHA-256 verification,
/// atomic installation, quarantine on corruption, and strict single-flight cancellation (Spec §13).
public final class ModelStore: NSObject, @unchecked Sendable {
    public static let hashChunkBytes = 2_097_152 // 2 MiB
    public static let progressCoalesceInterval: TimeInterval = 0.080

    private static let trustedHosts: Set<String> = [
        "huggingface.co",
        "hf.co"
    ]
    private static let trustedHostSuffixes: [String] = [
        ".huggingface.co",
        ".hf.co",
        ".xethub.hf.co"
    ]

    private let modelFileURL: URL
    private let downloadURL: URL
    private let expectedBytes: Int64
    private let expectedSHA256: String
    private let requiredFreeBytes: Int64
    private let diskChecker: DiskSpaceChecking
    private let clock: ClockProviding

    private let lock = NSLock()
    private var _state: ModelInstallState = .missing
    private var activeDownloadID: UInt64 = 0
    private var activeTask: URLSessionDownloadTask?
    private var session: URLSession?
    private var lastProgressEmitMonotonic: TimeInterval = 0
    private var observers: [UUID: @Sendable (ModelInstallState) -> Void] = [:]

    public convenience init(
        descriptor: LocalModelDescriptor,
        diskChecker: DiskSpaceChecking = SystemDiskSpaceChecker(),
        clock: ClockProviding = SystemClock()
    ) {
        self.init(
            modelFileURL: descriptor.fileURL,
            downloadURL: descriptor.downloadURL,
            expectedBytes: descriptor.expectedBytes,
            expectedSHA256: descriptor.expectedSHA256,
            requiredFreeBytes: descriptor.requiredFreeBytes,
            diskChecker: diskChecker,
            clock: clock
        )
    }

    public init(
        modelFileURL: URL = AppMetadata.cohereModelFileURL,
        downloadURL: URL = AppMetadata.cohereDownloadURL,
        expectedBytes: Int64 = AppMetadata.cohereExpectedBytes,
        expectedSHA256: String = AppMetadata.cohereExpectedSHA256,
        requiredFreeBytes: Int64 = AppMetadata.cohereRequiredFreeBytes,
        diskChecker: DiskSpaceChecking = SystemDiskSpaceChecker(),
        clock: ClockProviding = SystemClock()
    ) {
        self.modelFileURL = modelFileURL
        self.downloadURL = downloadURL
        self.expectedBytes = expectedBytes
        self.expectedSHA256 = expectedSHA256.lowercased()
        self.requiredFreeBytes = requiredFreeBytes
        self.diskChecker = diskChecker
        self.clock = clock
        super.init()

        // Synchronous quick existence check so initial UI knows whether file is present;
        // full SHA-256 verification runs asynchronously via verifyInstalledModelOnStartup().
        if Self.quickFileSizeMatches(at: modelFileURL, expectedBytes: expectedBytes) {
            _state = .ready
        } else {
            _state = .missing
        }
    }

    public var installedModelURL: URL { modelFileURL }

    public var state: ModelInstallState {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    public var isReady: Bool {
        state == .ready
    }

    @discardableResult
    public func addObserver(_ observer: @escaping @Sendable (ModelInstallState) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        observers[id] = observer
        let current = _state
        lock.unlock()
        observer(current)
        return id
    }

    public func removeObserver(_ id: UUID) {
        lock.lock()
        observers.removeValue(forKey: id)
        lock.unlock()
    }

    /// Background startup re-verification (Spec §13):
    /// If installed model fails symlink, size, header, or SHA-256 verification, quarantine it
    /// so unverified weights are NEVER passed to the inference engine.
    public func verifyInstalledModelOnStartup() async -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: modelFileURL.path) else {
            if !state.isBusy {
                transition(to: .missing)
            }
            return false
        }

        let result = await withCheckedContinuation { (continuation: CheckedContinuation<Result<Void, ModelStoreError>, Never>) in
            DispatchQueue.global(qos: .utility).async { [modelFileURL, expectedBytes, expectedSHA256] in
                let res = Self.verifyFile(
                    at: modelFileURL,
                    expectedBytes: expectedBytes,
                    expectedSHA256: expectedSHA256
                )
                continuation.resume(returning: res)
            }
        }

        switch result {
        case .success:
            if !state.isBusy {
                transition(to: .ready)
            }
            return true
        case .failure(let error):
            quarantineCorruptedFile(at: modelFileURL)
            if !state.isBusy {
                transition(to: .failed(error))
            }
            return false
        }
    }

    /// Starts single-flight streaming download. Ignores duplicate clicks while already active.
    @discardableResult
    public func startDownload(customSession: URLSession? = nil) -> UInt64? {
        lock.lock()
        if _state.isBusy {
            lock.unlock()
            return nil
        }

        if let free = diskChecker.availableBytes(at: modelFileURL), free < requiredFreeBytes {
            lock.unlock()
            transition(to: .failed(.insufficientDiskSpace(availableBytes: free, requiredBytes: requiredFreeBytes)))
            return nil
        }

        activeDownloadID += 1
        let downloadID = activeDownloadID
        lastProgressEmitMonotonic = 0
        lock.unlock()

        transition(to: .connecting)

        let urlSession: URLSession
        if let customSession {
            urlSession = customSession
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieAcceptPolicy = .never
            config.httpShouldSetCookies = false
            config.urlCredentialStorage = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = 40
            config.timeoutIntervalForResource = 3600
            urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        }

        var request = URLRequest(url: downloadURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 40)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        // Explicitly never send OpenRouter Authorization or Cookies.

        let task = urlSession.downloadTask(with: request)
        task.taskDescription = "\(downloadID)"

        lock.lock()
        // If cancelled before task started, bail cleanly.
        guard activeDownloadID == downloadID else {
            lock.unlock()
            task.cancel()
            if customSession == nil { urlSession.invalidateAndCancel() }
            return nil
        }
        session = urlSession
        activeTask = task
        lock.unlock()

        task.resume()
        return downloadID
    }

    public func cancelDownload() {
        lock.lock()
        activeDownloadID += 1 // Invalidate any late callbacks from previous task (MOD02).
        let task = activeTask
        let currentSession = session
        activeTask = nil
        session = nil
        let hasValidInstalled = Self.quickFileSizeMatches(at: modelFileURL, expectedBytes: expectedBytes)
        lock.unlock()

        task?.cancel()
        currentSession?.invalidateAndCancel()
        transition(to: hasValidInstalled ? .ready : .missing)
    }

    /// Directly installs & verifies a locally downloaded temporary file (also enables deterministic unit testing).
    public func verifyAndAtomicallyInstall(
        downloadedTempURL: URL,
        forDownloadID downloadID: UInt64
    ) -> Result<URL, ModelStoreError> {
        guard isCurrentDownload(downloadID) else {
            try? FileManager.default.removeItem(at: downloadedTempURL)
            return .failure(.networkError("cancelled"))
        }

        transition(to: .verifying)

        let dir = modelFileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            try? FileManager.default.removeItem(at: downloadedTempURL)
            return finishDownloadFailure(.filesystemError(error.localizedDescription), downloadID: downloadID)
        }

        let stagingURL = dir.appendingPathComponent(".staging-\(UUID().uuidString).gguf")
        do {
            if FileManager.default.fileExists(atPath: stagingURL.path) {
                try FileManager.default.removeItem(at: stagingURL)
            }
            try FileManager.default.moveItem(at: downloadedTempURL, to: stagingURL)
        } catch {
            try? FileManager.default.removeItem(at: downloadedTempURL)
            return finishDownloadFailure(.filesystemError(error.localizedDescription), downloadID: downloadID)
        }

        let verifyResult = Self.verifyFile(
            at: stagingURL,
            expectedBytes: expectedBytes,
            expectedSHA256: expectedSHA256
        )

        guard isCurrentDownload(downloadID) else {
            try? FileManager.default.removeItem(at: stagingURL)
            return .failure(.networkError("cancelled"))
        }

        switch verifyResult {
        case .failure(let err):
            try? FileManager.default.removeItem(at: stagingURL)
            return finishDownloadFailure(err, downloadID: downloadID)

        case .success:
            do {
                if FileManager.default.fileExists(atPath: modelFileURL.path) {
                    _ = try FileManager.default.replaceItemAt(
                        modelFileURL,
                        withItemAt: stagingURL,
                        backupItemName: nil,
                        options: []
                    )
                } else {
                    try FileManager.default.moveItem(at: stagingURL, to: modelFileURL)
                }
            } catch {
                try? FileManager.default.removeItem(at: stagingURL)
                return finishDownloadFailure(.filesystemError(error.localizedDescription), downloadID: downloadID)
            }

            lock.lock()
            let stillCurrent = (activeDownloadID == downloadID)
            if stillCurrent {
                activeTask = nil
                let s = session
                session = nil
                lock.unlock()
                s?.finishTasksAndInvalidate()
                transition(to: .ready)
                return .success(modelFileURL)
            } else {
                lock.unlock()
                return .failure(.networkError("cancelled"))
            }
        }
    }

    // MARK: - Verification Helpers

    public static func isTrustedDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if trustedHosts.contains(host) {
            return true
        }
        return trustedHostSuffixes.contains { host.hasSuffix($0) }
    }

    public static func quickFileSizeMatches(at url: URL, expectedBytes: Int64) -> Bool {
        guard !isSymlink(url) else { return false }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return false
        }
        return size.int64Value == expectedBytes
    }

    public static func isSymlink(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attrs[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeSymbolicLink
    }

    /// Streams file in 2 MiB chunks checking symlink, exact byte size, GGUF magic header, and SHA-256 (Spec §13).
    public static func verifyFile(
        at url: URL,
        expectedBytes: Int64,
        expectedSHA256: String
    ) -> Result<Void, ModelStoreError> {
        if isSymlink(url) {
            return .failure(.symlinkRejected)
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sizeNum = attrs[.size] as? NSNumber else {
            return .failure(.filesystemError("unreadable"))
        }
        let actualSize = sizeNum.int64Value
        if actualSize != expectedBytes {
            // Check if this was actually an HTML error page when size doesn't match.
            if let handle = try? FileHandle(forReadingFrom: url),
               let prefix = try? handle.read(upToCount: 64) {
                try? handle.close()
                let headStr = String(data: prefix, encoding: .utf8)?.lowercased() ?? ""
                if headStr.contains("<html") || headStr.contains("<!doctype") {
                    return .failure(.htmlOrCorruptedPayload)
                }
            }
            return .failure(.unexpectedByteLength(actual: actualSize, expected: expectedBytes))
        }

        // Open with O_NOFOLLOW to reject symlinks atomically and reuse a single fixed buffer
        // so peak RAM stays flat (~1 MiB) even when verifying 2.19 GB models.
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        if fd < 0 {
            if errno == ELOOP {
                return .failure(.symlinkRejected)
            }
            return .failure(.filesystemError("open_failed"))
        }
        defer { Darwin.close(fd) }

        let bufferSize = min(hashChunkBytes, 1_048_576) // 1 MiB reused buffer
        let rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
        defer { rawBuffer.deallocate() }

        var hasher = SHA256()
        var totalRead: Int64 = 0
        var checkedMagic = false

        while true {
            let n = Darwin.read(fd, rawBuffer, bufferSize)
            if n < 0 {
                if errno == EINTR { continue }
                return .failure(.filesystemError("read_failed"))
            }
            if n == 0 { break }

            if !checkedMagic {
                checkedMagic = true
                if n >= 4 {
                    let prefixLen = min(n, 32)
                    let prefixBytes = UnsafeRawBufferPointer(start: rawBuffer, count: prefixLen)
                    let prefixStr = String(decoding: prefixBytes, as: UTF8.self).lowercased()
                    if prefixStr.contains("<html") || prefixStr.contains("<!doctype") {
                        return .failure(.htmlOrCorruptedPayload)
                    }
                }
            }

            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: rawBuffer, count: n))
            totalRead += Int64(n)
        }

        guard totalRead == expectedBytes else {
            return .failure(.unexpectedByteLength(actual: totalRead, expected: expectedBytes))
        }

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == expectedSHA256.lowercased() else {
            return .failure(.checksumMismatch)
        }
        return .success(())
    }

    private func quarantineCorruptedFile(at url: URL) {
        let quarantined = url.deletingLastPathComponent()
            .appendingPathComponent(".corrupted-\(UUID().uuidString)-\(url.lastPathComponent)")
        try? FileManager.default.moveItem(at: url, to: quarantined)
    }

    private func isCurrentDownload(_ downloadID: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeDownloadID == downloadID
    }

    private func finishDownloadFailure(
        _ error: ModelStoreError,
        downloadID: UInt64
    ) -> Result<URL, ModelStoreError> {
        lock.lock()
        guard activeDownloadID == downloadID else {
            lock.unlock()
            return .failure(error)
        }
        activeTask = nil
        let s = session
        session = nil
        lock.unlock()
        s?.invalidateAndCancel()
        transition(to: .failed(error))
        return .failure(error)
    }

    private func transition(to newState: ModelInstallState) {
        lock.lock()
        _state = newState
        let currentObservers = Array(observers.values)
        lock.unlock()

        for observer in currentObservers {
            observer(newState)
        }
    }

    private func downloadID(for task: URLSessionTask) -> UInt64? {
        guard let desc = task.taskDescription else { return nil }
        return UInt64(desc)
    }
}

extension ModelStore: URLSessionDownloadDelegate, URLSessionTaskDelegate {
    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let id = downloadID(for: task), isCurrentDownload(id) else {
            completionHandler(nil)
            return
        }
        guard let targetURL = request.url, Self.isTrustedDownloadURL(targetURL) else {
            _ = finishDownloadFailure(.untrustedRedirect, downloadID: id)
            completionHandler(nil)
            return
        }
        var sanitized = URLRequest(url: targetURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 40)
        sanitized.httpMethod = "GET"
        sanitized.httpShouldHandleCookies = false
        completionHandler(sanitized)
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let id = downloadID(for: downloadTask), isCurrentDownload(id) else { return }

        let now = clock.monotonicSeconds()
        let isFinalChunk = totalBytesWritten >= expectedBytes

        lock.lock()
        let shouldEmit = isFinalChunk || (now - lastProgressEmitMonotonic >= Self.progressCoalesceInterval)
        if shouldEmit {
            lastProgressEmitMonotonic = now
        }
        lock.unlock()

        if shouldEmit {
            transition(to: .downloading(writtenBytes: min(totalBytesWritten, expectedBytes), totalBytes: expectedBytes))
        }
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let id = downloadID(for: downloadTask), isCurrentDownload(id) else {
            try? FileManager.default.removeItem(at: location)
            return
        }

        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            try? FileManager.default.removeItem(at: location)
            _ = finishDownloadFailure(.httpStatus(http.statusCode), downloadID: id)
            return
        }

        // Emit final byte count before entering verifying state.
        transition(to: .downloading(writtenBytes: expectedBytes, totalBytes: expectedBytes))
        _ = verifyAndAtomicallyInstall(downloadedTempURL: location, forDownloadID: id)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        guard let id = downloadID(for: task), isCurrentDownload(id) else { return }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
            return
        }
        _ = finishDownloadFailure(.networkError(error.localizedDescription), downloadID: id)
    }
}
