import Foundation
@preconcurrency import AVFoundation
import CoreMedia
#if canImport(Speech)
import Speech
#endif

public struct SpeechSegment: Equatable, Sendable {
    public let startSeconds: Double
    public let endSeconds: Double
    public let text: String
    public let isFinal: Bool

    public init(startSeconds: Double, endSeconds: Double, text: String, isFinal: Bool) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.text = text
        self.isFinal = isFinal
    }
}

/// Deterministic merger for Apple Speech progressive/volatile results (Spec §14, ASR02).
/// Replaces volatile segments overlapping within 0.1 ms tolerance, retains finalized non-overlapping
/// segments, clears empty hypotheses, and joins CJK/Latin cleanly.
public struct SpeechSegmentMerger: Sendable {
    public static let overlapToleranceSeconds: Double = 0.0001 // 0.1 ms

    private var finalizedSegments: [SpeechSegment] = []
    private var volatileSegments: [SpeechSegment] = []

    public init() {}

    public mutating func apply(_ incoming: SpeechSegment) -> String {
        let trimmed = incoming.text.trimmingCharacters(in: .whitespacesAndNewlines)

        // Remove any existing volatile segment that shares start time or overlaps the incoming range.
        volatileSegments.removeAll { existing in
            Self.rangesMatchOrOverlap(existing, incoming)
        }

        if incoming.isFinal {
            // Also deduplicate if finalized segment re-confirms exact overlapping span.
            finalizedSegments.removeAll { existing in
                Self.rangesMatchOrOverlap(existing, incoming)
            }
            if !trimmed.isEmpty {
                finalizedSegments.append(SpeechSegment(
                    startSeconds: incoming.startSeconds,
                    endSeconds: incoming.endSeconds,
                    text: trimmed,
                    isFinal: true
                ))
                finalizedSegments.sort { lhs, rhs in
                    if abs(lhs.startSeconds - rhs.startSeconds) > Self.overlapToleranceSeconds {
                        return lhs.startSeconds < rhs.startSeconds
                    }
                    return lhs.endSeconds < rhs.endSeconds
                }
            }
        } else if !trimmed.isEmpty {
            volatileSegments.append(SpeechSegment(
                startSeconds: incoming.startSeconds,
                endSeconds: incoming.endSeconds,
                text: trimmed,
                isFinal: false
            ))
            volatileSegments.sort { $0.startSeconds < $1.startSeconds }
        }

        return currentText
    }

    public var currentText: String {
        let combined = (finalizedSegments + volatileSegments).sorted { lhs, rhs in
            if abs(lhs.startSeconds - rhs.startSeconds) > Self.overlapToleranceSeconds {
                return lhs.startSeconds < rhs.startSeconds
            }
            if lhs.isFinal != rhs.isFinal { return lhs.isFinal }
            return lhs.endSeconds < rhs.endSeconds
        }
        return TranscriptNormalizer.joinSpeechSegments(combined.map(\.text))
    }

    public var finalizedOnlyText: String {
        TranscriptNormalizer.joinSpeechSegments(finalizedSegments.map(\.text))
    }

    public var hasFinalizedText: Bool {
        !finalizedOnlyText.isEmpty
    }

    private static func rangesMatchOrOverlap(_ a: SpeechSegment, _ b: SpeechSegment) -> Bool {
        let tol = overlapToleranceSeconds
        if abs(a.startSeconds - b.startSeconds) <= tol {
            return true
        }
        // True time overlap: max(start) < min(end) - tol
        let overlapStart = max(a.startSeconds, b.startSeconds)
        let overlapEnd = min(a.endSeconds, b.endSeconds)
        return overlapStart < overlapEnd - tol
    }
}

public enum AppleSpeechAvailabilityStatus: Equatable, Sendable {
    case unavailableOS
    case unavailableOnDevice
    case unsupportedLocale
    case needsAssetDownload
    case ready(resolvedLocaleIdentifier: String)
}

public enum AppleSpeechError: Error, Equatable, Sendable {
    case unsupportedOS
    case unavailable
    case unsupportedLocale
    case assetDownloadFailed
    case noCompatibleAudioFormat
    case recognizerFailed(String)
    case bufferOverflow
    case timedOut
}

/// Thread-safe bounded buffer overflow tracker for Apple Speech audio streaming.
/// Prevents unbounded memory growth without silently returning truncated transcripts.
public struct BoundedSpeechStreamPolicy: Sendable {
    public static let defaultMaxBufferedChunks = 256 // ~5-6s of audio buffers at typical tap sizes

    public let maxBufferedChunks: Int
    public private(set) var didOverflow = false

    public init(maxBufferedChunks: Int = defaultMaxBufferedChunks) {
        self.maxBufferedChunks = max(1, maxBufferedChunks)
    }

    public mutating func recordYieldResult(dropped: Bool) -> Bool {
        if dropped {
            didOverflow = true
            return false
        }
        return !didOverflow
    }
}

