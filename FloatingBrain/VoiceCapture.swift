import Foundation

struct VoiceTranscript {
    private(set) var committed = ""
    private var partial = ""
    var display: String { [committed, partial].filter { !$0.isEmpty }.joined(separator: " ") }

    private struct Event: Decodable {
        struct Word: Decodable { let text: String }
        let type: String
        let words, open, tail: [Word]?
    }

    mutating func apply(_ data: Data) throws {
        for event in try JSONDecoder().decode([Event].self, from: data) {
            switch event.type {
            case "commit", "replace":
                let text = (event.words ?? []).map(\.text).joined(separator: " ")
                if event.type == "replace" { committed = "" }
                committed = [committed, text].filter { !$0.isEmpty }.joined(separator: " ")
                partial = ""
            case "partial":
                partial = ((event.open ?? []) + (event.tail ?? [])).map(\.text).joined(separator: " ")
            default: break
            }
        }
    }
}

#if canImport(TinyASR)
import TinyASR

// Each recording owns one decoder on a single worker task.
final class VoiceDecoder {
    enum Failure: Error { case unavailable }
    private let model: OpaquePointer
    private let session: OpaquePointer
    private var transcript = VoiceTranscript()

    init(bundle: Bundle = .main) throws {
        guard let language = bundle.path(forResource: "english", ofType: "tzf", inDirectory: "Voice"),
              let vad = bundle.path(forResource: "silero", ofType: "onnx", inDirectory: "Voice"),
              let model = tinyasr_load_file(language, vad, nil, 0) else { throw Failure.unavailable }
        tinyasr_set_threads(model, 2)
        guard let session = tinyasr_session_new(model, "en", nil, 4, 0, nil, 0) else {
            tinyasr_free(model)
            throw Failure.unavailable
        }
        self.model = model
        self.session = session
    }

    deinit {
        tinyasr_session_free(session)
        tinyasr_free(model)
    }

    func push(_ samples: [Float]) throws -> String {
        let events = samples.withUnsafeBufferPointer { tinyasr_session_push(session, $0.baseAddress, $0.count) }
        try consume(events)
        return transcript.display
    }

    func finish() throws -> String {
        try consume(tinyasr_session_finish(session))
        return transcript.committed
    }

    private func consume(_ events: UnsafePointer<CChar>?) throws {
        guard let events else { return }
        try transcript.apply(Data(bytes: events, count: strlen(events)))
    }
}
#endif

#if canImport(TinyASR)
import AVFAudio
import SwiftUI

private enum CaptureFailure: Error {
    case format, overflow
}

private final class SpeechConverter {
    private let converter: AVAudioConverter
    private let output: AVAudioFormat

    init(_ input: AVAudioFormat) throws {
        guard input.sampleRate > 0, input.channelCount > 0,
              let mono = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let converter = AVAudioConverter(from: input, to: mono) else { throw CaptureFailure.format }
        self.converter = converter
        output = mono
    }

    func samples(from input: AVAudioPCMBuffer) throws -> [Float] {
        let length = ceil(Double(input.frameLength) * output.sampleRate / input.format.sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(length) + 64)
        else { throw CaptureFailure.format }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: buffer, error: &error) { _, state in
            if supplied {
                state.pointee = .noDataNow
                return nil
            }
            supplied = true
            state.pointee = .haveData
            return input
        }
        guard status != .error, let channel = buffer.floatChannelData else { throw CaptureFailure.format }
        return Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength)))
    }
}

@MainActor
final class VoiceCapture: ObservableObject {
    enum Phase { case idle, starting, recording, finishing }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var preview = ""
    @Published private(set) var message: String?
    @Published private(set) var result: String?
    private var engine: AVAudioEngine?
    private var worker: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var generation = UUID()
    private var finishInput: (() -> Void)?
    private var ownsSession = false

    func start() {
        guard phase == .idle else { return }
        phase = .starting
        result = nil
        message = nil
        preview = ""
        let id = UUID()
        generation = id
        worker = Task { [weak self] in
            let allowed = await AVAudioApplication.requestRecordPermission()
            guard let self, self.generation == id, !Task.isCancelled else { return }
            guard allowed else {
                self.cancel()
                self.message = "Microphone access is off. Type here or allow it in Settings."
                return
            }
            guard UIApplication.shared.applicationState == .active else {
                self.cancel()
                self.message = "Tap Speak again to start recording."
                return
            }
            do { try self.record(id) }
            catch { self.failed(id) }
        }
    }

    private func record(_ id: UUID) throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.record, mode: .measurement)
        try audio.setActive(true)
        ownsSession = true
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let converter = try SpeechConverter(format)
        let (stream, continuation) = AsyncThrowingStream<[Float], Error>.makeStream(bufferingPolicy: .bufferingOldest(150))
        finishInput = { continuation.finish() }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            do {
                let samples = try converter.samples(from: buffer)
                if case .dropped = continuation.yield(samples) { continuation.finish(throwing: CaptureFailure.overflow) }
            } catch { continuation.finish(throwing: error) }
        }
        self.engine = engine
        try engine.start()
        phase = .recording
        worker = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let decoder = try VoiceDecoder()
                var previous = ""
                for try await samples in stream {
                    try Task.checkCancellation()
                    guard !samples.isEmpty else { continue }
                    let text = try decoder.push(samples)
                    if text != previous {
                        await self?.update(id, text)
                        previous = text
                    }
                }
                try Task.checkCancellation()
                let text = try decoder.finish()
                await self?.complete(id, text)
            } catch { await self?.failed(id) }
        }
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard !Task.isCancelled, self?.generation == id else { return }
            self?.stop()
        }
    }

    private func update(_ id: UUID, _ text: String) {
        if generation == id { preview = text }
    }

    private func complete(_ id: UUID, _ text: String) {
        guard generation == id else { return }
        releaseInput()
        phase = .idle
        preview = ""
        if text.isEmpty { message = "No words detected. Try speaking again or type below." }
        else { result = text }
    }

    private func failed(_ id: UUID) {
        guard generation == id else { return }
        cancel()
        message = "Voice capture stopped. Try again or type your thought."
    }

    private func releaseInput() {
        timeout?.cancel()
        timeout = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        finishInput?()
        finishInput = nil
        if ownsSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            ownsSession = false
        }
    }

    func stop() {
        guard phase == .recording else { return }
        phase = .finishing
        releaseInput()
    }

    func cancel() {
        generation = UUID()
        worker?.cancel()
        worker = nil
        releaseInput()
        preview = ""
        phase = .idle
    }
}
#endif
