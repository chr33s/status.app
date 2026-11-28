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

/// Semantic meter identity. Titles are for display; this id is what sync compares.
enum QuotaMeterIdentity {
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

/// One normalized meter inside a versioned quota payload.
struct QuotaMeterValue: Codable, Sendable, Equatable {
    var id: String
    var title: String
    var fraction: Double?
    var used: Double?
    var remaining: Double?
    var limit: Double?
    var unit: String?
    var resetAt: Date?
    var windowID: String?
    var leading: String? = nil
    var status: String? = nil
}

/// Versioned JSON stored on a quota observation. Reset instants stay absolute.
struct QuotaPayload: Codable, Sendable, Equatable {
    static let currentVersion: Int64 = 1

    var version: Int64
    var planName: String?
    var note: String?
    var meters: [QuotaMeterValue]

    init(version: Int64 = currentVersion, planName: String?, note: String?, meters: [QuotaMeterValue]) {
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
                let defaultLeading = section.fraction.map { Format.percentUsed($0) }
                let customLeading = (!section.leading.isEmpty && section.leading != defaultLeading)
                    ? section.leading
                    : nil
                let status = section.resetAt == nil ? section.trailing : nil
                return QuotaMeterValue(
                    id: section.meterID ?? QuotaMeterIdentity.semanticID(forTitle: section.title),
                    title: section.title,
                    fraction: section.fraction,
                    used: section.used,
                    remaining: section.remaining,
                    limit: section.limit,
                    unit: section.unit ?? (section.fraction != nil ? "fraction" : nil),
                    resetAt: section.resetAt,
                    windowID: section.windowID,
                    leading: customLeading,
                    status: status
                )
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
