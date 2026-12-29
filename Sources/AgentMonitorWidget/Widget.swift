import AgentMonitorGlance
import SwiftUI
import WidgetKit

struct Entry: TimelineEntry { let date: Date, glance: Glance? }

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: .now, glance: Self.sample) }
    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(Entry(date: .now, glance: context.isPreview ? Self.sample : Glance.read()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        let now = Entry(date: .now, glance: Glance.read())
        // The app asks for a new one when something changes. This is for when it no longer runs.
        completion(Timeline(entries: [now], policy: .after(.now + 900)))
    }
    static var sample: Glance {
        var g = Glance()
        (g.at, g.working, g.costToday) = (.now, 2, 12.4)
        g.waiting = [.init(title: "Add a shopping list", project: "recipe-box", agent: "Claude Code", asks: true)]
        return g
    }
}

struct AgentsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "agents", provider: Provider()) { Sized(entry: $0).containerBackground(.background, for: .widget) }
            .configurationDisplayName("Agents")
            .description("Who is waiting for you, who is working, and today's cost.")
            .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct Sized: View {
    @Environment(\.widgetFamily) private var family
    let entry: Entry
    var body: some View { GlanceView(entry.glance, rows: family == .systemSmall ? 0 : family == .systemMedium ? 3 : 10, now: entry.date) }
}

@main struct Widgets: WidgetBundle { var body: some Widget { AgentsWidget() } }
