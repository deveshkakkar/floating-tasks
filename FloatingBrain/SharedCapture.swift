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

// The app's main-actor dashboard is the sole writer. Load before editing.
// Keep the original array immutable and commit one bounded page of edits at a time.
struct ThoughtStore: Sendable {
    private enum Edit: Codable {
        case capture(ThoughtRecord)
        case followUp(UUID, ThoughtFollowUp)
    }

    private static let pageSize = 64
    let file: URL
    var journal: URL { file.deletingPathExtension().appendingPathExtension("edits") }
    private var pageCountURL: URL { journal.appendingPathComponent("page-count") }
    private static let reservation = Data(#"{"reserved":true}"#.utf8)
    private var page = 0
    private var tail: [Edit] = []
    private var committed: Data?
    private var loaded = false
    private var legacyDate: Date?

    init(owner: UUID, directory: URL = .applicationSupportDirectory) {
        file = directory.appendingPathComponent("thoughts-" + owner.uuidString + ".json")
    }

    private func legacyModification() throws -> Date? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard let date = attributes[.modificationDate] as? Date else { throw CocoaError(.fileReadUnknown) }
            return date
        }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    private func pageURL(_ number: Int) -> URL {
        journal.appendingPathComponent("\(number).json")
    }

    private func pageCount() throws -> Int? {
        do {
            let data = try Data(contentsOf: pageCountURL)
            let count = try JSONDecoder().decode(Int.self, from: data)
            guard count > 0 else { throw CocoaError(.fileReadCorruptFile) }
            return count
        } catch CocoaError.fileReadNoSuchFile { return nil } // Pre-marker journals.
    }

    mutating func read() throws -> [ThoughtRecord] {
        loaded = false
        let decoder = JSONDecoder()
        legacyDate = try legacyModification()
        var records = legacyDate == nil ? [] : try decoder.decode([ThoughtRecord].self, from: Data(contentsOf: file))
        try Task.checkCancellation()
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: journal.path) }
        catch CocoaError.fileReadNoSuchFile { names = [] }
        let pages = Set(names.filter { $0.hasSuffix(".json") })
        let expected = try pageCount()
        page = 0
        tail = []
        committed = nil
        if pages.isEmpty {
            guard Set(records.lazy.map(\.id)).count == records.count else { throw CocoaError(.fileReadCorruptFile) }
        } else {
            // Replay oldest first so each capture appends in constant time.
            records.reverse()
            var indices = [UUID: Int]()
            for (index, record) in records.enumerated() {
                guard indices.updateValue(index, forKey: record.id) == nil else { throw CocoaError(.fileReadCorruptFile) }
            }
            for number in 0..<pages.count {
                try Task.checkCancellation()
                let url = pageURL(number)
                guard pages.contains(url.lastPathComponent) else { throw CocoaError(.fileReadCorruptFile) }
                let data = try Data(contentsOf: url)
                // A crash can leave one reserved page before or after advancing the count.
                // It contains no user edit and can be reused on the next save.
                if number == pages.count - 1, data == Self.reservation {
                    page = number
                    committed = data
                    tail = []
                    break
                }
                let edits = try decoder.decode([Edit].self, from: data)
                guard (1...Self.pageSize).contains(edits.count),
                      number == pages.count - 1 || edits.count == Self.pageSize else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                for edit in edits {
                    switch edit {
                    case .capture(let record):
                        guard indices.updateValue(records.count, forKey: record.id) == nil else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        records.append(record)
                    case .followUp(let id, let item):
                        guard let index = indices[id] else { throw CocoaError(.fileReadCorruptFile) }
                        records[index].followUps.append(item)
                    }
                }
                page = number
                tail = edits
                committed = data
            }
            records.reverse()
        }
        if let expected, expected != pages.count,
           !(expected == pages.count - 1 && committed == Self.reservation) {
            throw CocoaError(.fileReadCorruptFile)
        }
        loaded = true
        return records
    }

    private mutating func commit(_ edit: Edit) throws {
        guard loaded, try legacyModification() == legacyDate else { throw CocoaError(.fileWriteUnknown) }
        if let committed {
            guard try Data(contentsOf: pageURL(page)) == committed else { throw CocoaError(.fileWriteUnknown) }
        }
        let rollover = tail.count == Self.pageSize
        let number = rollover ? page + 1 : page
        let url = pageURL(number)
        let count = try pageCount()
        if let count, count != number && count != number + 1 { throw CocoaError(.fileWriteUnknown) }
        if rollover || committed == nil {
            try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
            do {
                // A previous failed attempt may already have reserved this page.
                guard try Data(contentsOf: url) == Self.reservation else { throw CocoaError(.fileWriteFileExists) }
            } catch CocoaError.fileReadNoSuchFile {
                guard count != number + 1 else { throw CocoaError(.fileReadCorruptFile) }
                // Reserve first, advance the count, then commit the edit. No fallible
                // housekeeping follows the edit, so a reported failure can safely retry.
                try Self.reservation.write(to: url, options: [.atomic, .completeFileProtection])
            }
        }
        if count != number + 1 {
            try JSONEncoder().encode(number + 1).write(to: pageCountURL, options: [.atomic, .completeFileProtection])
        }
        let edits = rollover ? [edit] : tail + [edit]
        let data = try JSONEncoder().encode(edits)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        page = number
        tail = edits
        committed = data
    }

    mutating func capture(_ text: String, in records: inout [ThoughtRecord]) throws {
        let record = ThoughtRecord(text: text)
        try commit(.capture(record))
        records.insert(record, at: 0)
    }

    mutating func append(_ text: String, to id: UUID, in records: inout [ThoughtRecord]) throws {
        guard let index = records.firstIndex(where: { $0.id == id }) else { throw CocoaError(.fileReadNoSuchFile) }
        let item = ThoughtFollowUp(text: text)
        try commit(.followUp(id, item))
        records[index].followUps.append(item)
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
