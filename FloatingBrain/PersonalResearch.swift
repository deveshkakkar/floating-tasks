import Foundation
import SwiftUI

struct ResearchPreferences: Codable, Equatable {
    var enabled = false
    var dailyBudget = 3
    var paused = false
    var effectiveBudget: Int { min(max(dailyBudget, 0), 10) }
}

struct InterestTheme: Codable, Equatable, Identifiable {
    let id: UUID
    let name: String
    let thoughtIDs: [UUID]
    let dates: [Date]
    let createdAt: Date
    var dismissed = false
}

struct ResearchState: Codable, Equatable {
    var preferences = ResearchPreferences()
    var ledgerDay = ""
    var reviewed = Set<UUID>()
    var dismissed = Set<UUID>()
    var tracked = Set<String>()
    var hiddenThemes = Set<String>()
    var usedToday: Int { reviewed.count }
    var themes: [InterestTheme] = []
    mutating func resetIfNeeded(day: String) { if ledgerDay != day { ledgerDay = day; reviewed.removeAll() } }
    mutating func admit(_ candidates: [ResearchInsight], day: String) -> [ResearchInsight] {
        resetIfNeeded(day: day)
        guard preferences.enabled, !preferences.paused else { return [] }
        var selected: [ResearchInsight] = []
        for item in candidates where !dismissed.contains(item.thoughtID) {
            guard reviewed.contains(item.thoughtID) || remainingToday > 0 else { continue }
            reviewed.insert(item.thoughtID)
            selected.append(item)
        }
        return selected
    }
    var remainingToday: Int { max(0, preferences.effectiveBudget - usedToday) }
}

struct ResearchInsight: Codable, Equatable, Identifiable {
    let id: UUID
    let thoughtID: UUID
    let title: String
    let summary: String
    let evidence: String
    let createdAt: Date
    var dismissed = false
    init(id: UUID = UUID(), thoughtID: UUID, title: String, summary: String, evidence: String,
         createdAt: Date = Date(), dismissed: Bool = false) {
        self.id = id; self.thoughtID = thoughtID; self.title = title; self.summary = summary
        self.evidence = evidence; self.createdAt = createdAt; self.dismissed = dismissed
    }
}

final class PersonalResearchStore {
    let file: URL
    init(owner: UUID, directory: URL = .applicationSupportDirectory) { file = directory.appendingPathComponent("research-" + owner.uuidString + ".json") }
    func read() throws -> ResearchState {
        do { return try JSONDecoder().decode(ResearchState.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { return ResearchState() }
    }
    func write(_ state: ResearchState) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: file, options: [.atomic, .completeFileProtection])
    }
}

enum PersonalResearch {
    static func insight(for thought: ThoughtRecord, preferences: ResearchPreferences = ResearchPreferences(), now: Date = Date()) -> ResearchInsight? {
        guard preferences.enabled, !preferences.paused, preferences.effectiveBudget > 0,
              thought.isPrivate != true, thought.taskCreatedAt == nil, thought.pendingTaskTitle == nil, thought.returnDismissed != true,
              (thought.returnAfter ?? .distantPast) <= now,
              thought.text.trimmingCharacters(in: .whitespacesAndNewlines).count >= 12 else { return nil }
        let title = thought.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let evidence = thought.followUps.last?.text ?? title
        let summary = thought.followUps.isEmpty ? "Saved locally. Add a follow-up thought when you learn something new." :
            "This idea has \(thought.followUps.count) dated follow-up\(thought.followUps.count == 1 ? "" : "s"). Review the original and the newest note together."
        return ResearchInsight(id: thought.id, thoughtID: thought.id, title: title, summary: summary, evidence: evidence, createdAt: thought.followUps.last?.createdAt ?? thought.capturedAt)
    }
    static func insights(for thoughts: [ThoughtRecord], preferences: ResearchPreferences = ResearchPreferences(), now: Date = Date()) -> [ResearchInsight] {
        guard preferences.enabled, !preferences.paused else { return [] }
        var seen = Set<UUID>()
        return thoughts.compactMap { t in guard seen.insert(t.id).inserted else { return nil }; return insight(for: t, preferences: preferences, now: now) }.prefix(preferences.effectiveBudget).map { $0 }
    }
    static func themes(for thoughts: [ThoughtRecord], now: Date = Date()) -> [InterestTheme] {
        var mentions: [String: [(UUID, Date)]] = [:]
        for t in thoughts where t.isPrivate != true && t.taskCreatedAt == nil && t.pendingTaskTitle == nil && t.returnDismissed != true {
            for word in ThoughtRecord.words(t.text).terms { mentions[word, default: []].append((t.id, t.capturedAt)) }
        }
        return mentions.compactMap { word, refs in
            let unique = Dictionary(grouping: refs, by: { $0.0 }).values.map { $0[0] }
            guard unique.count >= 2 else { return nil }
            return InterestTheme(id: UUID(), name: word.capitalized, thoughtIDs: unique.map(\.0), dates: unique.map(\.1), createdAt: now)
        }.sorted { ($0.dates.max() ?? .distantPast) > ($1.dates.max() ?? .distantPast) }
    }
}

