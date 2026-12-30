import XCTest
@testable import FloatingBrain

@MainActor
final class DashboardViewModelTests: XCTestCase {
    func testAuthorizedReminderListUpdatesDashboardCounts() async {
        let service = MockReminderAccessService(
            status: .authorized,
            snapshot: ReminderListSnapshot(listName: "Floating Brain", activeCount: 3, completedCount: 2)
        )
        let notificationScheduler = MockTaskNotificationScheduler()
        let viewModel = DashboardViewModel(
            reminderService: service,
            taskNotificationScheduler: notificationScheduler
        )

        await viewModel.refreshReminderStatus()

        XCTAssertEqual(viewModel.state.selectedListName, "Floating Brain")
        XCTAssertEqual(viewModel.state.activeReminderCount, 3)
        XCTAssertEqual(viewModel.state.completedReminderCount, 2)
        XCTAssertNil(viewModel.reminderError)
        XCTAssertEqual(notificationScheduler.scheduledTaskCount, 0)
    }

    func testDeniedAccessDoesNotAttemptToReadList() async {
        let service = MockReminderAccessService(status: .denied, snapshot: nil)
        let viewModel = DashboardViewModel(reminderService: service)

        await viewModel.refreshReminderStatus()

        XCTAssertEqual(viewModel.state.remindersPermission, .denied)
        XCTAssertFalse(service.didReadList)
    }
}

private final class MockTaskNotificationScheduler: TaskNotificationScheduling {
    private(set) var scheduledTaskCount: Int?
    var scheduleCalls = 0
    var permissionRequests = 0
    var requestedDate: Date?
    var requestedTimeMinutes: Int?
    var selectedIDs: [String] = []

    func isAuthorized() async -> Bool { true }
    func cancel() { scheduledTaskCount = 0 }
    func schedule(requestPermission: Bool, timeMinutes: Int,
                  selection: (Date) async throws -> DailySelectionResponse) async throws {
        scheduleCalls += 1
        if requestPermission { permissionRequests += 1 }
        requestedTimeMinutes = timeMinutes
        if let requestedDate {
            selectedIDs = try await selection(requestedDate).items.map(\.externalID)
        }
        scheduledTaskCount = 1
    }
}

private final class MockReminderAccessService: ReminderAccessService {
    var status: PermissionStatus
    var items: [SyncReminder] = []
    var readError: ReminderAccessError?
    var beforeReadReturns: (() -> Void)?
    private(set) var readCount = 0
    private(set) var requestedAccess = false
    let snapshot: ReminderListSnapshot?
    private(set) var didReadList = false

    init(status: PermissionStatus, snapshot: ReminderListSnapshot?) {
        self.status = status
        self.snapshot = snapshot
    }

    func authorizationStatus() -> PermissionStatus { status }

    func requestAccess() async throws -> Bool {
        requestedAccess = true
        return status == .authorized
    }

    func readFloatingBrainList() async throws -> ReminderListSnapshot {
        didReadList = true
        guard let snapshot else { throw ReminderAccessError.listNotFound }
        return snapshot
    }

    func readFloatingBrainReminders() async throws -> [SyncReminder] {
        readCount += 1
        if let readError { throw readError }
        beforeReadReturns?()
        return items
    }

    var completed: [String] = []
    func completeReminder(withID externalID: String) async throws { completed.append(externalID) }
}

@MainActor
final class ForegroundSyncTests: XCTestCase {
    private let access = MockReminderAccessService(status: .authorized, snapshot: nil)
    private let cloud = ForegroundSyncSpy()
    private let notifications = MockTaskNotificationScheduler()
    private let suite = "test.foreground." + UUID().uuidString

    private func model(signedIn: Bool = true) -> DashboardViewModel {
        DashboardViewModel(
            state: SyncState(authentication: signedIn ? .signedIn : .signedOut),
            reminderService: access,
            taskNotificationScheduler: notifications,
            syncService: cloud,
            foregroundSyncDefaults: UserDefaults(suiteName: suite),
            debounceNanoseconds: 0
        )
    }

