import Foundation
@preconcurrency import AVFoundation

public enum AudioCaptureError: Error, Equatable, Sendable {
    case microphonePermissionDenied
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
    func clearRecordedSamples()
}

public extension AudioCapturing {
    func clearRecordedSamples() {}
}

/// Downmixes arbitrary N-channel hardware audio (including macOS Aggregate Devices with 3–8+ channels
/// where only 1–2 channels carry the active microphone) into a full-scale 1-channel Float32 buffer.
/// Avoids macOS AVAudioConverter's default `channelMap = [-1]` (silent mute) on >2-channel inputs.
public final class MultiChannelMonoDownmixer: @unchecked Sendable {
    private var channelEnvelopes: [Float] = []
    private let activeFloor: Float = 0.00025 // ~ -72 dB
    private let activeRelativeRatio: Float = 0.22 // within ~13 dB of loudest channel

    public init() {}

    public func reset() {
        channelEnvelopes.removeAll(keepingCapacity: false)
    }

    /// Downmixes `input` into a fresh 1-channel non-interleaved Float32 buffer at the same sample rate.
    public func downmixToMono(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frameCount = Int(input.frameLength)
        let chCount = Int(input.format.channelCount)
        guard frameCount > 0, chCount > 0 else { return nil }

        guard let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: input.format.sampleRate,
            channels: 1,
            interleaved: false
        ),
        let output = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(frameCount)),
        let dst = output.floatChannelData?[0] else {
            return nil
        }
        output.frameLength = AVAudioFrameCount(frameCount)

        // Fast path: already 1-channel Float32
        if chCount == 1, input.format.commonFormat == .pcmFormatFloat32, let src = input.floatChannelData?[0] {
            dst.update(from: src, count: frameCount)
            return output
        }

        // Extract per-channel Float32 view (supports non-interleaved Float32, interleaved Float32, Int16, Int32)
        let channels = extractFloatChannels(from: input, frameCount: frameCount, channelCount: chCount)
        guard channels.count == chCount else { return nil }

        if chCount == 1 {
            channels[0].withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    dst.update(from: base, count: frameCount)
                }
            }
            return output
        }

        if channelEnvelopes.count != chCount {
            channelEnvelopes = [Float](repeating: 0, count: chCount)
        }

        // Compute per-channel mean (DC offset) and AC RMS, updating fast-attack / slow-release energy envelope.
        // Removing DC bias prevents a silent/unplugged sub-device channel with constant voltage offset from
        // hijacking active-channel selection or biasing speech energy.
        var channelMeans = [Float](repeating: 0, count: chCount)
        var maxEnv: Float = 0
        for c in 0..<chCount {
            let arr = channels[c]
            var sum: Float = 0
            for i in 0..<frameCount {
                sum += arr[i]
            }
            let mean = sum / Float(frameCount)
            channelMeans[c] = mean

            var sumSq: Float = 0
            for i in 0..<frameCount {
                let s = arr[i] - mean
                sumSq += s * s
            }
            let rms = sqrtf(sumSq / Float(frameCount))
            let prev = channelEnvelopes[c]
            let next = rms > prev ? (prev * 0.45 + rms * 0.55) : (prev * 0.96 + rms * 0.04)
            channelEnvelopes[c] = next
            if next > maxEnv { maxEnv = next }
        }

        // Select active channels carrying voice/signal so silent channels in an Aggregate Device
        // neither dilute signal gain nor add noise.
        var activeIndices: [Int] = []
        activeIndices.reserveCapacity(chCount)
        if maxEnv >= activeFloor {
            let threshold = max(activeFloor, maxEnv * activeRelativeRatio)
            for c in 0..<chCount where channelEnvelopes[c] >= threshold {
                activeIndices.append(c)
            }
        }
        if activeIndices.isEmpty {
            // All channels currently quiet: average all channels cleanly.
            activeIndices = Array(0..<chCount)
        }

        let invCount: Float = 1.0 / Float(activeIndices.count)
        if activeIndices.count == 1 {
            let idx = activeIndices[0]
            let mean = channelMeans[idx]
            channels[idx].withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    for i in 0..<frameCount {
                        dst[i] = max(-1.0, min(1.0, base[i] - mean))
                    }
                }
            }
        } else {
            for i in 0..<frameCount {
                var sum: Float = 0
                for c in activeIndices {
                    sum += channels[c][i] - channelMeans[c]
                }
                dst[i] = max(-1.0, min(1.0, sum * invCount))
            }
        }

        return output
    }

    private func extractFloatChannels(from buffer: AVAudioPCMBuffer, frameCount: Int, channelCount: Int) -> [[Float]] {
        let fmt = buffer.format
        switch fmt.commonFormat {
        case .pcmFormatFloat32:
            if !fmt.isInterleaved, let ptrs = buffer.floatChannelData {
                return (0..<channelCount).map { c in
                    Array(UnsafeBufferPointer(start: ptrs[c], count: frameCount))
                }
            } else if fmt.isInterleaved, let interleaved = buffer.floatChannelData?[0] {
                var result = Array(repeating: [Float](repeating: 0, count: frameCount), count: channelCount)
                for i in 0..<frameCount {
                    for c in 0..<channelCount {
                        result[c][i] = interleaved[i * channelCount + c]
                    }
                }
                return result
            }

        case .pcmFormatInt16:
            let scale: Float = 1.0 / 32768.0
            if !fmt.isInterleaved, let ptrs = buffer.int16ChannelData {
                return (0..<channelCount).map { c in
                    (0..<frameCount).map { Float(ptrs[c][$0]) * scale }
                }
            } else if fmt.isInterleaved, let interleaved = buffer.int16ChannelData?[0] {
                var result = Array(repeating: [Float](repeating: 0, count: frameCount), count: channelCount)
                for i in 0..<frameCount {
                    for c in 0..<channelCount {
                        result[c][i] = Float(interleaved[i * channelCount + c]) * scale
                    }
                }
                return result
            }

        case .pcmFormatInt32:
            let scale: Float = 1.0 / 2147483648.0
            if !fmt.isInterleaved, let ptrs = buffer.int32ChannelData {
                return (0..<channelCount).map { c in
                    (0..<frameCount).map { Float(ptrs[c][$0]) * scale }
                }
            } else if fmt.isInterleaved, let interleaved = buffer.int32ChannelData?[0] {
                var result = Array(repeating: [Float](repeating: 0, count: frameCount), count: channelCount)
                for i in 0..<frameCount {
                    for c in 0..<channelCount {
                        result[c][i] = Float(interleaved[i * channelCount + c]) * scale
                    }
                }
                return result
            }

        default:
            break
        }
        return []
    }
}

