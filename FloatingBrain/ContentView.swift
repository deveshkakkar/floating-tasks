import SwiftUI
import AVFAudio
import UniformTypeIdentifiers

@MainActor
struct ContentView: View {
    @StateObject private var viewModel: DashboardViewModel

    @MainActor
    init(viewModel: DashboardViewModel? = nil) {
        _viewModel = StateObject(wrappedValue: viewModel ?? DashboardViewModel())
    }

    @State private var adding = false
    @State private var openedMemory: ThoughtRecord?
    @State private var editingToday = false
    @State private var reviewing = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if viewModel.state.authentication == .signedIn {
                        HStack {
                            #if canImport(TinyASR)
                            Button { captureMode = .voice } label: {
                                Label("Speak", systemImage: "mic.fill")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.borderedProminent)
                            #endif
                            Button { captureMode = .text } label: {
                                Label("Type a thought", systemImage: "square.and.pencil")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                            .buttonStyle(.bordered)
                        }
                        today
                        if let item = viewModel.rediscovery {
                            TimelineView(.periodic(from: .now, by: 60)) { context in
                                if viewModel.memoryPreferences.mayPresent(at: context.date) {
                                    RediscoveryView(item: item, viewModel: viewModel, opened: $openedMemory)
                                }
                            }
                        }
                    } else if viewModel.state.authentication == .signedOut {
                        Horizon().frame(width: 170, height: 124)
                        Text("Connect to see today’s tasks")
                            .font(.system(.largeTitle, design: .serif))
                        Text("Sign in to Floating Brain. Apple Reminders is optional.")
                        Button("Sign In") { Task { await viewModel.signIn() } }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                    } else {
                        Text(viewModel.state.authentication == .restoring
                             ? "Unlock your phone to restore your session."
                             : "Couldn’t read your saved sign-in from Keychain.")
                        Button("Retry") { Task { await viewModel.refreshReminderStatus() } }
                    }
                    if let error = viewModel.authenticationError {
                        MessageBanner(text: error, symbol: "lock.trianglebadge.exclamationmark.fill", tint: FloatingBrainPalette.danger)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
            }
            .safeAreaInset(edge: .bottom) {
                if viewModel.state.authentication == .signedIn {
                    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
                    layout {
                        NavigationLink { AllTasksView(viewModel: viewModel) } label: {
                            HStack { Text("All tasks"); Image(systemName: "chevron.right").font(.caption) }
                                .frame(minHeight: 44)
                        }
                        NavigationLink { BrainView(viewModel: viewModel) } label: {
                            HStack { Text("Brain"); Image(systemName: "book.closed").font(.caption) }
                                .frame(minHeight: 44)
                        }
                        if !typeSize.isAccessibilitySize { Spacer() }
                        Button { viewModel.clearCaptureFeedback(); adding = true } label: { Label("Add task", systemImage: "plus") }
                            .buttonStyle(.borderedProminent)
                            .buttonBorderShape(.capsule)
                            .controlSize(.large)
                    }
                    .font(.headline)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .background(FloatingBrainPalette.paper)
                }
            }
            .background(FloatingBrainPalette.paper.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if viewModel.state.authentication == .signedIn {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Edit Today") { editingToday = true }
                            .disabled(viewModel.snapshot == nil)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        NavigationLink { MemoryActivityView(viewModel: viewModel) } label: {
                            Label("Activity", systemImage: "waveform.path.ecg")
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        NavigationLink { settings } label: {
                            Label("Settings", systemImage: "slider.horizontal.3")
                        }
                    }
                }
            }
            .sheet(isPresented: $adding) {
                AddReminderView(viewModel: viewModel).presentationDetents([.medium, .large])
            }
            .sheet(item: $captureMode) { mode in
                ThoughtCaptureView(viewModel: viewModel, startSpeaking: mode == .voice)
                    .presentationDetents([.medium, .large])
            }
            .sheet(item: $openedMemory) { note in ThoughtDetailView(viewModel: viewModel, thought: note) }
            .sheet(isPresented: $editingToday) {
                TodayEditor(viewModel: viewModel)
            }
            .sheet(isPresented: $reviewing) {
                SuggestionReview(viewModel: viewModel)
                    .presentationDetents([.medium, .large])
            }
            .task(id: phase) {
                if phase == .active {
                    await viewModel.importShares()
                    viewModel.refreshRediscovery()
                    await viewModel.refreshSuggestions()
                }
            }
            .task {
                CaptureInbox.quarantineLegacy()
                await SyncIntentHandler.shared.register {
                    await viewModel.syncNow()
                }
            }
        }
        .tint(FloatingBrainPalette.brandPrimary)
        .id(viewModel.state.authentication)
        .onChange(of: shortcut.requestedAt, initial: true) { _, _ in presentShortcut() }
        .onChange(of: phase) { _, _ in presentShortcut() }
        .onChange(of: viewModel.state.authentication) { _, _ in captureMode = nil; openedMemory = nil }
    }

    private enum CaptureMode: Int, Identifiable {
        case text, voice
        var id: Int { rawValue }
    }
    @State private var captureMode: CaptureMode?
    @ObservedObject private var shortcut = ThoughtShortcut.shared

    private func presentShortcut() {
        guard phase == .active,
              shortcut.consume(signedIn: viewModel.state.authentication == .signedIn),
              !adding, !editingToday, !reviewing, captureMode == nil else { return }
        captureMode = .text
    }

    private var settings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                accountCard
                Toggle(isOn: Binding(
                    get: { viewModel.reminderEnabled },
                    set: { viewModel.setReminderEnabled($0) }
                )) {
                    Label("Daily reminder", systemImage: "bell")
                }
                .task { await viewModel.refreshReminderPreference() }
                DatePicker("Reminder time", selection: Binding(
                    get: {
                        let minutes = viewModel.reminderTimeMinutes
                        return Calendar.current.date(bySettingHour: minutes / 60,
                                                     minute: minutes % 60,
                                                     second: 0,
                                                     of: Date()) ?? Date()
                    },
                    set: { date in
                        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                        viewModel.setReminderTime((parts.hour ?? 8) * 60 + (parts.minute ?? 0))
                    }
                ), displayedComponents: .hourAndMinute)
                .disabled(!viewModel.reminderEnabled)
                if let status = viewModel.notificationStatus {
                    Text(status).font(.footnote)
                }
                if viewModel.state.remindersPermission == .authorized {
                    syncCard
                } else if viewModel.state.remindersPermission == .notDetermined {
                    Button("Connect Apple Reminders (optional)") {
                        Task { await viewModel.requestReminderAccess() }
                    }
                } else {
                    Link("Manage Reminders access", destination: URL(string: UIApplication.openSettingsURLString)!)
                }
                NavigationLink { IntegrationsView(viewModel: viewModel) } label: {
                    Label("Integrations", systemImage: "key")
                }
                NavigationLink { ExportTasksView(viewModel: viewModel) } label: {
                    Label("Export my data", systemImage: "square.and.arrow.up")
                }
                NavigationLink { AccountRemovalView(viewModel: viewModel) } label: {
                    Label("Delete account", systemImage: "trash").foregroundStyle(.red)
                }
                NavigationLink { DebugInfoView(viewModel: viewModel) } label: {
                    Label("Diagnostics", systemImage: "stethoscope")
                }
            }
            .padding()
        }
        .navigationTitle("Settings")
        .background(FloatingBrainPalette.canvas)
    }

    private var syncCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: resultIcon)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(resultTint)
                    .frame(width: 34, height: 34)
                    .background(resultTint.opacity(0.12), in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text(viewModel.isSyncing ? "Syncing your reminders" : viewModel.state.result.title)
                        .font(.headline)
                    if case let .failed(message) = viewModel.state.result {
                        Text(message)
                            .font(.subheadline)
                            .foregroundStyle(FloatingBrainPalette.inkSecondary)
                    } else if !viewModel.isSyncing {
                        Text("Sync this Apple Reminders list with Floating Brain.")
                            .font(.subheadline)
                            .foregroundStyle(FloatingBrainPalette.inkSecondary)
                    }
                }
            }

            if viewModel.isSyncing {
                ProgressView()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button {
                Task { await viewModel.syncNow() }
            } label: {
                Label(viewModel.isSyncing ? "Syncing…" : "Sync Now", systemImage: "arrow.triangle.2.circlepath")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!viewModel.state.canSync || viewModel.isSyncing)

            if viewModel.canOfferForegroundSync {
                Toggle("Sync while the app is open", isOn: Binding(
                    get: { viewModel.foregroundSyncEnabled },
                    set: { viewModel.setForegroundSyncEnabled($0) }
                ))
                Text("On return and after edits, send the Floating Brain list and completed reminder text to your cloud. Three syncs missing an Apple reminder can archive it. Background refresh is separate.")
                    .font(.footnote)
                    .foregroundStyle(FloatingBrainPalette.inkSecondary)
            }

        }
        .cardSurface()
    }

    @ViewBuilder private var today: some View {
        Text(Date.now, format: .dateTime.weekday(.wide).month(.wide).day())
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Today").font(.system(.largeTitle, design: .serif)).accessibilityAddTraits(.isHeader)
                if let snapshot = viewModel.snapshot {
                    if !snapshot.tasks.isEmpty && snapshot.tasks.allSatisfy(\.completed) {
                        Text("Done for today").foregroundStyle(FloatingBrainPalette.success)
                    }
                    Text("Updated \(snapshot.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                    if viewModel.reminderError != nil {
                        Text("Selection from \(snapshot.selectionDate)").font(.caption)
                    }
                }
            }
            Spacer()
            if !typeSize.isAccessibilitySize { Horizon().frame(width: 134, height: 98) }
        }
        if let error = viewModel.reminderError {
            Text(error).foregroundStyle(FloatingBrainPalette.danger)
            Button("Retry") { Task { await viewModel.refreshReminderStatus() } }
        }
        VStack(spacing: 0) {
            Divider().overlay(FloatingBrainPalette.ink)
            ForEach(viewModel.dailyTasks) { task in
                let canUndo = task.completed && !task.pinned && task.source != "APPLE_REMINDERS"
                Button {
                    Task {
                        if task.completed { await viewModel.undoDailyTask(task) }
                        else { await viewModel.completeDailyTask(task) }
                    }
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: task.completed ? "checkmark.circle.fill" : "circle")
                            .font(.title).foregroundStyle(task.completed ? FloatingBrainPalette.success : FloatingBrainPalette.inkSecondary)
                        VStack(alignment: .leading, spacing: 4) {
                            if task.pinned { Label("Daily", systemImage: "pin.fill").font(.caption) }
                            Text(task.text).font(.title3).strikethrough(task.completed)
                                .foregroundStyle(task.completed ? FloatingBrainPalette.inkSecondary : FloatingBrainPalette.ink)
                            if let reason = task.reason, !task.completed, reason != "Daily rotation" {
                                Text(verbatim: reason).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        if viewModel.undoingID == task.id {
                            ProgressView()
                        } else if canUndo {
                            Text("Undo").font(.callout.weight(.medium)).foregroundStyle(Color.accentColor)
                        } else if task.completed && task.source == "APPLE_REMINDERS" {
                            Text("Reopen in Reminders").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 14).frame(minHeight: 78).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(task.completed && (!canUndo || viewModel.loadingHistory || viewModel.undoingID != nil))
                .accessibilityLabel(canUndo ? "Undo completion of \(task.text)" : task.completed ? "Completed \(task.text)" : "Finish \(task.text)")
                .accessibilityHint(task.completed ? "" : task.reason ?? "")
                if let error = viewModel.completionErrors[task.id] {
                    Text(error).foregroundStyle(FloatingBrainPalette.danger)
                }
                Divider()
            }
        }
        if !viewModel.suggestions.isEmpty {
            Button { reviewing = true } label: {
                HStack {
                    Image(systemName: "envelope")
                    Text(viewModel.suggestions.count == 1 ? "Review 1 suggestion" : "Review \(viewModel.suggestions.count) suggestions")
                    Spacer()
                    Image(systemName: "chevron.right")
                }
                .frame(minHeight: 44)
            }
        }
        CaptureFeedback(viewModel: viewModel)
        if viewModel.dailyTasks.isEmpty {
            if viewModel.isLoadingReminders { ProgressView("Loading tasks…") }
            else if viewModel.snapshot != nil { Text("Use Edit Today to choose your tasks or let the app pick for you.") }
        }
    }

    private var accountCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Account", systemImage: "person.crop.circle")
                .font(.headline)
            Text(viewModel.state.authentication == .signedIn ? "Your account is securely connected." : "Sign in to see your tasks. Apple Reminders is optional.")
                .font(.subheadline)
                .foregroundStyle(FloatingBrainPalette.inkSecondary)
            if viewModel.state.authentication == .signedIn {
                Button("Sign Out", role: .destructive) {
                    viewModel.signOut()
                }
                .frame(maxWidth: .infinity)
                .buttonStyle(.bordered)
            } else {
                Button {
                    Task { await viewModel.signIn() }
                } label: {
                    Label("Sign In", systemImage: "person.badge.key.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
        .cardSurface()
    }

    private var resultIcon: String {
        if viewModel.isSyncing { return "arrow.triangle.2.circlepath" }
        switch viewModel.state.result {
        case .never: return "clock"
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var resultTint: Color {
        if viewModel.isSyncing { return FloatingBrainPalette.info }
        switch viewModel.state.result {
        case .never: return FloatingBrainPalette.inkSecondary
        case .succeeded: return FloatingBrainPalette.success
        case .failed: return FloatingBrainPalette.danger
        }
    }
}

private struct Horizon: View {
    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 150, y: size.height / 112)
            context.fill(Path(ellipseIn: CGRect(x: 65, y: 26, width: 70, height: 70)), with: .color(Color(red: 1, green: 0.81, blue: 0.51)))
            var hills = Path()
            hills.move(to: CGPoint(x: 0, y: 99))
            hills.addQuadCurve(to: CGPoint(x: 83, y: 79), control: CGPoint(x: 48, y: 53))
            hills.addLine(to: CGPoint(x: 150, y: 99))
            context.fill(hills, with: .color(.indigo.opacity(0.25)))
            var ridge = Path()
            ridge.move(to: CGPoint(x: 30, y: 99))
            ridge.addCurve(to: CGPoint(x: 150, y: 70), control1: CGPoint(x: 72, y: 95), control2: CGPoint(x: 130, y: 57))
            ridge.addLine(to: CGPoint(x: 150, y: 99))
            context.fill(ridge, with: .color(.indigo.opacity(0.8)))
            var trail = Path()
            trail.move(to: CGPoint(x: 9, y: 81))
            trail.addCurve(to: CGPoint(x: 20, y: 52), control1: CGPoint(x: 61, y: 56), control2: CGPoint(x: 26, y: 27))
            trail.addCurve(to: CGPoint(x: 87, y: 24), control1: CGPoint(x: 14, y: 77), control2: CGPoint(x: 64, y: 58))
            context.stroke(trail, with: .color(FloatingBrainPalette.brandPrimary), style: StrokeStyle(lineWidth: 1.6, dash: [3, 4]))
            context.draw(Image(systemName: "paperplane.fill"), at: CGPoint(x: 93, y: 22))
        }
        .foregroundStyle(FloatingBrainPalette.brandPrimary)
        .accessibilityHidden(true)
    }
}

@MainActor
private struct CompletedTasksView: View {
    @ObservedObject var viewModel: DashboardViewModel

    var body: some View {
        List {
            if !viewModel.loadingHistory && viewModel.historyError == nil {
                let week = WeeklyReview(completed: viewModel.completedTasks, active: viewModel.allTasks)
                Section("This week · since \(week.start.formatted(date: .abbreviated, time: .omitted))") {
                    LabeledContent("Completed", value: String(week.completions))
                    if viewModel.allTasksError != nil || viewModel.isLoadingAllTasks {
                        Text("Carryover count unavailable. Pull down to refresh.").font(.caption)
                    } else {
                        LabeledContent("Still open from earlier weeks", value: String(week.carryovers))
                    }
                    if week.missingDates > 0 {
                        Text("Excluded tasks with missing dates: \(week.missingDates)").font(.caption)
                    }
                    Text("Based on synced tasks. Repeated completions count separately.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error = viewModel.historyError {
                Text(error).foregroundStyle(FloatingBrainPalette.danger)
                Button("Retry") { Task { await refresh() } }
            }
            if viewModel.loadingHistory {
                ProgressView("Loading history…")
            } else if viewModel.completedTasks.isEmpty && viewModel.historyError == nil {
                ContentUnavailableView("No completed tasks", systemImage: "checkmark.circle")
            }
            ForEach(viewModel.completedTasks) { task in
                VStack(alignment: .leading, spacing: 6) {
                    Text(task.text ?? "Untitled task")
                    Text(task.sourceName + " · " + (task.completedAt?.formatted(date: .abbreviated, time: .shortened) ?? "Time unavailable"))
                        .font(.caption).foregroundStyle(.secondary)
                    if task.canUndo {
                        Button("Undo completion") { Task { await viewModel.undoCompletion(task) } }
                            .buttonStyle(.borderless)
                            .disabled(viewModel.loadingHistory || viewModel.undoingID != nil)
                            .accessibilityLabel("Undo completion of \(task.text ?? "task")")
                    } else if task.source == "APPLE_REMINDERS" {
                        Text("Reopen in Apple Reminders.").font(.caption)
                    }
                }.padding(.vertical, 4)
            }
        }
        .navigationTitle("Completed tasks")
        .task { await refresh() }
        .refreshable { await refresh() }
    }

    private func refresh() async {
        await viewModel.loadHistory()
        if !Task.isCancelled { await viewModel.loadAllTasks() }
    }
}

@MainActor
private struct SnoozeTaskView: View {
    let task: SyncReminder
    @ObservedObject var viewModel: DashboardViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var date = shortcut(days: 1)
    @State private var saving = false
    @State private var error: String?

    private static func shortcut(days: Int) -> Date {
        let calendar = Calendar.current
        let day = calendar.date(byAdding: .day, value: days, to: Date()) ?? Date()
        return calendar.date(bySettingHour: 8, minute: 0, second: 0, of: day) ?? day
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(task.text) {
                    Button("Tomorrow at 8 AM") { date = Self.shortcut(days: 1) }
                    Button("In a week at 8 AM") { date = Self.shortcut(days: 7) }
                    DatePicker("Until", selection: $date, in: Date()...)
                }
                if let error { Text(error).foregroundStyle(FloatingBrainPalette.danger) }
            }
            .navigationTitle("Snooze task")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Snooze") {
                        saving = true
                        Task {
                            if await viewModel.setSnooze(task, until: date) { dismiss() }
                            else { error = viewModel.allTasksError ?? "Couldn’t snooze this task." }
                            saving = false
                        }
                    }.disabled(date <= Date())
                }
            }
            .disabled(saving)
            .interactiveDismissDisabled(saving)
        }
    }
}

