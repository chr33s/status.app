import Foundation
import WidgetKit

/// Shared timeline entry and provider for the macOS and iOS widgets.
/// Reads only the App Group snapshot written by the host app.
struct QuotaEntry: TimelineEntry {
    let date: Date
    /// Nil until the host app has published usage at least once.
    let payload: SharedUsagePayload?
}

struct QuotaTimelineProvider: TimelineProvider {
    var placeholderWhenEmpty: Bool = false

    func placeholder(in context: Context) -> QuotaEntry {
        QuotaEntry(date: Date(), payload: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (QuotaEntry) -> Void) {
        let stored = SharedUsage.read()
        let fallback: SharedUsagePayload? = (placeholderWhenEmpty || context.isPreview) ? .placeholder : nil
        completion(QuotaEntry(date: Date(), payload: stored ?? fallback))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<QuotaEntry>) -> Void) {
        let now = Date()
        let payload = SharedUsage.read()
        var entries = [QuotaEntry(date: now, payload: payload)]
        let next = now.addingTimeInterval(15 * 60)
        if let reset = payload?.providers.earliestReset(after: now), reset < next {
            entries.append(QuotaEntry(date: reset, payload: payload))
        }
        entries.append(QuotaEntry(date: next, payload: payload))
        completion(Timeline(entries: entries, policy: .atEnd))
    }
}
