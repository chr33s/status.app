import Foundation

/// One provider plus account/quota scope after duplicate and freshness selection.
struct ProjectedScope: Sendable, Equatable, Identifiable {
    var providerID: String
    var accountScopeKey: String
    var scopeResolved: Bool
    var freshness: ReadingFreshness
    var observationID: UUID?
    var originInstallationID: String?
    var originSequence: Int64?
    var observedAt: Date?
    var providerObservedAt: Date?
    var originLabel: String?
    var payload: QuotaPayload?
    var incompatibleVersion: Int64?

    var id: String { "\(providerID)|\(accountScopeKey)" }

    var peakFraction: Double? { peakFraction(at: Date()) }

    /// Highest fill among meters whose window is still open. A percentage from a
    /// window that has ended is no longer the account's usage.
    func peakFraction(at now: Date) -> Double? {
        guard freshness != .incompatible else { return nil }
        return payload?.meters
            .filter { meter in meter.resetAt.map { $0 > now } ?? true }
            .compactMap(\.fraction)
            .max()
    }

    /// Rebuilds display meters from the stored payload. Countdowns use `now` on this device.
    func usageSnapshot(now: Date) -> UsageSnapshot? {
        guard let payload, let observedAt, freshness != .incompatible else { return nil }
        var snapshot = UsageSnapshot()
        snapshot.planName = payload.planName
        snapshot.note = payload.note
        snapshot.fetchedAt = observedAt
        snapshot.providerObservedAt = providerObservedAt
        snapshot.sections = payload.meters.map { meter in
            var section = meter
            section.leading = meter.displayLeading
            section.trailing = meter.trailingText(at: now)
            return section
        }
        return snapshot
    }
}

/// Selects one reading per provider and account scope.
///
/// Percentages are never summed. A far-future device clock cannot outrank a plausible
/// reading. `observedAt` is copied from the record that won; importing a row does not
/// stamp it with the import time.
enum QuotaProjection {
    /// Device clocks more than this far ahead of the reader are not ordering times.
    static let futureSkewLimit: TimeInterval = 10 * 60

    /// A reading this old with no window still open describes an account or a Mac
    /// that stopped reporting (logged out, retired, reinstalled).
    static let defaultRetirementAge: TimeInterval = 14 * 24 * 3_600

    static func project(
        _ observations: [QuotaObservationValue],
        now: Date,
        retirementAge: TimeInterval? = defaultRetirementAge
    ) -> [ProjectedScope] {
        let live = withoutSuperseded(observations, now: now)
        let groups = Dictionary(grouping: live) { "\($0.providerID)\n\($0.accountScopeKey)" }
        return groups.values
            .compactMap { projectGroup($0, now: now) }
            .filter { !isRetired($0, now: now, retirementAge: retirementAge) }
            .sorted { lhs, rhs in
                if lhs.providerID != rhs.providerID { return lhs.providerID < rhs.providerID }
                return lhs.accountScopeKey < rhs.accountScopeKey
            }
    }

    /// One installation reads one account per provider at a time. Once it has
    /// published under another scope (an account switch, or an unresolved scope
    /// that later resolved), its readings for the earlier scope describe a login
    /// it no longer has, so they leave the projection. Readings other
    /// installations made for that scope are kept.
    private static func withoutSuperseded(
        _ observations: [QuotaObservationValue],
        now: Date
    ) -> [QuotaObservationValue] {
        struct Source: Hashable {
            var providerID: String
            var installation: String
        }
        var newest: [Source: QuotaObservationValue] = [:]
        for observation in observations where orderingDate(observation, now: now) != nil {
            let source = Source(providerID: observation.providerID, installation: observation.originInstallationID)
            if let existing = newest[source], !isStrictlyLater(observation, than: existing) { continue }
            newest[source] = observation
        }
        return observations.filter { observation in
            let source = Source(providerID: observation.providerID, installation: observation.originInstallationID)
            guard let current = newest[source], current.accountScopeKey != observation.accountScopeKey else {
                return true
            }
            // A tie is not evidence of a switch, so both scopes stay.
            return !isStrictlyLater(current, than: observation)
        }
    }

    /// Order of two readings from one installation: its own sequence within an
    /// epoch, its own clock across epochs. Equal positions are not ordered.
    private static func isStrictlyLater(_ lhs: QuotaObservationValue, than rhs: QuotaObservationValue) -> Bool {
        if lhs.originEpoch == rhs.originEpoch {
            return lhs.originSequence > rhs.originSequence
        }
        return lhs.observedAt > rhs.observedAt
    }

