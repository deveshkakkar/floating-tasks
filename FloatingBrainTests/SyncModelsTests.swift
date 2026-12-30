import XCTest
@testable import FloatingBrain

final class SyncModelsTests: XCTestCase {
    func testWeeklyReviewUsesLocalWeekAndCountsOccurrencesWithoutInventingDates() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.firstWeekday = 2
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let start = try Date.ISO8601FormatStyle().parse("2026-03-09T04:00:00Z")
        let now = start.addingTimeInterval(7200)
        func done(_ id: String, _ date: Date?) -> CompletedTask {
            CompletedTask(externalId: id, text: "Repeat", source: "AI", completedAt: date, canUndo: false)
        }
        func open(_ id: String, _ date: Date?) -> SyncReminder {
            SyncReminder(externalID: id, text: id, completed: false, createdAt: date, modifiedAt: nil, dueAt: nil, priority: 0)
        }
        let before = start.addingTimeInterval(-1)
        let result = WeeklyReview(completed: [done("a", before), done("b", start), done("c", now), done("d", nil)],
                                  active: [open("old", before), open("new", start), open("unknown", nil)],
                                  now: now, calendar: calendar)
        XCTAssertEqual(result.start, start)
        XCTAssertEqual(result.completions, 2)
        XCTAssertEqual(result.carryovers, 1)
        XCTAssertEqual(result.missingDates, 2)
        let empty = WeeklyReview(completed: [], active: [], now: now, calendar: calendar)
        XCTAssertEqual(empty.completions + empty.carryovers + empty.missingDates, 0)
    }

    func testPayloadUsesBackendFieldNamesAndISO8601Dates() throws {
        let request = ReminderSyncRequest(
            syncID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            generatedAt: Date(timeIntervalSince1970: 0),
            listName: "Floating Brain",
            items: [
                SyncReminder(
                    externalID: "apple-1",
                    text: "Replace the bedroom air filter",
                    completed: false,
                    createdAt: Date(timeIntervalSince1970: 0),
                    modifiedAt: nil,
                    dueAt: nil,
                    priority: 1
                )
            ]
        )

        let data = try SyncPayloadEncoder().encode(request)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let expected: [String: Any] = [
            "completedItems": [],
            "generatedAt": "1970-01-01T00:00:00Z",
            "items": [[
                "completed": false,
                "createdAt": "1970-01-01T00:00:00Z",
                "externalId": "apple-1",
                "priority": 1,
                "text": "Replace the bedroom air filter"
            ]],
            "listName": "Floating Brain",
            "syncId": "00000000-0000-0000-0000-000000000001"
        ]

        // Optional dates are omitted; the backend accepts absent and null dates.
        XCTAssertEqual(json as NSDictionary, expected as NSDictionary)
    }

    func testPayloadRoundTripsWithoutChangingReminderData() throws {
        let reminder = SyncReminder(
            externalID: "apple-2",
            text: "Read the whole note",
            completed: true,
            createdAt: nil,
            modifiedAt: Date(timeIntervalSince1970: 42),
            dueAt: Date(timeIntervalSince1970: 84),
            priority: 0
        )
        let request = ReminderSyncRequest(syncID: UUID(), generatedAt: Date(timeIntervalSince1970: 10), listName: "Floating Brain", items: [reminder])

        let data = try SyncPayloadEncoder().encode(request)
        let decoded = try JSONDecoder.iso8601.decode(ReminderSyncRequest.self, from: data)

        XCTAssertEqual(decoded, request)
    }

    func testDailySelectionResponsePreservesServerOrdering() throws {
        let data = Data("""
        {
          "date": "2026-08-18",
          "generatedAt": "2026-08-18T06:00:00Z",
          "items": [
            {"slot": 2, "externalId": "two", "text": "Two", "priority": 1},
            {"slot": 1, "externalId": "one", "text": "One", "priority": 0}
          ]
        }
        """.utf8)

        let response = try JSONDecoder.iso8601.decode(DailySelectionResponse.self, from: data)

        XCTAssertEqual(response.items.map(\.slot), [2, 1])
        XCTAssertEqual(response.items[0].reminder.externalID, "two")
        XCTAssertEqual(response.items[0].reminder.priority, 1)
    }

    func testWidgetTaskStoreRoundTripsTasks() {
        let suiteName = "FloatingBrainWidgetTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tasks = [WidgetTask(id: "task-1", text: "Walk the dog", priority: 1)]
        WidgetTaskStore(defaults: defaults).snapshot = DailySnapshot(sessionID: UUID(), selectionDate: "2026-12-24", updatedAt: Date(), tasks: tasks)

        XCTAssertEqual(WidgetTaskStore(defaults: defaults).snapshot?.tasks, tasks)
    }

    func testExistingTaskDataDefaultsToNotCompleted() throws {
        let data = Data("{\"id\":\"task-1\",\"text\":\"Keep going\",\"priority\":0}".utf8)

        XCTAssertEqual(
            try JSONDecoder().decode(DailyTask.self, from: data),
            DailyTask(id: "task-1", text: "Keep going", priority: 0)
        )
    }

}

private extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

extension SyncModelsTests {
    func testIntegrationListDecodesMetadataWithoutNeedingSecrets() throws {
        let json = Data("""
        {"items":[{"id":"example","name":"Desk","scopes":["tasks:read"],"status":"ACTIVE",
          "expiresAt":"2027-02-01T12:00:00.123456Z","lastUsedAt":"2026-12-20T12:00:00Z"}]}
        """.utf8)
        let list = try JSONDecoder.reminderResponse().decode(IntegrationList.self, from: json)
        XCTAssertEqual(list.items.first?.scopes, ["tasks:read"])
        XCTAssertNotNil(list.items.first?.lastUsedAt)
    }
}

import UserNotifications

extension SyncModelsTests {
    func testConfigurableMorningTimeUsesDeliveryDateAndServerOrderWithoutRepeating() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let now = try Date.ISO8601FormatStyle().parse("2026-03-07T14:00:00Z")
        let today = try XCTUnwrap(LocalTaskNotificationScheduler.nextMorning(after: now, timeMinutes: 570, calendar: calendar))
        XCTAssertEqual(today.ISO8601Format(), "2026-03-07T14:30:00Z")
        let delivery = try XCTUnwrap(LocalTaskNotificationScheduler.nextMorning(after: today, timeMinutes: 570, calendar: calendar))
        XCTAssertEqual(delivery.ISO8601Format(), "2026-03-08T13:30:00Z")
        let selection = DailySelectionResponse(date: "2026-03-08", generatedAt: now, items: [
            DailySelectionItem(slot: 2, source: nil, completed: true, externalID: "b", text: "Second", priority: 0),
            DailySelectionItem(slot: 1, source: nil, completed: false, externalID: "a", text: "First", priority: 0)
        ])
        let request = LocalTaskNotificationScheduler.request(for: delivery, selection: selection, calendar: calendar)
        XCTAssertEqual(request.content.body, "1. First\n✓ Second")
        XCTAssertEqual(request.content.userInfo["reminderIDs"] as? [String], ["a", "b"])
        let trigger = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
        XCTAssertFalse(trigger.repeats)
        XCTAssertEqual(trigger.dateComponents.day, 8)
        XCTAssertEqual(trigger.dateComponents.hour, 9)
        XCTAssertEqual(trigger.dateComponents.minute, 30)
        let fallback = LocalTaskNotificationScheduler.request(for: delivery, selection: nil)
        XCTAssertFalse(fallback.content.body.contains("First"))
        XCTAssertEqual(fallback.identifier, request.identifier)
    }

    func testDefaultMorningTimeRemainsEightAM() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let now = try Date.ISO8601FormatStyle().parse("2026-03-07T14:00:00Z")
        let delivery = try XCTUnwrap(LocalTaskNotificationScheduler.nextMorning(after: now, calendar: calendar))
        let components = calendar.dateComponents([.hour, .minute], from: delivery)
        XCTAssertEqual(components.hour, 8)
        XCTAssertEqual(components.minute, 0)
    }

    func testWidgetCompletionQueueIsBoundToTheAccountSession() {
        let suiteName = "FloatingBrainWidgetCompletionTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = WidgetTaskStore(defaults: defaults)
        let session = UUID()
        store.enqueueCompletion(WidgetCompletionEvent(sessionID: session, taskID: "task-1", source: "PHOTON"))
        store.enqueueCompletion(WidgetCompletionEvent(sessionID: session, taskID: "task-1", source: "PHOTON"))
        store.enqueueCompletion(WidgetCompletionEvent(sessionID: UUID(), taskID: "task-1", source: "PHOTON"))
        XCTAssertEqual(store.pendingCompletions.count, 2)
        XCTAssertEqual(store.pendingCompletions.first?.sessionID, session)
    }
}

