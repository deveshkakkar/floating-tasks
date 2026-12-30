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

struct BrainExport: Encodable {
    let schemaVersion = 1
    let exportedAt = Date()
    let thoughts: [ThoughtRecord]
}

struct ThoughtRecord: Codable, Equatable, Identifiable {
    let id: UUID
    let text: String
    let capturedAt: Date
    var followUps: [ThoughtFollowUp]
    var isPrivate: Bool?
    var splitFrom: UUID?

    var splitLines: [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    var taskCreatedAt: Date?
    var pendingTaskTitle: String?
    var returnDismissed: Bool?
    var returnAfter: Date?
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

    fileprivate static func words(_ text: String) -> (terms: Set<String>, negative: Bool) {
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
            if splitFrom == other.id || other.splitFrom == id { continue }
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

enum MemoryMode: String, Codable, CaseIterable {
    case live = "Live"
    case digest = "Daily digest"
    case quiet = "Quiet"
}

struct MemoryPreferences: Codable, Equatable {
    var mode: MemoryMode = .live
    var digestMinute = 18 * 60
    var pauseMatching = false

    func cutoff(at now: Date, calendar: Calendar = .current) -> Date {
        guard mode == .digest else { return now }
        return calendar.date(bySettingHour: digestMinute / 60, minute: digestMinute % 60,
                             second: 0, of: now) ?? now
    }

    func mayPresent(at now: Date, calendar: Calendar = .current) -> Bool {
        guard !pauseMatching, mode != .quiet else { return false }
        return now >= cutoff(at: now, calendar: calendar)
    }
}

struct Rediscovery: Identifiable {
    let original: ThoughtRecord
    let evidence: ThoughtRecord
    let words: [String]
    var id: UUID { evidence.id }

    // Only a new capture with new information can prompt a return.
    static func find(in records: [ThoughtRecord], now: Date = Date(), cutoff: Date? = nil) -> Self? {
        guard let recent = records.first(where: { record in
            record.isPrivate != true && record.capturedAt <= (cutoff ?? now)
                && record.capturedAt <= now && record.capturedAt > now.addingTimeInterval(-7 * 86400)
                && record.taskCreatedAt == nil && record.pendingTaskTitle == nil
                && record.returnDismissed != true && (record.returnAfter ?? .distantPast) <= now
        }) else { return nil }
        let terms = ThoughtRecord.words(recent.text)
        var best: Rediscovery?
        for old in records {
            if Task.isCancelled { return nil }
            guard old.id != recent.id, old.isPrivate != true, old.splitFrom != recent.id, recent.splitFrom != old.id,
                  old.capturedAt < recent.capturedAt, old.taskCreatedAt == nil, old.pendingTaskTitle == nil,
                  old.returnDismissed != true, (old.returnAfter ?? .distantPast) <= now,
                  old.decisions?[recent.id] != .dismissed, recent.decisions?[old.id] != .dismissed else { continue }
            if old.text.localizedCaseInsensitiveCompare(recent.text) == .orderedSame { continue }
            let prior = ThoughtRecord.words(old.text)
            guard terms.negative == prior.negative,
                  !terms.terms.isSubset(of: prior.terms) else { continue }
            let shared = prior.terms.intersection(terms.terms)
            guard shared.count >= 3, shared.count > (best?.words.count ?? 0) else { continue }
            best = Rediscovery(original: old, evidence: recent, words: shared.sorted())
        }
        return best
    }
}

// One immutable file per share. The extension never modifies the app's thought history.
struct SharedDropInbox {
    enum Destination: String, Codable { case brain, task }
    struct Drop: Codable {
        let capture: CapturedTask
        let destination: Destination
    }
    let directory: URL
    static var shared: Self? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: CaptureInbox.appGroup)
            .map { Self(directory: $0.appendingPathComponent("Shares", isDirectory: true)) }
    }

    private var marker: URL { directory.appendingPathComponent("owner") }
    var activeOwner: UUID? {
        guard let data = try? Data(contentsOf: marker) else { return nil }
        return try? JSONDecoder().decode(UUID.self, from: data)
    }

    func bind(_ owner: UUID?) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(owner).write(to: marker, options: [.atomic, .completeFileProtection])
    }

    private func folder(_ owner: UUID) -> URL { directory.appendingPathComponent(owner.uuidString) }
    private func file(_ id: UUID, owner: UUID) -> URL { folder(owner).appendingPathComponent(id.uuidString + ".json") }

    func enqueue(_ capture: CapturedTask, destination: Destination, owner: UUID) throws {
        guard activeOwner == owner else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.createDirectory(at: folder(owner), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(Drop(capture: capture, destination: destination))
        try data.write(to: file(capture.id, owner: owner), options: [.atomic, .completeFileProtection])
    }

    func pending(_ owner: UUID) throws -> [Drop] {
        let urls: [URL]
        do { urls = try FileManager.default.contentsOfDirectory(at: folder(owner), includingPropertiesForKeys: nil) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        return try urls.filter { $0.pathExtension == "json" }.map { url in
            let drop = try JSONDecoder().decode(Drop.self, from: Data(contentsOf: url))
            guard url.lastPathComponent == drop.capture.id.uuidString + ".json" else { throw CocoaError(.fileReadCorruptFile) }
            return drop
        }.sorted { $0.capture.capturedAt > $1.capture.capturedAt }
    }

    func acknowledge(_ id: UUID, owner: UUID) throws {
        try FileManager.default.removeItem(at: file(id, owner: owner))
    }
}