    override func tearDown() async throws {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    private func item(_ id: String, done: Bool = false) -> SyncReminder {
        SyncReminder(externalID: id, text: "Synthetic", completed: done,
                     createdAt: nil, modifiedAt: nil, dueAt: nil, priority: 0)
    }

    func testRequiresExplicitOptInAuthenticationAndExistingAccess() async {
        let first = model()
        first.setForegroundActive(true)
        first.reminderStoreDidChange()
        XCTAssertNil(first.scheduledForegroundSync)
        first.setForegroundSyncEnabled(true)
        first.setForegroundActive(false)
        XCTAssertTrue(model().foregroundSyncEnabled)
        let signedOut = model(signedIn: false)
        signedOut.setForegroundActive(true)
        signedOut.setForegroundSyncEnabled(true)
        XCTAssertFalse(signedOut.foregroundSyncEnabled)
        for status in [PermissionStatus.notDetermined, .denied] {
            access.status = status
            first.setForegroundActive(true)
            await first.scheduledForegroundSync?.value
            XCTAssertEqual(first.state.remindersPermission, status)
        }
        XCTAssertFalse(access.requestedAccess)
        XCTAssertEqual(access.readCount, 0)
        XCTAssertTrue(cloud.uploads.isEmpty)
    }

    func testBurstCoalescesAndUnrelatedChangesDoNotUploadAgain() async {
        let vm = model()
        access.items = [item("B"), item("A", done: true)]
        vm.setForegroundActive(true)
        vm.setForegroundSyncEnabled(true)
        for _ in 0..<25 { vm.reminderStoreDidChange() }
        await vm.scheduledForegroundSync?.value
        XCTAssertEqual(access.readCount, 1)
        XCTAssertEqual(cloud.uploads, [access.items])
        XCTAssertEqual(vm.state.activeReminderCount, 1)
        XCTAssertEqual(vm.state.completedReminderCount, 1)
        access.items.reverse()
        vm.reminderStoreDidChange()
        await vm.scheduledForegroundSync?.value
        vm.setForegroundActive(false)
        access.items.append(item("C"))
        vm.reminderStoreDidChange()
        XCTAssertNil(vm.scheduledForegroundSync)
        XCTAssertEqual(cloud.uploads.count, 1)
        vm.setForegroundActive(true)
        await vm.scheduledForegroundSync?.value
        XCTAssertEqual(cloud.uploads.count, 2)
        XCTAssertEqual(notifications.permissionRequests, 0, "Automatic uploads must never prompt for permission")
        XCTAssertFalse(access.requestedAccess)
    }

    func testDisableOrDeactivateCancelsPendingReadAndPermissionIsRechecked() async {
        let vm = model()
        vm.setForegroundActive(true)
        vm.setForegroundSyncEnabled(true)
        let first = vm.scheduledForegroundSync
        vm.setForegroundActive(false)
        await first?.value
        vm.setForegroundActive(true)
        let second = vm.scheduledForegroundSync
        vm.setForegroundSyncEnabled(false)
        await second?.value
        XCTAssertEqual(access.readCount, 0)
        XCTAssertFalse(model().foregroundSyncEnabled)

        access.beforeReadReturns = { [access] in access.status = .denied }
        vm.setForegroundSyncEnabled(true)
        await vm.scheduledForegroundSync?.value
        XCTAssertEqual(access.readCount, 1)
        XCTAssertTrue(cloud.uploads.isEmpty)
        XCTAssertEqual(vm.state.remindersPermission, .denied)
    }

    func testFailedReadsNeverUploadAndFailedUploadsCanRetryOnNextChange() async {
        let vm = model()
        access.readError = .unavailable
        vm.setForegroundActive(true)
        vm.setForegroundSyncEnabled(true)
        await vm.scheduledForegroundSync?.value
        XCTAssertTrue(cloud.uploads.isEmpty)
        access.readError = nil
        access.items = [item("A")]
        cloud.result = .failed(message: "Offline")
        vm.reminderStoreDidChange()
        await vm.scheduledForegroundSync?.value
        XCTAssertEqual(vm.state.result, cloud.result)
        XCTAssertNil(vm.scheduledForegroundSync)
        cloud.result = .succeeded(date: Date())
        vm.reminderStoreDidChange()
        await vm.scheduledForegroundSync?.value
        XCTAssertEqual(cloud.uploads.count, 2)
        XCTAssertEqual(vm.state.result, cloud.result)
    }

    func testLostResponseRequiresResendingEvenIfListReverts() async {
        let vm = model()
        access.items = [item("A")]
        vm.setForegroundActive(true)
        vm.setForegroundSyncEnabled(true)
        await vm.scheduledForegroundSync?.value
        access.items = [item("B")]
        cloud.result = .failed(message: "Response lost")
        vm.reminderStoreDidChange()
        await vm.scheduledForegroundSync?.value
        access.items = [item("A")]
        cloud.result = .succeeded(date: Date())
        vm.reminderStoreDidChange()
        await vm.scheduledForegroundSync?.value
        XCTAssertEqual(cloud.uploads, [[item("A")], [item("B")], [item("A")]])
    }

    func testAnUnchangedListCanRenewBeforeCloudExpiry() async {
        let vm = model()
        access.items = [item("A")]
        cloud.result = .succeeded(date: Date().addingTimeInterval(-8 * 24 * 3600))
        vm.setForegroundActive(true)
        vm.setForegroundSyncEnabled(true)
        await vm.scheduledForegroundSync?.value
        cloud.result = .succeeded(date: Date())
        vm.setForegroundActive(false)
        vm.setForegroundActive(true)
        await vm.scheduledForegroundSync?.value
        vm.reminderStoreDidChange()
        await vm.scheduledForegroundSync?.value
        XCTAssertEqual(cloud.uploads, [[item("A")], [item("A")]])
    }

    func testChangeDuringUploadQueuesExactlyOneNewSnapshot() async {
        let vm = model()
        access.items = [item("A")]
        cloud.onUpload = { [weak vm, access] in
            access.items = []
            vm?.reminderStoreDidChange()
            vm?.reminderStoreDidChange()
            await vm?.syncNow()
        }
        vm.setForegroundActive(true)
        vm.setForegroundSyncEnabled(true)
        await vm.scheduledForegroundSync?.value
        await vm.scheduledForegroundSync?.value
        XCTAssertEqual(cloud.uploads, [[item("A")], []])
        XCTAssertNil(vm.scheduledForegroundSync)
        XCTAssertFalse(vm.isSyncing)
    }
}

private final class ForegroundSyncSpy: ReminderSyncService, OwnerAPI {
    var cursors: [String?] = []
    var ownerHandler: ((String, Data?) throws -> Data)?

    func ownerRequest<Result: Decodable>(_ path: String, body: Data?, cursor: String?) async throws -> Result {
        cursors.append(cursor)
        let handler = try XCTUnwrap(ownerHandler)
        return try JSONDecoder.reminderResponse().decode(Result.self, from: handler(path, body))
    }

    var uploads: [[SyncReminder]] = []
    var result: SyncResult = .succeeded(date: Date())
    var onUpload: (@MainActor () async -> Void)?

    func sync(reminders: [SyncReminder], listName: String) async -> SyncResult {
        XCTAssertEqual(listName, "Floating Brain")
        uploads.append(reminders)
        let callback = onUpload
        onUpload = nil
        await callback?()
        return result
    }

    var daily: (@MainActor () throws -> DailySelectionResponse)?
    var completed: [String] = []
    func fetchDailySelection() async throws -> DailySelectionResponse {
        guard let daily else {
            XCTFail("A foreground upload must not request a daily selection")
            throw URLError(.badServerResponse)
        }
        return try await daily()
    }