extension SyncModelsTests {
    func testTaskQueryAppliesEachFilterIndependently() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let a = SyncReminder(externalID: "a", text: "Café", completed: false, source: "AI", createdAt: nil,
                             modifiedAt: nil, dueAt: now, priority: 4, snoozedUntil: now)
        let b = SyncReminder(externalID: "b", text: "Apple", completed: false, source: "PHOTON", createdAt: nil,
                             modifiedAt: nil, dueAt: nil, priority: 5, snoozedUntil: now.addingTimeInterval(1))
        let tasks = [a, b]
        XCTAssertEqual(TaskQuery().results(in: tasks), tasks)
        XCTAssertEqual(TaskQuery(text: " \n", order: .title).results(in: tasks), [b, a])
        XCTAssertEqual(TaskQuery(text: " cafe ").results(in: tasks), [a])
        XCTAssertEqual(TaskQuery(source: .message).results(in: tasks), [b])
        XCTAssertEqual(TaskQuery(highPriority: true).results(in: tasks), [a])
        XCTAssertEqual(TaskQuery(snoozedOnly: true).results(in: tasks, now: now), [b])
        XCTAssertEqual(TaskQuery(deadline: .overdue).results(in: tasks, now: now), [])
    }

    func testCombinedTaskFiltersAndMissingValuesSortLast() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let a = SyncReminder(externalID: "a", text: "Café", completed: false, source: "AI", createdAt: nil,
                             modifiedAt: nil, dueAt: now.addingTimeInterval(-60), priority: 1)
        let b = SyncReminder(externalID: "b", text: "Apple", completed: false, source: "PHOTON", createdAt: nil,
                             modifiedAt: nil, dueAt: nil, priority: 0)
        XCTAssertEqual(TaskQuery(text: "cafe", deadline: .overdue, source: .agent, highPriority: true)
            .results(in: [a, b], now: now), [a])
        XCTAssertEqual(TaskQuery(order: .title).results(in: [a, b]), [b, a])
        XCTAssertEqual(TaskQuery(order: .due).results(in: [b, a]), [a, b])
        XCTAssertEqual(TaskQuery(order: .priority).results(in: [b, a]), [a, b])
        XCTAssertEqual(TaskQuery(deadline: .none).results(in: [a, b]), [b])
    }
}

extension SyncModelsTests {
    func testFlexiblePicksKeepPinsAndSkipFutureOccurrences() {
        let snapshot = DailySnapshot(sessionID: UUID(), selectionDate: "2026-12-28", updatedAt: Date(),
            tasks: [DailyTask(id: "done", text: "Finished", completed: true, pinned: true)], targetCount: 5)
        var active = (1...8).map {
            SyncReminder(externalID: String($0), text: "Example", completed: false, createdAt: nil, modifiedAt: nil, dueAt: nil, priority: 0)
        }
        active[0].recurrence = RecurrenceRule(frequency: "daily", interval: 1, unit: nil, alwaysInclude: true)
        active[1].recurrence = active[0].recurrence
        active[1].eligibleToday = false
        var draft = TodayDraft(snapshot: snapshot, active: active)
        XCTAssertEqual(draft.target, 5)
        for _ in 0..<12 {
            draft.shuffle()
            XCTAssertEqual(Set(draft.selected).count, 5)
            XCTAssertEqual(Array(draft.selected.prefix(2)), ["done", "1"])
            XCTAssertFalse(draft.selected.contains("2"))
        }
        draft.toggle("1")
        draft.resize(1)
        XCTAssertEqual(draft.target, 2)
        XCTAssertEqual(draft.selected, ["done", "1"])
        draft.resize(10)
        draft.shuffle()
        XCTAssertEqual(draft.selected.count, 8)
        XCTAssertEqual(snapshot.tasks.count, 1)
    }