public protocol AppleSpeechRecognizing: Sendable {
    func checkAvailability(for locale: DictationLocale) async -> AppleSpeechAvailabilityStatus
    func prepare(
        locale: DictationLocale,
        onStatusProgress: @escaping @Sendable (String) -> Void
    ) async throws -> AVAudioFormat
    func startStreaming(
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws
    func appendBuffer(_ buffer: AVAudioPCMBuffer)
    func finish(timeoutSeconds: TimeInterval) async throws -> String
    func cancel() async
}

/// Native macOS 26+ on-device SpeechAnalyzer + SpeechTranscriber adapter (Spec §14).
/// Never falls back to legacy cloud SFSpeechRecognizer.
public actor AppleSpeechRecognizer: AppleSpeechRecognizing {
    private final class SessionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: AnyObject?

        var current: AnyObject? {
            lock.withLock { value }
        }

        func set(_ session: AnyObject?) {
            lock.withLock { value = session }
        }
    }

    private let sessionBox = SessionBox()
    private var activeSession: AnyObject? {
        didSet { sessionBox.set(activeSession) }
    }

    public init() {}

    public func checkAvailability(for locale: DictationLocale) async -> AppleSpeechAvailabilityStatus {
        #if canImport(Speech)
        if #available(macOS 26.0, *) {
            guard SpeechTranscriber.isAvailable else {
                return .unavailableOnDevice
            }
            guard let resolved = await Self.resolveSupportedLocale(for: locale) else {
                return .unsupportedLocale
            }
            let transcriber = SpeechTranscriber(locale: resolved, preset: .progressiveTranscription)
            let status = await AssetInventory.status(forModules: [transcriber])
            switch status {
            case .installed:
                return .ready(resolvedLocaleIdentifier: resolved.identifier)
            case .supported, .downloading:
                return .needsAssetDownload
            case .unsupported:
                return .unsupportedLocale
            @unknown default:
                return .unavailableOnDevice
            }
        }
        #endif
        return .unavailableOS
    }

    public func prepare(
        locale: DictationLocale,
        onStatusProgress: @escaping @Sendable (String) -> Void
    ) async throws -> AVAudioFormat {
        #if canImport(Speech)
        if #available(macOS 26.0, *) {
            await cancel()
            guard SpeechTranscriber.isAvailable else {
                throw AppleSpeechError.unavailable
            }
            guard let resolved = await Self.resolveSupportedLocale(for: locale) else {
                throw AppleSpeechError.unsupportedLocale
            }

            let transcriber = SpeechTranscriber(
                locale: resolved,
                preset: .timeIndexedProgressiveTranscription
            )

            let assetStatus = await AssetInventory.status(forModules: [transcriber])
            if assetStatus == .unsupported {
                throw AppleSpeechError.unsupportedLocale
            }
            if assetStatus == .supported || assetStatus == .downloading {
                onStatusProgress("正在準備系統語音資產…")
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    let progress = request.progress
                    let pollTask = Task {
                        while !Task.isCancelled {
                            let pct = Int(max(0, min(100, progress.fractionCompleted * 100)))
                            onStatusProgress("正在下載系統語音資產（\(pct)%）…")
                            try? await Task.sleep(nanoseconds: 200_000_000)
                        }
                    }
                    defer { pollTask.cancel() }
                    try await request.downloadAndInstall()
                }
                let postStatus = await AssetInventory.status(forModules: [transcriber])
                guard postStatus == .installed else {
                    throw AppleSpeechError.assetDownloadFailed
                }
            }

            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                throw AppleSpeechError.noCompatibleAudioFormat
            }

            let analyzer = SpeechAnalyzer(modules: [transcriber])
            try await analyzer.prepareToAnalyze(in: format)

            let session = ModernSpeechSession(
                locale: locale,
                transcriber: transcriber,
                analyzer: analyzer
            )
            self.activeSession = session
            return format
        }
        #endif
        throw AppleSpeechError.unsupportedOS
    }

    public func startStreaming(onPartial: @escaping @Sendable (String) -> Void) async throws {
        #if canImport(Speech)
        if #available(macOS 26.0, *) {
            guard let session = activeSession as? ModernSpeechSession else {
                throw AppleSpeechError.unavailable
            }
            try await session.start(onPartial: onPartial)
            return
        }
        #endif
        throw AppleSpeechError.unsupportedOS
    }

    public nonisolated func appendBuffer(_ buffer: AVAudioPCMBuffer) {
        // Push synchronously in exact audio callback order — zero per-buffer Task allocation or reordering.
        #if canImport(Speech)
        if #available(macOS 26.0, *), let session = sessionBox.current as? ModernSpeechSession {
            session.yield(buffer)
        }
        #endif
    }

    public func finish(timeoutSeconds: TimeInterval) async throws -> String {
        #if canImport(Speech)
        if #available(macOS 26.0, *) {
            guard let session = activeSession as? ModernSpeechSession else {
                throw AppleSpeechError.unavailable
            }
            defer { self.activeSession = nil }
            return try await session.finish(timeoutSeconds: timeoutSeconds)
        }
        #endif
        throw AppleSpeechError.unsupportedOS
    }

    public func cancel() async {
        #if canImport(Speech)
        if #available(macOS 26.0, *), let session = activeSession as? ModernSpeechSession {
            await session.cancel()
        }
        #endif
        activeSession = nil
    }

    #if canImport(Speech)
    @available(macOS 26.0, *)
    private static func resolveSupportedLocale(for locale: DictationLocale) async -> Locale? {
        for candidateID in locale.appleCandidateIdentifiers {
            let candidate = Locale(identifier: candidateID)
            if let matched = await SpeechTranscriber.supportedLocale(equivalentTo: candidate) {
                return matched
            }
        }
        return nil
    }
    #endif
}

