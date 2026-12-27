import Foundation
import AppIntents
import WidgetKit

struct CompleteWidgetTaskIntent: AppIntent {
    static let title: LocalizedStringResource = "Complete Floating Brain Task"
    static let description = IntentDescription("Mark a displayed Floating Brain task complete.")
    static var isDiscoverable: Bool = false
    static var openAppWhenRun: Bool = false
    @Parameter(title: "Task ID")
    var taskID: String
    @Parameter(title: "Session ID")
    var sessionID: String
    @Parameter(title: "Source")
    var source: String?

    init() {
        taskID = ""
        sessionID = ""
        source = nil
    }

    init(taskID: String, sessionID: UUID, source: String?) {
        self.taskID = taskID
        self.sessionID = sessionID.uuidString
        self.source = source
    }

    func perform() async throws -> some IntentResult {
        let store = WidgetTaskStore()
        guard let sessionID = UUID(uuidString: sessionID),
              let snapshot = store.snapshot,
              snapshot.sessionID == sessionID,
              let index = snapshot.tasks.firstIndex(where: { $0.id == taskID }),
              !snapshot.tasks[index].completed else { return .result() }
        let task = snapshot.tasks[index]
        let synced = await complete(task: task, sessionID: sessionID)
        guard var latest = store.snapshot, latest.sessionID == sessionID,
              let current = latest.tasks.firstIndex(where: { $0.id == taskID }) else { return .result() }
        if synced {
            latest.tasks[current].completed = true
            store.snapshot = latest
            let events = store.pendingCompletions.filter { $0.sessionID == sessionID && $0.taskID == taskID }
            store.removeCompletions(ids: Set(events.map(\.id)))
        } else {
            store.enqueueCompletion(WidgetCompletionEvent(sessionID: sessionID, taskID: taskID, source: task.source))
        }
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }

    private func complete(task: DailyTask, sessionID: UUID) async -> Bool {
        guard task.source != "APPLE_REMINDERS", let token = WidgetAccess.token(for: sessionID),
              let origin = Bundle.main.object(forInfoDictionaryKey: "FLOATING_BRAIN_API_URL") as? String,
              let url = URL(string: origin), url.scheme == "https", url.host != nil else { return false }
        var request = URLRequest(url: url.appendingPathComponent("v1/reminders/complete"), timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(["externalId": task.id])
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return (200...299).contains(http.statusCode)
    }
}
