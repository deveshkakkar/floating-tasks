import SwiftUI
import WidgetKit

struct FloatingBrainWidgetEntry: TimelineEntry {
    let date: Date
    let tasks: [WidgetTask]
    var updatedAt: Date?
    var sessionID: UUID?
    var pending: Set<String> = []
}

struct FloatingBrainWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> FloatingBrainWidgetEntry {
        FloatingBrainWidgetEntry(
            date: Date(),
            tasks: [
                WidgetTask(id: "one", text: "Your next task"),
                WidgetTask(id: "two", text: "Another small step"),
                WidgetTask(id: "three", text: "Make progress")
            ]
        )
    }

    private func currentEntry() -> FloatingBrainWidgetEntry {
        let store = WidgetTaskStore()
        let snapshot = store.snapshot
        let pending = store.pendingCompletions.filter { $0.sessionID == snapshot?.sessionID }
        return FloatingBrainWidgetEntry(date: Date(), tasks: snapshot?.tasks ?? [], updatedAt: snapshot?.updatedAt, sessionID: snapshot?.sessionID, pending: Set(pending.map(\.taskID)))
    }

    func getSnapshot(in context: Context, completion: @escaping (FloatingBrainWidgetEntry) -> Void) {
        completion(currentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<FloatingBrainWidgetEntry>) -> Void) {
        let entry = currentEntry()
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 30, to: Date()) ?? Date().addingTimeInterval(1800)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }
}

struct FloatingBrainWidgetView: View {
    let entry: FloatingBrainWidgetEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "brain.head.profile")
                    .foregroundStyle(FloatingBrainPalette.brandPrimary)
                Text("Floating Brain")
                    .font(.headline)
                    .lineLimit(1)
            }

            if let updated = entry.updatedAt {
                Text(updated, format: .dateTime.month().day().hour().minute()).font(.caption2)
            }
            if entry.tasks.isEmpty {
                Text(entry.updatedAt == nil ? "Open Floating Brain to get started." : "No tasks selected.")
                    .font(.caption)
                    .foregroundStyle(FloatingBrainPalette.inkSecondary)
            } else {
                if entry.tasks.count > 3 {
                    Text("+\(entry.tasks.count - 3) more in Today").font(.caption2)
                }
                ForEach(entry.tasks.prefix(3)) { task in
                    let queued = entry.pending.contains(task.id)
                    Button(intent: CompleteWidgetTaskIntent(taskID: task.id, sessionID: entry.sessionID ?? UUID(), source: task.source)) {
                        HStack(alignment: .top, spacing: 7) {
                            Image(systemName: task.completed ? "checkmark.circle.fill" : queued ? "clock" : "circle")
                                .foregroundStyle(task.completed ? FloatingBrainPalette.success : FloatingBrainPalette.taskAccent)
                            Text(task.text).font(.caption).lineLimit(2).strikethrough(task.completed)
                            Spacer(minLength: 0)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(task.completed || entry.sessionID == nil)
                    .accessibilityLabel(task.completed ? "Completed \(task.text)" : queued ? "Retry \(task.text)" : "Complete \(task.text)")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding()
        .widgetURL(URL(string: "floatingbrain://"))
        .containerBackground(FloatingBrainPalette.surface, for: .widget)
    }
}

struct FloatingBrainWidget: Widget {
    let kind = "FloatingBrainWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: FloatingBrainWidgetProvider()) { entry in
            FloatingBrainWidgetView(entry: entry)
        }
        .configurationDisplayName("Floating Brain")
        .description("See your first tasks and how many more are in Today.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct FloatingBrainWidgetBundle: WidgetBundle {
    var body: some Widget {
        FloatingBrainWidget()
    }
}
