import Foundation

struct SyncReminder: Codable, Equatable, Identifiable {
    let externalID: String
    let text: String
    var completed: Bool
    var source: String? = nil
    let createdAt: Date?
    let modifiedAt: Date?
    let dueAt: Date?
    let priority: Int
    var recurrence: RecurrenceRule? = nil

    var id: String { externalID }
    var canManage: Bool {
        !completed && ["SHARE_EXTENSION", "PHOTON", "AI"].contains(source ?? "")
    }

    enum CodingKeys: String, CodingKey {
        case externalID = "externalId"
        case text
        case completed, source
        case createdAt
        case modifiedAt
        case dueAt, recurrence
        case priority
    }
}

struct RecurrenceRule: Codable, Equatable {
    let frequency: String
    let interval: Int
    let unit: String?
}

struct ArchivedReminder: Decodable, Equatable, Identifiable {
    let externalID: String
    let text: String
    let source: String?
    let createdAt: Date?
    let modifiedAt: Date?
    let dueAt: Date?
    let priority: Int

    var id: String { externalID }

    enum CodingKeys: String, CodingKey {
        case externalID = "externalId"
        case text, source, createdAt, modifiedAt, dueAt, priority
    }
}

struct DailySelectionResponse: Decodable, Equatable {
    let date: String
    let generatedAt: Date
    let items: [DailySelectionItem]
}

struct DailySelectionItem: Decodable, Equatable {
    let slot: Int
    var reason: String? = nil
    let source: String?
    let completed: Bool?
    let externalID: String
    let text: String
    let priority: Int

    enum CodingKeys: String, CodingKey {
        case slot, source, completed, reason
        case externalID = "externalId"
        case text
        case priority
    }

    var reminder: SyncReminder {
        SyncReminder(
            externalID: externalID,
            text: text,
            completed: completed ?? false,
            source: source,
            createdAt: nil,
            modifiedAt: nil,
            dueAt: nil,
            priority: priority
        )
    }
}

struct BackendDiagnostics: Equatable {
    enum State: String {
        case notChecked = "Not checked"
        case configured = "Healthy"
        case unauthenticated = "Authentication required"
        case unavailable = "Unavailable"
        case invalidResponse = "Invalid response"
        case unconfigured = "Not configured"
    }

    let state: State
    let message: String
    let checkedAt: Date?
    let latencyMilliseconds: Int?
    let selectionDate: String?
    let selectionTaskCount: Int?

    static let notChecked = BackendDiagnostics(
        state: .notChecked,
        message: "Run a backend check to verify the authenticated API and daily selection.",
        checkedAt: nil,
        latencyMilliseconds: nil,
        selectionDate: nil,
        selectionTaskCount: nil
    )
}

struct ReminderSyncRequest: Codable, Equatable {
    let syncID: UUID
    let generatedAt: Date
    let listName: String
    let items: [SyncReminder]
    let completedItems: [SyncReminder]

    init(syncID: UUID, generatedAt: Date, listName: String, items: [SyncReminder], completedItems: [SyncReminder] = []) {
        self.syncID = syncID
        self.generatedAt = generatedAt
        self.listName = listName
        self.items = items
        self.completedItems = completedItems
    }

    enum CodingKeys: String, CodingKey {
        case syncID = "syncId"
        case generatedAt
        case listName
        case items
        case completedItems
    }
}

struct SyncPayloadEncoder {
    private let encoder: JSONEncoder

    init() {
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            // Preserve the order of edits made in the same second. Keep the
            // original wire format for whole seconds and other date fields.
            let fractional = encoder.codingPath.last?.stringValue == "modifiedAt"
                && date.timeIntervalSince1970.truncatingRemainder(dividingBy: 1) != 0
            var value = encoder.singleValueContainer()
            try value.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: fractional)))
        }
        encoder.outputFormatting = [.sortedKeys]
    }

    func encode(_ request: ReminderSyncRequest) throws -> Data {
        try encoder.encode(request)
    }
}

