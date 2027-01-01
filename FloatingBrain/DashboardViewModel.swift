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
    @Published private(set) var snapshot: DailySnapshot?
    var dailyTasks: [DailyTask] { snapshot?.tasks ?? [] }
    @Published private(set) var completionErrors: [String: String] = [:]
    private var completing = Set<String>()
    private var sessionID: UUID
    private let widgetStore: WidgetTaskStore
    private var fetchRevision = 0
    @Published private(set) var suggestions: [TaskSuggestion] = []
    private var suggestionRevision = 0
    @Published private(set) var allTasks: [SyncReminder] = []
    @Published private(set) var isLoadingAllTasks = false
    @Published private(set) var captureMessage: String?
    @Published private(set) var captureError: String?
    @Published private(set) var thoughts: [ThoughtRecord]?
    @Published private(set) var creatingThoughtTask = false
    @Published private(set) var thoughtTaskError: String?
    private var pendingSave: CapturedTask?
    private var saving = false
    @Published private(set) var allTasksError: String?
    @Published private(set) var completedTasks: [CompletedTask] = []
    @Published private(set) var historyError: String?
    @Published private(set) var loadingHistory = false
    @Published private(set) var undoingID: String?
    @Published private(set) var archivedTasks: [ArchivedReminder] = []
    @Published private(set) var archivedTasksError: String?
    @Published private(set) var isLoadingArchivedTasks = false
    @Published private(set) var backendDiagnostics = BackendDiagnostics.notChecked
    @Published private(set) var isCheckingBackend = false

    private let reminderService: any ReminderAccessService
    private static let reminderKey = "notifications.dailyEnabled"
    private static let reminderTimeKey = "notifications.dailyTimeMinutes"
    private static let defaultReminderTimeMinutes = 8 * 60
    @Published private(set) var reminderEnabled = false
    @Published private(set) var reminderTimeMinutes = defaultReminderTimeMinutes
    private var reminderRevision = 0
    @Published private(set) var notificationStatus: String?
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
        widgetStore: WidgetTaskStore = WidgetTaskStore(),
        shareInbox: SharedDropInbox? = nil,
        foregroundSyncDefaults: UserDefaults? = nil,
        debounceNanoseconds: UInt64 = 2_000_000_000
    ) {
        self.state = state
        if state.authentication == .restoring { SessionEvent.keychainLocked.record() }
        if state.authentication == .storageError { SessionEvent.storageFailure.record() }
        self.widgetStore = widgetStore
        sessionID = authenticationSession?.sessionID ?? UUID()
        self.reminderService = reminderService
        self.taskNotificationScheduler = taskNotificationScheduler
        self.syncService = syncService
        self.signInService = signInService
        self.authenticationSession = authenticationSession
        self.shareInbox = shareInbox ?? (authenticationSession is KeychainAuthenticationSession ? .shared : nil)
        self.foregroundSyncDefaults = foregroundSyncDefaults
        self.debounceNanoseconds = debounceNanoseconds

        if let savedMinutes = foregroundSyncDefaults?.object(forKey: Self.reminderTimeKey) as? Int {
            reminderTimeMinutes = min(max(savedMinutes, 0), 23 * 60 + 59)
        }
        foregroundSyncEnabled = state.authentication == .signedIn
            && foregroundSyncDefaults?.bool(forKey: Self.foregroundKey) == true
        restoreSnapshot()
        configureThoughtStore(authenticationSession?.thoughtOwner)
    }

    private func restoreSnapshot() {
        guard state.authentication != .restoring, state.authentication != .storageError, let cached = widgetStore.snapshot else { return }
        if state.authentication == .signedIn && cached.sessionID == sessionID {
            snapshot = cached
        } else {
            publish(nil)
        }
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
        if state.authentication == .restoring || state.authentication == .storageError, let authenticationSession {
            do {
                state.authentication = try authenticationSession.restore() == .signedIn ? .signedIn : .signedOut
                sessionID = authenticationSession.sessionID ?? UUID()
                foregroundSyncEnabled = state.authentication == .signedIn && foregroundSyncDefaults?.bool(forKey: Self.foregroundKey) == true
                restoreSnapshot()
                configureThoughtStore(authenticationSession.thoughtOwner)
            } catch {
                state.authentication = .restoreFailure(error)
                return
            }
        }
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
        guard !isLoadingReminders else { return }
        isLoadingReminders = true
        reminderError = nil
        defer {
            isLoadingReminders = false
            if foregroundPending { scheduleForegroundSync() }
        }

        let current = session
        if state.authentication == .signedIn {
            do {
                try await loadDailyTasksFromServer()
            } catch is CancellationError {
                return
            } catch {
                guard current == session else { return }
                handleSessionError(error)
                reminderError = error.localizedDescription
                await scheduleMorning()
            }
        } else {
            taskNotificationScheduler.cancel()
        }

        guard current == session, state.remindersPermission == .authorized else { return }
        do {
            let list = try await reminderService.readFloatingBrainList()
            guard current == session else { return }
            state.selectedListName = list.listName
            state.activeReminderCount = list.activeCount
            state.completedReminderCount = list.completedCount
        } catch {
            guard current == session else { return }
            reminderError = reminderError ?? error.localizedDescription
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
                if automatic {
                    await scheduleMorning()
                    return
                }
                do {
                    try await loadDailyTasksFromServer()
                } catch {
                    // The upload succeeded; cloud notification refresh can retry on the next refresh.
                }
            }
        } catch {
            guard startingSession == session, !automatic || startingRevision == revision else { return }
            state.result = .failed(message: error.localizedDescription)
        }
    }

    private let shareInbox: SharedDropInbox?
    private var shareOwner: UUID?
    var memoryOwner: UUID? { state.authentication == .signedIn ? shareOwner : nil }

    func clearRemovedAccount(_ owner: UUID) throws {
        guard memoryOwner == owner else { throw CancellationError() }
        CaptureInbox.quarantineLegacy()
        widgetStore.pendingCompletions = []
        publish(nil)
        try LocalRemoval.clear(owner: owner, shares: shareInbox)
        if let memoryKey { UserDefaults.standard.removeObject(forKey: memoryKey) }
        signOut()
        guard state.authentication == .signedOut else { throw KeychainTokenStoreError.invalidToken }
    }
    private var importingShares = false

    func importShares() async {
        guard !importingShares, state.authentication == .signedIn, let owner = shareOwner,
              let shareInbox else { return }
        let current = session
        var importedTask = false
        importingShares = true
        defer { if current == session { importingShares = false } }
        do {
            try shareInbox.bind(owner)
            let drops = try shareInbox.pending(owner)
            let notes = drops.filter { $0.destination == .brain }.map(\.capture)
            if !notes.isEmpty {
                guard updateThoughts({ records in
                    let known = Set(records.map(\.id))
                    let incoming = notes.filter { !known.contains($0.id) }.map {
                        ThoughtRecord(id: $0.id, text: $0.text, capturedAt: $0.capturedAt, isPrivate: true)
                    }
                    records.insert(contentsOf: incoming, at: 0)
                    return true
                }) else { return }
                for note in notes { try shareInbox.acknowledge(note.id, owner: owner) }
                captureMessage = "Shared thoughts saved in Brain."
            }
            for drop in drops where drop.destination == .task {
                guard current == session, !Task.isCancelled else { break }
                try await syncService.capture(tasks: [drop.capture])
                guard current == session else { return }
                importedTask = true
                try shareInbox.acknowledge(drop.capture.id, owner: owner)
                captureMessage = "Shared task saved to All Tasks."
            }
        } catch {
            guard current == session else { return }
            handleSessionError(error)
            if current == session { captureError = "Couldn’t finish importing shares. Open the app again to retry." }
        }
        if importedTask && current == session {
            await loadAllTasks(afterImport: true)
        }
    }

    func processWidgetCompletions() async {
        guard state.authentication == .signedIn else { return }
        let current = session
        let events = widgetStore.pendingCompletions.filter { $0.sessionID == sessionID }
        var needsSchedule = false
        for event in events {
            guard !Task.isCancelled else { break }
            if dailyTasks.first(where: { $0.id == event.taskID })?.completed != true {
                let completed = await complete(id: event.taskID, source: event.source, refreshMorning: false)
                guard current == session, event.sessionID == sessionID, state.authentication == .signedIn else { return }
                guard completed else { continue }
                needsSchedule = true
            }
            widgetStore.removeCompletions(ids: [event.id])
        }
        if needsSchedule { await scheduleMorning() }
        if !events.isEmpty { WidgetCenter.shared.reloadAllTimelines() }
    }

    func refreshBackendDiagnostics() async {
        guard !isCheckingBackend else { return }
        isCheckingBackend = true
        defer { isCheckingBackend = false }
        let current = session
        let result = await syncService.checkBackend()
        if current == session { backendDiagnostics = result }
    }

    private var allTasksRevision = 0

    func loadAllTasks(afterImport: Bool = false) async {
        let current = session
        guard state.authentication == .signedIn, afterImport || !isLoadingAllTasks else { return }

        // An earlier request may have read the list before the share was saved.
        allTasksRevision += 1
        let request = allTasksRevision
        isLoadingAllTasks = true
        allTasksError = nil
        defer { if request == allTasksRevision { isLoadingAllTasks = false } }
        do {
            let tasks = try await syncService.fetchActiveReminders(allTasks: true)
            guard current == session, request == allTasksRevision else { return }
            allTasks = tasks
        } catch {
            guard current == session, request == allTasksRevision else { return }
            handleSessionError(error)
            allTasksError = error.localizedDescription
        }
    }

    func loadHistory() async {
        guard !loadingHistory, undoingID == nil, state.authentication == .signedIn else { return }
        let current = session
        loadingHistory = true
        historyError = nil
        defer { if current == session { loadingHistory = false } }
        do {
            let rows = try await historyRows()
            guard current == session else { return }
            completedTasks = rows.values.sorted {
                if $0.completedAt == $1.completedAt { return $0.id < $1.id }
                return ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast)
            }
        } catch {
            if current == session && !Task.isCancelled { historyError = error.localizedDescription }
        }
    }

    private func historyRows(stoppingAt id: String? = nil) async throws -> [String: CompletedTask] {
        var cursor: String?
        var seen = Set<String>()
        var rows: [String: CompletedTask] = [:]
        repeat {
            try Task.checkCancellation()
            let page: CompletedTaskPage = try await ownerRequest("reminders/completed", cursor: cursor)
            for row in page.items {
                if let id {
                    if row.id == id { return [id: row] }
                } else {
                    rows[row.id] = row
                }
            }
            cursor = page.nextCursor
            if let cursor, !seen.insert(cursor).inserted { throw ReminderSyncAPIError.invalidResponse }
        } while cursor != nil
        return rows
    }

    func undoDailyTask(_ task: DailyTask) async {
        guard task.completed, !task.pinned, task.source != "APPLE_REMINDERS",
              dailyTasks.contains(task), state.authentication == .signedIn,
              !loadingHistory, undoingID == nil else { return }
        let current = session
        let date = snapshot?.selectionDate
        undoingID = task.id
        completionErrors[task.id] = nil
        defer { if current == session { undoingID = nil } }
        do {
            let rows = try await historyRows(stoppingAt: task.id)
            guard current == session, date == snapshot?.selectionDate, dailyTasks.contains(task) else { return }
            guard let row = rows[task.id], row.canUndo, let revision = row.revision else {
                completionErrors[task.id] = "Can’t undo this completion. Repeating tasks keep their next occurrence."
                return
            }
            try await reopenTask(task.id, revision: revision)
        } catch {
            if current == session { completionErrors[task.id] = "Couldn’t undo completion. Try again. " + error.localizedDescription }
        }
    }

    func undoCompletion(_ task: CompletedTask) async {
        guard task.canUndo, let revision = task.revision, !loadingHistory, undoingID == nil,
              completedTasks.contains(where: { $0.id == task.id && $0.canUndo }) else { return }
        let current = session
        undoingID = task.id
        historyError = nil
        defer { if current == session { undoingID = nil } }
        do {
            try await reopenTask(task.id, revision: revision)
        } catch {
            if current == session { historyError = "Couldn’t undo completion. Refresh history and try again. " + error.localizedDescription }
        }
    }

    private func reopenTask(_ id: String, revision: String) async throws {
        let current = session
        try await manageCloudTask(id, action: "undo", revision: revision)
        guard current == session else { return }
        completionErrors[id] = nil
        if let index = allTasks.firstIndex(where: { $0.id == id }) { allTasks[index].completed = false }
        completedTasks.removeAll { $0.id == id }
        // A daily read started before the undo may still report the task as complete.
        fetchRevision += 1
        if var cached = snapshot, let index = cached.tasks.firstIndex(where: { $0.id == id }) {
            cached.pendingCompletions?.remove(id)
            cached.tasks[index].completed = false
            publish(cached)
        }
        await loadAllTasks()
        if current == session { await refreshReminderStatus() }
    }

    func loadArchivedTasks() async {
        let current = session
        guard state.authentication == .signedIn, !isLoadingArchivedTasks else { return }
        isLoadingArchivedTasks = true
        archivedTasksError = nil
        defer { isLoadingArchivedTasks = false }
        do {
            let items = try await syncService.fetchArchivedReminders()
            guard current == session else { return }
            archivedTasks = items
        } catch {
            guard current == session else { return }
            handleSessionError(error)
            archivedTasksError = error.localizedDescription
        }
    }

    func restoreArchivedTask(_ task: ArchivedReminder) async {
        let current = session
        do {
            if task.source == "APPLE_REMINDERS" {
                try await syncService.restoreReminder(withID: task.externalID)
            } else {
                try await manageCloudTask(task.externalID, action: "restore")
            }
            guard current == session else { return }
            archivedTasks.removeAll { $0.id == task.id }
            await loadAllTasks()
            await refreshReminderStatus()
        } catch {
            guard current == session else { return }
            handleSessionError(error)
            archivedTasksError = error.localizedDescription
        }
    }

    func editCloudTask(_ task: SyncReminder, text: String, priority: Int, dueAt: Date?) async -> Bool {
        guard task.canManage else { return false }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return false }
        do {
            try await manageCloudTask(task.externalID, action: "edit", text: value, priority: priority, dueAt: dueAt)
            await loadAllTasks()
            await refreshReminderStatus()
            return true
        } catch {
            allTasksError = error.localizedDescription
            return false
        }
    }

    func archiveCloudTask(_ task: SyncReminder) async {
        guard task.canManage else { return }
        do {
            try await manageCloudTask(task.externalID, action: "archive")
            await loadAllTasks()
            await refreshReminderStatus()
        } catch { allTasksError = error.localizedDescription }
    }

    func deleteCloudTask(_ task: SyncReminder) async {
        guard task.canManage else { return }
        do {
            try await manageCloudTask(task.externalID, action: "delete")
            await loadAllTasks()
            await refreshReminderStatus()
        } catch { allTasksError = error.localizedDescription }
    }

    func setSnooze(_ task: SyncReminder, until date: Date?) async -> Bool {
        guard task.canManage else { return false }
        let current = session
        do {
            try await manageCloudTask(task.id, action: date == nil ? "resume" : "snooze", snoozedUntil: date)
            if let index = allTasks.firstIndex(where: { $0.id == task.id }) {
                allTasks[index].snoozedUntil = date
            }
            await loadAllTasks()
            guard current == session else { return false }
            await refreshReminderStatus()
            return current == session
        } catch {
            if current == session { allTasksError = error.localizedDescription }
            return false
        }
    }

    private func manageCloudTask(_ externalID: String, action: String, text: String? = nil, priority: Int? = nil, dueAt: Date? = nil, snoozedUntil: Date? = nil, revision: String? = nil) async throws {
        var payload: [String: Any] = ["externalId": externalID, "action": action]
        clearCaptureFeedback()
        allTasksError = nil
        if let text {
            payload["text"] = text
            payload["priority"] = priority
            payload["dueAt"] = dueAt.map { $0.ISO8601Format() as Any } ?? NSNull()
        }
        if let revision { payload["revision"] = revision }
        if let snoozedUntil { payload["snoozedUntil"] = snoozedUntil.ISO8601Format() }
        if action == "delete" { payload["confirm"] = "DELETE" }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let result: TaskManagementResponse = try await ownerRequest("reminders/manage", body: body)
        guard result.ok else { throw ReminderSyncAPIError.invalidResponse }
        if ["archive", "delete", "snooze"].contains(action) {
            if action != "snooze" { allTasks.removeAll { $0.id == externalID } }
            if var cached = snapshot {
                cached.tasks.removeAll { $0.id == externalID }
                cached.pendingCompletions?.remove(externalID)
                publish(cached)
            }
        }
    }

    func setRecurrence(_ task: SyncReminder, rule: RecurrenceRule?) async -> Bool {
        guard task.canManage else { return false }
        struct Change: Encodable {
            let externalId: String
            let action = "recurrence"
            let recurrence: RecurrenceRule?
            let stop: Bool
        }
        do {
            let body = try JSONEncoder().encode(Change(externalId: task.id, recurrence: rule, stop: rule == nil))
            let result: TaskManagementResponse = try await ownerRequest("reminders/manage", body: body)
            guard result.ok else { throw ReminderSyncAPIError.invalidResponse }
            await loadAllTasks()
            await refreshReminderStatus()
            return true
        } catch {
            allTasksError = error.localizedDescription
            return false
        }
    }

    func completeAllTask(_ task: SyncReminder) async {
        guard !task.completed else { return }
        await complete(id: task.id, source: task.source)
    }

    func addReminder(text: String, preview: CapturePreview? = nil) async -> Bool {
        let title = (preview?.title ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, state.authentication == .signedIn, !saving else { return false }
        let current = session
        saving = true
        defer { if session == current { saving = false } }
        captureError = nil
        captureMessage = nil
        let capture: CapturedTask
        if let pendingSave, pendingSave.text == title, pendingSave.priority == preview?.priority,
           pendingSave.dueAt == preview?.dueAt, pendingSave.repeatFrequency == preview?.frequency {
            capture = pendingSave
        } else {
            var draft = CapturedTask(text: title)
            draft.priority = preview?.priority
            draft.dueAt = preview?.dueAt
            draft.repeatFrequency = preview?.frequency
            capture = draft
            pendingSave = capture
        }
        do {
            try await syncService.capture(tasks: [capture])
            guard current == session else { return false }
            pendingSave = nil
            captureMessage = "Saved to All Tasks."
            Task { await scheduleMorning() }
            return true
        } catch {
            guard current == session else { return false }
            handleSessionError(error)
            captureError = error.localizedDescription
            return false
        }
    }

    @Published private(set) var memoryPreferences = MemoryPreferences()
    @Published private(set) var rediscovery: Rediscovery?
    private var memoryKey: String?
    private var matching: Task<Rediscovery?, Never>?

    func changeMemoryPreferences(_ preferences: MemoryPreferences) {
        guard let memoryKey, state.authentication == .signedIn,
              (0..<1440).contains(preferences.digestMinute),
              let data = try? JSONEncoder().encode(preferences) else { return }
        UserDefaults.standard.set(data, forKey: memoryKey)
        memoryPreferences = preferences
        refreshRediscovery()
    }

    func refreshRediscovery() {
        matching?.cancel()
        matching = nil
        rediscovery = nil
        guard let records = thoughts, records.count > 1, !memoryPreferences.pauseMatching,
              state.authentication == .signedIn else { return }
        let now = Date()
        let cutoff = min(now, memoryPreferences.cutoff(at: now))
        let job = Task.detached(priority: .utility) { Rediscovery.find(in: records, now: now, cutoff: cutoff) }
        matching = job
        Task { [weak self] in
            let result = await job.value
            guard let self, self.matching == job else { return }
            self.matching = nil
            self.rediscovery = result
        }
    }

    func setReturn(_ evidence: UUID, until date: Date?, dismissed: Bool) {
        _ = updateThoughts { records in
            guard let index = records.firstIndex(where: { $0.id == evidence && $0.isPrivate != true }) else { return false }
            records[index].returnAfter = date
            records[index].returnDismissed = dismissed
            return true
        }
    }

    private var thoughtStore: ThoughtStore?
    @Published private(set) var thoughtError: String?

    private var thoughtRead: Task<[ThoughtRecord], Error>?

    private func configureThoughtStore(_ owner: UUID?) {
        importingShares = false
        shareOwner = state.authentication == .signedIn ? owner : nil
        do { try shareInbox?.bind(shareOwner) }
        catch { captureError = "Open the app after unlocking to enable sharing." }
        thoughtRead?.cancel()
        thoughtRead = nil
        matching?.cancel()
        matching = nil
        rediscovery = nil
        memoryKey = nil
        memoryPreferences = MemoryPreferences()
        thoughtStore = nil
        thoughts = []
        thoughtError = nil
        guard state.authentication == .signedIn, let owner else { return }
        let key = "memory.preferences." + owner.uuidString
        memoryKey = key
        if let data = UserDefaults.standard.data(forKey: key),
           let preferences = try? JSONDecoder().decode(MemoryPreferences.self, from: data) {
            memoryPreferences = preferences
        }
        thoughtStore = ThoughtStore(owner: owner)
        thoughts = nil
    }

    func loadThoughtsIfNeeded() async {
        guard thoughts == nil, thoughtRead == nil, let thoughtStore else { return }
        let read = Task.detached(priority: .userInitiated) { try thoughtStore.read() }
        thoughtRead = read
        let result = await read.result
        // A save or account change can supersede even a completed read awaiting publication.
        guard thoughtRead == read else { return }
        thoughtRead = nil
        switch result {
        case .success(let records):
            thoughts = records
            thoughtError = nil
            refreshRediscovery()
        case .failure:
            thoughtError = "Couldn’t read saved thoughts. Unlock your phone and try again."
        }
    }

    private func updateThoughts(_ change: (inout [ThoughtRecord]) -> Bool) -> Bool {
        guard state.authentication == .signedIn, let thoughtStore else {
            thoughtError = "Sign in again to save thoughts."
            return false
        }
        thoughtRead?.cancel()
        thoughtRead = nil
        do {
            var records = try thoughtStore.read()
            guard change(&records) else { return false }
            try thoughtStore.write(records)
            thoughts = records
            thoughtError = nil
            refreshRediscovery()
            return true
        } catch {
            thoughtError = "Couldn’t save this thought. Keep your text and try again."
            return false
        }
    }

    func captureThought(_ text: String, isPrivate: Bool = false) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return updateThoughts { records in
            records.insert(ThoughtRecord(text: text, isPrivate: isPrivate ? true : nil), at: 0)
            return true
        }
    }

    func splitThought(_ original: ThoughtRecord) -> Bool {
        let lines = original.splitLines
        guard lines.count > 1 else { return false }
        return updateThoughts { records in
            guard let index = records.firstIndex(of: original),
                  !records.contains(where: { $0.splitFrom == original.id }) else { return false }
            let copies = lines.map { line in
                var copy = ThoughtRecord(text: line, capturedAt: original.capturedAt, isPrivate: original.isPrivate)
                copy.splitFrom = original.id
                return copy
            }
            records.insert(contentsOf: copies, at: index + 1)
            return true
        }
    }

    func exportBrain() async throws -> Data {
        guard let thoughtStore, state.authentication == .signedIn else {
            throw ReminderSyncAPIError.missingAccessToken
        }
        let current = session
        let export = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let records = try thoughtStore.read()
            try Task.checkCancellation()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            return try encoder.encode(BrainExport(thoughts: records))
        }
        let data = try await withTaskCancellationHandler {
            try await export.value
        } onCancel: { export.cancel() }
        try Task.checkCancellation()
        guard session == current, state.authentication == .signedIn else { throw CancellationError() }
        return data
    }

    func createTask(from thought: ThoughtRecord, title: String) async -> Bool {
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.unicodeScalars.count <= 500,
              state.authentication == .signedIn, !creatingThoughtTask else { return false }
        guard let currentThought = thoughts?.first(where: { $0.id == thought.id }),
              currentThought == thought, currentThought.isPrivate != true,
              currentThought.taskCreatedAt == nil else {
            thoughtTaskError = "This thought changed or is private. Refresh it before creating a task."
            return false
        }
        if let pending = currentThought.pendingTaskTitle, pending != value {
            thoughtTaskError = "A task review is already pending for this thought. Retry with the saved title."
            return false
        }
        let current = session
        guard updateThoughts({ records in
            guard let index = records.firstIndex(where: { $0.id == thought.id && $0 == currentThought }) else { return false }
            records[index].pendingTaskTitle = value
            return true
        }) else { return false }
        let capture = CapturedTask(id: thought.id, text: value)
        creatingThoughtTask = true
        thoughtTaskError = nil
        defer {
            if current == session { creatingThoughtTask = false }
        }
        do {
            try await syncService.capture(tasks: [capture])
            guard current == session else { return false }
            let marked = updateThoughts { records in
                guard let index = records.firstIndex(where: { $0.id == thought.id && $0.pendingTaskTitle == value }) else { return false }
                records[index].taskCreatedAt = Date()
                records[index].pendingTaskTitle = nil
                return true
            }
            guard marked else { return false }
            return true
        } catch {
            guard current == session else { return false }
            thoughtTaskError = "The task may still be saving. Retry the same reviewed title."
            handleSessionError(error)
            return false
        }
    }

    func setThoughtPrivacy(_ value: Bool, id: UUID) -> Bool {
        updateThoughts { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else { return false }
            records[index].isPrivate = value
            return true
        }
    }

    func setConnection(_ decision: ConnectionDecision?, from id: UUID, to other: UUID) -> Bool {
        updateThoughts { records in
            guard id != other,
                  let a = records.firstIndex(where: { $0.id == id && $0.isPrivate != true }),
                  let b = records.firstIndex(where: { $0.id == other && $0.isPrivate != true }) else { return false }
            // Store the pair once. Both directions read the same decision.
            let owner = id.uuidString < other.uuidString ? a : b
            let key = owner == a ? other : id
            var decisions = records[owner].decisions ?? [:]
            decisions[key] = decision
            records[owner].decisions = decisions.isEmpty ? nil : decisions
            return true
        }
    }

    func appendThought(_ text: String, to thought: ThoughtRecord) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return updateThoughts { records in
            guard let index = records.firstIndex(where: { $0.id == thought.id }) else { return false }
            records[index].followUps.append(ThoughtFollowUp(text: text))
            return true
        }
    }

    func reloadAfterCapture() async {
        let current = session
        await loadAllTasks()
        guard current == session else { return }
        captureMessage = allTasksError == nil ? "Saved to All Tasks." : "Saved. Couldn’t refresh the list."
    }

    func clearCaptureFeedback() {
        captureError = nil
        captureMessage = nil
    }

    func completeDailyTask(_ task: DailyTask) async {
        guard !task.completed else { return }
        await complete(id: task.id, source: task.source)
    }

    @discardableResult
    private func complete(id: String, source: String?, refreshMorning: Bool = true) async -> Bool {
        guard state.authentication == .signedIn, completing.insert(id).inserted else { return false }
        let current = session
        defer { if current == session { completing.remove(id) } }
        completionErrors[id] = nil
        do {
            if source == "APPLE_REMINDERS" {
                try await reminderService.completeReminder(withID: id)
            } else {
                do {
                    try await syncService.completeReminder(withID: id)
                } catch ReminderSyncAPIError.completeInAppleReminders where source == nil {
                    // Legacy selections omit origin. The completion endpoint rejects Apple IDs.
                    guard current == session else { return false }
                    try await reminderService.completeReminder(withID: id)
                }
            }
            guard current == session else { return false }
            if let index = allTasks.firstIndex(where: { $0.id == id }) {
                allTasks[index].completed = true
            }
            if var updated = snapshot, let index = updated.tasks.firstIndex(where: { $0.id == id }) {
                updated.tasks[index].completed = true
                updated.pendingCompletions = (updated.pendingCompletions ?? []).union([id])
                publish(updated)
            }
            if refreshMorning { await scheduleMorning() }
            return true
        } catch {
            guard current == session else { return false }
            handleSessionError(error)
            completionErrors[id] = error.localizedDescription
            return false
        }
    }

    private func handleSessionError(_ error: Error) {
        switch error {
        case CognitoTokenClientError.invalidGrant: break
        case ReminderSyncAPIError.missingAccessToken: SessionEvent.missingCredentials.record()
        default: return
        }
        signOut()
        authenticationError = error.localizedDescription
    }

    func ownerRequest<Result: Decodable>(_ path: String, body: Data? = nil, cursor: String? = nil) async throws -> Result {
        guard state.authentication == .signedIn, let client = syncService as? any OwnerAPI else {
            throw ReminderSyncAPIError.missingAccessToken
        }
        let current = session
        do {
            let result: Result = try await client.ownerRequest(path, body: body, cursor: cursor)
            guard current == session else { throw CancellationError() }
            return result
        } catch {
            if current == session { handleSessionError(error) }
            throw error
        }
    }

    func exportCloudData() async throws -> Data {
        guard state.authentication == .signedIn, let client = syncService as? ReminderSyncAPIClient else {
            throw ReminderSyncAPIError.missingAccessToken
        }
        let current = session
        do {
            let data = try await client.exportData(sessionID: sessionID)
            guard current == session else { throw CancellationError() }
            return data
        } catch {
            if current == session { handleSessionError(error) }
            throw error
        }
    }

    func refreshSuggestions() async {
        guard state.authentication == .signedIn else { return }
        suggestionRevision += 1
        let revision = suggestionRevision
        do {
            let result: SuggestionList = try await ownerRequest("suggestions")
            guard revision == suggestionRevision else { return }
            suggestions = result.items
        } catch {
            // A failed review request must not block Today or erase pending work.
        }
    }

    func decide(_ suggestion: TaskSuggestion, title: String?) async throws {
        var decision: [String: Any] = ["id": suggestion.id, "action": title == nil ? "dismiss" : "accept"]
        if let title { decision["title"] = title.trimmingCharacters(in: .whitespacesAndNewlines) }
        if suggestion.picks != nil && title != nil { decision["previousIds"] = dailyTasks.map(\.id) }
        let body = try JSONSerialization.data(withJSONObject: decision)
        do {
            let result: SuggestionDecision = try await ownerRequest("suggestions/decide", body: body)
            guard result.status == (title == nil ? "DISMISSED" : "ACCEPTED") else {
                throw ReminderSyncAPIError.invalidResponse
            }
            suggestionRevision += 1
            suggestions.removeAll { $0.id == suggestion.id }
            if suggestion.picks != nil && title != nil {
                await refreshReminderStatus()
            } else if title != nil {
                captureMessage = "Saved to All Tasks."
                await scheduleMorning()
            }
        } catch ReminderSyncAPIError.serverError(409) {
            await refreshSuggestions()
            throw ReminderSyncAPIError.serverError(statusCode: 409)
        }
    }

    func signIn() async {
        authenticationError = nil
        do {
            let tokens = try await signInService.signIn()
            session += 1
            sessionID = tokens.sessionID
            clearAccountData()
            state.authentication = .signedIn
            configureThoughtStore(tokens.thoughtOwner)
            await refreshReminderStatus()
            await importShares()
        } catch {
            authenticationError = error.localizedDescription
        }
    }

    func signOut() {
        session += 1
        setForegroundSyncEnabled(false)
        do { try authenticationSession?.signOut() }
        catch {
            authenticationError = error.localizedDescription
            return
        }
        state.authentication = .signedOut
        clearAccountData()
    }

    private func clearAccountData() {
        creatingThoughtTask = false
        thoughtTaskError = nil
        configureThoughtStore(nil)
        completedTasks = []
        historyError = nil
        loadingHistory = false
        undoingID = nil
        widgetStore.pendingCompletions = []
        publish(nil)
        suggestionRevision += 1
        suggestions = []
        clearCaptureFeedback()
        pendingSave = nil
        saving = false
        completing.removeAll()
        completionErrors = [:]
        reminderError = nil
        isLoadingReminders = false
        isLoadingAllTasks = false
        isLoadingArchivedTasks = false
        state.result = .never
        state.selectedListName = nil
        state.activeReminderCount = 0
        state.completedReminderCount = 0
        backendDiagnostics = .notChecked
        allTasks = []
        allTasksError = nil
        archivedTasks = []
        archivedTasksError = nil
        reminderRevision += 1
        taskNotificationScheduler.cancel()
        notificationStatus = nil
    }

    private func loadDailyTasksFromServer() async throws {
        fetchRevision += 1
        let revision = fetchRevision
        let current = session
        let selection = try await syncService.fetchDailySelection()
        guard current == session, revision == fetchRevision else { throw CancellationError() }
        applySelection(selection)
        await scheduleMorning()
    }

    func todayDraft() async throws -> TodayDraft {
        let current = session
        do {
            let active = try await syncService.fetchActiveReminders(allTasks: true)
            guard session == current, let snapshot else { throw CancellationError() }
            return TodayDraft(snapshot: snapshot, active: active)
        } catch {
            if session == current { handleSessionError(error) }
            throw error
        }
    }

    func saveToday(_ draft: TodayDraft) async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "date": draft.date, "previousIds": draft.previousIds, "ids": draft.selected, "targetCount": draft.target
        ])
        let selection: DailySelectionResponse = try await ownerRequest("reminders/daily", body: body)
        fetchRevision += 1
        reminderError = nil
        applySelection(selection)
        await scheduleMorning()
    }

    func setReminderEnabled(_ enabled: Bool) {
        reminderRevision += 1
        reminderEnabled = enabled
        notificationStatus = nil
        foregroundSyncDefaults?.set(enabled, forKey: Self.reminderKey)
        if enabled {
            Task { await scheduleMorning(requestPermission: true) }
        } else {
            taskNotificationScheduler.cancel()
        }
    }

    func setReminderTime(_ minutes: Int) {
        reminderRevision += 1
        reminderTimeMinutes = min(max(minutes, 0), 23 * 60 + 59)
        foregroundSyncDefaults?.set(reminderTimeMinutes, forKey: Self.reminderTimeKey)
        if reminderEnabled {
            Task { await scheduleMorning() }
        }
    }

    func refreshReminderPreference() async {
        let revision = reminderRevision
        // Earlier builds scheduled whenever iOS had granted notification access.
        let allowed = await taskNotificationScheduler.isAuthorized()
        guard revision == reminderRevision else { return }
        reminderEnabled = allowed && (foregroundSyncDefaults?.object(forKey: Self.reminderKey) as? Bool ?? true)
    }

    func scheduleMorning(requestPermission: Bool = false) async {
        guard state.authentication == .signedIn else { return }
        if foregroundSyncDefaults?.object(forKey: Self.reminderKey) as? Bool == false {
            reminderEnabled = false
            taskNotificationScheduler.cancel()
            return
        }
        let current = session
        let revision = reminderRevision
        do {
            try await taskNotificationScheduler.schedule(requestPermission: requestPermission,
                                                          timeMinutes: reminderTimeMinutes) { date in
                guard current == self.session, revision == self.reminderRevision else { throw CancellationError() }
                let body = try JSONEncoder().encode(["deliveryAt": date.ISO8601Format()])
                let selection: DailySelectionResponse = try await self.ownerRequest("reminders/notification", body: body)
                return selection
            }
            guard current == session, revision == reminderRevision else { return }
            notificationStatus = nil
        } catch {
            guard current == session, revision == reminderRevision else { return }
            notificationStatus = error.localizedDescription
        }
        await refreshReminderPreference()
    }

    private func applySelection(_ selection: DailySelectionResponse) {
        let sameDay = snapshot?.selectionDate == selection.date
        var pending = sameDay ? snapshot?.pendingCompletions ?? [] : []
        let checked = Set(dailyTasks.filter(\.completed).map(\.id))
        let slots = selection.items.sorted { $0.slot < $1.slot }
        pending.formIntersection(slots.map(\.externalID))
        let tasks = slots.map { slot in
            if slot.completed == true { pending.remove(slot.externalID) }
            let completed = slot.completed ?? (sameDay && checked.contains(slot.externalID))
            return DailyTask(id: slot.externalID, text: slot.text, priority: slot.priority,
                             completed: completed || pending.contains(slot.externalID), source: slot.source, reason: slot.reason, pinned: slot.pinned == true)
        }
        publish(DailySnapshot(sessionID: sessionID, selectionDate: selection.date, updatedAt: Date(),
                              tasks: tasks, pendingCompletions: pending, targetCount: selection.targetCount))
    }

    private func publish(_ value: DailySnapshot?) {
        snapshot = value
        widgetStore.snapshot = value
        WidgetCenter.shared.reloadAllTimelines()
    }
}