    func testSmallAndLargeTargetAndLegacyDefault() {
        let empty = DailySnapshot(sessionID: UUID(), selectionDate: "2026-12-28", updatedAt: Date(), tasks: [])
        let active = (1...15).map {
            SyncReminder(externalID: String($0), text: "Example", completed: false, createdAt: nil, modifiedAt: nil, dueAt: nil, priority: 0)
        }
        var draft = TodayDraft(snapshot: empty, active: active)
        XCTAssertEqual(draft.target, 3)
        for size in [1, 2, 4, 7, 10] {
            draft.resize(size)
            draft.shuffle()
            XCTAssertEqual(Set(draft.selected).count, size)
        }
    }
}

extension SyncModelsTests {
    func testThoughtFilesAreIsolatedAndKeepOriginal() throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var first = ThoughtStore(owner: UUID(), directory: dir)
        var second = ThoughtStore(owner: UUID(), directory: dir)
        var thought = ThoughtRecord(text: "An idea")
        thought.followUps.append(ThoughtFollowUp(text: "More detail"))
        XCTAssertTrue(thought.matches(" IDEA "))
        XCTAssertTrue(thought.matches("more detail"))
        XCTAssertFalse(thought.matches("unrelated"))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode([thought]).write(to: first.file)
        XCTAssertEqual(try first.read(), [thought])
        XCTAssertTrue(try second.read().isEmpty)
        try Data("corrupt".utf8).write(to: first.file)
        XCTAssertThrowsError(try first.read())
        var records = [thought]
        XCTAssertThrowsError(try first.capture("Unsafe", in: &records))
        XCTAssertEqual(try Data(contentsOf: first.file), Data("corrupt".utf8))
    }

    func testThoughtJournalReplaysLegacyAndNewRecordsAcrossPages() throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = UUID()
        var store = ThoughtStore(owner: owner, directory: dir)
        let original = ThoughtRecord(text: "Original")
        let legacy = try JSONEncoder().encode([original, ThoughtRecord(text: "Older")])
        try legacy.write(to: store.file)
        var records = try store.read()
        for i in 0..<65 { try store.capture("New \(i)", in: &records) }
        try store.append("Legacy detail", to: original.id, in: &records)
        let newest = records[0].id
        try store.append("First", to: newest, in: &records)
        try store.append("Second", to: newest, in: &records)
        XCTAssertEqual(records.first?.text, "New 64")
        XCTAssertEqual(records.first?.followUps.map(\.text), ["First", "Second"])
        XCTAssertEqual(records[65].followUps.first?.text, "Legacy detail")
        XCTAssertEqual(try Data(contentsOf: store.file), legacy)
        var reopened = ThoughtStore(owner: owner, directory: dir)
        var other = ThoughtStore(owner: UUID(), directory: dir)
        XCTAssertEqual(try reopened.read(), records)
        XCTAssertTrue(try other.read().isEmpty)
        let journal = store.file.deletingPathExtension().appendingPathExtension("edits")
        try FileManager.default.removeItem(at: journal.appendingPathComponent("0.json"))
        XCTAssertThrowsError(try store.read())
    }

    func testThoughtJournalRejectsStaleOrCorruptWritesAndIgnoresInterruptedTemp() throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = UUID()
        var first = ThoughtStore(owner: owner, directory: dir)
        var stale = ThoughtStore(owner: owner, directory: dir)
        var records = try first.read()
        var other = try stale.read()
        try first.capture("Saved", in: &records)
        XCTAssertThrowsError(try stale.capture("Stale", in: &other))
        XCTAssertTrue(other.isEmpty)
        let journal = first.file.deletingPathExtension().appendingPathExtension("edits")
        let partial = Data("[".utf8)
        try partial.write(to: journal.appendingPathComponent(".unfinished"))
        XCTAssertEqual(try stale.read(), records)
        let page = journal.appendingPathComponent("0.json")
        try partial.write(to: page)
        let savedID = records[0].id
        XCTAssertThrowsError(try first.append("Unsafe", to: savedID, in: &records))
        XCTAssertThrowsError(try first.capture("Unsafe", in: &records))
        XCTAssertThrowsError(try stale.read())
        XCTAssertThrowsError(try stale.capture("Unsafe", in: &other))
        XCTAssertEqual(try Data(contentsOf: page), partial)
        XCTAssertEqual(records.count, 1)
    }

    func testThoughtRolloverSurvivesInterruptionAndDetectsMissingTail() throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = UUID()
        var store = ThoughtStore(owner: owner, directory: dir)
        var records = try store.read()
        for i in 0..<64 { try store.capture("Item \(i)", in: &records) }
        let staleRecords = records
        var stale = store
        let finalPage = store.journal.appendingPathComponent("1.json")
        let count = store.journal.appendingPathComponent("page-count")
        var reopened = ThoughtStore(owner: owner, directory: dir)

        // Interrupt after reserving the next page, then after advancing the count.
        try Data(#"{"reserved":true}"#.utf8).write(to: finalPage)
        XCTAssertEqual(try reopened.read(), records)
        try Data("2".utf8).write(to: count)
        XCTAssertEqual(try reopened.read(), records)
        try reopened.capture("Retry", in: &records)
        XCTAssertEqual(try store.read(), records)
        XCTAssertEqual(records.count, 65)
        var old = staleRecords
        XCTAssertThrowsError(try stale.capture("Stale", in: &old))
        XCTAssertEqual(old, staleRecords)

        try Data("bad".utf8).write(to: count)
        XCTAssertThrowsError(try reopened.read())
        XCTAssertThrowsError(try store.capture("Bad count", in: &records))
        try Data("2".utf8).write(to: count)
        try FileManager.default.removeItem(at: finalPage)
        XCTAssertThrowsError(try stale.capture("Replace missing", in: &old))
        XCTAssertThrowsError(try reopened.read())
        XCTAssertThrowsError(try reopened.capture("Unsafe", in: &old))
        XCTAssertFalse(FileManager.default.fileExists(atPath: finalPage.path))
    }

    func testThoughtDowngradePreservesBothHistoriesAndRejectsStaleWriter() throws {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let owner = UUID()
        var store = ThoughtStore(owner: owner, directory: dir)
        let original = ThoughtRecord(text: "Legacy")
        try JSONEncoder().encode([original]).write(to: store.file)
        var records = try store.read()
        try store.capture("Journal", in: &records)
        try store.append("Detail", to: original.id, in: &records)
        let count = store.journal.appendingPathComponent("page-count")
        try FileManager.default.removeItem(at: count) // Simulate an earlier journal build.

        // An older array-only writer can see and modify only the legacy file.
        var legacy = try JSONDecoder().decode([ThoughtRecord].self, from: Data(contentsOf: store.file))
        XCTAssertEqual(legacy, [original])
        legacy.insert(ThoughtRecord(text: "Downgrade"), at: 0)
        try JSONEncoder().encode(legacy).write(to: store.file, options: .atomic)
        XCTAssertThrowsError(try store.capture("Stale", in: &records))
        var upgraded = ThoughtStore(owner: owner, directory: dir)
        var restored = try upgraded.read()
        XCTAssertEqual(restored.map(\.text), ["Journal", "Downgrade", "Legacy"])
        XCTAssertEqual(restored.last?.followUps.first?.text, "Detail")
        try upgraded.capture("After upgrade", in: &restored)
        XCTAssertEqual(try Data(contentsOf: count), Data("1".utf8))
        try FileManager.default.removeItem(at: store.journal.appendingPathComponent("0.json"))
        XCTAssertThrowsError(try upgraded.read())
    }

    func testThoughtOwnerSurvivesNewSession() throws {
        let owner = UUID()
        let data = try JSONEncoder().encode(["sub": owner.uuidString])
        let token = "header." + data.base64EncodedString().replacingOccurrences(of: "=", with: "") + ".signature"
        XCTAssertEqual(try AuthTokens(accessToken: token).thoughtOwner, owner)
        XCTAssertNil(try AuthTokens(accessToken: "invalid").thoughtOwner)
    }
}
