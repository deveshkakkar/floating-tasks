import Foundation

struct CapturedTask: Codable, Equatable, Identifiable {
    let id: UUID
    let text: String
    let capturedAt: Date
    var dueAt: Date?
    var priority: Int?
    var repeatFrequency: String?

    init(id: UUID = UUID(), text: String, capturedAt: Date = Date(), dueAt: Date? = nil,
         priority: Int? = nil, repeatFrequency: String? = nil) {
        self.id = id
        self.text = text
        self.capturedAt = capturedAt
        self.dueAt = dueAt
        self.priority = priority
        self.repeatFrequency = repeatFrequency
    }
}

struct ThoughtRecord: Codable, Equatable, Identifiable {
    let id: UUID
    let text: String
    let capturedAt: Date
    var followUps: [ThoughtFollowUp]
    var isPrivate: Bool?
    var decisions: [UUID: ConnectionDecision]?

    func matches(_ query: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || text.localizedStandardContains(term)
            || followUps.contains { $0.text.localizedStandardContains(term) }
    }

    init(id: UUID = UUID(), text: String, capturedAt: Date = Date(), followUps: [ThoughtFollowUp] = [], isPrivate: Bool? = nil) {
        self.id = id
        self.text = text
        self.capturedAt = capturedAt
        self.followUps = followUps
        self.isPrivate = isPrivate
    }
}

enum ConnectionDecision: String, Codable { case linked, dismissed }

struct ThoughtConnection: Identifiable {
    let id: UUID
    let passage: String
    let date: Date
    let commonWords: [String]
    let decision: ConnectionDecision?
}

extension ThoughtRecord {
    private static let ignored: Set<String> = [
        "the", "and", "for", "with", "that", "this", "have", "from", "what", "how", "about",
        "could", "would", "should", "into", "when", "need", "want", "make", "build", "idea",
        "think", "can", "new", "some", "our", "your", "are", "was", "has", "now", "not", "use"
    ]

    private static let negatives: Set<String> = ["no", "not", "never", "avoid", "stop", "without", "cannot"]

    private static func words(_ text: String) -> (terms: Set<String>, negative: Bool) {
        let normalized = text.lowercased().replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "n't", with: " not")
        let tokens = Set(normalized.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        let terms = tokens.filter { $0.count >= 3 }.subtracting(ignored).subtracting(negatives)
        return (terms, !tokens.isDisjoint(with: negatives))
    }

    // Compare individual passages so the quoted evidence always explains the match.
    func connections(in records: [ThoughtRecord], includeDismissed: Bool = false) -> [ThoughtConnection] {
        guard isPrivate != true else { return [] }
        let sources = ([text] + followUps.map(\.text)).map(Self.words)
        var results = [ThoughtConnection]()
        for other in records where other.id != id && other.isPrivate != true {
            if Task.isCancelled { return [] }
            let decision = decisions?[other.id] ?? other.decisions?[id]
            if decision == .dismissed && !includeDismissed { continue }
            var best: ThoughtConnection?
            let passages = [(other.text, other.capturedAt)] + other.followUps.map { ($0.text, $0.createdAt) }
            for (passage, date) in passages {
                let terms = Self.words(passage)
                let common = sources.compactMap { source -> Set<String>? in
                    guard decision != nil || source.negative == terms.negative else { return nil }
                    return source.terms.intersection(terms.terms)
                }.max { $0.count < $1.count } ?? []
                guard decision != nil || common.count >= 2 else { continue }
                if let best, best.commonWords.count > common.count ||
                    (best.commonWords.count == common.count && best.date >= date) { continue }
                best = ThoughtConnection(id: other.id, passage: passage, date: date,
                                         commonWords: common.sorted(), decision: decision)
            }
            if let best { results.append(best) }
        }
        return results.sorted {
            if $0.commonWords.count != $1.commonWords.count { return $0.commonWords.count > $1.commonWords.count }
            return $0.date > $1.date
        }
    }
}

struct ThoughtFollowUp: Codable, Equatable, Identifiable {
    let id: UUID
    let text: String
    let createdAt: Date

    init(id: UUID = UUID(), text: String, createdAt: Date = Date()) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
    }
}

struct ThoughtStore {
    let file: URL

    init(owner: UUID, directory: URL = .applicationSupportDirectory) {
        file = directory.appendingPathComponent("thoughts-" + owner.uuidString + ".json")
    }

    func read() throws -> [ThoughtRecord] {
        do { return try JSONDecoder().decode([ThoughtRecord].self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { return [] }
    }

    func write(_ records: [ThoughtRecord]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(records).write(to: file, options: [.atomic, .completeFileProtection])
    }
}

final class CaptureInbox {
    static let appGroup = "group.com.floatingbrain.app"
    private static let key = "pending-captures"

    private let defaults: UserDefaults

    init(defaults: UserDefaults? = UserDefaults(suiteName: appGroup)) {
        self.defaults = defaults ?? .standard
    }

    func append(_ capture: CapturedTask) {
        var captures = pending()
        captures.append(capture)
        save(captures)
    }

    func pending() -> [CapturedTask] {
        guard let data = defaults.data(forKey: Self.key) else { return [] }
        return (try? JSONDecoder().decode([CapturedTask].self, from: data)) ?? []
    }

    func remove(ids: Set<UUID>) {
        save(pending().filter { !ids.contains($0.id) })
    }

    private func save(_ captures: [CapturedTask]) {
        guard let data = try? JSONEncoder().encode(captures) else { return }
        defaults.set(data, forKey: Self.key)
    }
}
