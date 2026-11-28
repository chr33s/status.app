import Foundation

/// How fresh a selected reading is. An unsupported payload is `.incompatible`,
/// never a successful empty meter. The widget payload stores this so it does not
/// compare a free string.
enum ReadingFreshness: String, Sendable, Equatable, Codable {
    case current
    case expiredWindow
    case needsRefresh
    case incompatible
}

/// Absolute reset instant for one meter in the widget payload.
struct SharedMeter: Codable, Sendable, Equatable {
    var id: String
    var title: String
    var fraction: Double?
    var resetAt: Date?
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
    /// Absolute reset dates. The widget formats countdowns on this device.
    var meters: [SharedMeter]? = nil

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
            freshness: .current,
            meters: [
                SharedMeter(id: "session", title: "Session", fraction: session, resetAt: nil),
                SharedMeter(id: "weekly", title: "Weekly", fraction: weekly, resetAt: nil),
            ]
        )
    }
}

extension SharedProviderUsage {
    var weeklyFraction: Double? { clampedFraction(weekly: true) }
    var sessionFraction: Double? { clampedFraction(weekly: false) }

    /// Weekly meter when present, otherwise the other meter. Fractions are never added.
    var primaryMeter: SharedMeter? {
        meter(weekly: true) ?? meter(weekly: false)
    }

    /// Finite 0...1 fraction for safe drawing in rings and gauges.
    static func clamped(_ fraction: Double?) -> Double? {
        guard let fraction, fraction.isFinite else { return nil }
        return min(max(fraction, 0), 1)
    }

    func meter(weekly: Bool) -> SharedMeter? {
        if let meters, !meters.isEmpty {
            let candidates = meters.filter { weekly ? isWeeklyMeter($0) : isSessionMeter($0) }
            return candidates.first { $0.fraction != nil } ?? candidates.first
        }
        let sections = snapshot?.sections.filter { weekly ? isWeeklySection($0) : isSessionSection($0) } ?? []
        guard let section = sections.first(where: { $0.fraction != nil }) ?? sections.first else {
            return nil
        }
        return SharedMeter(
            id: section.meterID ?? section.title,
            title: section.title,
            fraction: section.fraction,
            resetAt: section.resetAt
        )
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

    /// Account label safe to show on the Home Screen. Lock Screen layouts omit it.
    var accountCaption: String? {
        guard let accountScopeKey, !accountScopeKey.isEmpty else { return nil }
        if accountScopeKey.hasPrefix("acct:") {
            return Self.formattedAccountID(String(accountScopeKey.dropFirst(5)))
        }
        if accountScopeKey.hasPrefix("unresolved:") { return "One Mac" }
        return nil
    }

    func provenanceLine(at now: Date = Date()) -> String {
        let who = originLabel.map { "From \($0)" } ?? provider.displayName
        guard let observedAt else { return who }
        return "\(who) · \(Format.updated(observedAt, now: now))"
    }

    func windowEnded(at now: Date) -> Bool {
        if freshness == .expiredWindow { return true }
        let resets = meters?.compactMap(\.resetAt) ?? []
        return !resets.isEmpty && resets.contains { $0 <= now }
    }

    func percentLabel(_ fraction: Double?) -> String {
        guard let clamped = Self.clamped(fraction) else { return "—" }
        return "\(Int((clamped * 100).rounded()))%"
    }

    private func clampedFraction(weekly: Bool) -> Double? {
        Self.clamped(meter(weekly: weekly)?.fraction)
    }

    private func isWeeklyMeter(_ meter: SharedMeter) -> Bool {
        isWeekly(meter.title) || isWeekly(meter.id)
    }

    private func isWeeklySection(_ section: UsageSection) -> Bool {
        isWeekly(section.title) || isWeekly(section.meterID ?? "")
    }

    private func isSessionMeter(_ meter: SharedMeter) -> Bool {
        !isWeeklyMeter(meter) && !isAuxiliary(meter.title) && !isAuxiliary(meter.id)
    }

    private func isSessionSection(_ section: UsageSection) -> Bool {
        !isWeeklySection(section) && !isAuxiliary(section.title) && !isAuxiliary(section.meterID ?? "")
    }

    private func isWeekly(_ value: String) -> Bool {
        value.localizedCaseInsensitiveContains("week")
    }

    private func isAuxiliary(_ value: String) -> Bool {
        let lower = value.lowercased()
        return lower == "extra-usage"
            || lower == "extra usage"
            || lower == "credits"
            || lower == "spend-limit"
            || lower == "spend limit"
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
}
