import BackgroundTasks
import Foundation
import OSLog
import UserNotifications

enum TaskNotificationSchedulerError: LocalizedError, Equatable {
    case permissionDenied

    var errorDescription: String? {
        "Notifications permission is required for the morning task reminder."
    }
}

protocol TaskNotificationScheduling {
    @MainActor func cancel()
    @MainActor func isAuthorized() async -> Bool
    @MainActor func schedule(requestPermission: Bool, timeMinutes: Int,
                             selection: (Date) async throws -> DailySelectionResponse) async throws
}

final class LocalTaskNotificationScheduler: TaskNotificationScheduling {
    static let identifier = "com.floatingbrain.app.daily-tasks"
    private let center: UNUserNotificationCenter
    private var revision = 0

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
    }

    private static let identifiers = [identifier] + (1...6).map { identifier + ".\($0)" }

    @MainActor func isAuthorized() async -> Bool {
        let status = await center.notificationSettings().authorizationStatus
        return [.authorized, .provisional, .ephemeral].contains(status)
    }

    @MainActor func cancel() {
        revision += 1
        center.removePendingNotificationRequests(withIdentifiers: Self.identifiers)
    }

    static func nextMorning(after now: Date, timeMinutes: Int = 8 * 60,
                            calendar: Calendar = .current) -> Date? {
        let minutes = min(max(timeMinutes, 0), 23 * 60 + 59)
        return calendar.nextDate(after: now,
                                 matching: DateComponents(hour: minutes / 60, minute: minutes % 60, second: 0),
                                 matchingPolicy: .nextTime)
    }

    static func request(for date: Date, selection: DailySelectionResponse?, offset: Int = 0,
                        calendar: Calendar = .current) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        let tasks = (selection?.items ?? []).sorted { $0.slot < $1.slot }
        content.title = "Floating Brain"
        content.body = tasks.isEmpty ? "Open Today to choose your tasks." : tasks.map {
            "\($0.completed == true ? "✓" : "\($0.slot).") \($0.text)"
        }.joined(separator: "\n")
        content.sound = .default
        content.userInfo = ["reminderIDs": tasks.map(\.externalID)]
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .timeZone], from: date)
        return UNNotificationRequest(identifier: identifiers[offset], content: content,
            trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false))
    }

    @MainActor func schedule(requestPermission: Bool, timeMinutes: Int,
                             selection: (Date) async throws -> DailySelectionResponse) async throws {
        revision += 1
        let current = revision
        let settings = await center.notificationSettings()
        guard current == revision else { return }
        if settings.authorizationStatus == .notDetermined && requestPermission {
            guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                throw TaskNotificationSchedulerError.permissionDenied
            }
        } else if ![.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus) {
            cancel()
            if requestPermission { throw TaskNotificationSchedulerError.permissionDenied }
            return
        }
        guard current == revision, let morning = Self.nextMorning(after: Date(), timeMinutes: timeMinutes) else { return }
        // Replace the legacy repeating request even if the server is unavailable.
        center.removePendingNotificationRequests(withIdentifiers: Self.identifiers)
        var delivery = morning
        for offset in Self.identifiers.indices {
            guard current == revision else { return }
            try await center.add(Self.request(for: delivery, selection: nil, offset: offset))
            guard let next = Self.nextMorning(after: delivery, timeMinutes: timeMinutes) else { break }
            delivery = next
        }
        guard current == revision else { return }
        let plan = try await selection(morning)
        guard current == revision, morning > Date(), !plan.items.isEmpty else { return }
        try await center.add(Self.request(for: morning, selection: plan))
    }
}

enum BackgroundSyncScheduler {
    static let identifier = "com.floatingbrain.app.refresh"
    private static let interval: TimeInterval = 15 * 60
    private static let logger = Logger(subsystem: "com.floatingbrain.app", category: "BackgroundSync")
    private static let lastScheduleKey = "backgroundSync.lastSchedule"
    private static let lastErrorKey = "backgroundSync.lastError"

    static var lastScheduleDescription: String {
        UserDefaults.standard.string(forKey: lastScheduleKey) ?? "Not scheduled in this process"
    }

    static var lastErrorDescription: String {
        UserDefaults.standard.string(forKey: lastErrorKey) ?? "None recorded"
    }

    static func schedule(after date: Date = Date().addingTimeInterval(interval)) {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = date
        do {
            try BGTaskScheduler.shared.submit(request)
            UserDefaults.standard.set(date.formatted(.iso8601), forKey: lastScheduleKey)
            UserDefaults.standard.removeObject(forKey: lastErrorKey)
            logger.info("Scheduled app refresh for after \(date.formatted(.iso8601), privacy: .public).")
        } catch {
            UserDefaults.standard.set(String(describing: error), forKey: lastErrorKey)
            logger.error("Unable to schedule app refresh: \(String(describing: error), privacy: .public)")
        }
    }

    static func pendingRequestDescription() async -> String {
        await withCheckedContinuation { continuation in
            BGTaskScheduler.shared.getPendingTaskRequests { requests in
                let matching = requests.filter { $0.identifier == identifier }
                guard let request = matching.first else {
                    continuation.resume(returning: "No pending request")
                    return
                }
                let date = request.earliestBeginDate?.formatted(.iso8601) ?? "unspecified"
                continuation.resume(returning: "Pending; earliest start: \(date)")
            }
        }
    }

    static func logRunStarted() {
        logger.info("Background sync task started.")
    }

    static func logRunFinished() {
        logger.info("Background sync task finished.")
    }
}
