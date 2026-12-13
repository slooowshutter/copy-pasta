import AVFoundation
import Foundation

/// The tap writes on the audio thread; health checks read on the main thread. Silent PCM
/// counts as arriving audio, and a gap remains recorded even after samples start arriving again.
final class RealtimeSampleMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var lastSampleAt: TimeInterval
    private var interrupted = false
    private var expectedSampleTime: Int64?

    init(startedAt: TimeInterval) {
        lastSampleAt = startedAt
    }

    func receivedSamples(frameCount: Int, sampleTime: Int64? = nil, at now: TimeInterval) {
        guard frameCount > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if now - lastSampleAt >= 2 { interrupted = true }
        if let sampleTime {
            if let expectedSampleTime, sampleTime != expectedSampleTime { interrupted = true }
            expectedSampleTime = sampleTime + Int64(frameCount)
        }
        lastSampleAt = now
    }

    func conversionFailed() {
        lock.lock()
        interrupted = true
        lock.unlock()
    }

    func hasDiscontinuity(at now: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return interrupted || now - lastSampleAt >= 2
    }
}

/// Coalesce delivery to the main actor. If it stalls, stop streaming rather than building
/// an unbounded queue or silently joining disconnected fragments of audio.
final class RealtimeAudioDeliveryBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data] = []
    private var acceptingAudio = true
    private var bufferedBytes = 0
    private var interrupted = false
    var hasDroppedAudio: Bool { lock.withLock { interrupted } }

    func interrupt() {
        lock.withLock { interrupted = true }
    }

    func enqueue(_ makeData: () -> Data?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard acceptingAudio, !interrupted, let data = makeData(), !data.isEmpty else { return false }
        guard bufferedBytes + data.count <= 240_000 else { // Five seconds of 24 kHz mono PCM.
            interrupted = true
            return false
        }
        bufferedBytes += data.count
        let needsDelivery = chunks.isEmpty
        chunks.append(data)
        return needsDelivery
    }

    func drain(finishing: Bool = false) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        if finishing { acceptingAudio = false }
        let result = chunks
        chunks.removeAll(keepingCapacity: false)
        bufferedBytes = 0
        return result
    }
}

@MainActor
protocol LiveAudioInput: AnyObject {
    var format: AVAudioFormat { get }
    var isRunning: Bool { get }
    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer, Int64?) -> Void,
               onInterruption: @escaping @Sendable () -> Void) throws
    func stop()
}

@MainActor
final class EngineAudioInput: LiveAudioInput {
    private let engine = AVAudioEngine()
    private var observer: NSObjectProtocol?
    var format: AVAudioFormat { engine.inputNode.outputFormat(forBus: 0) }
    var isRunning: Bool { engine.isRunning }

    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer, Int64?) -> Void,
               onInterruption: @escaping @Sendable () -> Void) throws {
        engine.inputNode.installTap(onBus: 0, bufferSize: 2_048, format: format) { @Sendable buffer, time in
            onBuffer(buffer, time.isSampleTimeValid ? time.sampleTime : nil)
        }
        engine.prepare()
        try engine.start()
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { @Sendable _ in
            // Only signal the interruption here. The controller tears down on its own queue.
            onInterruption()
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}

/// A single microphone timeline supplies both local recovery and live transcription.
/// Disconnecting the network consumer never stops the recorder.
@MainActor
final class RealtimeAudioCaptureService: AudioRecording {
    let url: URL
    private let input: any LiveAudioInput
    private let writer: CaptureWriter
    weak var delegate: (any AVAudioRecorderDelegate)?
    var isMeteringEnabled = true
    var isRecording: Bool { input.isRunning }
    var currentTime: TimeInterval { writer.duration }
    var interruption: String? { writer.interruption }
    var liveCaptureInterrupted: Bool { writer.liveInterrupted || interruption != nil }

    init(url: URL, input: any LiveAudioInput, sampleRate: Double,
         onChunk: @escaping @MainActor (Data) -> Void) throws {
        self.url = url
        self.input = input
        let format = input.format
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw AudioCaptureError.inputUnavailable
        }
        writer = try CaptureWriter(url: url, format: format, sampleRate: sampleRate, onChunk: onChunk)
    }

    func record() -> Bool {
        do {
            try input.start(
                onBuffer: { [weak writer] buffer, time in writer?.append(buffer, sampleTime: time) },
                onInterruption: { [weak writer] in writer?.monitor.conversionFailed() }
            )
            return true
        } catch {
            writer.abortStreaming()
            return false
        }
    }

    func stop() {
        if !input.isRunning { writer.monitor.conversionFailed() }
        input.stop()
        writer.finish()
    }

    func updateMeters() {}
    func averagePower(forChannel channelNumber: Int) -> Float { writer.decibels }
}

/// The tap copies the borrowed buffer and returns. Only the serial queue touches the
/// converters and AAC file. The lock protects admission, progress, and failure reporting.
private final class CaptureWriter: @unchecked Sendable {
    /// Only the serial writer can read this copy. The engine is free to reuse the original.
    private struct InputBlock: @unchecked Sendable {
        let samples: AVAudioPCMBuffer
        init?(copying buffer: AVAudioPCMBuffer) {
            guard let copy = buffer.copy() as? AVAudioPCMBuffer else { return nil }
            samples = copy
        }
    }

