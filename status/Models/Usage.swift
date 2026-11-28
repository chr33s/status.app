import Foundation

/// A single labelled usage meter, e.g. "Session", "Weekly", "Spend".
/// Codable so snapshots can be handed to the widget via the App Group.
struct UsageSection: Identifiable, Hashable, Sendable, Codable {
    var id = UUID()
    var title: String
    /// 0...1 fill for the progress bar. `nil` hides the bar.
    var fraction: Double?
    /// Left caption, e.g. "2% used" or "This month: $ 12.00".
    var leading: String
    /// Right caption, e.g. "Resets in 3h 53m". Formatted on this device from `resetAt`.
    var trailing: String?
    /// Optional muted note under the bar.
    var note: String?
    /// Stable semantic meter id (`session`, `weekly`, …). Rendering `id` is not identity.
    var meterID: String? = nil
    /// Absolute reset instant. Countdowns are formatted where the reading is shown.
    var resetAt: Date? = nil
    var used: Double? = nil
    var remaining: Double? = nil
    var limit: Double? = nil
    /// `fraction`, `currency`, or `count` when known.
    var unit: String? = nil
    /// Provider window identity, when the backend names one.
    var windowID: String? = nil
}

/// Everything needed to render one provider's detail panel.
struct UsageSnapshot: Sendable, Codable, Equatable {
    var planName: String?
    var sections: [UsageSection] = []
    /// Free-form note shown when there are no meters.
    var note: String?
    var fetchedAt: Date = Date()
    /// Provider clock for this measurement, when the backend reports one.
    var providerObservedAt: Date? = nil
    /// Stable, non-secret account or project scope reported by the provider response.
    var accountID: String? = nil

    /// Largest meter fill across sections — used for the optional menu-bar badge.
    var peakFraction: Double? {
        sections.compactMap(\.fraction).max()
    }

    /// A snapshot that shows only a plan name and an informational note.
    static func notice(plan: String?, _ note: String) -> UsageSnapshot {
        var snapshot = UsageSnapshot()
        snapshot.planName = plan
        snapshot.note = note
        return snapshot
    }
}
