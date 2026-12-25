import SwiftUI
import WidgetKit

struct FloatingBrainWidgetEntry: TimelineEntry {
    let date: Date
    let tasks: [WidgetTask]
    var updatedAt: Date?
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
        let snapshot = WidgetTaskStore().snapshot
        return FloatingBrainWidgetEntry(date: Date(), tasks: snapshot?.tasks ?? [], updatedAt: snapshot?.updatedAt)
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
                ForEach(entry.tasks) { task in
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: task.completed ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(task.completed ? FloatingBrainPalette.success : FloatingBrainPalette.taskAccent)
                        Text(task.text)
                            .font(.caption)
                            .lineLimit(2)
                            .strikethrough(task.completed)
                    }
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
        .description("Keep your next three tasks visible.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct FloatingBrainWidgetBundle: WidgetBundle {
    var body: some Widget {
        FloatingBrainWidget()
    }
}
