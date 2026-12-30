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
        func reminder(_ id: String, _ date: Date?, completed: Bool = false) -> SyncReminder {
            SyncReminder(externalID: id, text: id, completed: completed, createdAt: date, modifiedAt: nil, dueAt: nil, priority: 0)
        }
        let before = start.addingTimeInterval(-1)
        let result = WeeklyReview(
            completed: [done("a", before), done("repeat", start), done("repeat", now),
                        done("future", now.addingTimeInterval(1)), done("unknown", nil)],
            active: [reminder("old", before), reminder("new", start), reminder("unknown", nil),
                     reminder("closed", before, completed: true), reminder("closedUnknown", nil, completed: true)],
            now: now, calendar: calendar
        )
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
        draft.shuffle()
        XCTAssertEqual(draft.selected, ["done", "1"])
        draft.resize(10)
        draft.shuffle()
        XCTAssertEqual(draft.selected.count, 8)
        XCTAssertEqual(snapshot.tasks.count, 1)
    }

    func testShuffleUsesUniqueEligibleOptionsAfterResize() {
        let snapshot = DailySnapshot(sessionID: UUID(), selectionDate: "2026-12-28", updatedAt: Date(),
            tasks: [DailyTask(id: "done", text: "Done", completed: true), DailyTask(id: "b", text: "B")])
        var active = ["a", "b", "a", "done", "later", "closed", "c"].map {
            SyncReminder(externalID: $0, text: $0, completed: false, createdAt: nil, modifiedAt: nil, dueAt: nil, priority: 0)
        }
        active[4].snoozedUntil = .distantFuture
        active[5].completed = true
        var draft = TodayDraft(snapshot: snapshot, active: active)
        XCTAssertEqual(draft.selected, ["done", "b"])
        draft.resize(2)
        XCTAssertEqual(draft.pickCount, 2)
        for _ in 0..<30 {
            let previous = Set(draft.selected)
            draft.shuffle()
            XCTAssertEqual(draft.selected.count, 2)
            XCTAssertEqual(Set(draft.selected).count, 2)
            XCTAssertTrue(Set(draft.selected).isSubset(of: ["a", "b", "c"]))
            XCTAssertNotEqual(Set(draft.selected), previous)
        }
        draft.resize(10)
        XCTAssertEqual(draft.pickCount, 3)
        draft.shuffle()
        XCTAssertEqual(Set(draft.selected), ["a", "b", "c"])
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
        let first = ThoughtStore(owner: UUID(), directory: dir)
        let second = ThoughtStore(owner: UUID(), directory: dir)
        var thought = ThoughtRecord(text: "An idea")
        thought.followUps.append(ThoughtFollowUp(text: "More detail"))
        XCTAssertTrue(thought.matches(" IDEA "))
        XCTAssertTrue(thought.matches("more detail"))
        XCTAssertFalse(thought.matches("unrelated"))
        try first.write([thought])
        XCTAssertEqual(try first.read(), [thought])
        XCTAssertTrue(try second.read().isEmpty)
        try Data("corrupt".utf8).write(to: first.file)
        XCTAssertThrowsError(try first.read())
    }

    func testThoughtOwnerSurvivesNewSession() throws {
        let owner = UUID()
        let data = try JSONEncoder().encode(["sub": owner.uuidString])
        let token = "header." + data.base64EncodedString().replacingOccurrences(of: "=", with: "") + ".signature"
        XCTAssertEqual(try AuthTokens(accessToken: token).thoughtOwner, owner)
        XCTAssertNil(try AuthTokens(accessToken: "invalid").thoughtOwner)
    }
}

extension SyncModelsTests {
    func testVoicePreviewReplacesUnstableWordsWithoutDuplicatingTheFinalNote() throws {
        var result = VoiceTranscript()
        try result.apply(Data(#"[{"type":"partial","open":[{"text":"Call"}],"tail":[{"text":"Dan"}]}]"#.utf8))
        XCTAssertEqual(result.display, "Call Dan")
        XCTAssertTrue(result.committed.isEmpty)
        try result.apply(Data(#"[{"type":"commit","words":[{"text":"Call"},{"text":"Dad."}]},{"type":"eou"}]"#.utf8))
        XCTAssertEqual(result.display, "Call Dad.")
        try result.apply(Data(#"[{"type":"replace","words":[{"text":"Call Dad tomorrow."}]}]"#.utf8))
        XCTAssertEqual(result.committed, "Call Dad tomorrow.")
        XCTAssertThrowsError(try result.apply(Data("invalid".utf8)))
    }
}
