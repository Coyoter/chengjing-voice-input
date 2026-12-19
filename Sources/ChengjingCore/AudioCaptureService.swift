import Foundation
@preconcurrency import AVFoundation

public enum AudioCaptureError: Error, Equatable, Sendable {
    case invalidHardwareFormat
    case converterCreationFailed
    case engineStartFailed(String)
    case routeChangedOrDisconnected
    case conversionFailed
    case bufferOverflow
}

public protocol AudioCapturing: Sendable {
    func start(
        targetFormat: AVAudioFormat,
        onLevel: @escaping @Sendable (Float) -> Void,
        onPCMBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onError: @escaping @Sendable (AudioCaptureError) -> Void
    ) throws
    func stop()
    func snapshotFloat16kSamples() -> [Float]
}

/// Real-time microphone capture using AVAudioEngine with deterministic resampling,
/// bounded memory buffer (~5 min max), RMS level smoothing, and route-change interruption (Spec §14).
public final class AudioCaptureService: AudioCapturing, @unchecked Sendable {
    public static let cohereSampleRate: Double = 16_000.0
    public static let maxRecordedSamples: Int = 305 * 16_000 // 305s @ 16kHz (~19.5 MB)
    public static let tapBufferFrames: AVAudioFrameCount = 1_024
    public static let levelEmitIntervalSeconds: TimeInterval = 0.055

