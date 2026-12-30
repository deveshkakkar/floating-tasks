import Foundation

protocol ReminderSyncService {
    func sync(reminders: [SyncReminder], listName: String) async -> SyncResult
    func fetchDailySelection() async throws -> DailySelectionResponse
    func checkBackend() async -> BackendDiagnostics
    func fetchActiveRemindersPage(limit: Int, cursor: String?, allTasks: Bool) async throws -> ReminderPage
    func fetchArchivedReminders() async throws -> [ArchivedReminder]
    func restoreReminder(withID externalID: String) async throws
    func completeReminder(withID externalID: String) async throws
    func capture(tasks: [CapturedTask]) async throws
}

struct ReminderPage: Equatable {
    let items: [SyncReminder]
    let nextCursor: String?
}

struct UnconfiguredReminderSyncService: ReminderSyncService {
    func sync(reminders: [SyncReminder], listName: String) async -> SyncResult {
        .failed(message: "Sync is not configured yet.")
    }

    func fetchDailySelection() async throws -> DailySelectionResponse {
        throw ReminderSyncAPIError.missingAccessToken
    }

    func checkBackend() async -> BackendDiagnostics {
        BackendDiagnostics(
            state: .unconfigured,
            message: "The sync service is not configured.",
            checkedAt: Date(),
            latencyMilliseconds: nil,
            selectionDate: nil,
            selectionTaskCount: nil
        )
    }

    func fetchActiveRemindersPage(limit: Int, cursor: String?, allTasks: Bool) async throws -> ReminderPage {
        throw ReminderSyncAPIError.missingAccessToken
    }

    func fetchArchivedReminders() async throws -> [ArchivedReminder] {
        throw ReminderSyncAPIError.missingAccessToken
    }

    func restoreReminder(withID externalID: String) async throws {
        throw ReminderSyncAPIError.missingAccessToken
    }

    func completeReminder(withID externalID: String) async throws {
        throw ReminderSyncAPIError.missingAccessToken
    }

    func capture(tasks: [CapturedTask]) async throws {
        throw ReminderSyncAPIError.missingAccessToken
    }
}

extension ReminderSyncService {
    func fetchActiveReminders(allTasks: Bool = false) async throws -> [SyncReminder] {
        var items: [SyncReminder] = []
        var seen = Set<String>()
        var cursor: String?
        repeat {
            try Task.checkCancellation()
            let page = try await fetchActiveRemindersPage(limit: allTasks ? 500 : 50, cursor: cursor, allTasks: allTasks)
            try Task.checkCancellation()
            if page.nextCursor == "" { throw ReminderSyncAPIError.invalidResponse }
            items.append(contentsOf: page.items)
            cursor = page.nextCursor
            if let cursor, !seen.insert(cursor).inserted { throw ReminderSyncAPIError.invalidResponse }
        } while cursor != nil
        return items
    }
}
