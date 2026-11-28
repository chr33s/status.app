import WidgetKit
import SwiftUI

/// Quota rings widget — one circular gauge per configured provider, laid out
/// 2 per row (small) or 4 per row (medium), Batteries-widget style.
///
/// Data comes exclusively from the App Group file the app writes after each
/// refresh (see `SharedUsage`); the widget never fetches or touches
/// credentials itself.

struct QuotaEntry: TimelineEntry {
    let date: Date
    /// nil until the app has published usage at least once.
    let payload: SharedUsagePayload?
}

struct QuotaTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> QuotaEntry {
        QuotaEntry(date: Date(), payload: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (QuotaEntry) -> Void) {
        completion(QuotaEntry(date: Date(), payload: SharedUsage.read() ?? .placeholder))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<QuotaEntry>) -> Void) {
        let now = Date()
        let payload = SharedUsage.read()
        var entries = [QuotaEntry(date: now, payload: payload)]
        // The app pokes WidgetCenter after every refresh; this is only a
        // fallback re-read in case a poke is missed (e.g. app quit).
        let next = now.addingTimeInterval(15 * 60)
        if let payload {
            let reset = payload.providers
                .flatMap { $0.meters ?? [] }
                .compactMap(\.resetAt)
                .filter { $0 > now }
                .min()
            if let reset, reset < next {
                entries.append(QuotaEntry(date: reset, payload: payload))
            }
        }
        entries.append(QuotaEntry(date: next, payload: payload))
        completion(Timeline(entries: entries, policy: .atEnd))
    }
}

// MARK: - Views

struct QuotaGridView: View {
    @Environment(\.widgetFamily) private var family
    var entry: QuotaEntry

    private var columns: Int { family == .systemMedium ? 4 : 2 }

    var body: some View {
        Group {
            if let payload = entry.payload, !payload.providers.isEmpty {
                VStack(spacing: 4) {
                    grid(payload.providers, at: entry.date)
                        .frame(maxHeight: .infinity)
                    provenance(payload.providers, at: entry.date)
                }
            } else {
                Text("Open Status in the menu bar to publish usage. This widget shows the last reading and does not collect usage while the app is not running.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .widgetURL(URL(string: "status://open"))
    }

    /// Source, age, and a locally formatted reset. The dates in the payload are absolute.
    @ViewBuilder
    private func provenance(_ providers: [SharedProviderUsage], at now: Date) -> some View {
        let newest = providers.newestObserved()
        let reset = providers
            .flatMap { $0.meters ?? [] }
            .compactMap(\.resetAt)
            .filter { $0 > now }
            .min()
        VStack(spacing: 1) {
            if let newest {
                Text(newest.provenanceLine(at: now))
            }
            if family == .systemMedium {
                if let reset {
                    Text(Format.resetCountdown(to: reset, now: now))
                }
                Text("Last published · not live while Status isn't running")
            }
        }
        .font(.system(size: 9))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    private func grid(_ providers: [SharedProviderUsage], at now: Date) -> some View {
        // 2×2 on small; medium grows to a second row of 4 when needed.
        let rows = family == .systemMedium ? (providers.count > columns ? 2 : 1) : 2
        let slots = columns * rows
        let shown = Array(providers.prefix(slots))

        return LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns),
            spacing: 10
        ) {
            ForEach(shown) { usage in
                QuotaRing(usage: usage, now: now)
            }
            // Dimmed empty slots keep the grid shape, like the Batteries widget.
            ForEach(0..<max(0, slots - shown.count), id: \.self) { _ in
                EmptySlot()
            }
        }
    }
}

/// One provider's meters as concentric rings — outer = weekly quota, inner =
/// session quota — with the brand glyph in the centre. Providers reporting a
/// single meter (or none) fall back to one ring.
struct QuotaRing: View {
    let usage: SharedProviderUsage
    var now: Date = Date()

    private var isIncompatible: Bool {
        usage.freshness == .incompatible
    }

    var body: some View {
        ZStack {
            QuotaRingStack(
                weekly: isIncompatible ? nil : usage.weeklyFraction,
                session: isIncompatible ? nil : usage.sessionFraction
            )
            // Same 6pt stroke inset 3pt as `EmptySlot`, i.e. the old gauge size.
            .padding(3)
            .foregroundStyle(ringColor)

            if isIncompatible {
                Image(systemName: "arrow.up.circle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
            } else if usage.needsAttention {
                Image(systemName: "exclamationmark")
                    .font(.system(size: 12, weight: .semibold))
            } else {
                Image(usage.provider.assetIcon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 12, height: 12)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityElement()
        .accessibilityLabel(usage.provider.displayName)
        .accessibilityValue(accessibilityValue)
    }

    private var ringColor: Color {
        if isIncompatible { return .secondary }
        return usage.needsAttention ? Color.orange : usage.provider.accentColor
    }

    private var accessibilityValue: String {
        if isIncompatible {
            var parts = ["Saved by a newer version of Status"]
            if let origin = usage.originLabel { parts.append("From \(origin)") }
            return parts.joined(separator: ", ")
        }
        var parts: [String] = []
        if let origin = usage.originLabel { parts.append("From \(origin)") }
        if let observed = usage.observedAt { parts.append(Format.updated(observed, now: now)) }
        if usage.windowEnded(at: now) {
            parts.append("Window ended")
        }
        if let reset = usage.meters?.compactMap(\.resetAt).filter({ $0 > now }).min() {
            parts.append(Format.resetCountdown(to: reset, now: now))
        }
        if usage.needsAttention { parts.append("Needs re-authentication") }
        if let session = usage.sessionFraction {
            parts.append("session \(Int((session * 100).rounded())) percent used")
        }
        if let weekly = usage.weeklyFraction {
            parts.append("weekly \(Int((weekly * 100).rounded())) percent used")
        }
        return parts.isEmpty ? "No usage data" : parts.joined(separator: ", ")
    }
}

private struct EmptySlot: View {
    var body: some View {
        Circle()
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 6)
            .padding(3)
    }
}

// MARK: - Widget

struct StatusQuotaWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: SharedUsage.widgetKind, provider: QuotaTimelineProvider()) { entry in
            QuotaGridView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("AI Quotas")
        .description("Last published quota readings. The menu-bar app collects usage; this widget does not collect it while that app is not running.")
        .supportedFamilies([.systemSmall, .systemMedium])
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
