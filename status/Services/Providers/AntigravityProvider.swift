import Foundation
import os

private let log = Logger(subsystem: "app.status", category: "provider.antigravity")

/// Antigravity (Google's AI IDE) usage via the OAuth login the Antigravity app /
/// `agy` CLI keeps in the Keychain — no API key.
///
/// Mirrors openusage's Cloud Code strategy:
///  1. `retrieveUserQuotaSummary` — the authoritative source: two shared pools
///     (Gemini, and every non-Gemini model shown as "Claude"), each with a
///     weekly window and, on some tiers, a rolling 5-hour window.
///  2. Builds without that endpoint fall back to `loadCodeAssist` +
///     `retrieveUserQuota`, whose per-model buckets are merged into the two
///     pools by keeping each pool's worst remaining fraction (5-hour only).
///
/// ── Verify on a real Mac ──
/// These are `v1internal` (undocumented) endpoints reverse-engineered from the
/// Antigravity app; shapes are isolated here. Each call tries the daily base
/// first, then production. The two deployments disagree about the same
/// account: production answers a "no window open" sentinel (100% remaining)
/// or a stale, already-expiring window for accounts metered on daily, while
/// daily omits whole groups (e.g. the Gemini pool) for some accounts. The quota
/// summary is therefore fetched from *both* and merged per bucket, daily
/// preferred; other calls take the first success. Only a 401 is propagated so the store can refresh —
/// this API answers 403 "You do not have a valid license" to well-authenticated
/// requests it merely dislikes (e.g. quota calls without `project`), which
/// must not be surfaced as an expired session.
struct AntigravityProvider: UsageProviding {
    /// Performs a POST and returns the result, throwing `ProviderError.http` on
    /// non-2xx. Injectable for tests.
    typealias Transport = @Sendable (URL, [String: String], Data) async throws -> HTTPResult

    static let baseURLs = [
        URL(string: "https://daily-cloudcode-pa.googleapis.com")!,
        URL(string: "https://cloudcode-pa.googleapis.com")!,
    ]
    static let summaryPath = "v1internal:retrieveUserQuotaSummary"
    static let loadPath = "v1internal:loadCodeAssist"
    static let quotaPath = "v1internal:retrieveUserQuota"
    /// The `agy` CLI's User-Agent. The daily deployment gates the summary's
    /// Gemini group on it: a bare `antigravity` (or an `antigravity/cli/` version
    /// below the CLI's current release, e.g. 1.0.0) gets only the Claude/GPT
    /// group. Observed with agy 1.5.21 (Dec 2026); bump if Gemini disappears.
    static let userAgent = "antigravity/cli/1.5.21 (aidev_client; os_type=darwin; arch=arm64; auth_method=consumer)"

    /// Quota-summary buckets matched by exact `bucketId`, in display order. An
    /// unknown future bucket never silently joins a pool. The 5-hour buckets
    /// are kept for tiers that still report them.
    static let summaryBuckets: [(id: String, title: String)] = [
        ("gemini-5h", "Session"),
        ("gemini-weekly", "Weekly"),
        ("3p-5h", "Claude"),
        ("3p-weekly", "Claude Weekly"),
    ]

    private let transport: Transport
    private let now: @Sendable () -> Date