    public static func makeCohereFormat() -> AVAudioFormat {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: cohereSampleRate,
            channels: 1,
            interleaved: false
        )!
    }

    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private var isRunning = false
    private var recordedSamples: [Float] = []
    private var smoothedLevel: Float = 0
    private var lastLevelEmitUptime: TimeInterval = 0
    private var onErrorCallback: (@Sendable (AudioCaptureError) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public func start(
        targetFormat: AVAudioFormat,
        onLevel: @escaping @Sendable (Float) -> Void,
        onPCMBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onError: @escaping @Sendable (AudioCaptureError) -> Void
    ) throws {
        stop()

        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)

        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw AudioCaptureError.invalidHardwareFormat
        }

        let needsConversion = hwFormat != targetFormat
        var converter: AVAudioConverter?
        if needsConversion {
            guard let conv = AVAudioConverter(from: hwFormat, to: targetFormat) else {
                throw AudioCaptureError.converterCreationFailed
            }
            converter = conv
        }

        let collectFloat16k = (targetFormat.sampleRate == Self.cohereSampleRate &&
                               targetFormat.channelCount == 1 &&
                               targetFormat.commonFormat == .pcmFormatFloat32)

        lock.lock()
        recordedSamples.removeAll(keepingCapacity: true)
        if collectFloat16k {
            recordedSamples.reserveCapacity(16_000 * 30)
        }
        smoothedLevel = 0
        lastLevelEmitUptime = 0
        onErrorCallback = onError
        isRunning = true
        engine = audioEngine
        lock.unlock()

        // Observe route changes / Bluetooth disconnects.
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.handleRouteChange()
        }
        lock.lock()
        configObserver = observer
        lock.unlock()

        inputNode.installTap(onBus: 0, bufferSize: Self.tapBufferFrames, format: hwFormat) { [weak self] buffer, _ in
            guard let self else { return }
            self.processTapBuffer(
                buffer,
                hwFormat: hwFormat,
                targetFormat: targetFormat,
                converter: converter,
                collectFloat16k: collectFloat16k,
                onLevel: onLevel,
                onPCMBuffer: onPCMBuffer
            )
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            stop()
            throw AudioCaptureError.engineStartFailed(error.localizedDescription)
        }
    }

    public func stop() {
        lock.lock()
        let activeEngine = engine
        let observer = configObserver
        engine = nil
        configObserver = nil
        isRunning = false
        onErrorCallback = nil
        lock.unlock()

        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        if let activeEngine {
            activeEngine.inputNode.removeTap(onBus: 0)
            activeEngine.stop()
        }
    }

    public func snapshotFloat16kSamples() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        return recordedSamples
    }

    public func clearRecordedSamples() {
        lock.lock()
        recordedSamples.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    /// Computes normalized smoothed level matching Spec §14:
    /// dB = 20 * log10(max(0.00001, RMS)), norm = clamp((dB + 54) / 46, 0, 1), smooth = old * 0.34 + new * 0.66.
    public static func computeNormalizedLevel(rms: Float, previousSmoothed: Float) -> Float {
        let clampedRMS = max(0.00001, rms)
        let db = 20.0 * log10f(clampedRMS)
        let normalized = min(1.0, max(0.0, (db + 54.0) / 46.0))
        return previousSmoothed * 0.34 + normalized * 0.66
    }

    /// Checks whether a float32 PCM slice has sufficient speech energy for preview (Spec §14).
    public static func hasPreviewSpeechEnergy(_ samples: ArraySlice<Float>) -> Bool {
        guard samples.count >= 3_200 else { return false }
        var voicedCount = 0
        for s in samples {
            if s * s > 0.000004 {
                voicedCount += 1
                if voicedCount >= 1_280 {
                    return true
                }
            }
        }
        return false
    }

    private func handleRouteChange() {
        lock.lock()
        guard isRunning else {
            lock.unlock()
            return
        }
        let callback = onErrorCallback
        lock.unlock()
        stop()
        callback?(.routeChangedOrDisconnected)
    }

    private func processTapBuffer(
        _ buffer: AVAudioPCMBuffer,
        hwFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        converter: AVAudioConverter?,
        collectFloat16k: Bool,
        onLevel: @Sendable (Float) -> Void,
        onPCMBuffer: @Sendable (AVAudioPCMBuffer) -> Void
    ) {
        lock.lock()
        guard isRunning else {
            lock.unlock()
            return
        }
        lock.unlock()

        // Compute RMS on incoming hardware channel 0.
        let rms = computeRMS(buffer: buffer)
        let now = ProcessInfo.processInfo.systemUptime
        var levelToEmit: Float?

        lock.lock()
        let nextSmoothed = Self.computeNormalizedLevel(rms: rms, previousSmoothed: smoothedLevel)
        smoothedLevel = nextSmoothed
        if now - lastLevelEmitUptime >= Self.levelEmitIntervalSeconds {
            lastLevelEmitUptime = now
            levelToEmit = nextSmoothed
        }
        lock.unlock()

        if let levelToEmit {
            onLevel(levelToEmit)
        }

        let outBuffer: AVAudioPCMBuffer
        if let converter {
            let ratio = targetFormat.sampleRate / hwFormat.sampleRate
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 64
            guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
                triggerError(.conversionFailed)
                return
            }

            var conversionError: NSError?
            var provided = false
            let status = converter.convert(to: converted, error: &conversionError) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return buffer
            }

            if status == .error || conversionError != nil {
                triggerError(.conversionFailed)
                return
            }
            guard converted.frameLength > 0 else { return }
            outBuffer = converted
        } else {
            outBuffer = buffer
        }

        if collectFloat16k, let channelData = outBuffer.floatChannelData?[0] {
            let count = Int(outBuffer.frameLength)
            lock.lock()
            if recordedSamples.count + count > Self.maxRecordedSamples {
                lock.unlock()
                triggerError(.bufferOverflow)
                return
            }
            recordedSamples.append(contentsOf: UnsafeBufferPointer(start: channelData, count: count))
            lock.unlock()
        }

        onPCMBuffer(outBuffer)
    }

    private func triggerError(_ error: AudioCaptureError) {
        lock.lock()
        let callback = onErrorCallback
        lock.unlock()
        stop()
        callback?(error)
    }

    private func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
        let count = Int(buffer.frameLength)
        guard count > 0 else { return 0 }
        if let floats = buffer.floatChannelData?[0] {
            var sumSq: Float = 0
            for i in 0..<count {
                let s = floats[i]
                sumSq += s * s
            }
            return sqrtf(sumSq / Float(count))
        }
        return 0
    }
}