    var active: [SyncReminder] = []
    var pages: [ReminderPage] = []
    var activeRequests: [(limit: Int, allTasks: Bool)] = []
    func fetchActiveRemindersPage(limit: Int, cursor: String?, allTasks: Bool) async throws -> ReminderPage {
        activeRequests.append((limit, allTasks))
        reads += 1
        if failRead { throw URLError(.notConnectedToInternet) }
        return pages.isEmpty ? ReminderPage(items: active, nextCursor: nil) : pages.removeFirst()
    }
    func fetchArchivedReminders() async throws -> [ArchivedReminder] { [] }
    func checkBackend() async -> BackendDiagnostics { .notChecked }
    func restoreReminder(withID externalID: String) async throws { XCTFail() }
    var beforeComplete: (@MainActor (String) async throws -> Void)?
    var completionError: ReminderSyncAPIError?
    func completeReminder(withID externalID: String) async throws {
        try await beforeComplete?(externalID)
        if let completionError { throw completionError }
        completed.append(externalID)
    }
    var reads = 0
    var failRead = false
    var failSave = false
    var saves: [CapturedTask] = []
    func capture(tasks: [CapturedTask]) async throws {
        saves.append(contentsOf: tasks)
        if failSave { throw URLError(.timedOut) }
    }
}

@MainActor
final class CloudDashboardTests: XCTestCase {
    private let suite = "cloud-tests." + UUID().uuidString
    private let cloud = ForegroundSyncSpy()
    private let apple = MockReminderAccessService(status: .denied, snapshot: nil)
    private let account = TestSession()
    private var store: WidgetTaskStore { WidgetTaskStore(defaults: UserDefaults(suiteName: suite)) }

    override func tearDown() async throws {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    private func model(clock: MockTaskNotificationScheduler = MockTaskNotificationScheduler()) -> DashboardViewModel {
        DashboardViewModel(state: SyncState(authentication: .signedIn), reminderService: apple,
                           taskNotificationScheduler: clock,
                           syncService: cloud, authenticationSession: account, widgetStore: store)
    }

    func testCaptureBeforeBrowsingPreservesOfflineHistory() async throws {
        let owner = UUID()
        account.thoughtOwner = owner
        let file = ThoughtStore(owner: owner)
        defer { try? FileManager.default.removeItem(at: file.file) }
        let original = ThoughtRecord(text: "Original")
        try file.write([original])
        let vm = model()
        XCTAssertNil(vm.thoughts)
        XCTAssertTrue(vm.captureThought("New"))
        await vm.loadThoughtsIfNeeded()
        XCTAssertEqual(vm.thoughts?.map(\.text), ["New", "Original"])
        XCTAssertEqual(try file.read(), vm.thoughts)
        vm.signOut()
        XCTAssertEqual(vm.thoughts, [])
        XCTAssertFalse(vm.captureThought("Signed out"))
    }

    func testDeferredReadRetriesWithoutOverwritingDamagedHistory() async throws {
        let owner = UUID()
        account.thoughtOwner = owner
        let file = ThoughtStore(owner: owner)
        defer { try? FileManager.default.removeItem(at: file.file) }
        try file.write([])
        let damaged = Data("bad json".utf8)
        try damaged.write(to: file.file)
        let vm = model()
        XCTAssertNil(vm.thoughtError)
        await vm.loadThoughtsIfNeeded()
        XCTAssertNotNil(vm.thoughtError)
        XCTAssertFalse(vm.captureThought("Keep this draft"))
        XCTAssertEqual(try Data(contentsOf: file.file), damaged)
        try FileManager.default.removeItem(at: file.file)
        await vm.loadThoughtsIfNeeded()
        XCTAssertEqual(vm.thoughts, [])
        XCTAssertNil(vm.thoughtError)
    }

    private func selection(date: String = "2026-12-24") -> DailySelectionResponse {
        DailySelectionResponse(date: date, generatedAt: Date(), items: [
            DailySelectionItem(slot: 1, source: "SHARE_EXTENSION", completed: false, externalID: "one", text: "Cloud", priority: 0),
            DailySelectionItem(slot: 2, source: "APPLE_REMINDERS", completed: false, externalID: "two", text: "Local", priority: 0)
        ])
    }

    func testCloudOnlyCompletionSurvivesOfflineRelaunchAndClearsOnSignOut() async throws {
        cloud.daily = { [selection = selection()] in selection }
        let first = model()
        await first.refreshReminderStatus()
        XCTAssertFalse(apple.didReadList)
        XCTAssertFalse(apple.requestedAccess)
        await first.completeDailyTask(try XCTUnwrap(first.dailyTasks.first))
        XCTAssertEqual(cloud.completed, ["one"])
        XCTAssertEqual(apple.completed, [])
        cloud.daily = { throw URLError(.notConnectedToInternet) }
        let second = model()
        await second.refreshReminderStatus()
        XCTAssertEqual(second.dailyTasks.first?.completed, true)
        XCTAssertEqual(store.snapshot?.tasks, first.dailyTasks)
        XCTAssertEqual(second.state.authentication, .signedIn)
        second.signOut()
        XCTAssertNil(store.snapshot)
        XCTAssertTrue(second.dailyTasks.isEmpty)
    }

    func testBothViewsRouteBySourceAndPreserveSlots() async throws {
        apple.status = .authorized // No local list. Cloud selection still loads.
        let data = selection()
        cloud.daily = { data }
        let vm = model()
        await vm.refreshReminderStatus()
        await vm.completeAllTask(data.items[1].reminder)
        await vm.completeAllTask(data.items[0].reminder)
        XCTAssertEqual(apple.completed, ["two"])
        XCTAssertEqual(cloud.completed, ["one"])
        XCTAssertEqual(vm.dailyTasks.map(\.completed), [true, true])
        await vm.refreshReminderStatus()
        XCTAssertEqual(vm.dailyTasks.map(\.id), ["one", "two"])
        XCTAssertEqual(vm.dailyTasks.map(\.completed), [true, true])
        cloud.daily = { [next = selection(date: "2026-12-25")] in next }
        await vm.refreshReminderStatus()
        XCTAssertEqual(vm.dailyTasks.map(\.completed), [false, false])
    }

    func testOnlyExplicitAppleResponseCanRouteLegacyTaskToEventKit() async {
        let vm = model()
        let task = DailyTask(id: "legacy", text: "Task")
        cloud.completionError = .serverError(statusCode: 409)
        await vm.completeDailyTask(task)
        XCTAssertTrue(apple.completed.isEmpty)
        XCTAssertNotNil(vm.completionErrors[task.id])
        cloud.completionError = .completeInAppleReminders
        await vm.completeDailyTask(task)
        XCTAssertEqual(apple.completed, [task.id])
        XCTAssertNil(vm.completionErrors[task.id])
    }

    func testAcknowledgedCompletionCanReopenWithoutChangingDailyOrder() async throws {
        let initial = selection()
        let vm = model()
        cloud.daily = { initial }
        await vm.refreshReminderStatus()
        await vm.completeDailyTask(try XCTUnwrap(vm.dailyTasks.first))
        let relaunched = model()
        await relaunched.refreshReminderStatus()
        XCTAssertEqual(relaunched.dailyTasks.first?.completed, true, "Still waiting for acknowledgement")
        let done = DailySelectionItem(slot: 1, source: "SHARE_EXTENSION", completed: true,
                                      externalID: "one", text: "Cloud", priority: 0)
        cloud.daily = { DailySelectionResponse(date: initial.date, generatedAt: Date(),
                                                items: [done, initial.items[1]]) }
        await relaunched.refreshReminderStatus()
        XCTAssertEqual(store.snapshot?.pendingCompletions, [])
        cloud.daily = { initial }
        await relaunched.refreshReminderStatus()
        XCTAssertEqual(relaunched.dailyTasks.map(\.id), ["one", "two"])
        XCTAssertEqual(relaunched.dailyTasks.map(\.completed), [false, false])
        XCTAssertEqual(store.snapshot?.tasks, relaunched.dailyTasks)
    }

    func testEmptySelectionReplacesCachedTasksAfterSuccessfulReadOnly() async {
        let initial = selection()
        cloud.daily = { initial }
        let vm = model()
        await vm.refreshReminderStatus()
        cloud.daily = { throw URLError(.notConnectedToInternet) }
        await vm.refreshReminderStatus()
        XCTAssertEqual(store.snapshot?.tasks.count, 2)
        cloud.daily = { DailySelectionResponse(date: initial.date, generatedAt: Date(), items: []) }
        await vm.refreshReminderStatus()
        XCTAssertEqual(store.snapshot?.tasks, [])
        XCTAssertTrue(vm.dailyTasks.isEmpty)
        XCTAssertNil(vm.reminderError)
    }

    func testDifferentSessionAndLateFetchCannotExposeSnapshot() async {
        let data = selection()
        cloud.daily = { data }
        let first = model()
        await first.refreshReminderStatus()
        XCTAssertNotNil(store.snapshot)
        account.sessionID = UUID()
        let next = model()
        XCTAssertTrue(next.dailyTasks.isEmpty)
        XCTAssertNil(store.snapshot)
        cloud.daily = { [weak next] in
            next?.signOut()
            return data
        }
        await next.refreshReminderStatus()
        XCTAssertNil(store.snapshot)
        XCTAssertEqual(next.state.authentication, .signedOut)
    }

    func testCaptureOnlyAppliesConfirmedDetailsAndKeepsLocalDates() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let now = try Date.ISO8601FormatStyle().parse("2026-03-08T03:00:00Z")
        let text = "Call  Mom tomorrow every week high priority"
        let details = try XCTUnwrap(CapturePreview.parse(text, now: now, calendar: calendar))
        XCTAssertEqual(details.title, "Call  Mom")
        XCTAssertEqual(details.dueAt?.ISO8601Format(), "2026-03-08T22:00:00Z")
        XCTAssertNil(CapturePreview.parse("Call Mom 03/04"))
        XCTAssertNil(CapturePreview.parse("Call Mom today tomorrow"))
        XCTAssertNil(CapturePreview.parse("Call Mom every week every day"))
        let vm = model()
        _ = await vm.addReminder(text: text)
        XCTAssertEqual(cloud.saves.first?.text, text)
        XCTAssertNil(cloud.saves.first?.dueAt)
        _ = await vm.addReminder(text: text, preview: details)
        XCTAssertEqual(cloud.saves.last?.text, details.title)
        XCTAssertEqual(cloud.saves.last?.priority, 1)
        XCTAssertEqual(cloud.saves.last?.repeatFrequency, "weekly")
        XCTAssertEqual(cloud.saves.last?.dueAt, details.dueAt)
    }