/// Real-time microphone capture using AVAudioEngine with multi-channel Aggregate Device downmix,
/// deterministic 1ch->1ch resampling, bounded memory buffer (~5 min max), RMS level smoothing,
/// and route-change interruption (Spec §14).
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
    private let downmixer = MultiChannelMonoDownmixer()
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

        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw AudioCaptureError.microphonePermissionDenied
        }

        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)

        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw AudioCaptureError.invalidHardwareFormat
        }

        // Always downmix N-channel hardware audio (e.g. 4ch Aggregate Device) to 1ch Float32 at hwFormat.sampleRate
        // BEFORE handing it to AVAudioConverter so channelMap is guaranteed [0] and never [-1] (muted).
        guard let monoHwFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: hwFormat.sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw AudioCaptureError.invalidHardwareFormat
        }

        let needsConversion = monoHwFormat != targetFormat
        var converter: AVAudioConverter?
        if needsConversion {
            guard let conv = AVAudioConverter(from: monoHwFormat, to: targetFormat) else {
                throw AudioCaptureError.converterCreationFailed
            }
            conv.channelMap = Array(repeating: NSNumber(value: 0), count: Int(targetFormat.channelCount))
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
        downmixer.reset()
        smoothedLevel = 0
        lastLevelEmitUptime = 0
        onErrorCallback = onError
        isRunning = true
        engine = audioEngine
        lock.unlock()

        inputNode.installTap(onBus: 0, bufferSize: Self.tapBufferFrames, format: hwFormat) { [weak self] buffer, _ in
            guard let self else { return }
            self.processTapBuffer(
                buffer,
                monoHwFormat: monoHwFormat,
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

        // Observe route changes / Bluetooth disconnects ONLY after engine has cleanly started.
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.handleRouteChange()
        }
        lock.lock()
        if isRunning {
            configObserver = observer
        } else {
            NotificationCenter.default.removeObserver(observer)
        }
        lock.unlock()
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
        downmixer.reset()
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
        monoHwFormat: AVAudioFormat,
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

        // 1. Downmix all active channels (1ch, 2ch, or N-ch Aggregate Device) into mono Float32.
        guard let monoBuffer = downmixer.downmixToMono(buffer) else {
            return
        }

        // 2. Compute RMS on the active-channel mono mix so waveform animates for ANY sub-device channel!
        let rms = computeMonoRMS(buffer: monoBuffer)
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

        // 3. Resample 1ch -> 1ch into targetFormat (16kHz Float32 for Cohere or SpeechAnalyzer format).
        let outBuffer: AVAudioPCMBuffer
        if let converter {
            let ratio = targetFormat.sampleRate / monoHwFormat.sampleRate
            let capacity = AVAudioFrameCount(ceil(Double(monoBuffer.frameLength) * ratio)) + 64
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
                return monoBuffer
            }

            if status == .error || conversionError != nil {
                triggerError(.conversionFailed)
                return
            }
            guard converted.frameLength > 0 else { return }
            outBuffer = converted
        } else {
            outBuffer = monoBuffer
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

    private func computeMonoRMS(buffer: AVAudioPCMBuffer) -> Float {
        let count = Int(buffer.frameLength)
        guard count > 0, let floats = buffer.floatChannelData?[0] else { return 0 }
        var sumSq: Float = 0
        for i in 0..<count {
            let s = floats[i]
            sumSq += s * s
        }
        return sqrtf(sumSq / Float(count))
    }
}
