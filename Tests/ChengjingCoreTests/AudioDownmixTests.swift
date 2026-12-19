import XCTest
@preconcurrency import AVFoundation
@testable import ChengjingCore

final class AudioDownmixTests: XCTestCase {
    private func make4ChBuffer(sampleRate: Double = 44_100, frames: Int = 1_024, activeChannels: [Int], amplitude: Float = 0.5) -> AVAudioPCMBuffer {
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 4)!
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, interleaved: false, channelLayout: layout)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames))!
        buf.frameLength = AVAudioFrameCount(frames)
        for ch in 0..<4 {
            let ptr = buf.floatChannelData![ch]
            if activeChannels.contains(ch) {
                for i in 0..<frames {
                    ptr[i] = amplitude * sinf(2.0 * Float.pi * 440.0 * Float(i) / Float(sampleRate))
                }
            } else {
                for i in 0..<frames { ptr[i] = 0 }
            }
        }
        return buf
    }

    func testAggregateDevice4ChSingleActiveChannelPreservesFullAmplitude() throws {
        // Test each individual channel (0, 1, 2, 3) active on a 4ch 44.1kHz Aggregate Device
        for activeCh in 0..<4 {
            let downmixer = MultiChannelMonoDownmixer()
            let inBuf = make4ChBuffer(activeChannels: [activeCh], amplitude: 0.5)
            let mono = try XCTUnwrap(downmixer.downmixToMono(inBuf))
            XCTAssertEqual(mono.format.channelCount, 1)
            XCTAssertEqual(Int(mono.frameLength), 1_024)

            let ptr = try XCTUnwrap(mono.floatChannelData?[0])
            var maxAbs: Float = 0
            for i in 0..<1_024 { maxAbs = max(maxAbs, abs(ptr[i])) }
            // Full 0 dB amplitude preserved (not attenuated by 1/4 or muted to 0!)
            XCTAssertEqual(maxAbs, 0.5, accuracy: 0.01, "Channel \(activeCh) must preserve full amplitude")
        }
    }

    func testAggregateDevice4ChStereoPairMixesCleanlyAt0dB() throws {
        let downmixer = MultiChannelMonoDownmixer()
        let inBuf = make4ChBuffer(activeChannels: [1, 2], amplitude: 0.4)
        let mono = try XCTUnwrap(downmixer.downmixToMono(inBuf))
        let ptr = try XCTUnwrap(mono.floatChannelData?[0])
        var maxAbs: Float = 0
        for i in 0..<1_024 { maxAbs = max(maxAbs, abs(ptr[i])) }
        XCTAssertEqual(maxAbs, 0.4, accuracy: 0.01)
    }

    func testAggregateDevice4ChDownmixThenResampleToCohere16kProducesNonZeroSpeechEnergy() throws {
        let downmixer = MultiChannelMonoDownmixer()
        let monoHwFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false)!
        let cohereFmt = AudioCaptureService.makeCohereFormat()
        let converter = try XCTUnwrap(AVAudioConverter(from: monoHwFmt, to: cohereFmt))
        converter.channelMap = [0]

        var all16k: [Float] = []
        // Feed 15 buffers (~348 ms) with voice ONLY on channel 2 (e.g. USB mic inside Aggregate Device)
        for _ in 0..<15 {
            let inBuf = make4ChBuffer(sampleRate: 44_100, frames: 1_024, activeChannels: [2], amplitude: 0.35)
            let mono = try XCTUnwrap(downmixer.downmixToMono(inBuf))
            let ratio = cohereFmt.sampleRate / monoHwFmt.sampleRate
            let cap = AVAudioFrameCount(ceil(Double(mono.frameLength) * ratio)) + 64
            let outBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: cohereFmt, frameCapacity: cap))

            var err: NSError?
            var provided = false
            let status = converter.convert(to: outBuf, error: &err) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return mono
            }
            XCTAssertNotEqual(status, .error)
            XCTAssertNil(err)
            if let ptr = outBuf.floatChannelData?[0] {
                all16k.append(contentsOf: UnsafeBufferPointer(start: ptr, count: Int(outBuf.frameLength)))
            }
        }

        XCTAssertGreaterThan(all16k.count, 4_000)
        XCTAssertTrue(AudioCaptureService.hasPreviewSpeechEnergy(all16k[...]))
        let maxAbs = all16k.map(abs).max() ?? 0
        XCTAssertGreaterThan(maxAbs, 0.25)
    }

    func testAggregateDevice4ChDCOffsetOnUnusedChannelDoesNotHijackActiveMic() throws {
        let downmixer = MultiChannelMonoDownmixer()
        let inBuf = make4ChBuffer(activeChannels: [3], amplitude: 0.25)
        // Inject a large constant DC offset (+0.4) onto silent channel 0 (simulating an unplugged analog jack)
        let ch0 = inBuf.floatChannelData![0]
        for i in 0..<Int(inBuf.frameLength) {
            ch0[i] = 0.4
        }
        let mono = try XCTUnwrap(downmixer.downmixToMono(inBuf))
        let ptr = try XCTUnwrap(mono.floatChannelData?[0])
        var sum: Float = 0
        var maxAbs: Float = 0
        for i in 0..<Int(mono.frameLength) {
            sum += ptr[i]
            maxAbs = max(maxAbs, abs(ptr[i]))
        }
        let mean = sum / Float(mono.frameLength)
        XCTAssertEqual(mean, 0.0, accuracy: 0.005, "DC offset must be removed")
        XCTAssertEqual(maxAbs, 0.25, accuracy: 0.01, "Active mic on ch 3 must be preserved at full amplitude")
    }
}