    func testLostResponseReusesIDAndFailedReloadOnlyRetriesRead() async {
        let vm = model()
        cloud.failSave = true
        let lost = await vm.addReminder(text: "  Draft  ")
        XCTAssertFalse(lost)
        cloud.failSave = false
        cloud.failRead = true
        let saved = await vm.addReminder(text: "Draft")
        XCTAssertTrue(saved)
        XCTAssertEqual(cloud.saves.count, 2)
        XCTAssertEqual(cloud.saves.first, cloud.saves.last)
        await vm.reloadAfterCapture()
        XCTAssertEqual(vm.captureMessage, "Saved. Couldn’t refresh the list.")
        cloud.failRead = false
        await vm.reloadAfterCapture()
        XCTAssertEqual(cloud.reads, 2)
        XCTAssertEqual(cloud.saves.count, 2)
        XCTAssertEqual(vm.captureMessage, "Saved to All Tasks.")
    }

    func testSearchCrossesEmptyPagesAndKeepsLastResultOnFailure() async {
        let vm = model()
        let tasks = selection().items.map(\.reminder)
        cloud.pages = [ReminderPage(items: [tasks[0]], nextCursor: "a"),
                       ReminderPage(items: [], nextCursor: "b"),
                       ReminderPage(items: [tasks[1]], nextCursor: nil)]
        await vm.loadAllTasks()
        XCTAssertEqual(cloud.activeRequests.map(\.limit), [500, 500, 500])
        XCTAssertTrue(cloud.activeRequests.allSatisfy { $0.allTasks })
        XCTAssertEqual(TaskQuery(text: "LOCAL").results(in: vm.allTasks).map(\.id), ["two"])
        cloud.pages = [ReminderPage(items: [], nextCursor: "a"), ReminderPage(items: [], nextCursor: "a")]
        await vm.loadAllTasks()
        XCTAssertNotNil(vm.allTasksError)
        XCTAssertEqual(vm.allTasks, tasks)
    }

