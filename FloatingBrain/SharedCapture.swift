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

    func matches(_ query: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || text.localizedStandardContains(term)
            || followUps.contains { $0.text.localizedStandardContains(term) }
    }

    init(id: UUID = UUID(), text: String, capturedAt: Date = Date(), followUps: [ThoughtFollowUp] = []) {
        self.id = id
        self.text = text
        self.capturedAt = capturedAt
        self.followUps = followUps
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