    private static func isRetired(_ scope: ProjectedScope, now: Date, retirementAge: TimeInterval?) -> Bool {
        guard let retirementAge, let observedAt = scope.observedAt,
              now.timeIntervalSince(observedAt) > retirementAge else { return false }
        let resets = scope.payload?.meters.compactMap(\.resetAt) ?? []
        return !resets.contains { $0 > now }
    }

    private struct Decoded {
        var value: QuotaObservationValue
        var payload: QuotaPayload
    }

    private static func projectGroup(_ observations: [QuotaObservationValue], now: Date) -> ProjectedScope? {
        let unique = deduped(observations)
        guard !unique.isEmpty else { return nil }

        var decoded: [Decoded] = []
        var unsupported: [QuotaObservationValue] = []
        for observation in unique {
            switch QuotaPayloadCodec.decode(observation.payload, declaredVersion: observation.payloadVersion) {
            case let .success(payload):
                decoded.append(Decoded(value: observation, payload: payload))
            case .unsupported:
                unsupported.append(observation)
            case .invalid:
                continue
            }
        }

        let newestUnsupported = unsupported.max(by: { isNewerUnsupported($1, than: $0, now: now) })

        guard !decoded.isEmpty else {
            return newestUnsupported.map(incompatibleScope(from:))
        }

        let plausible = decoded.filter { orderingDate($0.value, now: now) != nil }
        let eligible = latestPerStream(plausible)
        guard let winner = eligible.max(by: { isBetter($1, than: $0, now: now) }) else {
            if let incompatible = newestUnsupported, orderingDate(incompatible, now: now) != nil {
                return incompatibleScope(from: incompatible)
            }
            return nil
        }

        // If a newer device published a plausible reading in a newer payload version,
        // surface compatibility rather than silently sticking on an older v1 row.
        if let incompatible = newestUnsupported,
           let incompatibleDate = orderingDate(incompatible, now: now),
           let winnerDate = orderingDate(winner.value, now: now),
           incompatibleDate > winnerDate {
            return incompatibleScope(from: incompatible)
        }

        let resets = winner.payload.meters.compactMap(\.resetAt)
        let freshness: ReadingFreshness = !resets.isEmpty && resets.contains(where: { $0 <= now })
            ? .expiredWindow
            : .current
        return ProjectedScope(
            providerID: winner.value.providerID,
            accountScopeKey: winner.value.accountScopeKey,
            scopeResolved: winner.value.scopeResolved,
            freshness: freshness,
            observationID: winner.value.observationID,
            originInstallationID: winner.value.originInstallationID,
            originSequence: winner.value.originSequence,
            observedAt: winner.value.observedAt,
            providerObservedAt: winner.value.providerObservedAt,
            originLabel: winner.value.originLabel,
            payload: winner.payload,
            incompatibleVersion: nil
        )
    }

    private static func incompatibleScope(from incompatible: QuotaObservationValue) -> ProjectedScope {
        ProjectedScope(
            providerID: incompatible.providerID,
            accountScopeKey: incompatible.accountScopeKey,
            scopeResolved: incompatible.scopeResolved,
            freshness: .incompatible,
            observationID: nil,
            originInstallationID: nil,
            originSequence: nil,
            observedAt: incompatible.observedAt,
            providerObservedAt: nil,
            originLabel: incompatible.originLabel,
            payload: nil,
            incompatibleVersion: incompatible.payloadVersion
        )
    }

    /// Duplicate logical ids contribute one record. Fractions are not added.
    private static func deduped(_ observations: [QuotaObservationValue]) -> [QuotaObservationValue] {
        var byID: [UUID: QuotaObservationValue] = [:]
        for observation in observations {
            if let existing = byID[observation.observationID] {
                byID[observation.observationID] = comesAfter(observation, existing) ? observation : existing
            } else {
                byID[observation.observationID] = observation
            }
        }
        return Array(byID.values)
    }

    /// Within one installation epoch, the highest origin sequence is that stream's candidate.
    private static func latestPerStream(_ decoded: [Decoded]) -> [Decoded] {
        struct Stream: Hashable {
            var installation: String
            var epoch: UUID
        }
        var best: [Stream: Decoded] = [:]
        for item in decoded {
            let key = Stream(installation: item.value.originInstallationID, epoch: item.value.originEpoch)
            if let existing = best[key] {
                if item.value.originSequence > existing.value.originSequence
                    || (item.value.originSequence == existing.value.originSequence && comesAfter(item.value, existing.value)) {
                    best[key] = item
                }
            } else {
                best[key] = item
            }
        }
        return Array(best.values)
    }