    func testEditingTodayPreviewsBeforeSavingAndUpdatesWidgetInOrder() async throws {
        let vm = model()
        let original = selection()
        cloud.daily = { original }
        var pinned = original.items[1].reminder
        pinned.recurrence = RecurrenceRule(frequency: "daily", interval: 1, unit: nil, alwaysInclude: true)
        cloud.pages = [ReminderPage(items: [original.items[0].reminder], nextCursor: "a"),
                       ReminderPage(items: [], nextCursor: "b"),
                       ReminderPage(items: [pinned], nextCursor: nil)]
        await vm.refreshReminderStatus()
        var draft = try await vm.todayDraft()
        XCTAssertEqual(cloud.activeRequests.map(\.limit), [500, 500, 500])
        XCTAssertTrue(cloud.activeRequests.allSatisfy { $0.allTasks })
        XCTAssertEqual(draft.options.map(\.id), ["one", "two"])
        XCTAssertEqual(draft.pinnedIDs, ["two"])
        draft.toggle("two")
        XCTAssertEqual(draft.selected, ["two", "one"])
        draft.toggle("one")
        XCTAssertEqual(vm.dailyTasks.map(\.id), ["one", "two"])
        XCTAssertEqual(store.snapshot?.tasks.count, 2)
        cloud.ownerHandler = { path, body in
            XCTAssertEqual(path, "reminders/daily")
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any])
            XCTAssertEqual(request["targetCount"] as? Int, 3)
            XCTAssertEqual(request["ids"] as? [String], ["two"])
            XCTAssertEqual(request["previousIds"] as? [String], ["one", "two"])
            return Data(#"{"date":"2026-12-24","generatedAt":"2026-12-24T10:00:00Z","items":[{"slot":1,"externalId":"two","text":"Local","priority":0}]}"#.utf8)
        }
        try await vm.saveToday(draft)
        XCTAssertEqual(vm.dailyTasks.map(\.id), ["two"])
        XCTAssertEqual(store.snapshot?.tasks, vm.dailyTasks)
        XCTAssertTrue(cloud.completed.isEmpty)
    }

    func testShufflePicksDistinctActiveTasksAndHonorsShortLists() {
        let snapshot = DailySnapshot(sessionID: UUID(), selectionDate: "2026-12-24",
                                     updatedAt: Date(), tasks: [DailyTask(id: "done", text: "Done", completed: true)])
        let choices = ["one", "two", "three", "four", "one"].map {
            SyncReminder(externalID: $0, text: $0, completed: false, createdAt: nil, modifiedAt: nil, dueAt: nil, priority: 0)
        }
        var draft = TodayDraft(snapshot: snapshot, active: choices)
        draft.toggle("one")
        draft.toggle("two")
        draft.toggle("three")
        XCTAssertEqual(draft.selected, ["done", "one", "two"])
        for _ in 0..<10 {
            let prior = Set(draft.selected)
            draft.shuffle()
            XCTAssertEqual(Set(draft.selected).count, 3)
            XCTAssertNotEqual(Set(draft.selected), prior)
            XCTAssertFalse(draft.selected.contains("done"))
        }
        var short = TodayDraft(snapshot: snapshot, active: Array(choices.prefix(2)))
        short.shuffle()
        XCTAssertEqual(Set(short.selected), ["one", "two"])
    }

    func testWidgetBatchRefreshesOnceEvenForTasksOutsideToday() async {
        for count in [1, 3, 10, 30] {
            let clock = MockTaskNotificationScheduler()
            let ids = (0..<count).map { String($0) }
            let session = account.sessionID!
            let today = ids.prefix(3).map { DailyTask(id: $0, text: $0) }
            store.snapshot = DailySnapshot(sessionID: session, selectionDate: "2026-12-30", updatedAt: Date(), tasks: today)
            store.pendingCompletions = ids.map { WidgetCompletionEvent(sessionID: session, taskID: $0, source: "AI") }
            cloud.completed = []
            let vm = model(clock: clock)

            await vm.processWidgetCompletions()
            await vm.processWidgetCompletions()

            XCTAssertEqual(cloud.completed, ids)
            XCTAssertTrue(store.pendingCompletions.isEmpty)
            XCTAssertEqual(store.snapshot?.pendingCompletions, Set(today.map(\.id)))
            XCTAssertEqual(store.snapshot?.tasks, vm.dailyTasks)
            XCTAssertTrue(vm.dailyTasks.allSatisfy(\.completed))
            XCTAssertEqual(clock.scheduleCalls, 1)
        }
    }

    func testWidgetBatchKeepsFailedAndNewEventsWhileSkippingCompletedRows() async {
        let clock = MockTaskNotificationScheduler()
        let session = account.sessionID!
        func event(_ id: String) -> WidgetCompletionEvent {
            WidgetCompletionEvent(sessionID: session, taskID: id, source: "AI")
        }
        store.snapshot = DailySnapshot(sessionID: session, selectionDate: "2026-12-30", updatedAt: Date(),
                                       tasks: [DailyTask(id: "done", text: "Done", completed: true)])
        let vm = model(clock: clock)
        store.pendingCompletions = [event("done")]
        await vm.processWidgetCompletions()
        XCTAssertTrue(store.pendingCompletions.isEmpty)
        XCTAssertEqual(clock.scheduleCalls, 0)

        let failed = event("offline")
        let incoming = event("new")
        store.pendingCompletions = [event("first"), failed, event("last")]
        cloud.beforeComplete = { [store] id in
            if id == "offline" {
                store.enqueueCompletion(incoming)
                throw URLError(.notConnectedToInternet)
            }
        }
        await vm.processWidgetCompletions()
        XCTAssertEqual(cloud.completed, ["first", "last"])
        XCTAssertEqual(store.pendingCompletions, [failed, incoming])
        XCTAssertEqual(clock.scheduleCalls, 1)
    }

