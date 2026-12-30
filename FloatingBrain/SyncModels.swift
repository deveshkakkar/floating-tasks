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
    var eligibleToday: Bool? = nil
    var snoozedUntil: Date? = nil

    func isSnoozed(at now: Date = Date()) -> Bool {
        snoozedUntil.map { $0 > now } ?? false
    }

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
        case dueAt, recurrence, eligibleToday, snoozedUntil
        case priority
    }
}

struct CapturePreview: Equatable {
    let title: String
    var dueAt: Date?
    let priority: Int?
    let frequency: String?

    // Only consume complete trailing phrases. Unrecognized text stays in the title.
    static func parse(_ input: String, now: Date = Date(), calendar: Calendar = .current) -> Self? {
        var words = input.split(whereSeparator: { $0.isWhitespace })
        let original = words.count
        var day: Int?
        var priority: Int?
        var frequency: String?
        while words.count > 1 {
            let pair = words.suffix(2).joined(separator: " ").lowercased()
            let last = words.last?.lowercased()
            if pair == "high priority" || pair == "low priority" {
                guard priority == nil else { return nil }
                priority = pair == "high priority" ? 1 : 9
                words.removeLast(2)
            } else if pair == "every day" || pair == "every week" {
                guard frequency == nil else { return nil }
                frequency = pair == "every day" ? "daily" : "weekly"
                words.removeLast(2)
            } else if last == "today" || last == "tomorrow" {
                guard day == nil else { return nil }
                day = last == "today" ? 0 : 1
                words.removeLast()
            } else { break }
        }
        guard words.count < original, let last = words.last else { return nil }
        let title = String(input[..<last.endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        var dueAt: Date?
        if let day {
            guard let date = calendar.date(byAdding: .day, value: day, to: now) else { return nil }
            dueAt = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: date)
            guard dueAt != nil else { return nil }
        }
        return Self(title: title, dueAt: dueAt, priority: priority, frequency: frequency)
    }
}

struct RecurrenceRule: Codable, Equatable {
    let frequency: String
    let interval: Int
    let unit: String?
    var alwaysInclude: Bool? = nil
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
    var targetCount: Int? = nil
}

struct DailySelectionItem: Decodable, Equatable {
    let slot: Int
    var reason: String? = nil
    var pinned: Bool? = nil
    let source: String?
    let completed: Bool?
    let externalID: String
    let text: String
    let priority: Int

    enum CodingKeys: String, CodingKey {
        case slot, source, completed, reason, pinned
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

struct CompletedTask: Decodable, Identifiable {
    let externalId: String
    let text: String?
    let source: String?
    let completedAt: Date?
    let canUndo: Bool
    var revision: String? = nil
    var id: String { externalId }
    var sourceName: String {
        switch source {
        case "APPLE_REMINDERS": return "Apple Reminders"
        case "SHARE_EXTENSION": return "Captured"
        case "PHOTON": return "Messages"
        case "AI": return "AI"
        default: return "Unknown source"
        }
    }
}

struct WeeklyReview {
    let start: Date
    let completions: Int
    let carryovers: Int
    let missingDates: Int

    init(completed: [CompletedTask], active: [SyncReminder], now: Date = Date(), calendar: Calendar = .current) {
        let boundary = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? calendar.startOfDay(for: now)
        start = boundary
        var completionCount = 0
        var carryoverCount = 0
        var missingCount = 0
        // Index directly to avoid copying whole task values just to read dates and flags.
        for index in completed.indices {
            guard let date = completed[index].completedAt else {
                missingCount += 1
                continue
            }
            if date >= boundary && date <= now { completionCount += 1 }
        }
        for index in active.indices where !active[index].completed {
            let date = active[index].createdAt
            if date == nil { missingCount += 1 }
            if (date ?? .distantFuture) < boundary { carryoverCount += 1 }
        }
        completions = completionCount
        carryovers = carryoverCount
        missingDates = missingCount
    }
}

struct CompletedTaskPage: Decodable {
    let items: [CompletedTask]
    let nextCursor: String?
}

struct TaskManagementResponse: Decodable {
    let ok: Bool
}

struct TodayDraft {
    static let maximum = 10
    let date: String
    let previousIds: [String]
    let options: [DailyTask]
    let pinnedIDs: [String]
    private let activeIDs: [String]
    private let originalTarget: Int
    private(set) var target: Int
    private(set) var selected: [String]