@MainActor
private struct AllTasksView: View {
    @ObservedObject var viewModel: DashboardViewModel
    @State private var query = TaskQuery()
    @State private var isShowingAddReminder = false
    @State private var editingTask: SyncReminder?
    @State private var snoozingTask: SyncReminder?
    @State private var repeatingTask: SyncReminder?
    @State private var deletingTask: SyncReminder?

    var body: some View {
        let matches = query.results(in: viewModel.allTasks)
        List {
            if query != TaskQuery() {
                HStack {
                    Text("\(matches.count) of \(viewModel.allTasks.count)").foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset") { query = TaskQuery() }
                }
            }
            CaptureFeedback(viewModel: viewModel)
            ForEach(matches) { task in
                HStack(spacing: 12) {
                    Button {
                        Task { await viewModel.completeAllTask(task) }
                    } label: {
                        Image(systemName: task.completed ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(task.completed ? FloatingBrainPalette.success : FloatingBrainPalette.taskAccent)
                    }
                    .buttonStyle(.plain)
                    .disabled(task.completed)
                    .accessibilityLabel(task.completed ? "Completed \(task.text)" : "Finish \(task.text)")

                    VStack(alignment: .leading) {
                        Text(task.text)
                            .strikethrough(task.completed)
                            .foregroundStyle(task.completed ? FloatingBrainPalette.inkSecondary : FloatingBrainPalette.ink)
                        if let until = task.snoozedUntil, task.isSnoozed() {
                            Label("Snoozed until \(until.formatted(date: .abbreviated, time: .shortened))", systemImage: "moon")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 6)
                    Spacer(minLength: 0)
                    if task.recurrence != nil {
                        Image(systemName: "repeat").accessibilityLabel("Repeating task")
                    }
                    if task.canManage {
                        Menu {
                            Button("Edit") { editingTask = task }
                            Button("Snooze…") { snoozingTask = task }
                            if task.isSnoozed() {
                                Button("Resume now") { Task { _ = await viewModel.setSnooze(task, until: nil) } }
                            }
                            Button("Repeat…") { repeatingTask = task }
                            Button("Archive") { Task { await viewModel.archiveCloudTask(task) } }
                            Button("Delete", role: .destructive) { deletingTask = task }
                        } label: {
                            Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Manage \(task.text)")
                    }
                }
                if let message = viewModel.completionErrors[task.id] { Text(message).foregroundStyle(FloatingBrainPalette.danger) }
            }

            if let error = viewModel.allTasksError, viewModel.captureMessage == nil {
                Text(error)
                    .foregroundStyle(FloatingBrainPalette.danger)
            }

            if viewModel.isLoadingAllTasks {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
            } else if matches.isEmpty && viewModel.allTasksError == nil {
                if viewModel.allTasks.isEmpty {
                    ContentUnavailableView("No active tasks", systemImage: "checklist")
                } else {
                    ContentUnavailableView("No matching tasks", systemImage: "magnifyingglass",
                        description: Text("Change your search or reset the filters."))
                }
            }
        }
        .searchable(text: $query.text, prompt: "Search tasks")
        .refreshable { await viewModel.loadAllTasks() }
        .navigationTitle("All Tasks")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Sort by", selection: $query.order) {
                        ForEach(TaskQuery.Order.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Deadline", selection: $query.deadline) {
                        ForEach(TaskQuery.Deadline.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Source", selection: $query.source) {
                        ForEach(TaskQuery.Source.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Toggle("Snoozed only", isOn: $query.snoozedOnly)
                    Toggle("High priority only", isOn: $query.highPriority)
                    Button("Reset all") { query = TaskQuery() }
                } label: {
                    Label("Filter and sort", systemImage: "line.3.horizontal.decrease.circle")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    viewModel.clearCaptureFeedback()
                    isShowingAddReminder = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add reminder")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    NavigationLink("Completed tasks") { CompletedTasksView(viewModel: viewModel) }
                    NavigationLink("Archived tasks") { ArchivedTasksView(viewModel: viewModel) }
                } label: {
                    Label("Task history", systemImage: "clock.arrow.circlepath")
                }
            }
        }
        .sheet(isPresented: $isShowingAddReminder) {
            AddReminderView(viewModel: viewModel)
                .presentationDetents([.medium])
        }
        .sheet(item: $snoozingTask) { task in
            SnoozeTaskView(task: task, viewModel: viewModel)
        }
        .sheet(item: $repeatingTask) { task in
            RepeatTaskView(task: task, viewModel: viewModel)
        }
        .sheet(item: $editingTask) { task in
            EditCloudTaskView(task: task, viewModel: viewModel)
        }
        .confirmationDialog("Delete this task?", isPresented: Binding(
            get: { deletingTask != nil }, set: { if !$0 { deletingTask = nil } }
        ), presenting: deletingTask) { task in
            Button("Delete permanently", role: .destructive) {
                Task { await viewModel.deleteCloudTask(task) }
            }
        }
        .task {
            await viewModel.loadAllTasks()
        }
    }
}

@MainActor
private struct ArchivedTasksView: View {
    @ObservedObject var viewModel: DashboardViewModel

    var body: some View {
        List {
            ForEach(viewModel.archivedTasks) { task in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(task.text)
                        Text(task.source ?? "Unknown source")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Restore") { Task { await viewModel.restoreArchivedTask(task) } }
                }
                .padding(.vertical, 4)
            }
            if let error = viewModel.archivedTasksError {
                Text(error).foregroundStyle(FloatingBrainPalette.danger)
            }
        }
        .overlay {
            if viewModel.archivedTasks.isEmpty && !viewModel.isLoadingArchivedTasks && viewModel.archivedTasksError == nil {
                ContentUnavailableView("No archived tasks", systemImage: "archivebox")
            }
        }
        .navigationTitle("Archived Tasks")
        .task { await viewModel.loadArchivedTasks() }
    }
}

@MainActor
private struct EditCloudTaskView: View {
    let task: SyncReminder
    @ObservedObject var viewModel: DashboardViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var saving = false
    @State private var priority: Int
    @State private var hasDeadline: Bool
    @State private var deadline: Date

    init(task: SyncReminder, viewModel: DashboardViewModel) {
        self.task = task
        self.viewModel = viewModel
        _text = State(initialValue: task.text)
        _priority = State(initialValue: task.priority)
        _hasDeadline = State(initialValue: task.dueAt != nil)
        _deadline = State(initialValue: task.dueAt ?? Date())
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Task", text: $text, axis: .vertical).lineLimit(3...6)
                Picker("Priority", selection: $priority) {
                    Text("None").tag(0)
                    Text("Low").tag(9)
                    Text("Medium").tag(5)
                    Text("High").tag(1)
                }
                Toggle("Set a due date", isOn: $hasDeadline)
                if hasDeadline { DatePicker("Due", selection: $deadline) }
                if let error = viewModel.allTasksError { Text(error).foregroundStyle(.red) }
            }
                .interactiveDismissDisabled(saving)
                .navigationTitle("Edit Task")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            saving = true
                            Task {
                                if await viewModel.editCloudTask(task, text: text, priority: priority, dueAt: hasDeadline ? deadline : nil) { dismiss() }
                                saving = false
                            }
                        }.disabled(saving || text.count > 500 || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
        }
    }
}

