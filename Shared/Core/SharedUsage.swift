import Foundation

/// How fresh a selected reading is. An unsupported payload is `.incompatible`,
/// never a successful empty meter. The widget payload stores this so it does not
/// compare a free string.
enum ReadingFreshness: String, Sendable, Equatable, Codable {
    case current
    case expiredWindow
    case incompatible
}

/// One provider's usage as shared with the widget: the last projection plus
/// whether the provider needs attention (expired login, failed fetch).
struct SharedProviderUsage: Codable, Sendable, Identifiable, Equatable {
    var provider: Provider
    var snapshot: UsageSnapshot?
    var needsAttention: Bool
    var originLabel: String? = nil
    var observedAt: Date? = nil
    var freshness: ReadingFreshness? = nil
    var accountScopeKey: String? = nil

    /// Scope is part of the identity. Two accounts for one provider must not collapse in `ForEach`.
    var id: String {
        guard let accountScopeKey, !accountScopeKey.isEmpty else { return provider.id }
        return "\(provider.id)|\(accountScopeKey)"
    }
}

/// Everything the widget renders, written by the app after each refresh.
/// Only configured providers are included, in menu order.
struct SharedUsagePayload: Codable, Sendable {
    var updatedAt: Date
    var providers: [SharedProviderUsage]
}

/// App ⇄ widget hand-off through the shared App Group container.
///
/// The widget runs in its own sandbox: it can't read the CLI credential
/// stores, and it has no way to present the Keychain consent dialog. So the
/// app publishes whatever it last fetched and the widget only reads this file.
enum SharedUsage {
    /// Team-prefixed so macOS grants the group without provisioning changes.
    /// Must match the `com.apple.security.application-groups` entitlement on
    /// both targets ($(TeamIdentifierPrefix)dev.chr33s.status).
    static var appGroupID: String {
        Bundle.main.object(forInfoDictionaryKey: "StatusAppGroupIdentifier") as? String
            ?? "72KB9YQR7B.dev.chr33s.status"
    }

    /// WidgetKit kind for the quota-rings widget; used for targeted reloads.
    static let widgetKind = "QuotaRings"

    private static var fileURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent("usage.json")
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func write(_ payload: SharedUsagePayload) {
        guard let url = fileURL,
              let data = try? encoder().encode(payload) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func read() -> SharedUsagePayload? {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder().decode(SharedUsagePayload.self, from: data)
    }
}

extension SharedUsagePayload {
    /// Gallery sample shared by the Mac and iOS widgets. A missing snapshot stays empty.
    static let placeholder = SharedUsagePayload(
        updatedAt: Date(),
        providers: [
            demo(.codex, session: 0.35, weekly: 0.55),
            demo(.claude, session: 0.62, weekly: 0.40),
            demo(.antigravity, session: 0.12, weekly: 0.30),
            demo(.copilot, session: 0.80, weekly: 0.65),
        ]
    )

    private static func demo(_ provider: Provider, session: Double, weekly: Double) -> SharedProviderUsage {
        var snapshot = UsageSnapshot()
        snapshot.sections = [
            UsageSection(title: "Session", fraction: session, leading: Format.percentUsed(session)),
            UsageSection(title: "Weekly", fraction: weekly, leading: Format.percentUsed(weekly)),
        ]
        return SharedProviderUsage(
            provider: provider,
            snapshot: snapshot,
            needsAttention: false,
            freshness: .current
        )
    }
}

extension SharedProviderUsage {
    var sections: [UsageSection] { snapshot?.sections ?? [] }
    var weeklyFraction: Double? { Self.clamped(meter(weekly: true)?.fraction) }
    var sessionFraction: Double? { Self.clamped(meter(weekly: false)?.fraction) }

    /// Weekly meter when present, otherwise the other meter. Fractions are never added.
    var primaryMeter: UsageSection? {
        meter(weekly: true) ?? meter(weekly: false)
    }

    /// Finite 0...1 fraction for safe drawing in rings and gauges.
    static func clamped(_ fraction: Double?) -> Double? {
        guard let fraction, fraction.isFinite else { return nil }
        return min(max(fraction, 0), 1)
    }

