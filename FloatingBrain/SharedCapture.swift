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

final class ThoughtStore {
    private let defaults: UserDefaults
    private let key: String

    init(sessionID: UUID, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.key = "thoughts.(sessionID.uuidString)"
    }

    func read() -> [ThoughtRecord] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([ThoughtRecord].self, from: data)) ?? []
    }

    func write(_ thoughts: [ThoughtRecord]) {
        guard let data = try? JSONEncoder().encode(thoughts) else { return }
        defaults.set(data, forKey: key)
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