@MainActor
private struct CaptureFeedback: View {
    @ObservedObject var viewModel: DashboardViewModel

    var body: some View {
        if let message = viewModel.captureMessage {
            HStack {
                Text(message).font(.subheadline)
                if viewModel.allTasksError != nil {
                    Button("Retry refresh") { Task { await viewModel.reloadAfterCapture() } }
                        .disabled(viewModel.isLoadingAllTasks)
                }
                Spacer()
                Button { viewModel.clearCaptureFeedback() } label: {
                    Label("Dismiss", systemImage: "xmark").labelStyle(.iconOnly)
                }
            }
            .buttonStyle(.borderless)
        }
    }
}

@MainActor
private struct BrainView: View {
    @ObservedObject var viewModel: DashboardViewModel
    @State private var selected: ThoughtRecord?
    @State private var query = ""
    @State private var adding = false

    var body: some View {
        let thoughts = viewModel.thoughts ?? []
        let matches = query.isEmpty ? thoughts : thoughts.filter { $0.matches(query) }
        List {
            if let error = viewModel.thoughtError { Text(error) }
            else if viewModel.thoughts == nil { ProgressView("Loading thoughts…") }
            else if thoughts.isEmpty {
                ContentUnavailableView("No thoughts yet", systemImage: "lightbulb",
                                       description: Text("Capture an idea before it disappears."))
            }
            else if matches.isEmpty {
                ContentUnavailableView.search(text: query)
            }
            ForEach(matches) { thought in
                Button {
                    selected = thought
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(thought.text)
                            .foregroundStyle(FloatingBrainPalette.ink)
                            .multilineTextAlignment(.leading)
                        Text(thought.capturedAt.formatted(date: .abbreviated, time: .shortened)
                             + (thought.followUps.isEmpty ? "" : " · \(thought.followUps.count) follow-up(s)"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .task { await viewModel.loadThoughtsIfNeeded() }
        .searchable(text: $query, prompt: "Find thoughts and follow-ups")
        .navigationTitle("Brain")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { adding = true } label: { Label("Capture thought", systemImage: "lightbulb") }
            }
        }
        .sheet(isPresented: $adding) {
            ThoughtCaptureView(viewModel: viewModel).presentationDetents([.medium, .large])
        }
        .sheet(item: $selected) { thought in
            ThoughtDetailView(viewModel: viewModel, thought: thought)
        }
    }
}

private struct ThoughtCaptureView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewModel: DashboardViewModel
    var startSpeaking = false
    #if canImport(TinyASR)
    @StateObject private var voice = VoiceCapture()
    @Environment(\.scenePhase) private var phase
    private var busy: Bool { voice.phase != .idle }
    #else
    private var busy: Bool { false }
    #endif
    @State private var text = ""
    @State private var isSaving = false
    @State private var isPrivate = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                #if canImport(TinyASR)
                Section {
                    switch voice.phase {
                    case .idle:
                        Button { focused = false; voice.start() } label: {
                            Label("Speak", systemImage: "mic.fill")
                        }
                    case .starting: ProgressView("Preparing microphone…")
                    case .recording:
                        Button { voice.stop() } label: {
                            Label("Stop recording", systemImage: "stop.circle.fill")
                        }
                    case .finishing: ProgressView("Finishing transcript…")
                    }
                    if let message = voice.message { Text(message).foregroundStyle(.secondary) }
                    if !voice.preview.isEmpty { Text(voice.preview) }
                } footer: {
                    Text("English · Up to 45 seconds. Audio stays in memory on this device. Review the text before saving.")
                }
                #endif
                Section("Capture a thought") {
                    TextEditor(text: $text)
                        .focused($focused)
                        .disabled(busy)
                        .frame(minHeight: 120)
                        .overlay(alignment: .topLeading) {
                            if text.isEmpty {
                                Text("What just crossed your mind?")
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 8)
                                    .allowsHitTesting(false)
                            }
                        }
                }
                if let error = viewModel.thoughtError { Text(error) }
                Toggle("Keep private", isOn: $isPrivate)
                Text("Saved on this device only. Private thoughts are excluded from matching and task creation.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .onAppear {
                #if canImport(TinyASR)
                if startSpeaking { voice.start(); return }
                #endif
                focused = true
            }
            #if canImport(TinyASR)
            .onChange(of: voice.result) { _, transcript in
                if let transcript { text += (text.isEmpty ? "" : " ") + transcript }
            }
            .onChange(of: phase) { _, state in
                if state == .background { voice.cancel() }
                else if state == .inactive { voice.stop() }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in voice.stop() }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { notice in
                if notice.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                    voice.stop()
                }
            }
            .onDisappear { voice.cancel() }
            #endif
            .navigationTitle("New thought")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        isSaving = true
                        if viewModel.captureThought(text, isPrivate: isPrivate) { dismiss() }
                        isSaving = false
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSaving || busy)
                }
            }
        }
    }
}