extension JSONDecoder {
    static func reminderResponse() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { field in
            let text = try field.singleValueContainer().decode(String.self)
            // Older iOS versions require an exact match for fractional seconds.
            return try Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains(".")).parse(text)
        }
        return decoder
    }
}

struct TaskSuggestion: Decodable, Identifiable, Equatable {
    let id: String
    let title: String
    let agent: String
    let rationale: String
    let picks: [ProposedTask]?
}

struct ProposedTask: Decodable, Identifiable, Equatable {
    let externalId: String
    let text: String
    let reason: String
    var id: String { externalId }
}

struct SuggestionList: Decodable {
    let items: [TaskSuggestion]
}

struct SuggestionDecision: Decodable {
    let status: String
}

struct TaskManagementResponse: Decodable {
    let ok: Bool
}

struct TodayDraft {
    let date: String
    let previousIds: [String]
    let options: [DailyTask]
    private(set) var selected: [String]

    init(snapshot: DailySnapshot, active: [SyncReminder]) {
        date = snapshot.selectionDate
        previousIds = snapshot.tasks.map(\.id)
        var seen = Set<String>()
        let checked = snapshot.tasks.filter(\.completed)
        options = (checked + active.filter { !$0.completed }.map {
            DailyTask(id: $0.id, text: $0.text, priority: $0.priority, source: $0.source)
        }).filter { seen.insert($0.id).inserted }
        selected = previousIds.filter { seen.contains($0) }
    }

    var activeIDs: [String] { options.filter { !$0.completed }.map(\.id) }

    mutating func toggle(_ id: String) {
        if selected.contains(id) {
            selected.removeAll { $0 == id }
        } else if selected.count < 3 && options.contains(where: { $0.id == id }) {
            selected.append(id)
        }
    }

    mutating func shuffle() {
        let pool = activeIDs.shuffled()
        var next = Array(pool.prefix(3))
        if pool.count > 3 && Set(next) == Set(selected) { next[2] = pool[3] }
        selected = next
    }
}

struct TaskQuery: Equatable {
    enum Order: String, CaseIterable { case original = "Default", title = "Title", due = "Due date", priority = "Priority" }
    enum Deadline: String, CaseIterable { case any = "Any deadline", overdue = "Overdue", today = "Due today", none = "No deadline" }
    enum Source: String, CaseIterable { case any = "Any source", capture = "Captured", apple = "Apple Reminders", agent = "AI", message = "Messages" }

    var text = ""
    var order = Order.original
    var deadline = Deadline.any
    var source = Source.any
    var highPriority = false

    func results(in tasks: [SyncReminder], now: Date = Date(), calendar: Calendar = .current) -> [SyncReminder] {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = tasks.filter { task in
            if !term.isEmpty && !task.text.localizedStandardContains(term) { return false }
            if highPriority && !(1...4).contains(task.priority) { return false }
            switch source {
            case .any: break
            case .apple: if task.source != "APPLE_REMINDERS" { return false }
            case .agent: if task.source != "AI" { return false }
            case .capture: if task.source != "SHARE_EXTENSION" { return false }
            case .message: if task.source != "PHOTON" { return false }
            }
            switch deadline {
            case .any: return true
            case .none: return task.dueAt == nil
            case .overdue: return task.dueAt.map { $0 < now && !task.completed } ?? false
            case .today: return task.dueAt.map { calendar.isDate($0, inSameDayAs: now) } ?? false
            }
        }
        switch order {
        case .original: return matches
        case .title: return matches.sorted { $0.text.localizedStandardCompare($1.text) == .orderedAscending }
        case .due: return matches.sorted { ($0.dueAt ?? .distantFuture) < ($1.dueAt ?? .distantFuture) }
        case .priority: return matches.sorted { ($0.priority == 0 ? 10 : $0.priority) < ($1.priority == 0 ? 10 : $1.priority) }
        }
    }
}