    func meter(weekly: Bool) -> UsageSection? {
        let candidates = sections.filter { weekly ? isWeeklySection($0) : isSessionSection($0) }
        return candidates.first { $0.fraction != nil } ?? candidates.first
    }

    /// Compacts long opaque account identifiers (UUIDs, numeric `sub` claims) for display.
    static func formattedAccountID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count > 16, !trimmed.contains(" ") {
            return "\(trimmed.prefix(6))…\(trimmed.suffix(4))"
        }
        return trimmed
    }

    /// Account label safe to show in menus and on the Home Screen. Lock Screen layouts omit it.
    static func accountCaption(for scopeKey: String?, unresolvedLabel: String = "One Mac") -> String? {
        guard let scopeKey, !scopeKey.isEmpty else { return nil }
        if scopeKey.hasPrefix("acct:") {
            return formattedAccountID(String(scopeKey.dropFirst(5)))
        }
        if scopeKey.hasPrefix("unresolved:") {
            return unresolvedLabel
        }
        return nil
    }

    var accountCaption: String? {
        Self.accountCaption(for: accountScopeKey)
    }

    func provenanceLine(at now: Date = Date()) -> String {
        let who = originLabel.map { "From \($0)" } ?? provider.displayName
        guard let observedAt else { return who }
        return "\(who) · \(Format.updated(observedAt, now: now))"
    }

    func windowEnded(at now: Date) -> Bool {
        if freshness == .expiredWindow { return true }
        let resets = sections.compactMap(\.resetAt)
        return !resets.isEmpty && resets.contains { $0 <= now }
    }

    func percentLabel(_ fraction: Double?) -> String {
        guard let clamped = Self.clamped(fraction) else { return "—" }
        return "\(Int((clamped * 100).rounded()))%"
    }

    /// The long-window meter: weekly, or a monthly / N-day window on plans that report one.
    private func isWeeklySection(_ section: UsageSection) -> Bool {
        [section.title, section.id].contains { value in
            let lowered = value.lowercased()
            return lowered.contains("week") || lowered.contains("month") || lowered.hasSuffix("-day")
        }
    }

    private func isSessionSection(_ section: UsageSection) -> Bool {
        !isWeeklySection(section) && !isAuxiliary(section.title) && !isAuxiliary(section.id)
    }

    private func isAuxiliary(_ value: String) -> Bool {
        switch value.lowercased() {
        case "extra-usage", "extra usage", "credits", "spend-limit", "spend limit":
            return true
        default:
            return false
        }
    }
}

extension Sequence where Element == SharedProviderUsage {
    func newestObserved() -> SharedProviderUsage? {
        self.max { lhs, rhs in
            let left = lhs.observedAt ?? .distantPast
            let right = rhs.observedAt ?? .distantPast
            if left != right { return left < right }
            return lhs.id > rhs.id
        }
    }

    /// The reading a single-provider layout shows: the one closest to its limit
    /// among current readings, falling back to the first in menu order.
    ///
    /// Providers are refreshed in one batch and stamped milliseconds apart, so
    /// "newest" would be whichever request happened to finish last and the
    /// featured provider would change on every refresh.
    func featured(at now: Date) -> SharedProviderUsage? {
        let all = Array(self)
        let ranked = all.enumerated().compactMap { index, usage -> (index: Int, fraction: Double)? in
            guard usage.freshness != .incompatible, !usage.windowEnded(at: now),
                  let fraction = SharedProviderUsage.clamped(usage.primaryMeter?.fraction) else { return nil }
            return (index, fraction)
        }
        let best = ranked.max { lhs, rhs in
            if lhs.fraction != rhs.fraction { return lhs.fraction < rhs.fraction }
            return lhs.index > rhs.index
        }
        return best.map { all[$0.index] } ?? all.first
    }

    func earliestReset(after now: Date) -> Date? {
        flatMap(\.sections).compactMap(\.resetAt).filter { $0 > now }.min()
    }
}