private struct ThoughtConnectionsView: View {
    @ObservedObject var viewModel: DashboardViewModel
    let id: UUID
    @State private var matches: [ThoughtConnection]?
    @State private var revision = 0
    @State private var showDismissed = false

    var body: some View {
        List {
            if let error = viewModel.thoughtError { Text(error) }
            if let matches {
                let suggestions = matches.filter { $0.decision == nil }
                let linked = matches.filter { $0.decision == .linked }
                let dismissed = matches.filter { $0.decision == .dismissed }
                if linked.isEmpty && suggestions.isEmpty {
                    ContentUnavailableView("No connections yet", systemImage: "link",
                        description: Text("New thoughts and follow-ups may reveal a connection."))
                }
                if !linked.isEmpty {
                    Section("Linked by you") { ForEach(linked) { row($0) } }
                }
                if !suggestions.isEmpty {
                    Section("Possible connections") { ForEach(suggestions.prefix(5)) { row($0) } }
                }
                if !dismissed.isEmpty {
                    DisclosureGroup("Kept separate", isExpanded: $showDismissed) {
                        ForEach(dismissed) { row($0) }
                    }
                }
            } else {
                ProgressView("Looking for connections…")
            }
        }
        .navigationTitle("Connections")
        .task(id: revision) {
            let records = viewModel.thoughts ?? []
            guard let original = records.first(where: { $0.id == id }) else { matches = []; return }
            let search = Task.detached(priority: .userInitiated) {
                original.connections(in: records, includeDismissed: true)
            }
            let results = await withTaskCancellationHandler {
                await search.value
            } onCancel: { search.cancel() }
            guard !Task.isCancelled else { return }
            matches = results
        }
    }