    init(
        transport: @escaping Transport = { url, headers, body in
            try await HTTPClient.send(url, method: "POST", headers: headers, body: body)
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.now = now
    }

    func fetch(_ request: ProviderRequest) async throws -> UsageSnapshot {
        guard case let .oauth(token, _, displayName) = request.credential else {
            return .notice(plan: "Antigravity", "Antigravity has no API-key usage endpoint. Open Antigravity or run `agy` to sign in.")
        }

        let loadBody: [String: Any] = [
            "metadata": [
                "ideType": "ANTIGRAVITY",
                "platform": "PLATFORM_UNSPECIFIED",
                "pluginType": "GEMINI",
            ],
        ]
        let load = try await call(Self.loadPath, token: token, userAgent: Self.userAgent, body: loadBody)
        var snapshot = UsageSnapshot()
        snapshot.planName = load.flatMap { Self.plan(from: $0.json) } ?? displayName ?? "Antigravity"

        let now = now()
        // Both quota endpoints are project-scoped: without `project` they answer
        // 403 "You do not have a valid license" even for a valid, licensed login.
        let project = load?.json["cloudaicompanionProject"].string.flatMap { $0.isEmpty ? nil : $0 }
        snapshot.accountID = project
        let quotaBody: [String: Any] = project.map { ["project": $0] } ?? [:]

        let summaries = try await callEveryBase(Self.summaryPath, token: token, userAgent: Self.userAgent, body: quotaBody)
        if let sections = Self.summarySections(in: summaries.map(\.json), now: now) {
            // A parsed summary — even an empty one — is authoritative; the legacy
            // path would fabricate "fully used" from missing quota info.
            snapshot.sections = sections
            // The summary can omit the Gemini pool entirely (observed on both
            // hosts for free-tier logins) while the legacy quota still reports
            // it, so only that missing pool is filled from the legacy call.
            if !sections.contains(where: { Self.geminiTitles.contains($0.title) }) {
                let quota = try await call(Self.quotaPath, token: token, userAgent: Self.userAgent, body: quotaBody)
                if let gemini = quota.flatMap({ Self.geminiSupplement(in: $0.json, now: now) }) {
                    snapshot.sections.insert(gemini, at: 0)
                }
            }
        } else {
            log.debug("no quota summary; falling back to retrieveUserQuota")
            let quota = try await call(Self.quotaPath, token: token, userAgent: Self.userAgent, body: quotaBody)
            snapshot.sections = quota.map { Self.legacySections(in: $0.json, now: now) } ?? []
        }
        log.info("loaded \(snapshot.sections.count) quota section(s)")
        if snapshot.sections.isEmpty {
            snapshot.note = "Signed in to Antigravity. No quota was returned for this account."
        }
        return snapshot
    }

    /// POSTs `path` against each base URL in turn and returns the first
    /// success, or nil when every base failed.
    private func call(_ path: String, token: String, userAgent: String, body: [String: Any]) async throws -> HTTPResult? {
        try await callBases(path, token: token, userAgent: userAgent, body: body, stopAtFirstSuccess: true).first
    }

    /// POSTs `path` against every base URL and returns each success, in base
    /// order. Used for the quota summary, whose deployments must be merged.
    private func callEveryBase(_ path: String, token: String, userAgent: String, body: [String: Any]) async throws -> [HTTPResult] {
        try await callBases(path, token: token, userAgent: userAgent, body: body, stopAtFirstSuccess: false)
    }

    /// A 401 (expired/revoked token) propagates so the store can refresh — the
    /// same token fails everywhere. Other HTTP answers, including this API's
    /// 403 licensing response, are logged and the next base is tried, so the
    /// caller falls back instead of demanding a needless re-auth. Cancellation
    /// propagates at once, and a transport error propagates when no base
    /// produced a response.
    private func callBases(
        _ path: String, token: String, userAgent: String, body: [String: Any], stopAtFirstSuccess: Bool
    ) async throws -> [HTTPResult] {
        let payload = try JSONSerialization.data(withJSONObject: body)
        let headers = [
            "Authorization": "Bearer \(token)",
            "Content-Type": "application/json",
            "Accept": "application/json",
            "User-Agent": userAgent,
        ]
        var results: [HTTPResult] = []
        var transportFailure: Error?
        for base in Self.baseURLs {
            do {
                results.append(try await transport(base.appendingPathComponent(path), headers, payload))
                if stopAtFirstSuccess { break }
            } catch let error as ProviderError {
                if case let .http(status, message) = error, status == 401 {
                    log.error("\(path, privacy: .public) unauthorized on \(base.host() ?? "", privacy: .public): \(message, privacy: .public)")
                    throw error
                }
                log.notice("\(path, privacy: .public) failed on \(base.host() ?? "", privacy: .public): \(error.localizedDescription, privacy: .public)")
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                    throw error
                }
                transportFailure = error
                log.notice("\(path, privacy: .public) failed on \(base.host() ?? "", privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        // No base answered at all (offline, DNS, timeout): the fetch failed.
        // Returning nothing here would be stored as "no quota for this account".
        if results.isEmpty, let transportFailure { throw transportFailure }
        return results
    }

    // MARK: Parsing

    /// `retrieveUserQuotaSummary` → up to four pool sections. Nil when the body
    /// has no `groups` (not a summary). Buckets without a usable
    /// `remainingFraction` are dropped rather than guessed.
    static func summarySections(in json: JSON, now: Date = Date()) -> [UsageSection]? {
        summarySections(in: [json], now: now)
    }

    /// Merges `retrieveUserQuotaSummary` bodies from several deployments (in
    /// base order, primary first) into up to four pool sections. A bucket keeps
    /// the first deployment's report unless that report is a "no window open"
    /// sentinel (fully remaining, no reset time), so a sentinel never hides real
    /// usage and a host that omits a group never hides the group. Lowest
    /// remaining does *not* win: production has been seen reporting a stale
    /// Gemini weekly window (lower fraction, reset within the hour) while daily
    /// — which `agy` matches — reported the live one. Nil when no body is a
    /// summary (none has `groups`).
    static func summarySections(in responses: [JSON], now: Date = Date()) -> [UsageSection]? {
        var pooled: [String: JSON] = [:]
        var parsedAny = false
        for json in responses {
            let root = json["response"]["groups"].value == nil ? json : json["response"]
            guard root["groups"].value != nil else { continue }
            parsedAny = true
            for bucket in root["groups"].array.flatMap(\.["buckets"].array) {
                guard let id = bucket["bucketId"].string,
                      let remaining = bucket["remainingFraction"].double else { continue }
                if let existing = pooled[id], !isNoWindowSentinel(existing) || remaining >= 1 { continue }
                pooled[id] = bucket
            }
        }
        guard parsedAny else { return nil }
        return summaryBuckets.compactMap { spec in
            pooled[spec.id].map { section(title: spec.title, remaining: $0["remainingFraction"].double ?? 0,
                                          reset: $0["resetTime"].string, now: now) }
        }
    }

    /// A bucket reporting a full allowance with no reset time: no window is
    /// open on that deployment, so another deployment's report is preferred.
    private static func isNoWindowSentinel(_ bucket: JSON) -> Bool {
        (bucket["remainingFraction"].double ?? 0) >= 1 && (bucket["resetTime"].string ?? "").isEmpty
    }

    static let geminiTitles: Set<String> = ["Session", "Weekly"]

    /// The Gemini pool from a legacy `retrieveUserQuota` body (worst remaining
    /// fraction across Gemini models), titled by how far away its reset is:
    /// a window closing within a day is the 5-hour "Session", otherwise
    /// "Weekly". Used only when the quota summary omits the Gemini group.
    static func geminiSupplement(in json: JSON, now: Date = Date()) -> UsageSection? {
        var worst: (remaining: Double, reset: String?)?
        for bucket in json["buckets"].array {
            guard let model = bucket["modelId"].string, model.lowercased().contains("gemini"),
                  let remaining = bucket["remainingFraction"].double else { continue }
            if let existing = worst, existing.remaining <= remaining { continue }
            worst = (remaining, bucket["resetTime"].string)
        }
        guard let worst else { return nil }
        let isSession = SessionUsage.resetDate(from: worst.reset, now: now)
            .map { $0.timeIntervalSince(now) < 24 * 3_600 } ?? false
        return section(title: isSession ? "Session" : "Weekly", remaining: worst.remaining, reset: worst.reset, now: now)
    }

    /// Legacy `retrieveUserQuota` buckets merged into the Gemini ("Session") and
    /// non-Gemini ("Claude") 5-hour pools, worst remaining fraction wins. A
    /// bucket with no fraction is treated as depleted, matching openusage.
    static func legacySections(in json: JSON, now: Date = Date()) -> [UsageSection] {
        var pooled: [String: (remaining: Double, reset: String?)] = [:]
        for bucket in json["buckets"].array {
            guard let model = bucket["modelId"].string, !model.isEmpty else { continue }
            let pool = model.lowercased().contains("gemini") ? "Session" : "Claude"
            let remaining = bucket["remainingFraction"].double ?? 0
            if let existing = pooled[pool], existing.remaining <= remaining { continue }
            pooled[pool] = (remaining, bucket["resetTime"].string)
        }
        return ["Session", "Claude"].compactMap { title in
            pooled[title].map { section(title: title, remaining: $0.remaining, reset: $0.reset, now: now) }
        }
    }

    static func section(title: String, remaining: Double, reset: String?, now: Date = Date()) -> UsageSection {
        let used = min(max(1 - remaining, 0), 1)
        var section = UsageSection(title: title, fraction: used, leading: Format.percentUsed(used), trailing: nil)
        if let date = SessionUsage.resetDate(from: reset, now: now) {
            section.trailing = Format.resetCountdown(to: date, now: now)
            section.resetAt = date
        }
        section.meterID = UsageSection.semanticID(forTitle: title)
        return section
    }

    /// `loadCodeAssist` tier → short plan label ("Gemini Code Assist in Google
    /// One AI Pro" → "Antigravity Pro"). Paid tier preferred over current tier.
    static func plan(from json: JSON) -> String? {
        guard let raw = json["paidTier"]["name"].string ?? json["currentTier"]["name"].string,
              !raw.isEmpty else { return nil }
        for keyword in ["Ultra", "Pro", "Free"] where raw.localizedCaseInsensitiveContains(keyword) {
            return "Antigravity \(keyword)"
        }
        return raw
    }
}
