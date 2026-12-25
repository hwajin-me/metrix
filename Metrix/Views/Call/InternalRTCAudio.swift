import AVFoundation
import Foundation

/// The tap owns the converter. Only value bytes, never an engine buffer,
/// cross from the audio callback to the network queue.
private nonisolated final class RTCEncoder: @unchecked Sendable {
    let converter: AVAudioConverter
    let output: AVAudioFormat
    let stream: AsyncStream<Data>.Continuation

    init?(input: AVAudioFormat, stream: AsyncStream<Data>.Continuation) {
        guard input.sampleRate > 0, input.channelCount > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: format) else { return nil }
        self.converter = converter
        output = format
        self.stream = stream
    }

    func encode(_ buffer: AVAudioPCMBuffer) {
        let frames = ceil(Double(buffer.frameLength) * output.sampleRate / buffer.format.sampleRate)
        guard frames > 0, frames <= 8192,
              let pcm = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: UInt32(frames) + 64) else { return }
        nonisolated(unsafe) var supplied = false
        nonisolated(unsafe) let input = buffer
        let result = converter.convert(to: pcm, error: nil) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return input
        }
        guard result != .error, pcm.frameLength > 0, let samples = pcm.int16ChannelData else { return }
        stream.yield(Data(bytes: samples[0], count: Int(pcm.frameLength) * 2))
    }
}

@MainActor
final class InternalRTCAudio: InternalRTCMedia {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var capture: Task<Void, Never>?
    private var observation: NSObjectProtocol?
    private var queued = 0
    private var tapped = false
    private var playbackFormat: AVAudioFormat?

    func start(send: @escaping @MainActor (Data) -> Void, interrupted: @escaping @MainActor () -> Void) throws {
        let input = engine.inputNode
        guard input.inputFormat(forBus: 0).channelCount > 0,
              engine.outputNode.outputFormat(forBus: 0).channelCount > 0 else { throw CocoaError(.featureUnsupported) }
        try input.setVoiceProcessingEnabled(true)
        let format = input.outputFormat(forBus: 0)
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(3))
        guard let encoder = RTCEncoder(input: format, stream: continuation),
              let mono = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1) else {
            throw CocoaError(.featureUnsupported)
        }
        playbackFormat = mono
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: mono)
        input.installTap(onBus: 0, bufferSize: 960, format: format, block: Self.tap(encoder))
        tapped = true
        try engine.start()
        player.play()
        observation = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { _ in MainActor.assumeIsolated { interrupted() } }
        capture = Task {
            var pending = Data()
            for await bytes in stream {
                guard !Task.isCancelled else { break }
                pending.append(bytes)
                while pending.count >= InternalRTC.frameBytes {
                    send(Data(pending.prefix(InternalRTC.frameBytes)))
                    pending.removeFirst(InternalRTC.frameBytes)
                }
            }
        }
    }

    private nonisolated static func tap(_ encoder: RTCEncoder) -> AVAudioNodeTapBlock {
        { buffer, _ in encoder.encode(buffer) }
    }

    func play(_ bytes: Data) {
        guard queued < 6, bytes.count == InternalRTC.frameBytes, let playbackFormat,
              let pcm = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: 320),
              let samples = pcm.floatChannelData else { return }
        pcm.frameLength = 320
        bytes.withUnsafeBytes { raw in
            for index in 0..<320 {
                let sample = raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                samples[0][index] = Float(Int16(littleEndian: sample)) / 32768
            }
        }
        queued += 1
        player.scheduleBuffer(pcm, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.queued -= 1 }
        }
    }

    func stop() {
        if let observation { NotificationCenter.default.removeObserver(observation) }
        observation = nil
        capture?.cancel()
        capture = nil
        if tapped { engine.inputNode.removeTap(onBus: 0); tapped = false }
        if player.engine != nil { player.stop() }
        engine.stop()
    }
}