    let monitor = RealtimeSampleMonitor(startedAt: ProcessInfo.processInfo.systemUptime)
    private let queue = DispatchQueue(label: "CopyPasta.audio-writer", qos: .userInitiated,
                                      autoreleaseFrequency: .workItem)
    private let lock = NSLock()
    private let delivery = RealtimeAudioDeliveryBuffer()
    private let onChunk: @MainActor (Data) -> Void
    private let saved: AVAudioConverter
    private let live: AVAudioConverter?
    private let url: URL
    private var file: AVAudioFile?
    private var accepting = true
    private var pending = 0
    private var frames = 0
    private var power: Float = -160
    private var error: String?

    var duration: TimeInterval { lock.withLock { Double(frames) / 16_000 } }
    var decibels: Float { lock.withLock { power } }
    var liveInterrupted: Bool { delivery.hasDroppedAudio }
    var interruption: String? {
        if let message = lock.withLock({ error }) { return message }
        return monitor.hasDiscontinuity(at: ProcessInfo.processInfo.systemUptime)
            ? "Microphone audio was interrupted. The recorded parts will be kept." : nil
    }

    init(url: URL, format: AVAudioFormat, sampleRate: Double,
         onChunk: @escaping @MainActor (Data) -> Void) throws {
        func converter(_ rate: Double) throws -> AVAudioConverter {
            guard rate > 0, let output = AVAudioFormat(commonFormat: .pcmFormatInt16,
                    sampleRate: rate, channels: 1, interleaved: false),
                  let converter = AVAudioConverter(from: format, to: output) else {
                throw AudioCaptureError.inputUnavailable
            }
            converter.downmix = format.channelCount > 1
            return converter
        }
        saved = try converter(16_000)
        // A 16 kHz provider gets exactly the PCM that goes into the AAC encoder.
        live = sampleRate == 16_000 ? nil : try converter(sampleRate)
        self.onChunk = onChunk
        self.url = url
    }

    func append(_ buffer: AVAudioPCMBuffer, sampleTime: Int64?) {
        guard buffer.frameLength > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard accepting else { return }
        // Limit retained buffers if the disk stalls. Any lost audio requires explicit recovery.
        guard pending < 64, let copy = InputBlock(copying: buffer) else {
            monitor.conversionFailed()
            return
        }
        monitor.receivedSamples(frameCount: Int(buffer.frameLength), sampleTime: sampleTime,
                                at: ProcessInfo.processInfo.systemUptime)
        pending += 1
        queue.async { [self] in
            write(copy.samples)
            lock.withLock { pending -= 1 }
        }
    }

    func abortStreaming() {
        _ = delivery.drain(finishing: true)
    }

    @MainActor func finish() {
        lock.withLock { accepting = false }
        // Await accepted blocks and flush the resamplers before closing the AAC container.
        queue.sync {
            write(nil)
            file = nil
        }
        for chunk in delivery.drain(finishing: true) { onChunk(chunk) }
    }

    private func write(_ input: AVAudioPCMBuffer?) {
        do {
            let block = try saved.resample(input)
            if let block {
                // Open on the first samples so an unavailable tap leaves the destination
                // available for the independent, local-only recorder.
                if file == nil {
                    file = try AVAudioFile(forWriting: url, settings: AudioCaptureService.aacSettings,
                                           commonFormat: .pcmFormatInt16, interleaved: false)
                }
                try file?.write(from: block)
                let count = Int(block.frameLength)
                let samples = UnsafeBufferPointer(start: block.int16ChannelData![0], count: count)
                let sum = samples.reduce(Float(0)) { $0 + Float($1) * Float($1) }
                let average = sqrt(sum / Float(count)) / 32768
                let db = average > 0 ? 20 * log10(average) : -160
                lock.withLock {
                    frames += count
                    power = db
                }
            }

            guard !delivery.hasDroppedAudio else { return }
            let pcm: AVAudioPCMBuffer?
            if let live {
                do { pcm = try live.resample(input) }
                catch {
                    delivery.interrupt()
                    return
                }
            } else {
                pcm = block
            }
            guard let pcm else { return }
            if delivery.enqueue({ Data(bytes: pcm.int16ChannelData![0], count: Int(pcm.frameLength) * 2) }) {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    for chunk in self.delivery.drain() { self.onChunk(chunk) }
                }
            }
        } catch {
            lock.withLock { self.error = "Microphone capture failed. \(error.localizedDescription)" }
        }
    }
}

private extension AVAudioConverter {
    /// Supply each input block once. Only Stop signals end of stream to release trailing samples.
    func resample(_ block: AVAudioPCMBuffer?) throws -> AVAudioPCMBuffer? {
        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(block?.frameLength ?? 0) * ratio)) + 256
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            throw AudioCaptureError.inputUnavailable
        }
        var input = block
        var conversionError: NSError?
        let status = convert(to: output, error: &conversionError) { _, flag in
            if let buffer = input {
                input = nil
                flag.pointee = .haveData
                return buffer
            }
            flag.pointee = block == nil ? .endOfStream : .noDataNow
            return nil
        }
        if let conversionError { throw conversionError }
        guard status != .error else { throw AudioCaptureError.inputUnavailable }
        return output.frameLength > 0 ? output : nil
    }
}
