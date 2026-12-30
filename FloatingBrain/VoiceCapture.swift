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
