import Foundation

/// A single labelled usage meter, e.g. "Session", "Weekly", "Spend".
/// Shared across provider fetchers, SwiftData sync payloads, and the widget hand-off.
struct UsageSection: Identifiable, Hashable, Sendable, Codable {
    var title: String
    /// 0...1 fill for the progress bar. `nil` hides the bar.
    var fraction: Double?
    /// Left caption, e.g. "2% used" or "This month: $ 12.00".
    var leading: String
    /// Right caption, e.g. "Resets in 3h 53m", or a static status ("Limit reached").
    var trailing: String?
    /// Optional muted note under the bar.
    var note: String?
    /// Stable semantic meter id (`session`, `weekly`, …).
    var meterID: String? = nil
    /// Absolute reset instant. Countdowns are formatted where the reading is shown.
    var resetAt: Date? = nil

    var id: String { meterID ?? Self.semanticID(forTitle: title) }

    var displayLeading: String {
        if !leading.isEmpty { return leading }
        return fraction.map { Format.percentUsed($0) } ?? title
    }

    func trailingText(at now: Date = Date()) -> String? {
        if let resetAt {
            return resetAt <= now ? "Window ended" : Format.resetCountdown(to: resetAt, now: now)
        }
        return trailing
    }

    /// Semantic meter identity. Titles are for display; this id is what sync and widgets compare.
    static func semanticID(forTitle title: String) -> String {
        switch title.lowercased() {
        case "session": return "session"
        case "weekly": return "weekly"
        case "requests": return "requests"
        case "tokens": return "tokens"
        case "extra usage": return "extra-usage"
        case "credits": return "credits"
        case "spend limit": return "spend-limit"
        case "premium requests": return "premium-requests"
        case "chat": return "chat"
        case "completions": return "completions"
        default:
            let slug = title.lowercased().map { character -> Character in
                character.isLetter || character.isNumber ? character : "-"
            }
            return String(slug)
        }
    }
}

extension UsageSection {
    private enum CodingKeys: String, CodingKey {
        case title, fraction, leading, trailing, note, meterID, resetAt
        // Legacy v1 `QuotaMeterValue` keys retained for decoding stored/synced payloads.
        case id, status
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decode(String.self, forKey: .title)
        fraction = try container.decodeIfPresent(Double.self, forKey: .fraction)
        leading = try container.decodeIfPresent(String.self, forKey: .leading) ?? ""
        trailing = try container.decodeIfPresent(String.self, forKey: .trailing)
            ?? container.decodeIfPresent(String.self, forKey: .status)
        note = try container.decodeIfPresent(String.self, forKey: .note)
        let explicitID = try container.decodeIfPresent(String.self, forKey: .meterID)
        let legacyID = try container.decodeIfPresent(String.self, forKey: .id)
            .flatMap { UUID(uuidString: $0) == nil ? $0 : nil }
        meterID = explicitID ?? legacyID
        resetAt = try container.decodeIfPresent(Date.self, forKey: .resetAt)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(fraction, forKey: .fraction)
        try container.encode(leading, forKey: .leading)
        try container.encodeIfPresent(trailing, forKey: .trailing)
        try container.encodeIfPresent(note, forKey: .note)
        try container.encodeIfPresent(meterID, forKey: .meterID)
        try container.encodeIfPresent(resetAt, forKey: .resetAt)
    }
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
