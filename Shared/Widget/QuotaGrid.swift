import SwiftUI
import WidgetKit

/// Quota rings grid — one circular gauge per provider, laid out 2 per row
/// (small) or 4 per row (medium), Batteries-widget style. Shared by the Mac
/// and iOS widgets; each passes its own platform wording.
struct QuotaGridView: View {
    @Environment(\.widgetFamily) private var family
    var entry: QuotaEntry
    /// Shown when no reading has been published yet.
    var emptyMessage: String
    /// Extra medium-size line describing where the data comes from.
    var mediumFootnote: String

    private var columns: Int { family == .systemMedium ? 4 : 2 }

    var body: some View {
        Group {
            if let payload = entry.payload, !payload.providers.isEmpty {
                VStack(spacing: 4) {
                    grid(payload.providers, at: entry.date)
                        .frame(maxHeight: .infinity)
                    if family == .systemMedium {
                        provenance(payload.providers, at: entry.date)
                    }
                }
                // Configurations disable the default content margins so the rings
                // match the Batteries widget's tighter inset.
                .padding(Self.gridInset)
            } else {
                Text(emptyMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding()
            }
        }
        .widgetURL(URL(string: "status://open"))
    }

    /// Outer margin and ring spacing, matching the system Batteries widget.
    static let gridInset: CGFloat = 11

    /// Medium only: a locally formatted reset and the data source. The dates in the payload are absolute.
    private func provenance(_ providers: [SharedProviderUsage], at now: Date) -> some View {
        let reset = providers.earliestReset(after: now)
        return VStack(spacing: 1) {
            if let reset {
                Text(Format.resetCountdown(to: reset, now: now))
            }
            Text(mediumFootnote)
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
            columns: Array(repeating: GridItem(.flexible(), spacing: Self.gridInset), count: columns),
            spacing: Self.gridInset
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
        if let reset = usage.sections.compactMap(\.resetAt).filter({ $0 > now }).min() {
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
    }
}