    private func decide(_ decision: ConnectionDecision?, _ match: ThoughtConnection) {
        if viewModel.setConnection(decision, from: id, to: match.id) {
            matches = nil
            revision += 1
        }
    }

    private func row(_ match: ThoughtConnection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            NavigationLink {
                if let source = viewModel.thoughts?.first(where: { $0.id == match.id && $0.isPrivate != true }) {
                    List {
                        Section("Original thought") {
                            Text(source.text)
                            Text(source.capturedAt.formatted()).font(.caption)
                        }
                        if !source.followUps.isEmpty {
                            Section("Follow-ups") {
                                ForEach(source.followUps) { note in
                                    VStack(alignment: .leading) {
                                        Text(note.text)
                                        Text(note.createdAt.formatted()).font(.caption)
                                    }
                                }
                            }
                        }
                    }.navigationTitle("Source")
                }
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(match.passage).lineLimit(5)
                    Text(match.date.formatted()).font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("Shared words: " + match.commonWords.prefix(5).joined(separator: ", "))
                .font(.footnote).foregroundStyle(.secondary)
            if match.decision == nil {
                Button("Link thoughts") { decide(.linked, match) }
                Button("Keep separate") { decide(.dismissed, match) }
            } else {
                Button(match.decision == .linked ? "Unlink" : "Undo dismissal") { decide(nil, match) }
            }
        }
        .buttonStyle(.bordered)
        .padding(.vertical, 6)
    }
}

private struct MemoryActivityView: View {
    @ObservedObject var viewModel: DashboardViewModel
    @State private var opened: ThoughtRecord?

    private func setting<Value>(_ path: WritableKeyPath<MemoryPreferences, Value>) -> Binding<Value> {
        Binding(get: { viewModel.memoryPreferences[keyPath: path] }, set: { value in
            var preferences = viewModel.memoryPreferences
            preferences[keyPath: path] = value
            viewModel.changeMemoryPreferences(preferences)
        })
    }

    var body: some View {
        List {
            Section {
                Picker("Updates", selection: setting(\.mode)) {
                    ForEach(MemoryMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if viewModel.memoryPreferences.mode == .digest {
                    DatePicker("Show from", selection: Binding(get: {
                        let minutes = viewModel.memoryPreferences.digestMinute
                        return Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
                    }, set: { date in
                        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                        setting(\.digestMinute).wrappedValue = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
                    }), displayedComponents: .hourAndMinute)
                }
                Toggle("Pause automatic matching", isOn: setting(\.pauseMatching))
            } footer: {
                Text("Live shows a connection on Today when you save or browse thoughts. Daily digest waits for your local time. Quiet keeps updates here. No push alerts or external research.")
            }
            if let error = viewModel.thoughtError { Text(error) }
            Section("Explore") {
                NavigationLink("Local insights and interests") { InsightsView(viewModel: viewModel) }
                NavigationLink("Agent work and evidence") { AgentWorkView(viewModel: viewModel) }
            }
            if let records = viewModel.thoughts {
                let pending = records.filter { $0.pendingTaskTitle != nil && $0.isPrivate != true }
                if !pending.isEmpty {
                    Section("Needs your decision") {
                        ForEach(pending) { note in
                            Button { opened = note } label: {
                                Label(note.pendingTaskTitle ?? note.text, systemImage: "arrow.clockwise")
                            }
                        }
                    }
                }
                if let item = viewModel.rediscovery {
                    Section("Worth revisiting") {
                        RediscoveryView(item: item, viewModel: viewModel, opened: $opened)
                    }
                } else if pending.isEmpty {
                    Text("No new connections to review.").foregroundStyle(.secondary)
                }
                let handled = records.filter { $0.taskCreatedAt != nil && $0.isPrivate != true }
                if !handled.isEmpty {
                    DisclosureGroup("Created tasks (\(handled.count))") {
                        ForEach(handled) { note in
                            Button { opened = note } label: {
                                VStack(alignment: .leading) {
                                    Text(note.text).lineLimit(2)
                                    if let date = note.taskCreatedAt { Text(date.formatted()).font(.caption) }
                                }
                            }
                        }
                    }
                }
            } else if viewModel.thoughtError == nil { ProgressView() }
        }
        .navigationTitle("Activity")
        .task { await viewModel.loadThoughtsIfNeeded() }
        .sheet(item: $opened) { note in ThoughtDetailView(viewModel: viewModel, thought: note) }
    }
}

private struct RediscoveryView: View {
    let item: Rediscovery
    @ObservedObject var viewModel: DashboardViewModel
    @Binding var opened: ThoughtRecord?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Why this came back").font(.headline)
            Text(item.original.capturedAt.formatted()).font(.caption)
            Button { opened = item.original } label: {
                Text(item.original.text).font(.system(.title3, design: .serif)).lineLimit(4)
            }
            Text("Your later note also mentions " + item.words.prefix(4).joined(separator: ", ") + ".")
                .font(.subheadline)
            Text(item.evidence.capturedAt.formatted()).font(.caption)
            Button { opened = item.evidence } label: { Text(item.evidence.text).lineLimit(3) }
            Button("Remind me tomorrow") {
                if let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Date()) {
                    viewModel.setReturn(item.id, until: tomorrow, dismissed: false)
                }
            }
            Button("Dismiss this connection") {
                viewModel.setReturn(item.id, until: nil, dismissed: true)
            }
        }
        .buttonStyle(.borderless)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ReviewThoughtTask: View {
    @ObservedObject var viewModel: DashboardViewModel
    let thought: ThoughtRecord
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var attempted = false

    init(viewModel: DashboardViewModel, thought: ThoughtRecord) {
        self.viewModel = viewModel
        self.thought = thought
        _title = State(initialValue: thought.pendingTaskTitle ?? thought.text)
    }

    var body: some View {
        let latest = viewModel.thoughts?.first(where: { $0.id == thought.id })
        NavigationStack {
            Form {
                Section("Task title") {
                    TextField("Task", text: $title, axis: .vertical)
                        .disabled(latest?.pendingTaskTitle != nil)
                    Text("The title will be copied to your cloud task list. Connected agents with task access may see it. The original stays on this device.")
                    Text("This does not delegate work or change today’s plan.").font(.footnote)
                }
                if latest?.pendingTaskTitle != nil {
                    Text("The last save was not confirmed. Check All Tasks first. Retrying uses the same title and ID.")
                }
                if attempted, let error = viewModel.thoughtTaskError ?? viewModel.thoughtError {
                    Text(error).foregroundStyle(FloatingBrainPalette.danger)
                }
                let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if value.unicodeScalars.count > 500 { Text("Shorten the title to 500 characters.") }
                Button(latest?.pendingTaskTitle == nil ? "Create in All Tasks" : "Retry reviewed task") {
                    var reviewed = thought
                    if attempted && latest?.pendingTaskTitle == value { reviewed.pendingTaskTitle = value }
                    attempted = true
                    Task {
                        if await viewModel.createTask(from: reviewed, title: value) {
                            dismiss()
                            await viewModel.loadAllTasks()
                        }
                    }
                }.disabled(value.isEmpty || value.unicodeScalars.count > 500)
                if viewModel.creatingThoughtTask { ProgressView("Saving…") }
            }
            .navigationTitle("Review task")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .disabled(viewModel.creatingThoughtTask)
            .interactiveDismissDisabled(viewModel.creatingThoughtTask)
        }
    }
}

private struct ThoughtDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewModel: DashboardViewModel
    let thought: ThoughtRecord
    @State private var followUp = ""
    @State private var reviewingTask: ThoughtRecord?
    @State private var splitting: ThoughtRecord?

