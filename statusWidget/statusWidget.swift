import WidgetKit
import SwiftUI

/// Quota rings widget — one circular gauge per configured provider, laid out
/// 2 per row (small) or 4 per row (medium), Batteries-widget style.
///
/// Data comes exclusively from the App Group file the app writes after each
/// refresh (see `SharedUsage`); the widget never fetches or touches
/// credentials itself. The grid views live in `Shared/Widget/QuotaGrid.swift`.

// MARK: - Widget

struct StatusQuotaWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SharedUsage.widgetKind, provider: QuotaTimelineProvider(placeholderWhenEmpty: true)) { entry in
            QuotaGridView(
                entry: entry,
                emptyMessage: "Open Status in the menu bar to publish usage. This widget shows the last reading and does not collect usage while the app is not running.",
                mediumFootnote: "Last published · not live while Status isn't running"
            )
            .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("AI Quotas")
        .description("Last published quota readings. The menu-bar app collects usage; this widget does not collect it while that app is not running.")
        .supportedFamilies([.systemSmall, .systemMedium])
        .contentMarginsDisabled()
    }
}

#Preview(as: .systemSmall) {
    StatusQuotaWidget()
} timeline: {
    QuotaEntry(date: .now, payload: .placeholder)
}

#Preview(as: .systemMedium) {
    StatusQuotaWidget()
} timeline: {
    QuotaEntry(date: .now, payload: .placeholder)
}
