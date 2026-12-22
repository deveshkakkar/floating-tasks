import Combine
import CryptoKit
import Foundation
import WidgetKit

@MainActor
final class DashboardViewModel: ObservableObject {
    @Published private(set) var state: SyncState
    @Published private(set) var isLoadingReminders = false
    @Published private(set) var isSyncing = false
    @Published private(set) var foregroundSyncEnabled: Bool
    @Published private(set) var reminderError: String?
    @Published private(set) var authenticationError: String?
    @Published private(set) var dailyTasks: [DailyTask] = []
    @Published private(set) var allTasks: [SyncReminder] = []
    @Published private(set) var isLoadingAllTasks = false
    @Published private(set) var allTasksCursor: String?
    @Published private(set) var allTasksError: String?
    @Published private(set) var archivedTasks: [ArchivedReminder] = []
    @Published private(set) var archivedTasksError: String?
    @Published private(set) var isLoadingArchivedTasks = false
    @Published private(set) var backendDiagnostics = BackendDiagnostics.notChecked
    @Published private(set) var isCheckingBackend = false

    private let reminderService: any ReminderAccessService
    private let taskNotificationScheduler: any TaskNotificationScheduling
    private let syncService: any ReminderSyncService
    private let signInService: any SignInService
    private let authenticationSession: (any AuthenticationSession)?
    private static let foregroundKey = "sync.foregroundEnabled"
    private let foregroundSyncDefaults: UserDefaults?
    private let debounceNanoseconds: UInt64
    private var foregroundActive = false
    private var foregroundPending = false
    private var revision = 0
    private var session = 0
    // Active cloud records expire after 30 days. Allow a refresh on the next
    // foreground trigger after a week, even if the list has remained unchanged.
    private static let refreshInterval: TimeInterval = 7 * 24 * 60 * 60
    private var lastUpload: (digest: SHA256.Digest, date: Date)?
    private(set) var scheduledForegroundSync: Task<Void, Never>?

    var canOfferForegroundSync: Bool {
        foregroundSyncDefaults != nil && (state.canSync || foregroundSyncEnabled)
    }

    init(
        state: SyncState = SyncState(),
        reminderService: any ReminderAccessService = EventKitReminderAccessService(),
        taskNotificationScheduler: any TaskNotificationScheduling = LocalTaskNotificationScheduler(),
        syncService: any ReminderSyncService = UnconfiguredReminderSyncService(),
        signInService: any SignInService = UnconfiguredSignInService(),
        authenticationSession: (any AuthenticationSession)? = nil,
        foregroundSyncDefaults: UserDefaults? = nil,
        debounceNanoseconds: UInt64 = 2_000_000_000
    ) {
        self.state = state
        self.reminderService = reminderService
        self.taskNotificationScheduler = taskNotificationScheduler
        self.syncService = syncService
        self.signInService = signInService
        self.authenticationSession = authenticationSession
        self.foregroundSyncDefaults = foregroundSyncDefaults
        self.debounceNanoseconds = debounceNanoseconds
        foregroundSyncEnabled = state.authentication == .signedIn
            && foregroundSyncDefaults?.bool(forKey: Self.foregroundKey) == true
    }

    func setForegroundSyncEnabled(_ enabled: Bool) {
        guard !enabled || (state.canSync && foregroundSyncDefaults != nil) else { return }
        foregroundSyncEnabled = enabled
        foregroundSyncDefaults?.set(enabled, forKey: Self.foregroundKey)
        if !enabled { lastUpload = nil }
        scheduleForegroundSync()
    }

    func setForegroundActive(_ active: Bool) {
        foregroundActive = active
        if active { state.remindersPermission = reminderService.authorizationStatus() }
        scheduleForegroundSync()
    }

    func reminderStoreDidChange() {
        guard foregroundActive && foregroundSyncEnabled else { return }
        scheduleForegroundSync()
    }