    var body: some View {
        NavigationStack {
            Form {
                Section("Original thought") {
                    Text(thought.text)
                        .font(.body)
                        .textSelection(.enabled)
                    Text(thought.capturedAt.formatted(date: .complete, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let error = viewModel.thoughtError { Text(error) }
                if let current = viewModel.thoughts?.first(where: { $0.id == thought.id }) {
                    Section {
                        Toggle("Keep private", isOn: Binding(
                            get: { current.isPrivate == true },
                            set: { _ = viewModel.setThoughtPrivacy($0, id: current.id) }
                        ))
                        if current.isPrivate != true {
                            NavigationLink("Explore connections") {
                                ThoughtConnectionsView(viewModel: viewModel, id: current.id)
                            }
                        }
                    } footer: {
                        Text("Private thoughts stay in Brain, hidden from matching and task creation. Previously copied cloud tasks stay in All Tasks.")
                    }
                }
                if let current = viewModel.thoughts?.first(where: { $0.id == thought.id }), current.isPrivate != true {
                    Section("Explore this thought") {
                        NavigationLink("Local insights") { ResearchView(viewModel: viewModel, thought: current) }
                        NavigationLink("Review a research request") {
                            AgentWorkView(viewModel: viewModel, prefillTitle: current.text, sourceThoughtID: current.id)
                        }
                    }
                    Section("Take action") {
                        if let date = current.taskCreatedAt {
                            Text("Copied to All Tasks on " + date.formatted())
                        } else {
                            Button(current.pendingTaskTitle == nil ? "Review as a task" : "Review pending task") {
                                reviewingTask = current
                            }
                            if let error = viewModel.thoughtTaskError, current.pendingTaskTitle != nil {
                                Text(error).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if let current = viewModel.thoughts?.first(where: { $0.id == thought.id }),
                   current.splitLines.count > 1 {
                    Section("Separate ideas") {
                        if viewModel.thoughts?.contains(where: { $0.splitFrom == current.id }) == true {
                            Text("The individual thoughts are saved beside this original in Brain.")
                        } else {
                            Button("Review individual lines") { splitting = current }
                        }
                    }
                }
                Section("Follow-ups") {
                    ForEach(thought.followUps) { item in
                        VStack(alignment: .leading) {
                            Text(item.text)
                            Text(item.createdAt.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    TextField("Add a follow-up thought", text: $followUp, axis: .vertical)
                    Button("Save follow-up") {
                        if viewModel.appendThought(followUp, to: thought) {
                            followUp = ""
                            dismiss()
                        }
                    }
                    .disabled(followUp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .sheet(item: $splitting) { source in
                NavigationStack {
                    List {
                        Text("Each distinct nonempty line becomes a local thought with the same date and privacy setting. The original stays intact. Later privacy changes apply to each copy separately.")
                        ForEach(source.splitLines, id: \.self) { Text($0) }
                        if let error = viewModel.thoughtError { Text(error) }
                        Button("Save \(source.splitLines.count) thoughts") {
                            if viewModel.splitThought(source) { splitting = nil }
                        }
                    }
                    .navigationTitle("Review lines")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { splitting = nil } }
                    }
                }
            }
            .sheet(item: $reviewingTask) { current in
                ReviewThoughtTask(viewModel: viewModel, thought: current)
            }
            .navigationTitle("Thought")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }
}

private struct AddReminderView: View {
    @State private var preview: CapturePreview?
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var viewModel: DashboardViewModel
    @State private var text = ""
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Floating Brain · All Tasks") {
                    TextField("What needs doing?", text: $text, axis: .vertical)
                        .lineLimit(3...6)
                        .disabled(isSaving)
                        .onChange(of: text) { _, _ in preview = nil }
                }
                if let details = preview {
                    Section("Review before adding") {
                        LabeledContent("Task", value: details.title)
                        if let date = details.dueAt {
                            DatePicker("Due", selection: Binding(get: { preview?.dueAt ?? date },
                                                                 set: { preview?.dueAt = $0 }))
                        }
                        if let priority = details.priority {
                            LabeledContent("Priority", value: priority == 1 ? "High" : "Low")
                        }
                        if let frequency = details.frequency {
                            LabeledContent("Repeat", value: frequency == "daily" ? "Daily" : "Weekly")
                        }
                        Button("Use original text") { preview = nil }
                    }.disabled(isSaving)
                } else if let suggestion = CapturePreview.parse(text) {
                    Button("Preview task details") { preview = suggestion }.disabled(isSaving)
                }

                if let error = viewModel.captureError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(FloatingBrainPalette.danger)
                }
            }
            .interactiveDismissDisabled(isSaving)
            .navigationTitle(preview == nil ? "New task" : "Review task")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(preview == nil ? "Add" : "Add with details") {
                        guard !isSaving else { return }
                        isSaving = true
                        Task {
                            if await viewModel.addReminder(text: text, preview: preview) {
                                dismiss()
                                await viewModel.reloadAfterCapture()
                            }
                            isSaving = false
                        }
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSaving)
                }
            }
            .overlay {
                if isSaving {
                    ProgressView("Saving…")
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
    }
}

private struct MessageBanner: View {
    let text: String
    let symbol: String
    let tint: Color

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.footnote)
            .foregroundStyle(tint)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct StatusRow: View {
    let title: String
    let value: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .frame(width: 24)
                .foregroundStyle(FloatingBrainPalette.brandPrimary)
            Text(title)
            Spacer(minLength: 8)
            Text(value)
                .multilineTextAlignment(.trailing)
                .foregroundStyle(FloatingBrainPalette.inkSecondary)
        }
        .font(.subheadline)
    }
}

private extension View {
    func cardSurface() -> some View {
        padding(18)
            .background(FloatingBrainPalette.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(FloatingBrainPalette.border.opacity(0.75), lineWidth: 1)
            }
            .shadow(color: FloatingBrainPalette.brandDeep.opacity(0.10), radius: 8, y: 3)
    }
}

@MainActor
private struct IntegrationsView: View {
    @ObservedObject var viewModel: DashboardViewModel
    @Environment(\.scenePhase) private var phase
    @State private var items: [Integration] = []
    @State private var name = ""
    @State private var role = ""
    @State private var reads = true
    @State private var writes = false
    @State private var edits = false
    @State private var completes = false
    @State private var days = 30
    @State private var secret: String?
    @State private var error: String?
    @State private var busy = false
    @State private var revoking: Integration?

    var body: some View {
        Form {
            if let secret {
                Section("Save this token now") {
                    Text("Shown only once. Store it on your agent’s server. Keep it out of prompts and browser code.")
                    if phase == .active {
                        Text(secret).font(.footnote.monospaced()).privacySensitive()
                        Button("Copy for 2 minutes") {
                            UIPasteboard.general.setItems([["public.utf8-plain-text": secret]],
                                options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
                        }
                    }
                    Button("Done") { self.secret = nil }
                }
            } else {
                Section("New connection") {
                    TextField("Name", text: $name)
                    Picker("Connection type", selection: $role) {
                        Text("Tasks").tag("")
                        Text("Reviewed research only").tag("work:research")
                        Text("Linked outcomes only").tag("work:outcome")
                    }
                    if role.isEmpty {
                        Toggle("Read tasks", isOn: $reads)
                        Toggle("Submit suggestions", isOn: $writes)
                        Toggle("Edit cloud tasks", isOn: $edits)
                        Toggle("Complete cloud tasks", isOn: $completes)
                        if edits || completes {
                            Text("This agent can change non-repeating cloud tasks without asking you first. Apple reminders are excluded.")
                                .font(.footnote)
                        }
                    } else {
                        Text("This token can fetch its approved requests and report results. It cannot browse or edit your task list.")
                    }
                    Picker("Expires in", selection: $days) {
                        ForEach([7, 30, 90, 180, 365], id: \.self) { Text("\($0) days").tag($0) }
                    }
                    Button("Create token") { perform { try await create() } }
                        .disabled(busy || (role.isEmpty && !reads && !writes && !edits && !completes) || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 100)
                }
            }
            if let error {
                Text(error).foregroundStyle(.red)
                Button("Refresh connections") { perform { try await reload() } }.disabled(busy)
            }
            if busy { ProgressView() }
            Section("Connections") {
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.name).font(.headline)
                        Text(item.scopes.joined(separator: ", ")).font(.caption)
                        Text("Expires \(item.expiresAt.formatted())")
                        Text("Last used · \(item.lastUsedAt?.formatted() ?? "Never")")
                        if item.status == "ACTIVE" {
                            Button("Revoke", role: .destructive) { revoking = item }.disabled(busy)
                        } else { Text(item.status.capitalized) }
                    }.font(.subheadline)
                }
            }
        }
        .navigationTitle("Integrations")
        .onAppear { perform { try await reload() } }
        .onDisappear { secret = nil }
        .confirmationDialog("Revoke access for \(revoking?.name ?? "")?", isPresented: Binding(
            get: { revoking != nil }, set: { if !$0 { revoking = nil } }
        ), presenting: revoking) { item in
            Button("Revoke access", role: .destructive) {
                perform {
                    let body = try JSONEncoder().encode(["id": item.id])
                    let _: Revocation = try await viewModel.ownerRequest("integrations/revoke", body: body)
                    secret = nil
                    try await reload()
                }
            }
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { try await operation() }
            catch { self.error = error.localizedDescription }
        }
    }

    private func reload() async throws {
        let list: IntegrationList = try await viewModel.ownerRequest("integrations")
        items = list.items
    }

    private func create() async throws {
        var scopes: [String] = []
        if reads { scopes.append("tasks:read") }
        if writes { scopes.append("suggestions:write") }
        if edits { scopes.append("tasks:edit") }
        if completes { scopes.append("tasks:complete") }
        if !role.isEmpty { scopes = [role] }
        let body = try JSONSerialization.data(withJSONObject: ["name": name, "scopes": scopes, "expiresInDays": days])
        let credential: NewCredential = try await viewModel.ownerRequest("integrations", body: body)
        edits = false
        completes = false
        secret = credential.token
        name = ""
        try await reload()
    }
}

@MainActor
private struct SuggestionReview: View {
    @ObservedObject var viewModel: DashboardViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(viewModel.suggestions) { suggestion in
                SuggestionEditor(suggestion: suggestion, viewModel: viewModel)
            }
            .navigationTitle("Suggestions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Close") { dismiss() } }
            .onChange(of: viewModel.suggestions.isEmpty, initial: true) { _, empty in
                if empty { dismiss() }
            }
        }
    }
}

@MainActor
private struct SuggestionEditor: View {
    let suggestion: TaskSuggestion
    @ObservedObject var viewModel: DashboardViewModel
    @State private var text: String
    @State private var saving = false
    @State private var message: String?