    func testCancelledWidgetBatchStopsAfterAcknowledgedSuccess() async {
        let clock = MockTaskNotificationScheduler()
        let vm = model(clock: clock)
        let events = ["first", "second", "third"].map {
            WidgetCompletionEvent(sessionID: account.sessionID!, taskID: $0, source: "AI")
        }
        store.pendingCompletions = events
        cloud.beforeComplete = { id in
            if id == "second" {
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
            }
        }
        await Task { await vm.processWidgetCompletions() }.value
        XCTAssertEqual(cloud.completed, ["first"])
        XCTAssertEqual(store.pendingCompletions, Array(events.dropFirst()))
        XCTAssertEqual(clock.scheduleCalls, 1)
    }

    func testWidgetBatchDoesNotAcknowledgeAnInFlightDirectCompletion() async {
        let clock = MockTaskNotificationScheduler()
        let vm = model(clock: clock)
        let event = WidgetCompletionEvent(sessionID: account.sessionID!, taskID: "one", source: "AI")
        store.pendingCompletions = [event]
        cloud.beforeComplete = { [weak vm, store] _ in
            await vm?.processWidgetCompletions()
            XCTAssertEqual(store.pendingCompletions, [event])
            XCTAssertEqual(clock.scheduleCalls, 0)
        }
        await vm.completeDailyTask(DailyTask(id: "one", text: "One", source: "AI"))
        XCTAssertEqual(cloud.completed, ["one"])
        XCTAssertEqual(clock.scheduleCalls, 1)
    }

    func testSignOutDuringWidgetBatchSuppressesPendingRefresh() async {
        let clock = MockTaskNotificationScheduler()
        let vm = model(clock: clock)
        store.pendingCompletions = ["first", "second", "third"].map {
            WidgetCompletionEvent(sessionID: account.sessionID!, taskID: $0, source: "AI")
        }
        cloud.beforeComplete = { [weak vm] id in
            if id == "second" { vm?.signOut() }
        }
        await vm.processWidgetCompletions()
        XCTAssertEqual(cloud.completed, ["first", "second"])
        XCTAssertTrue(store.pendingCompletions.isEmpty)
        XCTAssertNil(store.snapshot)
        XCTAssertEqual(clock.scheduleCalls, 0)
    }

    func testWidgetRetriesOnlyTheCurrentSessionAndClearsOnSignOut() async {
        let clock = MockTaskNotificationScheduler()
        let vm = model(clock: clock)
        let day = selection()
        cloud.daily = { day }
        await vm.refreshReminderStatus()
        let other = WidgetCompletionEvent(sessionID: UUID(), taskID: "other", source: "AI")
        let event = WidgetCompletionEvent(sessionID: account.sessionID!, taskID: "one", source: "SHARE_EXTENSION")
        store.pendingCompletions = [other, event]
        let initialCalls = clock.scheduleCalls
        cloud.completionError = .transport("Offline")
        await vm.processWidgetCompletions()
        XCTAssertEqual(store.pendingCompletions, [other, event])
        XCTAssertEqual(clock.scheduleCalls, initialCalls)
        cloud.completionError = nil
        await vm.processWidgetCompletions()
        XCTAssertEqual(clock.scheduleCalls, initialCalls + 1)
        XCTAssertEqual(cloud.completed, ["one"])
        XCTAssertEqual(store.pendingCompletions, [other])
        vm.signOut()
        XCTAssertTrue(store.pendingCompletions.isEmpty)
    }

    func testRepeatRuleRoundTripsAndCanBeStopped() async throws {
        let vm = model()
        cloud.daily = { [day = selection()] in day }
        let json = Data(#"{"externalId":"one","text":"Task","completed":false,"priority":0,"source":"AI","recurrence":{"frequency":"custom","unit":"weeks","interval":2}}"#.utf8)
        let task = try JSONDecoder().decode(SyncReminder.self, from: json)
        let rule = try XCTUnwrap(task.recurrence)
        XCTAssertEqual(rule.interval, 2)
        var bodies: [[String: Any]] = []
        cloud.ownerHandler = { path, body in
            XCTAssertEqual(path, "reminders/manage")
            bodies.append(try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any]))
            return Data(#"{"ok":true}"#.utf8)
        }
        let saved = await vm.setRecurrence(task, rule: rule)
        let stopped = await vm.setRecurrence(task, rule: nil)
        XCTAssertTrue(saved && stopped)
        XCTAssertEqual(vm.dailyTasks.map(\.id), ["one", "two"])
        XCTAssertEqual((bodies.first?["recurrence"] as? [String: Any])?["unit"] as? String, "weeks")
        XCTAssertEqual(bodies.last?["stop"] as? Bool, true)
    }

