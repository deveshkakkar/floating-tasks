import EventKit
import Foundation

struct ReminderListSnapshot: Equatable {
    let listName: String
    let activeCount: Int
    let completedCount: Int
}

enum ReminderAccessError: LocalizedError, Equatable {
    case permissionDenied
    case listNotFound
    case ambiguousList
    case reminderNotFound
    case unavailable

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Reminders access is required to read the Floating Brain list."
        case .listNotFound:
            "Create a Reminders list named Floating Brain to continue."
        case .ambiguousList:
            "More than one Reminders list is named Floating Brain. Use a unique list name before syncing."
        case .reminderNotFound:
            "That reminder is no longer available. Refresh and try again."
        case .unavailable:
            "Reminders are unavailable on this device."
        }
    }
}

protocol ReminderAccessService {
    func authorizationStatus() -> PermissionStatus
    func requestAccess() async throws -> Bool
    func readFloatingBrainList() async throws -> ReminderListSnapshot
    func readFloatingBrainReminders() async throws -> [SyncReminder]
    func completeReminder(withID externalID: String) async throws
}

final class EventKitReminderAccessService: ReminderAccessService {
    private let eventStore: EKEventStore
    private let listName = "Floating Brain"

    init(eventStore: EKEventStore = EKEventStore()) {
        self.eventStore = eventStore
    }

    func authorizationStatus() -> PermissionStatus {
        switch EKEventStore.authorizationStatus(for: .reminder) {
        case .notDetermined:
            .notDetermined
        case .fullAccess:
            .authorized
        case .writeOnly, .denied, .restricted:
            .denied
        @unknown default:
            .denied
        }
    }

    func requestAccess() async throws -> Bool {
        try await eventStore.requestFullAccessToReminders()
    }

    func readFloatingBrainList() async throws -> ReminderListSnapshot {
        let reminders = try await readFloatingBrainReminders()
        let activeCount = reminders.filter { !$0.completed }.count
        let completedCount = reminders.filter(\.completed).count
        return ReminderListSnapshot(listName: listName, activeCount: activeCount, completedCount: completedCount)
    }

    func readFloatingBrainReminders() async throws -> [SyncReminder] {
        guard authorizationStatus() == .authorized else {
            throw ReminderAccessError.permissionDenied
        }

        let lists = eventStore.calendars(for: .reminder).filter { $0.title == listName }
        guard let list = lists.first else { throw ReminderAccessError.listNotFound }
        guard lists.count == 1 else { throw ReminderAccessError.ambiguousList }

        let reminders = try await fetchReminders(matching: eventStore.predicateForReminders(in: [list]))
        // A partial list would count as missing reminders during cloud reconciliation.
        return try reminders.map {
            guard let reminder = SyncReminder(eventKitReminder: $0) else { throw ReminderAccessError.unavailable }
            return reminder
        }
    }

    func completeReminder(withID externalID: String) async throws {
        guard authorizationStatus() == .authorized else {
            throw ReminderAccessError.permissionDenied
        }
        guard let reminder = eventStore.calendarItem(withIdentifier: externalID) as? EKReminder else {
            throw ReminderAccessError.reminderNotFound
        }
        reminder.isCompleted = true
        try eventStore.save(reminder, commit: true)
    }

    private func fetchReminders(matching predicate: NSPredicate) async throws -> [EKReminder] {
        try await withCheckedThrowingContinuation { continuation in
            eventStore.fetchReminders(matching: predicate) { reminders in
                guard let reminders else {
                    continuation.resume(throwing: ReminderAccessError.unavailable)
                    return
                }
                continuation.resume(returning: reminders)
            }
        }
    }
}

private extension SyncReminder {
    init?(eventKitReminder: EKReminder) {
        guard let externalID = eventKitReminder.calendarItemIdentifier.nilIfEmpty,
              let text = eventKitReminder.title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }

        self.init(
            externalID: externalID,
            text: text,
            completed: eventKitReminder.isCompleted,
            createdAt: eventKitReminder.creationDate,
            modifiedAt: eventKitReminder.lastModifiedDate,
            dueAt: eventKitReminder.dueDateComponents?.date,
            priority: eventKitReminder.priority
        )
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
