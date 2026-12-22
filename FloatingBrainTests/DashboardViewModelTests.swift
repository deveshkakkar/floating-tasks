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

    func scheduleDailyTaskNotification(for tasks: [SyncReminder]) async throws {
        scheduledTaskCount = tasks.count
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

    func completeReminder(withID externalID: String) async throws {}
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
        XCTAssertNil(notifications.scheduledTaskCount)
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

private final class ForegroundSyncSpy: ReminderSyncService {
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

    func fetchDailyReminders() async throws -> [SyncReminder] {
        XCTFail("A foreground upload must not request a daily selection")
        return []
    }

    func fetchActiveReminders() async throws -> [SyncReminder] { [] }
    func fetchActiveRemindersPage(limit: Int, cursor: String?) async throws -> ReminderPage {
        ReminderPage(items: [], nextCursor: nil)
    }
    func fetchArchivedReminders() async throws -> [ArchivedReminder] { [] }
    func checkBackend() async -> BackendDiagnostics { .notChecked }
    func restoreReminder(withID externalID: String) async throws { XCTFail() }
    func completeReminder(withID externalID: String) async throws { XCTFail() }
    func capture(tasks: [CapturedTask]) async throws { XCTFail() }
}