    func testDailyApprovalIncludesVisibleIDsAndRefreshesTheSelection() async throws {
        let vm = model()
        let day = selection()
        cloud.daily = { day }
        await vm.refreshReminderStatus()
        let suggestion = try JSONDecoder().decode(TaskSuggestion.self, from: Data(#"{"id":"abc","agent":"Desk","title":"Proposed Today","rationale":"","picks":[{"externalId":"first","text":"First","reason":"Due"}]}"#.utf8))
        cloud.ownerHandler = { path, body in
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any])
            XCTAssertEqual(request["previousIds"] as? [String], ["one", "two"])
            return Data(#"{"status":"ACCEPTED"}"#.utf8)
        }
        cloud.daily = { DailySelectionResponse(date: day.date, generatedAt: Date(), items: day.items.prefix(1).map { $0 }) }
        try await vm.decide(suggestion, title: suggestion.title)
        XCTAssertEqual(store.snapshot?.tasks.map(\.id), ["one"])
    }

    func testReviewPreservesTodayAndSendsEditedTitle() async throws {
        let vm = model()
        cloud.daily = { [data = selection()] in data }
        await vm.refreshReminderStatus()
        let today = vm.dailyTasks
        cloud.ownerHandler = { path, body in
            if path == "suggestions" {
                return Data(#"{"items":[{"id":"abc","agent":"Desk","title":"Print","rationale":"Ready"}]}"#.utf8)
            }
            XCTAssertEqual(path, "suggestions/decide")
            let decision = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(body))
            XCTAssertEqual(decision, ["id": "abc", "action": "accept", "title": "Collect print"])
            return Data(#"{"status":"ACCEPTED"}"#.utf8)
        }
        await vm.refreshSuggestions()
        let proposal = try XCTUnwrap(vm.suggestions.first)
        try await vm.decide(proposal, title: "Collect print ")
        XCTAssertTrue(vm.suggestions.isEmpty)
        XCTAssertEqual(vm.dailyTasks, today)
        XCTAssertEqual(vm.captureMessage, "Saved to All Tasks.")
        await vm.refreshSuggestions()
        vm.signOut()
        XCTAssertTrue(vm.suggestions.isEmpty)
    }

    func testDisablingAlertCancelsItAndSurvivesRelaunchAndRefresh() async {
        let clock = MockTaskNotificationScheduler()
        let defaults = UserDefaults(suiteName: suite)!
        func make() -> DashboardViewModel {
            DashboardViewModel(state: SyncState(authentication: .signedIn), reminderService: apple,
                taskNotificationScheduler: clock, syncService: cloud, authenticationSession: account,
                widgetStore: store, foregroundSyncDefaults: defaults)
        }
        let vm = make()
        await vm.refreshReminderPreference()
        XCTAssertTrue(vm.reminderEnabled)
        vm.setReminderEnabled(false)
        XCTAssertEqual(clock.scheduledTaskCount, 0)
        let next = make()
        await next.scheduleMorning()
        XCTAssertFalse(next.reminderEnabled)
        XCTAssertEqual(clock.scheduledTaskCount, 0)
        next.setReminderEnabled(true)
        next.setReminderEnabled(false)
        await Task.yield()
        XCTAssertEqual(clock.permissionRequests, 0)
        XCTAssertFalse(next.reminderEnabled)
    }

    func testReminderTimePersistsAndIsPassedToScheduler() async throws {
        let clock = MockTaskNotificationScheduler()
        clock.requestedDate = Date(timeIntervalSince1970: 1_800_000_000)
        let defaults = UserDefaults(suiteName: suite)!
        let vm = DashboardViewModel(state: SyncState(authentication: .signedIn), reminderService: apple,
            taskNotificationScheduler: clock, syncService: cloud, authenticationSession: account,
            widgetStore: store, foregroundSyncDefaults: defaults)
        cloud.ownerHandler = { path, _ in
            XCTAssertEqual(path, "reminders/notification")
            return Data(#"{"date":"2027-01-15","generatedAt":"2027-01-14T10:00:00Z","items":[]}"#.utf8)
        }
        await vm.refreshReminderPreference()
        vm.setReminderTime(9 * 60 + 30)
        await vm.scheduleMorning()

        XCTAssertEqual(vm.reminderTimeMinutes, 9 * 60 + 30)
        XCTAssertEqual(defaults.object(forKey: "notifications.dailyTimeMinutes") as? Int, 9 * 60 + 30)
        XCTAssertEqual(clock.requestedTimeMinutes, 9 * 60 + 30)
        let relaunched = DashboardViewModel(state: SyncState(authentication: .signedIn), reminderService: apple,
            taskNotificationScheduler: MockTaskNotificationScheduler(), syncService: cloud,
            authenticationSession: account, widgetStore: store, foregroundSyncDefaults: defaults)
        XCTAssertEqual(relaunched.reminderTimeMinutes, 9 * 60 + 30)
    }

    func testCloudOnlyNotificationReservesTheDeliverySelectionWithoutReplacingToday() async {
        let clock = MockTaskNotificationScheduler()
        clock.requestedDate = Date(timeIntervalSince1970: 1_800_000_000)
        let vm = DashboardViewModel(state: SyncState(authentication: .signedIn), reminderService: apple,
            taskNotificationScheduler: clock, syncService: cloud, authenticationSession: account, widgetStore: store)
        cloud.daily = { [data = selection()] in data }
        cloud.ownerHandler = { path, body in
            XCTAssertEqual(path, "reminders/notification")
            let request = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(body))
            XCTAssertEqual(request["deliveryAt"], clock.requestedDate?.ISO8601Format())
            return Data(#"{"date":"2027-01-15","generatedAt":"2027-01-14T10:00:00Z","items":[{"slot":1,"externalId":"next","text":"Tomorrow","priority":0}]}"#.utf8)
        }
        await vm.refreshReminderStatus()
        XCTAssertEqual(clock.selectedIDs, ["next"])
        XCTAssertEqual(vm.dailyTasks.map(\.id), ["one", "two"])
        XCTAssertFalse(apple.requestedAccess)
        vm.signOut()
        XCTAssertEqual(clock.scheduledTaskCount, 0)
    }

    func testHistoryPaginatesSortsAndOnlyUndoesEligibleRowsOnce() async throws {
        let vm = model()
        cloud.daily = { [day = selection()] in day }
        var pages = [
            #"{"items":[],"nextCursor":"second"}"#,
            #"{"items":[{"externalId":"old","source":"APPLE_REMINDERS","canUndo":false}],"nextCursor":"last"}"#,
            #"{"items":[{"externalId":"one","source":"AI","completedAt":"2026-12-26T15:00:00Z","canUndo":true,"revision":"v2"}]}"#
        ]
        var writes = 0
        cloud.ownerHandler = { path, body in
            if path == "reminders/completed" { return Data(pages.removeFirst().utf8) }
            XCTAssertEqual(path, "reminders/manage")
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: XCTUnwrap(body)),
                           ["action": "undo", "externalId": "one", "revision": "v2"])
            writes += 1
            return Data(#"{"ok":true}"#.utf8)
        }
        await vm.loadHistory()
        XCTAssertEqual(cloud.cursors, [nil, "second", "last"])
        XCTAssertEqual(vm.completedTasks.map(\.id), ["one", "old"])
        let task = try XCTUnwrap(vm.completedTasks.first)
        await vm.undoCompletion(try XCTUnwrap(vm.completedTasks.last))
        await vm.undoCompletion(task)
        await vm.undoCompletion(task)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(vm.completedTasks.map(\.id), ["old"])
        cloud.ownerHandler = { _, _ in throw URLError(.notConnectedToInternet) }
        await vm.loadHistory()
        XCTAssertNotNil(vm.historyError)
        XCTAssertEqual(vm.completedTasks.map(\.id), ["old"])
        vm.signOut()
        XCTAssertTrue(vm.completedTasks.isEmpty)
        XCTAssertNil(vm.historyError)
    }

    func testSnoozeAndResumeUseAbsoluteTimesAndKeepTaskSearchable() async throws {
        let vm = model()
        var task = SyncReminder(externalID: "one", text: "Later", completed: false, source: "SHARE_EXTENSION",
                                createdAt: nil, modifiedAt: nil, dueAt: nil, priority: 0)
        let until = Date().addingTimeInterval(86400)
        cloud.daily = { [day = selection()] in day }
        var actions: [String] = []
        cloud.ownerHandler = { path, body in
            XCTAssertEqual(path, "reminders/manage")
            let data = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(body))
            actions.append(try XCTUnwrap(data["action"]))
            XCTAssertEqual(data["snoozedUntil"], actions.count == 1 ? until.ISO8601Format() : nil)
            return Data(#"{"ok":true}"#.utf8)
        }
        let saved = await vm.setSnooze(task, until: until)
        XCTAssertTrue(saved)
        task.snoozedUntil = until
        XCTAssertEqual(TaskQuery().results(in: [task]), [task])
        var query = TaskQuery()
        query.snoozedOnly = true
        XCTAssertEqual(query.results(in: [task]), [task])
        XCTAssertTrue(query.results(in: [task], now: until).isEmpty)
        let resumed = await vm.setSnooze(task, until: nil)
        XCTAssertTrue(resumed)
        XCTAssertEqual(actions, ["snooze", "resume"])
    }

    func testCloudTaskManagementUsesOwnerAPIAndRefreshesToday() async throws {
        let vm = model()
        let task = SyncReminder(externalID: "cloud", text: "Old", completed: false, source: "SHARE_EXTENSION",
                                createdAt: nil, modifiedAt: nil, dueAt: nil, priority: 0)
        cloud.daily = { DailySelectionResponse(date: "2026-12-27", generatedAt: Date(), items: []) }
        var requests: [(String, [String: Any])] = []
        cloud.ownerHandler = { path, body in
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any])
            requests.append((path, payload))
            return Data(#"{"ok":true}"#.utf8)
        }
        let edited = await vm.editCloudTask(task, text: "New", priority: 1, dueAt: nil)
        XCTAssertTrue(edited)
        await vm.archiveCloudTask(task)
        await vm.deleteCloudTask(task)
        XCTAssertEqual(requests.map(\.0), ["reminders/manage", "reminders/manage", "reminders/manage"])
        XCTAssertEqual(requests.map { $0.1["action"] as? String }, ["edit", "archive", "delete"])
        XCTAssertEqual(requests.first?.1["text"] as? String, "New")
        XCTAssertEqual(requests.first?.1["priority"] as? Int, 1)
        XCTAssertTrue(requests.first?.1["dueAt"] is NSNull)
        XCTAssertEqual(requests.last?.1["confirm"] as? String, "DELETE")
        XCTAssertNil(requests.first?.1["confirm"])
    }

    func testAppleTaskCannotUseCloudManagement() async {
        let vm = model()
        let task = SyncReminder(externalID: "apple", text: "Local", completed: false, source: "APPLE_REMINDERS",
                                createdAt: nil, modifiedAt: nil, dueAt: nil, priority: 0)
        let edited = await vm.editCloudTask(task, text: "Changed", priority: 0, dueAt: nil)
        XCTAssertFalse(edited)
        await vm.archiveCloudTask(task)
        await vm.deleteCloudTask(task)
        XCTAssertNil(cloud.ownerHandler)
    }

    func testLockedRestoreRetriesWithoutSigningOutOrClearingWidget() async {
        let data = selection()
        cloud.daily = { data }
        let first = model()
        await first.refreshReminderStatus()
        account.locked = true
        let retry = DashboardViewModel(state: SyncState(authentication: .restoring), reminderService: apple,
                                       taskNotificationScheduler: MockTaskNotificationScheduler(),
                                       syncService: cloud, authenticationSession: account, widgetStore: store)
        await retry.refreshReminderStatus()
        XCTAssertEqual(retry.state.authentication, .restoring)
        XCTAssertTrue(retry.dailyTasks.isEmpty)
        XCTAssertEqual(store.snapshot?.tasks.count, 2)
        account.locked = false
        cloud.daily = { throw URLError(.notConnectedToInternet) }
        await retry.refreshReminderStatus()
        XCTAssertEqual(retry.state.authentication, .signedIn)
        XCTAssertEqual(retry.dailyTasks.count, 2)
    }

    func testRejectedGrantDisconnectsButTemporaryFailureDoesNot() async {
        let vm = model()
        cloud.daily = { throw CognitoTokenClientError.serverError(statusCode: 503) }
        await vm.refreshReminderStatus()
        XCTAssertEqual(vm.state.authentication, .signedIn)
        cloud.daily = { throw CognitoTokenClientError.invalidGrant }
        await vm.refreshReminderStatus()
        XCTAssertEqual(vm.state.authentication, .signedOut)
        XCTAssertNotNil(vm.authenticationError)
    }
}

private final class TestSession: AuthenticationSession {
    var thoughtOwner: UUID?
    var sessionID: UUID? = UUID()
    var state: AuthenticationState = .signedIn
    var locked = false
    func restore() throws -> AuthenticationState {
        if locked { throw KeychainTokenStoreError.unexpectedStatus(-25308) }
        return state
    }
    func signOut() throws { state = .signedOut }
}