#if canImport(Speech)
@available(macOS 26.0, *)
private final class ModernSpeechSession: @unchecked Sendable {
    private let locale: DictationLocale
    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private let inputStream: AsyncStream<AnalyzerInput>
    private let inputContinuation: AsyncStream<AnalyzerInput>.Continuation
    private let mergerLock = NSLock()
    private var merger = SpeechSegmentMerger()
    private let stateLock = NSLock()
    private var policy = BoundedSpeechStreamPolicy()
    private var consumerTask: Task<Void, Error>?
    private var isEnded = false

    init(locale: DictationLocale, transcriber: SpeechTranscriber, analyzer: SpeechAnalyzer) {
        self.locale = locale
        self.transcriber = transcriber
        self.analyzer = analyzer
        var cont: AsyncStream<AnalyzerInput>.Continuation!
        // Bounded buffer prevents runaway memory if SpeechAnalyzer stalls;
        // if any buffer is dropped, `policy.didOverflow` forces an explicit error rather than truncated text.
        self.inputStream = AsyncStream<AnalyzerInput>(
            bufferingPolicy: .bufferingOldest(BoundedSpeechStreamPolicy.defaultMaxBufferedChunks)
        ) { c in
            cont = c
        }
        self.inputContinuation = cont
    }

    func start(onPartial: @escaping @Sendable (String) -> Void) async throws {
        consumerTask = Task { [weak self] in
            guard let self else { return }
            for try await result in self.transcriber.results {
                let text = String(result.text.characters)
                let startSec = CMTimeGetSeconds(result.range.start)
                let durationSec = CMTimeGetSeconds(result.range.duration)
                let endSec = startSec + max(0, durationSec)
                let finalizationSec = CMTimeGetSeconds(result.resultsFinalizationTime)
                let isFinal = finalizationSec.isFinite && endSec.isFinite && (finalizationSec + 0.0001 >= endSec)

                let segment = SpeechSegment(
                    startSeconds: startSec.isFinite ? startSec : 0,
                    endSeconds: endSec.isFinite ? endSec : 0,
                    text: text,
                    isFinal: isFinal
                )

                let preview = self.mergerLock.withLock {
                    self.merger.apply(segment)
                }

                let normalized = TranscriptNormalizer.normalize(preview, locale: self.locale)
                onPartial(normalized)
            }
        }

        try await analyzer.start(inputSequence: inputStream)
    }

    func yield(_ buffer: AVAudioPCMBuffer) {
        let shouldSend = stateLock.withLock { !isEnded && !policy.didOverflow }
        guard shouldSend else { return }

        let result = inputContinuation.yield(AnalyzerInput(buffer: buffer))
        let overflowedNow: Bool
        switch result {
        case .dropped:
            overflowedNow = stateLock.withLock {
                _ = policy.recordYieldResult(dropped: true)
                isEnded = true
                return true
            }
        case .enqueued, .terminated:
            overflowedNow = false
        @unknown default:
            overflowedNow = false
        }
        if overflowedNow {
            inputContinuation.finish()
        }
    }

    func finish(timeoutSeconds: TimeInterval) async throws -> String {
        let didOverflow = stateLock.withLock { () -> Bool in
            isEnded = true
            return policy.didOverflow
        }
        inputContinuation.finish()

        if didOverflow {
            consumerTask?.cancel()
            await analyzer.cancelAndFinishNow()
            throw AppleSpeechError.bufferOverflow
        }

        try await AsyncTimeout.run(
            seconds: max(0.5, timeoutSeconds),
            timeoutError: { AppleSpeechError.timedOut },
            onTimeout: { [weak self] in
                guard let self else { return }
                self.consumerTask?.cancel()
                Task { await self.analyzer.cancelAndFinishNow() }
            },
            onCancel: { [weak self] in
                guard let self else { return }
                self.consumerTask?.cancel()
                Task { await self.analyzer.cancelAndFinishNow() }
            },
            operation: {
                try await self.analyzer.finalizeAndFinishThroughEndOfInput()
                if let task = self.consumerTask {
                    try await task.value
                }
            }
        )

        let postOverflow = stateLock.withLock { policy.didOverflow }
        if postOverflow {
            throw AppleSpeechError.bufferOverflow
        }

        let finalText = mergerLock.withLock { merger.finalizedOnlyText }
        return TranscriptNormalizer.normalize(finalText, locale: locale)
    }

    func cancel() async {
        stateLock.withLock {
            isEnded = true
        }
        inputContinuation.finish()
        consumerTask?.cancel()
        await analyzer.cancelAndFinishNow()
    }
}
#endif