    init(snapshot: DailySnapshot, active: [SyncReminder]) {
        date = snapshot.selectionDate
        previousIds = snapshot.tasks.map(\.id)
        var seen = Set<String>()
        var choices = snapshot.tasks.filter { $0.completed && seen.insert($0.id).inserted }
        var pins = choices.filter(\.pinned).map(\.id)
        var eligible = [String]()
        for reminder in active {
            guard !reminder.completed, reminder.eligibleToday != false, !reminder.isSnoozed(),
                  seen.insert(reminder.id).inserted else { continue }
            let pinned = reminder.recurrence?.alwaysInclude == true
            choices.append(DailyTask(id: reminder.id, text: reminder.text, priority: reminder.priority,
                                     source: reminder.source, pinned: pinned))
            if pinned {
                pins.append(reminder.id)
            } else {
                eligible.append(reminder.id)
            }
        }
        options = choices
        activeIDs = eligible
        pinnedIDs = pins
        let limit = max(1, pins.count, min(Self.maximum, snapshot.targetCount ?? 3))
        originalTarget = snapshot.targetCount ?? 3
        target = limit
        let others = previousIds.filter { seen.contains($0) && !pins.contains($0) }
        selected = pins + others.prefix(limit - pins.count)
    }

    var minimum: Int { max(1, pinnedIDs.count) }
    var pickCount: Int { min(target, pinnedIDs.count + activeIDs.count) }
    var canSave: Bool { !selected.isEmpty || (options.isEmpty && previousIds.isEmpty && target != originalTarget) }

    mutating func resize(_ count: Int) {
        target = max(minimum, min(count, Self.maximum))
        selected = Array(selected.prefix(target))
    }

    mutating func toggle(_ id: String) {
        guard !pinnedIDs.contains(id) else { return }
        if selected.contains(id) {
            selected.removeAll { $0 == id }
        } else if selected.count < target && options.contains(where: { $0.id == id }) {
            selected.append(id)
        }
    }

    mutating func shuffle() {
        let spaces = min(target - pinnedIDs.count, activeIDs.count)
        // Partial Fisher-Yates. Record only the displaced indices so the cached pool stays shared.
        var swaps = [Int: Int]()
        func draw(_ index: Int) -> String {
            let other = Int.random(in: index..<activeIDs.count)
            let picked = swaps[other] ?? other
            swaps[other] = swaps[index] ?? index
            return activeIDs[picked]
        }

        var next = pinnedIDs
        for index in 0..<spaces {
            next.append(draw(index))
        }
        if spaces > 0 && spaces < activeIDs.count && Set(next) == Set(selected) {
            next[next.count - 1] = draw(spaces)
        }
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
    var snoozedOnly = false

    func results(in tasks: [SyncReminder], now: Date = Date(), calendar: Calendar = .current) -> [SyncReminder] {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let needsFiltering = !term.isEmpty || snoozedOnly || highPriority || source != .any || deadline != .any
        let matches = needsFiltering ? tasks.filter { task in
            if snoozedOnly && !task.isSnoozed(at: now) { return false }
            if highPriority && !(1...4).contains(task.priority) { return false }
            switch source {
            case .any: break
            case .apple: if task.source != "APPLE_REMINDERS" { return false }
            case .agent: if task.source != "AI" { return false }
            case .capture: if task.source != "SHARE_EXTENSION" { return false }
            case .message: if task.source != "PHOTON" { return false }
            }
            if !term.isEmpty && !task.text.localizedStandardContains(term) { return false }
            switch deadline {
            case .any: return true
            case .none: return task.dueAt == nil
            case .overdue: return task.dueAt.map { $0 < now && !task.completed } ?? false
            case .today: return task.dueAt.map { calendar.isDate($0, inSameDayAs: now) } ?? false
            }
        } : tasks
        switch order {
        case .original: return matches
        case .title: return matches.sorted { $0.text.localizedStandardCompare($1.text) == .orderedAscending }
        case .due: return matches.sorted { ($0.dueAt ?? .distantFuture) < ($1.dueAt ?? .distantFuture) }
        case .priority: return matches.sorted { ($0.priority == 0 ? 10 : $0.priority) < ($1.priority == 0 ? 10 : $1.priority) }
        }
    }
}
