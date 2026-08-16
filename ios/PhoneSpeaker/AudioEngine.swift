import Accelerate
import AVFoundation

/// Plays a live PCM stream with a jitter buffer in front of it.
final class AudioEngine: @unchecked Sendable {

    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var ring: AudioRingBuffer?

    private let scratchCapacity = 16_384
    private var scratch: UnsafeMutablePointer<Float>?

    private(set) var sampleRate: Double = 48_000
    private(set) var channels = 2
    private(set) var isRunning = false

    /// How much audio we try to keep queued. Higher survives a worse Wi-Fi
    /// link but adds delay. Set from the picker in the UI.
    private var targetSamples = 0
    private var ceilingSamples = 0

    var volume: Float {
        get { engine.mainMixerNode.outputVolume }
        set { engine.mainMixerNode.outputVolume = max(0, min(1, newValue)) }
    }

    var bufferedMilliseconds: Double {
        guard let ring, channels > 0 else { return 0 }
        return Double(ring.count) / Double(channels) / sampleRate * 1000
    }

    var underruns: Int { ring?.underrunCount ?? 0 }

    // MARK: - Lifecycle

    func start(sampleRate rate: Double, channels requested: Int,
               targetSeconds: Double) throws {
        stop()

        sampleRate = rate
        channels = max(1, min(requested, 2))

        let target = max(0.05, min(targetSeconds, 0.60))
        let ceiling = target * 2.5 + 0.05

        let buffer = AudioRingBuffer(capacity: Int(rate * (ceiling * 2 + 1)) * channels)
        ring = buffer
        targetSamples = Int(rate * target) * channels
        ceilingSamples = Int(rate * ceiling) * channels
        buffer.prime(threshold: targetSamples)

        let pad = UnsafeMutablePointer<Float>.allocate(capacity: scratchCapacity)
        pad.initialize(repeating: 0, count: scratchCapacity)
        scratch = pad

        try configureSession(rate: rate)

        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: rate,
            channels: AVAudioChannelCount(channels)
        ) else {
            throw NSError(domain: "PhoneSpeaker", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The stream format \(Int(rate)) Hz / \(channels) ch isn't supported."
            ])
        }

        // Capture locals only: the render block must not retain `self`, both to
        // avoid a cycle and to keep the real-time thread off Swift's ARC path.
        let channelCount = channels
        let padCapacity = scratchCapacity
        let node = AVAudioSourceNode(format: format) { _, _, frameCount, ablPointer -> OSStatus in
            let bufferList = UnsafeMutableAudioBufferListPointer(ablPointer)
            let frames = Int(frameCount)
            let needed = frames * channelCount

            guard needed <= padCapacity else {
                for buf in bufferList {
                    memset(buf.mData, 0, Int(buf.mDataByteSize))
                }
                return noErr
            }

            let got = buffer.read(into: pad, count: needed)
            if got < needed {
                (pad + got).update(repeating: 0, count: needed - got)
            }

            // The engine hands us deinterleaved planar buffers.
            for channel in 0..<bufferList.count {
                guard let out = bufferList[channel].mData?.assumingMemoryBound(to: Float.self)
                else { continue }
                var index = min(channel, channelCount - 1)
                for frame in 0..<frames {
                    out[frame] = pad[index]
                    index += channelCount
                }
            }
            return noErr
        }

        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()

        sourceNode = node
        isRunning = true
    }

    func stop() {
        guard isRunning || sourceNode != nil else { return }

        engine.stop()
        if let node = sourceNode {
            engine.detach(node)
        }
        sourceNode = nil
        ring = nil
        isRunning = false

        if let pad = scratch {
            pad.deinitialize(count: scratchCapacity)
            pad.deallocate()
            scratch = nil
        }

        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Feeding the buffer

    func enqueue(pcm16 data: Data) {
        guard let ring else { return }
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return }

        var interleaved = [Int16](repeating: 0, count: sampleCount)
        _ = interleaved.withUnsafeMutableBytes { data.copyBytes(to: $0) }

        var floats = [Float](repeating: 0, count: sampleCount)
        floats.withUnsafeMutableBufferPointer { output in
            guard let base = output.baseAddress else { return }
            vDSP_vflt16(interleaved, 1, base, 1, vDSP_Length(sampleCount))
            var scale = Float(1.0 / 32_768.0)
            vDSP_vsmul(base, 1, &scale, base, 1, vDSP_Length(sampleCount))
        }

        ring.write(floats, count: sampleCount)
        trimForDrift()
    }

    /// Covers a gap left by packets that never arrived, so playback stays aligned.
    func fillGap(samples: Int) {
        guard let ring, samples > 0 else { return }
        ring.writeSilence(count: samples)
        trimForDrift()
    }

    func flush() {
        ring?.reset()
    }

    /// The PC clock and the phone clock drift apart over time. Left alone the
    /// buffer creeps upward until latency is unusable, so shed the excess.
    private func trimForDrift() {
        guard let ring else { return }
        let queued = ring.count
        if queued > ceilingSamples {
            ring.discard(queued - targetSamples)
        }
    }

    // MARK: - Session

    private func configureSession(rate: Double) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [])
        try session.setPreferredSampleRate(rate)
        try session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true)
    }
}