    init(suggestion: TaskSuggestion, viewModel: DashboardViewModel) {
        self.suggestion = suggestion
        self.viewModel = viewModel
        _text = State(initialValue: suggestion.title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: suggestion.agent).font(.headline)
            if !suggestion.rationale.isEmpty {
                Text(verbatim: suggestion.rationale).foregroundStyle(.secondary)
            }
            if let picks = suggestion.picks {
                Text("Proposed for Today").font(.headline)
                ForEach(picks) { pick in
                    VStack(alignment: .leading) {
                        Text(verbatim: pick.text)
                        Text(verbatim: pick.reason).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Text("This replaces today’s selection. Your other tasks stay in All Tasks.").font(.footnote)
                Button("Use this selection today") { decide(title: suggestion.title) }
                    .buttonStyle(.borderedProminent)
            } else {
                TextField("Task title", text: $text, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Edit suggested task")
                Text("Accepting adds this to All Tasks and keeps today’s selection unchanged.").font(.footnote)
                Button("Accept into All Tasks") { decide(title: text) }
                    .buttonStyle(.borderedProminent)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.count > 500)
            }
            if let message { Text(message).foregroundStyle(.red) }
            Button("Dismiss suggestion", role: .destructive) { decide(title: nil) }
                .buttonStyle(.borderless)
            if saving { ProgressView() }
        }
        .padding(.vertical, 8)
        .disabled(saving)
    }

    private func decide(title: String?) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do { try await viewModel.decide(suggestion, title: title) }
            catch { message = error.localizedDescription }
        }
    }
}

@MainActor
private struct TodayEditor: View {
    @ObservedObject var viewModel: DashboardViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft: TodayDraft?
    @State private var saving = false
    @State private var message: String?
    @State private var conflict = false

