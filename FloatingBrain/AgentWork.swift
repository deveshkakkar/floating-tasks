import Foundation
import CryptoKit
import SwiftUI

struct AgentWorkItem: Decodable, Identifiable, Equatable {
    let id: UUID
    let kind: String
    let status: String
    let integrationId: String?
    let title: String
    let createdAt: Date?
    let externalId: String?
    let modifiedAt: String?
    let autoComplete: Bool?
    let result: String?
    let source: String?
    let reportedAt: Date?
    let validUntil: Double?
}

struct AgentWorkList: Decodable {
    let items: [AgentWorkItem]
    let nextCursor: String?
}

private struct AgentActivePage: Decodable {
    let items: [AgentActiveTask]
    let nextCursor: String?
}

private struct AgentActiveTask: Decodable {
    let externalId: String
    let text: String
    let modifiedAt: String?
    let source: String?
    let recurrence: RecurrenceRule?
    let completed: Bool

    var eligible: Bool {
        !completed && recurrence == nil && modifiedAt != nil &&
            ["AI", "PHOTON", "SHARE_EXTENSION"].contains(source ?? "")
    }
}

struct AgentWorkDecision: Encodable, Equatable {
    let action: String
    let id: UUID
    let kind: String?
    let integrationId: String?
    let title: String?
    let externalId: String?
    let modifiedAt: String?
    let autoComplete: Bool?

    var dailyLimit: Int? = nil
    var sourceRevision: String? = nil

    static func revision(of thought: ThoughtRecord) -> String {
        // Only a pseudonymous fingerprint goes to the server. Bind to original and follow-up IDs.
        let identity = ([thought.id] + thought.followUps.map(\.id)).map(\.uuidString).joined(separator: "|")
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func cancel(_ id: UUID) -> Self {
        Self(action: "cancel", id: id, kind: nil, integrationId: nil, title: nil,
             externalId: nil, modifiedAt: nil, autoComplete: nil)
    }
}

@MainActor
struct AgentWorkView: View {
    @ObservedObject var viewModel: DashboardViewModel
    let prefillTitle: String?
    let sourceThoughtID: UUID?
    @State private var items: [AgentWorkItem] = []
    @State private var integrations: [Integration] = []
    @State private var integrationID = ""
    @State private var tasks: [AgentActiveTask] = []
    @State private var selectedTaskID = ""
    @State private var title: String
    @State private var kind = "research"
    @State private var autoComplete = false
    @State private var busy = false
    @State private var message: String?
    @State private var researchLimit = 0
    @State private var requestID = UUID()
    @State private var review: AgentWorkDecision?
    @State private var showingReview = false
    @State private var submitted = false

    init(viewModel: DashboardViewModel, prefillTitle: String? = nil, sourceThoughtID: UUID? = nil) {
        self.viewModel = viewModel
        self.prefillTitle = prefillTitle
        self.sourceThoughtID = sourceThoughtID
        _title = State(initialValue: prefillTitle ?? "")
    }

    private var eligible: [Integration] {
        integrations.filter { $0.status == "ACTIVE" && $0.expiresAt > Date() && $0.scopes == ["work:" + kind] }
    }

    private var selected: AgentActiveTask? {
        kind == "outcome" ? tasks.first { $0.externalId == selectedTaskID } : nil
    }

    private var decision: AgentWorkDecision? {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.unicodeScalars.count <= 500,
              eligible.contains(where: { $0.id == integrationID }),
              kind != "outcome" || selected != nil else { return nil }
        var fingerprint: String?
        if let sourceThoughtID {
            guard let source = viewModel.thoughts?.first(where: { $0.id == sourceThoughtID }),
                  source.isPrivate != true, source.text == prefillTitle else { return nil }
            fingerprint = AgentWorkDecision.revision(of: source)
        }
        guard kind != "research" || (researchLimit > 0 && !viewModel.memoryPreferences.pauseMatching) else { return nil }
        return AgentWorkDecision(action: "approve", id: requestID, kind: kind, integrationId: integrationID,
                                 title: clean, externalId: selected?.externalId, modifiedAt: selected?.modifiedAt,
                                 autoComplete: kind == "outcome" && autoComplete, dailyLimit: kind == "research" ? researchLimit : nil, sourceRevision: fingerprint)
    }

