import AppIntents
import Combine
import Foundation

enum SyncIntentError: LocalizedError, Equatable {
    case notConfigured
    case tooLong
    case emptyTask

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            "Floating Brain sync is not configured yet."
        case .tooLong: "Task titles can contain up to 500 characters."
        case .emptyTask:
            "Tell me what task to add."
        }
    }
}

actor SyncIntentHandler {
    static let shared = SyncIntentHandler()
    private var operation: (@Sendable () async throws -> Void)?

    func register(operation: @escaping @Sendable () async throws -> Void) {
        self.operation = operation
    }

    func clear() {
        operation = nil
    }

    func run() async throws {
        guard let operation else { throw SyncIntentError.notConfigured }
        try await operation()
    }
}

struct SyncFloatingBrainIntent: AppIntent {
    static let title: LocalizedStringResource = "Sync Floating Brain"
    static let description = IntentDescription("Synchronize reminders from the Floating Brain list.")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        try await SyncIntentHandler.shared.run()
        return .result()
    }
}

struct AddFloatingBrainTaskIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Floating Brain Task"
    static let description = IntentDescription("Save a task to Floating Brain for the next sync.")
    static var openAppWhenRun: Bool = false

    @Parameter(
        title: "Task",
        requestValueDialog: "What task should I add?"
    )
    var task: String

    func perform() async throws -> some IntentResult {
        let trimmedTask = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTask.isEmpty else {
            throw SyncIntentError.emptyTask
        }

        guard let inbox = SharedDropInbox.shared, let owner = inbox.activeOwner else {
            throw SyncIntentError.notConfigured
        }
        guard trimmedTask.unicodeScalars.count <= 500 else { throw SyncIntentError.tooLong }
        try inbox.enqueue(CapturedTask(text: trimmedTask), destination: .task, owner: owner)
        return .result(dialog: "Queued the task for your next visit to Floating Brain.")
    }
}

// Keep a cold-launch request until SwiftUI becomes active. Never persist it.
@MainActor
final class ThoughtShortcut: ObservableObject {
    static let shared = ThoughtShortcut()
    @Published private(set) var requestedAt: Date?

    func request(now: Date = Date()) { requestedAt = now }

    func consume(signedIn: Bool, now: Date = Date()) -> Bool {
        guard let requestedAt else { return false }
        self.requestedAt = nil
        return signedIn && (0..<10).contains(now.timeIntervalSince(requestedAt))
    }
}

struct CaptureThoughtIntent: AppIntent {
    static let title: LocalizedStringResource = "Capture Thought"
    static let description = IntentDescription("Open a private thought in Floating Brain. Tap Speak to dictate or type a note.")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        ThoughtShortcut.shared.request()
        return .result()
    }
}

struct FloatingBrainShortcuts: AppShortcutsProvider {
    @AppShortcutsBuilder
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: CaptureThoughtIntent(),
            phrases: ["Capture a thought in \(.applicationName)"],
            shortTitle: "Capture Thought",
            systemImageName: "lightbulb"
        )
        AppShortcut(
            intent: AddFloatingBrainTaskIntent(),
            phrases: [
                "Add a task to \(.applicationName)",
                "Remember this with \(.applicationName)"
            ],
            shortTitle: "Add Task",
            systemImageName: "brain.head.profile"
        )
        AppShortcut(
            intent: SyncFloatingBrainIntent(),
            phrases: ["Sync \(.applicationName)"],
            shortTitle: "Sync",
            systemImageName: "arrow.triangle.2.circlepath"
        )
    }
}