    var body: some View {
        NavigationStack {
            List {
                if let message {
                    Section {
                        Text(message).foregroundStyle(FloatingBrainPalette.danger)
                        if draft == nil || conflict {
                            Button("Reload tasks") { Task { await load() } }
                        }
                    }
                }
                if let current = draft {
                    Section {
                        Stepper("Daily target: \(current.target)", value: Binding(
                            get: { current.target }, set: { draft?.resize($0) }
                        ), in: current.minimum...TodayDraft.maximum)
                        if current.pickCount > 0 && current.target > current.pinnedIDs.count {
                            Button { draft?.shuffle() } label: {
                                Label("Pick \(current.pickCount) for me", systemImage: "shuffle")
                            }
                        }
                    } footer: {
                        if current.pinnedIDs.isEmpty {
                            Text("Save to use this target each day. You can choose fewer tasks for today.")
                        } else {
                            Text("Pinned tasks count toward your daily target and stay when you shuffle. Change them in All Tasks → Repeat.")
                        }
                    }
                    if current.options.isEmpty {
                        ContentUnavailableView("No active tasks", systemImage: "checklist",
                            description: Text("Add a task first, then come back to choose it."))
                    } else {
                        Section("\(current.selected.count) of \(current.target) selected") {
                            ForEach(current.options) { task in
                                let slot = current.selected.firstIndex(of: task.id)
                                if task.pinned {
                                    HStack(spacing: 12) {
                                        Image(systemName: "pin.fill").foregroundStyle(FloatingBrainPalette.brandPrimary)
                                        Text(task.text).strikethrough(task.completed)
                                        Spacer()
                                        Text("Daily").font(.caption).foregroundStyle(.secondary)
                                    }
                                    .frame(minHeight: 44)
                                    .accessibilityElement(children: .combine)
                                    .accessibilityValue("Pinned every day")
                                } else {
                                    Button { draft?.toggle(task.id) } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: slot.map { "\($0 + 1).circle.fill" } ?? "circle")
                                                .font(.title2)
                                            Text(task.text).strikethrough(task.completed)
                                                .multilineTextAlignment(.leading)
                                            Spacer()
                                        }
                                        .frame(minHeight: 44)
                                    }
                                    .disabled(slot == nil && current.selected.count >= current.target)
                                    .accessibilityLabel(task.completed ? "Completed \(task.text)" : task.text)
                                    .accessibilityValue(slot.map { "Selected, position \($0 + 1)" } ?? "Not selected")
                                }
                            }
                        }
                    }
                } else if message == nil {
                    ProgressView("Loading tasks…")
                }
            }
            .disabled(saving)
            .scrollContentBackground(.hidden)
            .background(FloatingBrainPalette.paper)
            .navigationTitle("Edit Today")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let draft, !saving else { return }
                        saving = true
                        Task {
                            defer { saving = false }
                            do {
                                try await viewModel.saveToday(draft)
                                dismiss()
                            } catch ReminderSyncAPIError.serverError(409) {
                                conflict = true
                                message = "The day or task list changed. Reload before choosing again."
                            } catch {
                                message = error.localizedDescription
                            }
                        }
                    }
                    .disabled(draft?.canSave != true || saving || conflict)
                }
            }
            .interactiveDismissDisabled(saving)
            .task { await load() }
        }
    }

    private func load() async {
        message = nil
        draft = nil
        if conflict { await viewModel.refreshReminderStatus() }
        do {
            draft = try await viewModel.todayDraft()
            conflict = false
        } catch {
            message = error.localizedDescription
        }
    }
}

@MainActor
private struct RepeatTaskView: View {
    let task: SyncReminder
    @ObservedObject var viewModel: DashboardViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var alwaysInclude: Bool
    @State private var frequency: String
    @State private var interval: Int
    @State private var unit: String
    @State private var busy = false
    @State private var failed = false

    init(task: SyncReminder, viewModel: DashboardViewModel) {
        self.task = task
        self.viewModel = viewModel
        _alwaysInclude = State(initialValue: task.recurrence?.alwaysInclude == true)
        _frequency = State(initialValue: task.recurrence?.frequency ?? "none")
        _interval = State(initialValue: task.recurrence?.interval ?? 1)
        _unit = State(initialValue: task.recurrence?.unit ?? "days")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(task.text)
                    Picker("Repeat", selection: $frequency) {
                        Text("Never").tag("none")
                        Text("Daily").tag("daily")
                        Text("Weekly").tag("weekly")
                        Text("Custom").tag("custom")
                    }
                    if frequency == "daily" {
                        Toggle("Always include in Today", isOn: $alwaysInclude)
                    }
                    if frequency == "custom" {
                        Stepper("Every \(interval)", value: $interval, in: 1...365)
                        Picker("Unit", selection: $unit) {
                            Text("Days").tag("days")
                            Text("Weeks").tag("weeks")
                        }
                    }
                    if let due = task.dueAt { Text("Due \(due.formatted())") }
                } footer: {
                    Text("Completing this task creates the next occurrence. Missed dates are skipped. Choose Never to stop repeating.")
                }
                if failed { Text(viewModel.allTasksError ?? "Couldn’t save the repeat schedule.").foregroundStyle(.red) }
            }
            .navigationTitle("Repeat task")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let custom = frequency == "custom"
                        let rule = frequency == "none" ? nil : RecurrenceRule(frequency: frequency,
                            interval: custom ? interval : 1, unit: custom ? unit : nil,
                            alwaysInclude: frequency == "daily" ? alwaysInclude : nil)
                        busy = true
                        Task {
                            if await viewModel.setRecurrence(task, rule: rule) { dismiss() }
                            else { failed = true }
                            busy = false
                        }
                    }
                }
            }
            .disabled(busy)
            .interactiveDismissDisabled(busy)
        }
    }
}

private struct ExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

@MainActor
private struct ExportTasksView: View {
    @ObservedObject var viewModel: DashboardViewModel
    @State private var document: ExportDocument?
    @State private var showingPicker = false
    @State private var preparing = false
    @State private var localExport = false
    @State private var message: String?

    var body: some View {
        Form {
            Section("Brain on this device") {
                Text("Includes private thoughts, follow-ups, links and task review titles for this account. The JSON file is unencrypted. Save it somewhere you trust.")
                Button("Save local Brain JSON…") {
                    message = nil
                    localExport = true
                    preparing = true
                }.disabled(preparing || showingPicker)
            }
            Section("Cloud data") {
                Text("Cloud tasks, including completed and archived items, saved daily selections, suggestions and integration details.")
                Text("Excludes passwords, tokens, local drafts and historical backups.")
            }
            Section {
                if preparing {
                    ProgressView("Preparing export…")
                    Button("Cancel", role: .cancel) { preparing = false }
                } else {
                    Button("Save cloud JSON file…") {
                        localExport = false
                        message = nil
                        preparing = true
                    }
                    .disabled(showingPicker)
                }
                if let message { Text(message) }
            } footer: {
                Text("The file contains private task text. Choose a location you trust.")
            }
        }
        .navigationTitle("Export my data")
        .task(id: preparing) {
            guard preparing else { return }
            do {
                let data: Data
                if localExport { data = try await viewModel.exportBrain() }
                else { data = try await viewModel.exportCloudData() }
                try Task.checkCancellation()
                document = ExportDocument(data: data)
                showingPicker = true
            } catch {
                guard !Task.isCancelled else { return }
                message = localExport ? "Couldn’t read local thoughts. Unlock your phone and retry." : "Couldn’t prepare the export. Check your connection and try again."
            }
            preparing = false
        }
        .fileExporter(isPresented: $showingPicker, document: document, contentType: .json,
                      defaultFilename: localExport ? "Floating Brain Thoughts" : "Floating Brain") { result in
            document = nil
            switch result {
            case .success: message = "Export saved."
            case .failure: message = "Couldn’t save the file. Try a different location."
            }
        }
        .onChange(of: showingPicker) { _, showing in
            if !showing { document = nil }
        }
    }
}