    /// Trustworthy provider time when it is not far in the future; otherwise a plausible `observedAt`.
    private static func orderingDate(_ value: QuotaObservationValue, now: Date) -> Date? {
        if let provider = value.providerObservedAt, !isFarFuture(provider, now: now) {
            return provider
        }
        if !isFarFuture(value.observedAt, now: now) {
            return value.observedAt
        }
        return nil
    }

    private static func isFarFuture(_ date: Date, now: Date) -> Bool {
        date.timeIntervalSince(now) > futureSkewLimit
    }

    private static func compareDates(_ lhs: Date?, _ rhs: Date?) -> Bool? {
        switch (lhs, rhs) {
        case let (left?, right?) where left != right: return left > right
        case (_?, nil): return true
        case (nil, _?): return false
        default: return nil
        }
    }

    private static func isNewerUnsupported(
        _ lhs: QuotaObservationValue,
        than rhs: QuotaObservationValue,
        now: Date
    ) -> Bool {
        if let ordered = compareDates(orderingDate(lhs, now: now), orderingDate(rhs, now: now)) {
            return ordered
        }
        if lhs.observedAt != rhs.observedAt { return lhs.observedAt > rhs.observedAt }
        return comesAfter(lhs, rhs)
    }

    private static func isBetter(_ lhs: Decoded, than rhs: Decoded, now: Date) -> Bool {
        if let ordered = compareDates(orderingDate(lhs.value, now: now), orderingDate(rhs.value, now: now)) {
            return ordered
        }
        let leftReset = lhs.payload.meters.compactMap(\.resetAt).max()
        let rightReset = rhs.payload.meters.compactMap(\.resetAt).max()
        if let ordered = compareDates(leftReset, rightReset) {
            return ordered
        }
        return comesAfter(lhs.value, rhs.value)
    }

    private static func comesAfter(_ lhs: QuotaObservationValue, _ rhs: QuotaObservationValue) -> Bool {
        if lhs.originSequence != rhs.originSequence { return lhs.originSequence > rhs.originSequence }
        if lhs.originEpoch != rhs.originEpoch { return lhs.originEpoch.uuidString > rhs.originEpoch.uuidString }
        if lhs.originInstallationID != rhs.originInstallationID {
            return lhs.originInstallationID > rhs.originInstallationID
        }
        if lhs.observedAt != rhs.observedAt { return lhs.observedAt > rhs.observedAt }
        return lhs.observationID.uuidString > rhs.observationID.uuidString
    }
}

/// Keeps a short history per source without dropping the only reading from an offline source.
/// Rows are not deleted for age: `QuotaProjection` stops showing a scope that was
/// superseded or stopped reporting, and the rows stay bounded per stream.
enum QuotaRetention {
    static let maxPerStream = 8

    static func idsToDelete(_ observations: [QuotaObservationValue]) -> Set<UUID> {
        let groups = Dictionary(grouping: observations) {
            "\($0.providerID)|\($0.accountScopeKey)|\($0.originInstallationID)|\($0.originEpoch.uuidString)"
        }
        var doomed = Set<UUID>()
        for group in groups.values where group.count > maxPerStream {
            let sorted = group.sorted { lhs, rhs in
                if lhs.originSequence != rhs.originSequence { return lhs.originSequence > rhs.originSequence }
                return lhs.observationID.uuidString > rhs.observationID.uuidString
            }
            for observation in sorted.dropFirst(maxPerStream) {
                doomed.insert(observation.observationID)
            }
        }
        return doomed
    }
}

/// Sync wording is availability of this Mac's store. A local save is not delivery to other devices.
enum SyncAvailability: Sendable, Equatable {
    case off
    case unavailable
    case cached
    case savedLocally

    /// Mac menu copy. The phone passes its own device name and `collectsLocally: false`.
    var statusText: String {
        statusText(device: "Mac", collectsLocally: true)
    }

    func statusText(device: String, collectsLocally: Bool) -> String {
        switch self {
        case .off:
            return "iCloud sync is off on this \(device)"
        case .unavailable:
            return collectsLocally
                ? "iCloud unavailable — showing cached data"
                : "iCloud unavailable — showing the last imported reading"
        case .cached:
            return collectsLocally ? "Showing cached data" : "Showing the last imported reading"
        case .savedLocally:
            return collectsLocally
                ? "Saved on this \(device)"
                : "iCloud is available — showing the latest imported reading"
        }
    }
}

enum SyncAvailabilityResolver {
    static func resolve(syncEnabled: Bool, accountIsAvailable: Bool?) -> SyncAvailability {
        guard syncEnabled else { return .off }
        guard let accountIsAvailable else { return .cached }
        return accountIsAvailable ? .savedLocally : .unavailable
    }
}