    var body: some View {
        List {
            Section("New request") {
                if sourceThoughtID == nil {
                    Picker("Purpose", selection: $kind) {
                        Text("Research").tag("research")
                        Text("Verify an outcome").tag("outcome")
                    }.onChange(of: kind) { _, _ in integrationID = ""; autoComplete = false }
                }
                TextField("What should the agent check?", text: $title, axis: .vertical)
                Picker("Agent", selection: $integrationID) {
                    Text("Choose a connection").tag("")
                    ForEach(eligible) { agent in Text(agent.name).tag(agent.id) }
                }
                if eligible.isEmpty {
                    Text("Create a dedicated connection for this purpose in Settings → Integrations.").font(.footnote)
                }
                if kind == "research" {
                    Stepper("Request limit today (UTC): \(researchLimit)", value: $researchLimit, in: 0...10)
                    Text("Zero disables sharing. Each approval counts toward this limit. No spending authorized.")
                        .font(.footnote)
                    if viewModel.memoryPreferences.pauseMatching {
                        Text("Research is paused in Activity.")
                    }
                }
                if kind == "outcome" {
                    Picker("Cloud task", selection: $selectedTaskID) {
                        Text("Choose a task").tag("")
                        ForEach(tasks, id: \.externalId) { task in Text(task.text).tag(task.externalId) }
                    }
                    Toggle("Complete on a full report from this agent", isOn: $autoComplete)
                }
                Text("The chosen agent can read the approved text for 24 hours. Remove private details first. This grants no permission to spend money or contact anyone.").font(.footnote)
            }.disabled(submitted)
            if let message { Text(message) }
            if busy { ProgressView() }
            Button(submitted ? "Retry this request" : "Review request") {
                review = decision
                showingReview = review != nil
            }.disabled(decision == nil || busy)
            if submitted {
                Button("Start a different request") { reset() }
            }
            Button("Refresh") { Task { await load() } }
            Section("Evidence and requests") {
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.title).font(.headline)
                        Text((item.status == "APPROVED" && (item.validUntil ?? .infinity) <= Date().timeIntervalSince1970 ? "Expired" : item.status.capitalized) + " · " + (integrations.first { $0.id == item.integrationId }?.name ?? "Former connection"))
                        if let date = item.reportedAt ?? item.createdAt { Text(date.formatted()).font(.caption) }
                        if let source = item.source { Text(source).font(.caption) }
                        if let result = item.result { Text(result).textSelection(.enabled) }
                        if item.status == "APPROVED" {
                            Button("Cancel request", role: .destructive) { Task { await send(.cancel(item.id)) } }
                        } else if item.status == "COMPLETED" {
                            Button("Undo this completion") { Task { await undo(item) } }
                        }
                    }.buttonStyle(.borderless)
                }
            }
        }
        .disabled(busy)
        .navigationTitle("Agent work")
        .task { await load() }
        .confirmationDialog("Share this request?", isPresented: $showingReview, titleVisibility: .visible) {
            Button("Approve for this agent") {
                guard let review, review == decision else { message = "Review the changed request again."; return }
                Task { await send(review) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text([eligible.first { $0.id == integrationID }?.name, review?.title, selected?.text,
                  review?.autoComplete == true ? "Full reports will complete this task." : "Review results manually."].compactMap { $0 }.joined(separator: "\n"))
        }
    }

    private func undo(_ item: AgentWorkItem) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        await viewModel.loadHistory()
        guard viewModel.historyError == nil, let timestamp = item.reportedAt,
              let row = viewModel.completedTasks.first(where: {
                  $0.id == item.externalId && $0.canUndo && $0.completedAt == timestamp
              }) else { message = "This completion is no longer available to undo."; return }
        await viewModel.undoCompletion(row)
        message = viewModel.historyError ?? "Task reopened. The original report remains in history."
    }

    private func send(_ proposal: AgentWorkDecision) async {
        guard !busy else { return }
        busy = true
        do {
            if proposal.action == "approve" {
                guard proposal == decision else { busy = false; return }
                submitted = true
            }
            let response: TaskManagementResponse = try await viewModel.ownerRequest("work", body: JSONEncoder().encode(proposal))
            guard response.ok else { throw ReminderSyncAPIError.invalidResponse }
            if proposal.action == "approve" { reset() }
            busy = false
            await load()
        } catch {
            busy = false
            message = "Result unconfirmed. Refresh before retrying."
        }
    }

    private func reset() {
        requestID = UUID()
        submitted = false
        title = ""
        autoComplete = false
        selectedTaskID = ""
    }

    private func load() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let list: IntegrationList = try await viewModel.ownerRequest("integrations")
            integrations = list.items
            var cursor: String?
            var seen = Set<String>()
            var rows = [AgentWorkItem]()
            repeat {
                let page: AgentWorkList = try await viewModel.ownerRequest("work", cursor: cursor)
                rows.append(contentsOf: page.items)
                cursor = page.nextCursor
                if let cursor, !seen.insert(cursor).inserted { throw ReminderSyncAPIError.invalidResponse }
            } while cursor != nil
            items = rows.sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
            if items.contains(where: { $0.id == requestID }) { reset() }
            seen.removeAll()
            var available = [AgentActiveTask]()
            if integrations.contains(where: { $0.scopes == ["work:outcome"] }) {
                repeat {
                    let page: AgentActivePage = try await viewModel.ownerRequest("reminders/active", cursor: cursor)
                    available.append(contentsOf: page.items.filter(\.eligible))
                    cursor = page.nextCursor
                    if let cursor, !seen.insert(cursor).inserted { throw ReminderSyncAPIError.invalidResponse }
                } while cursor != nil
            }
            tasks = available
            message = nil
        } catch {
            message = "Couldn’t load agent work. Try again."
        }
    }
}
