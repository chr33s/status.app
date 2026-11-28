import Foundation

/// Stable, non-secret identity for the account and quota scope that produced a reading.
///
/// Unresolved scopes stay tied to the installation that collected them. They are not
/// merged by provider, plan name, email label, or access-token hash.
struct AccountScope: Sendable, Equatable, Hashable {
    var providerID: String
    var key: String
    var resolved: Bool

    /// `accountID` is the provider's stable account identifier. Tokens and API keys never enter the scope.
    static func capture(providerID: String, accountID: String?, installationID: String) -> AccountScope {
        if let accountID {
            let stable = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !stable.isEmpty {
                return AccountScope(providerID: providerID, key: "acct:\(stable)", resolved: true)
            }
        }
        return unresolved(providerID: providerID, installationID: installationID)
    }

    static func unresolved(providerID: String, installationID: String) -> AccountScope {
        AccountScope(providerID: providerID, key: "unresolved:\(installationID)", resolved: false)
    }
}

/// Versioned JSON stored on a quota observation. Reset instants stay absolute;
/// relative countdown text is stripped before storage and formatted on the reader.
struct QuotaPayload: Codable, Sendable, Equatable {
    static let currentVersion: Int64 = 1

    var version: Int64
    var planName: String?
    var note: String?
    var meters: [UsageSection]

    init(version: Int64 = currentVersion, planName: String?, note: String?, meters: [UsageSection]) {
        self.version = version
        self.planName = planName
        self.note = note
        self.meters = meters
    }

    init(snapshot: UsageSnapshot) {
        self.init(
            version: Self.currentVersion,
            planName: snapshot.planName,
            note: snapshot.note,
            meters: snapshot.sections.map { section in
                var clean = section
                clean.meterID = section.id
                if clean.resetAt != nil {
                    clean.trailing = nil
                }
                return clean
            }
        )
    }
}

enum QuotaPayloadDecode: Sendable, Equatable {
    case success(QuotaPayload)
    case unsupported(Int64)
    case invalid
}

enum QuotaPayloadCodec {
    static func encode(_ payload: QuotaPayload) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(payload)
    }

    /// Unsupported versions are a compatibility result. They are not decoded as an empty success.
    static func decode(_ data: Data, declaredVersion: Int64) -> QuotaPayloadDecode {
        guard declaredVersion == QuotaPayload.currentVersion else {
            return .unsupported(declaredVersion)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(QuotaPayload.self, from: data),
              payload.version == QuotaPayload.currentVersion else {
            return .invalid
        }
        return .success(payload)
    }
}

/// Sendable copy of one immutable quota observation. Persistence maps models into this
/// before any other actor or delayed task sees them.
struct QuotaObservationValue: Sendable, Equatable, Identifiable {
    var observationID: UUID
    var providerID: String
    var accountScopeKey: String
    var scopeResolved: Bool
    var originInstallationID: String
    var originEpoch: UUID
    var originSequence: Int64
    var observedAt: Date
    var providerObservedAt: Date?
    var payloadVersion: Int64
    var payload: Data
    var originLabel: String?

    var id: UUID { observationID }
}
