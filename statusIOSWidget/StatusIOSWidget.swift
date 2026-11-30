import SwiftUI
import WidgetKit

struct StatusIOSQuotaWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SharedUsage.widgetKind, provider: QuotaTimelineProvider()) { entry in
            IOSQuotaWidgetView(entry: entry)
        }
        .configurationDisplayName("AI Quotas")
        .description("Quota readings imported by Status on this iPhone. Home Screen sizes show a ring per provider; Lock Screen sizes show the provider closest to its limit. This widget does not collect usage.")
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryInline,
        ])
        .contentMarginsDisabled()
    }
}

struct IOSQuotaWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetContentMargins) private var contentMargins
    var entry: QuotaEntry

    var body: some View {
        content
            // Margins are disabled for the ring grid; Lock Screen sizes keep the system default.
            .padding(isHomeScreen ? EdgeInsets() : contentMargins)
            .containerBackground(for: .widget) {
                if isHomeScreen {
                    ContainerRelativeShape().fill(.fill.tertiary)
                } else {
                    Color.clear
                }
            }
            .widgetURL(URL(string: "status://open"))
    }

    @ViewBuilder
    private var content: some View {
        switch family {
        case .accessoryCircular:
            circular
        case .accessoryRectangular:
            rectangular
        case .accessoryInline:
            inline
        default:
            QuotaGridView(
                entry: entry,
                emptyMessage: "Open Status on this iPhone. This widget does not collect usage.",
                mediumFootnote: "Latest imported reading · Status on your Mac collects usage"
            )
        }
    }

    private var isHomeScreen: Bool {
        family == .systemSmall || family == .systemMedium
    }

    private var providers: [SharedProviderUsage] {
        entry.payload?.providers ?? []
    }

    private var featured: SharedProviderUsage? {
        providers.featured(at: entry.date)
    }

    private var circular: some View {
        Group {
            if let usage = featured {
                if usage.freshness == .incompatible {
                    ZStack {
                        AccessoryWidgetBackground()
                        Image(systemName: "arrow.up.circle")
                            .font(.body.weight(.semibold))
                    }
                    .accessibilityLabel("\(usage.provider.displayName), saved by a newer version of Status")
                } else {
                    let meter = usage.primaryMeter
                    ZStack {
                        AccessoryWidgetBackground()
                        QuotaRingArc(fraction: SharedProviderUsage.clamped(meter?.fraction) ?? 0, lineWidth: 5)
                            .foregroundStyle(usage.needsAttention ? Color.orange : usage.provider.accentColor)
                        Text(usage.percentLabel(meter?.fraction))
                            .font(.caption2.weight(.semibold))
                            .minimumScaleFactor(0.6)
                    }
                    .accessibilityLabel(lockScreenLabel(usage))
                }
            } else {
                ZStack {
                    AccessoryWidgetBackground()
                    Text("—")
                }
                .accessibilityLabel("No quota reading")
            }
        }
    }

    private var rectangular: some View {
        Group {
            if let usage = featured {
                VStack(alignment: .leading, spacing: 2) {
                    Text(usage.provider.displayName)
                        .font(.headline)
                        .lineLimit(1)
                    if usage.freshness == .incompatible {
                        Text("Update Status")
                            .font(.caption)
                            .lineLimit(1)
                        Text(shortAge(usage))
                            .font(.caption2)
                            .lineLimit(1)
                    } else {
                        Text(meterSummary(usage))
                            .font(.caption)
                            .lineLimit(1)
                        Text(usage.windowEnded(at: entry.date)
                            ? "Window ended · \(shortAge(usage))"
                            : shortAge(usage))
                            .font(.caption2)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            } else {
                Text("Open Status")
                    .font(.headline)
            }
        }
    }

    private var inline: some View {
        Group {
            if let usage = featured, usage.freshness == .incompatible {
                Text("\(usage.provider.displayName) · Update")
            } else if let usage = featured, let meter = usage.primaryMeter {
                Text("\(usage.provider.displayName) \(usage.percentLabel(meter.fraction))")
            } else if let usage = featured {
                Text(usage.provider.displayName)
            } else {
                Text("Open Status")
            }
        }
    }

    private func meterSummary(_ usage: SharedProviderUsage) -> String {
        var parts: [String] = []
        if let weekly = usage.meter(weekly: true) {
            parts.append("Weekly \(usage.percentLabel(weekly.fraction))")
        }
        if let session = usage.meter(weekly: false) {
            parts.append("Session \(usage.percentLabel(session.fraction))")
        }
        return parts.isEmpty ? "No meter" : parts.joined(separator: " · ")
    }

    private func shortAge(_ usage: SharedProviderUsage) -> String {
        guard let observed = usage.observedAt else { return "No observation time" }
        return Format.updated(observed, now: entry.date)
    }

    private func lockScreenLabel(_ usage: SharedProviderUsage) -> String {
        var parts = [usage.provider.displayName]
        if let meter = usage.primaryMeter {
            let kind = meter.title.localizedCaseInsensitiveContains("week") ? "weekly" : meter.title.lowercased()
            parts.append("\(kind) \(usage.percentLabel(meter.fraction))")
        }
        if usage.windowEnded(at: entry.date) { parts.append("window ended") }
        parts.append(shortAge(usage))
        return parts.joined(separator: ", ")
    }
}

#Preview(as: .systemSmall) {
    StatusIOSQuotaWidget()
} timeline: {
    QuotaEntry(date: .now, payload: .placeholder)
}

#Preview(as: .systemMedium) {
    StatusIOSQuotaWidget()
} timeline: {
    QuotaEntry(date: .now, payload: .placeholder)
}

#Preview(as: .accessoryRectangular) {
    StatusIOSQuotaWidget()
} timeline: {
    QuotaEntry(date: .now, payload: .placeholder)
}