@MainActor
struct ResearchView: View {
    @ObservedObject var viewModel: DashboardViewModel
    let thought: ThoughtRecord

    var body: some View {
        InsightsView(viewModel: viewModel, focus: thought.id)
    }
}

@MainActor
struct InsightsView: View {
    @ObservedObject var viewModel: DashboardViewModel
    var focus: UUID? = nil
    @State private var state = ResearchState()
    @State private var insights = [ResearchInsight]()
    @State private var themes = [InterestTheme]()
    @State private var failure = false
    @State private var revision = 0

    private func preference<T>(_ key: WritableKeyPath<ResearchPreferences,T>) -> Binding<T> {
        Binding(get: { state.preferences[keyPath: key] }, set: { newValue in
            change { $0.preferences[keyPath: key] = newValue }
        })
    }

    private func change(_ edit: (inout ResearchState) -> Void) {
        guard let owner = viewModel.memoryOwner else { return }
        do {
            let store = PersonalResearchStore(owner: owner)
            var fresh = try store.read()
            edit(&fresh)
            try store.write(fresh)
            state = fresh
            revision += 1
        } catch { failure = true }
    }

    var body: some View {
        List {
            Section {
                Toggle("Explore local notes", isOn: preference(\.enabled))
                Toggle("Pause insights", isOn: preference(\.paused))
                Stepper("New insights per day: \(state.preferences.dailyBudget)",
                        value: preference(\.dailyBudget), in: 0...10)
                Text("\(state.usedToday) reviewed today · No paid requests")
                if viewModel.memoryPreferences.pauseMatching { Text("Automatic matching is paused in Activity.") }
            } footer: {
                Text("Questions, follow-ups and repeated topics get priority. These are prompts from your notes. No outside sources are checked.")
            }
            if failure { Text("Couldn’t access your preferences. Unlock the device and retry.") }
            if state.preferences.enabled && !state.preferences.paused && !viewModel.memoryPreferences.pauseMatching {
                Section("Ideas to explore") {
                    if insights.isEmpty { Text("No eligible insights within today’s limit.") }
                    ForEach(insights) { item in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(item.title).font(.headline)
                            Text(item.summary)
                            Text(item.evidence)
                            Text(item.createdAt.formatted()).font(.caption)
                            Button("Dismiss") { change { $0.dismissed.insert(item.thoughtID) } }
                        }.buttonStyle(.borderless)
                    }
                }
                Section("Recurring interests") {
                    ForEach(themes.filter { !state.hiddenThemes.contains($0.name) }.prefix(10)) { theme in
                        DisclosureGroup(theme.name) {
                            ForEach(theme.thoughtIDs, id: \.self) { id in
                                if let note = viewModel.thoughts?.first(where: { $0.id == id && $0.isPrivate != true }) {
                                    Text(note.text)
                                    Text(note.capturedAt.formatted()).font(.caption)
                                }
                            }
                            if state.tracked.contains(theme.name) {
                                Button("Stop tracking") { change { $0.tracked.remove(theme.name) } }
                            } else {
                                Button("Track this interest") { change { $0.tracked.insert(theme.name) } }
                            }
                            Button("Hide this interest") {
                                change { $0.hiddenThemes.insert(theme.name); $0.tracked.remove(theme.name) }
                            }
                        }.buttonStyle(.borderless)
                    }
                }
                Button("Reset dismissals") {
                    change { $0.hiddenThemes.removeAll(); $0.dismissed.removeAll() }
                }
            }
        }
        .navigationTitle("Local insights")
        .task(id: revision) { await refresh() }
    }

    private func refresh() async {
        insights = []
        themes = []
        guard let owner = viewModel.memoryOwner else { return }
        let store = PersonalResearchStore(owner: owner)
        do {
            state = try store.read()
            failure = false
            guard state.preferences.enabled, !state.preferences.paused,
                  !viewModel.memoryPreferences.pauseMatching else { return }
            await viewModel.loadThoughtsIfNeeded()
            guard owner == viewModel.memoryOwner, let notes = viewModel.thoughts else { return }
            let preferences = state.preferences
            let source = focus
            let work = Task.detached(priority: .utility) {
                let found = PersonalResearch.themes(for: notes)
                let recurring = Set(found.flatMap(\.thoughtIDs))
                let results = notes.compactMap { note -> ResearchInsight? in
                    guard !Task.isCancelled, source == nil || note.id == source,
                          source != nil || note.text.contains("?") || !note.followUps.isEmpty || recurring.contains(note.id)
                    else { return nil }
                    return PersonalResearch.insight(for: note, preferences: preferences)
                }
                return (found, results)
            }
            let (found, results) = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            try Task.checkCancellation()
            guard owner == viewModel.memoryOwner, !viewModel.memoryPreferences.pauseMatching else { return }
            var latest = try store.read()
            guard latest.preferences == preferences else { return }
            let day = String(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970)
            let admitted = latest.admit(results, day: day)
            try store.write(latest)
            state = latest
            insights = admitted
            themes = found.sorted { latest.tracked.contains($0.name) && !latest.tracked.contains($1.name) }
        } catch is CancellationError { return }
        catch { failure = true }
    }
}