    // EventKit also announces unrelated calendar edits. Debounce the read,
    // compare the complete list in memory, and retain one change during an upload.
    private func scheduleForegroundSync() {
        revision += 1
        scheduledForegroundSync?.cancel()
        scheduledForegroundSync = nil
        foregroundPending = false
        guard foregroundActive, foregroundSyncEnabled, state.authentication == .signedIn else { return }
        if isSyncing || isLoadingReminders {
            foregroundPending = true
            return
        }
        scheduledForegroundSync = Task { [weak self, debounceNanoseconds] in
            do { try await Task.sleep(nanoseconds: debounceNanoseconds) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.scheduledForegroundSync = nil
            if self.isSyncing || self.isLoadingReminders {
                self.foregroundPending = true
                return
            }
            self.state.remindersPermission = self.reminderService.authorizationStatus()
            guard self.state.canSync else { return }
            await self.sync(automatic: true)
        }
    }

    func refreshReminderStatus() async {
        state.remindersPermission = reminderService.authorizationStatus()
        guard state.remindersPermission == .authorized else { return }
        await loadReminderList()
    }

    func requestReminderAccess() async {
        reminderError = nil
        do {
            let granted = try await reminderService.requestAccess()
            state.remindersPermission = granted ? .authorized : .denied
            if granted {
                await loadReminderList()
            }
        } catch {
            state.remindersPermission = .denied
            reminderError = error.localizedDescription
        }
    }

    func loadReminderList() async {
        guard state.remindersPermission == .authorized else { return }
        guard !isLoadingReminders else { return }
        isLoadingReminders = true
        reminderError = nil
        defer {
            isLoadingReminders = false
            if foregroundPending { scheduleForegroundSync() }
        }

        clearPublishedDailyTasks()

        do {
            let snapshot = try await reminderService.readFloatingBrainList()
            state.selectedListName = snapshot.listName
            state.activeReminderCount = snapshot.activeCount
            state.completedReminderCount = snapshot.completedCount

            if state.authentication == .signedIn {
                let selectedTasks = try await loadDailyTasksFromServer()
                try? await taskNotificationScheduler.scheduleDailyTaskNotification(for: selectedTasks)
            } else {
                dailyTasks = []
                try? await taskNotificationScheduler.scheduleDailyTaskNotification(for: [])
            }
        } catch {
            reminderError = error.localizedDescription
        }
    }

    func syncNow() async {
        await sync(automatic: false)
    }

    private func sync(automatic: Bool) async {
        guard !isSyncing else { return }
        guard state.remindersPermission == .authorized else {
            state.result = .failed(message: "Allow Reminders access before syncing.")
            return
        }
        guard state.authentication == .signedIn else {
            state.result = .failed(message: "Sign in before syncing.")
            return
        }

        isSyncing = true
        let startingRevision = revision
        let startingSession = session
        defer {
            isSyncing = false
            if foregroundPending { scheduleForegroundSync() }
        }

        do {
            let reminders = try await reminderService.readFloatingBrainReminders()
            guard startingSession == session, !Task.isCancelled else { return }
            if automatic {
                guard startingRevision == revision, foregroundActive, foregroundSyncEnabled else { return }
                state.remindersPermission = reminderService.authorizationStatus()
                guard state.canSync else { return }
                state.selectedListName = "Floating Brain"
                state.completedReminderCount = reminders.filter(\.completed).count
                state.activeReminderCount = reminders.count - state.completedReminderCount
                reminderError = nil
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let digest = SHA256.hash(data: try encoder.encode(reminders.sorted { $0.externalID < $1.externalID }))
            if automatic, let lastUpload, digest == lastUpload.digest,
               (0..<Self.refreshInterval).contains(Date().timeIntervalSince(lastUpload.date)) { return }
            // A failed response does not prove the server kept our previous snapshot.
            lastUpload = nil
            let result = await syncService.sync(reminders: reminders, listName: "Floating Brain")
            guard startingSession == session else { return }
            state.result = result
            if case let .succeeded(date) = result {
                if foregroundSyncEnabled { lastUpload = (digest, date) }
                // Only the existing explicit flow may request notification access.
                guard !automatic else { return }
                do {
                    let selectedTasks = try await loadDailyTasksFromServer()
                    try? await taskNotificationScheduler.scheduleDailyTaskNotification(for: selectedTasks)
                } catch {
                    // The upload succeeded; cloud notification refresh can retry on the next refresh.
                }
            }
        } catch {
            guard startingSession == session, !automatic || startingRevision == revision else { return }
            state.result = .failed(message: error.localizedDescription)
        }
    }

    func processPendingCaptures() async {
        guard state.authentication == .signedIn else { return }

        let inbox = CaptureInbox()
        let captures = inbox.pending()
        guard !captures.isEmpty else { return }

        do {
            try await syncService.capture(tasks: captures)
            inbox.remove(ids: Set(captures.map(\.id)))
            let selectedTasks = try await loadDailyTasksFromServer()
            try? await taskNotificationScheduler.scheduleDailyTaskNotification(for: selectedTasks)
        } catch {
            // Keep captures queued for the next refresh when the network is unavailable.
        }
    }

    func refreshBackendDiagnostics() async {
        guard !isCheckingBackend else { return }
        isCheckingBackend = true
        defer { isCheckingBackend = false }
        backendDiagnostics = await syncService.checkBackend()
    }

    func loadAllTasksPage(reset: Bool = false) async {
        guard state.authentication == .signedIn, !isLoadingAllTasks else { return }
        if reset {
            allTasks = []
            allTasksCursor = nil
            allTasksError = nil
        }
        if !reset, allTasksCursor == nil, !allTasks.isEmpty { return }

        isLoadingAllTasks = true
        allTasksError = nil
        defer { isLoadingAllTasks = false }
        do {
            let page = try await syncService.fetchActiveRemindersPage(limit: 25, cursor: reset ? nil : allTasksCursor)
            allTasks.append(contentsOf: page.items)
            allTasksCursor = page.nextCursor
        } catch {
            allTasksError = error.localizedDescription
        }
    }

    func loadArchivedTasks() async {
        guard state.authentication == .signedIn, !isLoadingArchivedTasks else { return }
        isLoadingArchivedTasks = true
        archivedTasksError = nil
        defer { isLoadingArchivedTasks = false }
        do {
            archivedTasks = try await syncService.fetchArchivedReminders()
        } catch {
            archivedTasksError = error.localizedDescription
        }
    }

    func restoreArchivedTask(_ task: ArchivedReminder) async {
        do {
            try await syncService.restoreReminder(withID: task.externalID)
            archivedTasks.removeAll { $0.id == task.id }
            await loadAllTasksPage(reset: true)
        } catch {
            archivedTasksError = error.localizedDescription
        }
    }

    func completeAllTask(_ task: SyncReminder) async {
        guard !task.completed else { return }
        do {
            try await syncService.completeReminder(withID: task.externalID)
            allTasks = allTasks.map { current in
                guard current.id == task.id else { return current }
                return SyncReminder(externalID: current.externalID, text: current.text, completed: true, createdAt: current.createdAt, modifiedAt: current.modifiedAt, dueAt: current.dueAt, priority: current.priority)
            }
        } catch {
            allTasksError = error.localizedDescription
        }
    }

    func addReminder(text: String) async -> Bool {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else {
            allTasksError = "Enter a reminder before saving."
            return false
        }

        do {
            try await syncService.capture(tasks: [CapturedTask(text: trimmedText)])
            await loadAllTasksPage(reset: true)
            return allTasksError == nil
        } catch {
            allTasksError = error.localizedDescription
            return false
        }
    }

    func completeDailyTask(_ task: DailyTask) async {
        guard !task.completed else { return }
        do {
            try await reminderService.completeReminder(withID: task.id)
            let updatedTasks = dailyTasks.map { current in
                guard current.id == task.id else { return current }
                var completed = current
                completed.completed = true
                return completed
            }
            publishDailyTasks(updatedTasks)
        } catch {
            reminderError = error.localizedDescription
        }
    }

    func signIn() async {
        authenticationError = nil
        do {
            _ = try await signInService.signIn()
            state.authentication = .signedIn
            if state.remindersPermission == .authorized {
                await loadReminderList()
                await processPendingCaptures()
            }
        } catch {
            authenticationError = error.localizedDescription
        }
    }

    func signOut() {
        session += 1
        setForegroundSyncEnabled(false)
        try? authenticationSession?.signOut()
        state.authentication = .signedOut
        dailyTasks = []
        allTasks = []
        allTasksCursor = nil
        allTasksError = nil
        archivedTasks = []
        archivedTasksError = nil
        WidgetTaskStore().save([])
        WidgetCenter.shared.reloadAllTimelines()
        Task {
            try? await taskNotificationScheduler.scheduleDailyTaskNotification(for: [])
        }
    }

    private func loadDailyTasksFromServer() async throws -> [SyncReminder] {
        clearPublishedDailyTasks()
        let reminders = try await syncService.fetchDailyReminders()
        let tasks = reminders.map {
            DailyTask(id: $0.externalID, text: $0.text, priority: $0.priority)
        }
        publishDailyTasks(tasks)
        return reminders
    }

    private func clearPublishedDailyTasks() {
        dailyTasks = []
        WidgetTaskStore().save([])
        WidgetCenter.shared.reloadAllTimelines()
    }

    private func publishDailyTasks(_ tasks: [DailyTask]) {
        dailyTasks = tasks
        WidgetTaskStore().save(tasks.map { WidgetTask(id: $0.id, text: $0.text, priority: $0.priority, completed: $0.completed) })
        WidgetCenter.shared.reloadAllTimelines()
    }
}
