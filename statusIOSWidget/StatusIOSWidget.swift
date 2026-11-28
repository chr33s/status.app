import SwiftUI
import WidgetKit

/// Reads the snapshot Status writes on this iPhone. It does not fetch providers or open CloudKit.
struct IOSQuotaEntry: TimelineEntry {
    let date: Date
    let payload: SharedUsagePayload?
}

struct IOSQuotaTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> IOSQuotaEntry {
        IOSQuotaEntry(date: Date(), payload: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (IOSQuotaEntry) -> Void) {
        let stored = SharedUsage.read()
        let payload = stored ?? (context.isPreview ? .placeholder : nil)
        completion(IOSQuotaEntry(date: Date(), payload: payload))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<IOSQuotaEntry>) -> Void) {
        let now = Date()
        let payload = SharedUsage.read()
        var entries = [IOSQuotaEntry(date: now, payload: payload)]
        let followUp = now.addingTimeInterval(15 * 60)
        if let payload {
            let reset = payload.providers
                .flatMap { $0.meters ?? [] }
                .compactMap(\.resetAt)
                .filter { $0 > now }
                .min()
            if let reset, reset < followUp {
                entries.append(IOSQuotaEntry(date: reset, payload: payload))
            }
        }
        entries.append(IOSQuotaEntry(date: followUp, payload: payload))
        completion(Timeline(entries: entries, policy: .atEnd))
    }
}

struct StatusIOSQuotaWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SharedUsage.widgetKind, provider: IOSQuotaTimelineProvider()) { entry in
            IOSQuotaWidgetView(entry: entry)
        }
        .configurationDisplayName("AI Quotas")
        .description("Latest quota reading imported by Status on this iPhone. This widget does not collect usage.")
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryInline,
        ])
    }
}

struct IOSQuotaWidgetView: View {
    @Environment(\.widgetFamily) private var family
    var entry: IOSQuotaEntry

    var body: some View {
        content
            .containerBackground(for: .widget) {
                if family == .systemSmall || family == .systemMedium {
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
        case .systemMedium:
            medium
        case .accessoryCircular:
            circular
        case .accessoryRectangular:
            rectangular
        case .accessoryInline:
            inline
        default:
            small
        }
    }

    private var providers: [SharedProviderUsage] {
        entry.payload?.providers ?? []
    }

    private var featured: SharedProviderUsage? {
        providers.newestObserved()
    }

    private var small: some View {
        Group {
            if let usage = featured {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        brand(usage, size: 14)
                        Text(usage.provider.displayName)
                            .font(.headline)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    if let account = usage.accountCaption {
                        Text(account)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if usage.freshness == .incompatible {
                        Spacer(minLength: 0)
                        Text("Update Status to view this reading.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    } else {
                        QuotaRingStack(
                            weekly: usage.weeklyFraction,
                            session: usage.sessionFraction,
                            outerWidth: 7,
                            innerWidth: 4,
                            innerInset: 11
                        )
                        .foregroundStyle(usage.needsAttention ? Color.orange : usage.provider.accentColor)
                        .frame(maxWidth: .infinity, maxHeight: 88)
                    }
                    Text(usage.provenanceLine(at: entry.date))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    if usage.freshness != .incompatible, usage.windowEnded(at: entry.date) {
                        Text("Window ended")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                empty
            }
        }
    }

    private var medium: some View {
        Group {
            if providers.isEmpty {
                empty
            } else {
                let shown = providers.sorted { ($0.observedAt ?? .distantPast) > ($1.observedAt ?? .distantPast) }
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(shown.prefix(3))) { usage in
                        HStack(spacing: 8) {
                            brand(usage, size: 16)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(rowTitle(usage))
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(usage.provenanceLine(at: entry.date))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            meterColumn(usage)
                        }
                    }
                    Text("Latest imported reading")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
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

    private var empty: some View {
        Text("Open Status on this iPhone. This widget does not collect usage.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
    }

    private func brand(_ usage: SharedProviderUsage, size: CGFloat) -> some View {
        Image(usage.provider.assetIcon)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .foregroundStyle(usage.provider.accentColor)
            .accessibilityHidden(true)
    }

    private func rowTitle(_ usage: SharedProviderUsage) -> String {
        if let account = usage.accountCaption {
            return "\(usage.provider.displayName) · \(account)"
        }
        return usage.provider.displayName
    }

    private func meterColumn(_ usage: SharedProviderUsage) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            if usage.freshness == .incompatible {
                Text("Update")
                    .foregroundStyle(.secondary)
            } else {
                if let weekly = usage.meter(weekly: true) {
                    Text("W \(usage.percentLabel(weekly.fraction))")
                }
                if let session = usage.meter(weekly: false) {
                    Text("S \(usage.percentLabel(session.fraction))")
                }
                if usage.meter(weekly: true) == nil, usage.meter(weekly: false) == nil {
                    Text("—")
                }
            }
        }
        .font(.caption.monospacedDigit())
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
    IOSQuotaEntry(date: .now, payload: .placeholder)
}

#Preview(as: .systemMedium) {
    StatusIOSQuotaWidget()
} timeline: {
    IOSQuotaEntry(date: .now, payload: .placeholder)
}

#Preview(as: .accessoryRectangular) {
    StatusIOSQuotaWidget()
} timeline: {
    IOSQuotaEntry(date: .now, payload: .placeholder)
}
