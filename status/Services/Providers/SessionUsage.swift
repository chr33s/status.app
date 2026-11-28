import Foundation

/// Shared helpers for building subscription "session limit" meters from the
/// data returned by the Claude Code / Codex back-ends.
enum SessionUsage {
    /// Interprets a reset value that may be a unix timestamp (seconds) or an
    /// RFC3339 string, returning the absolute reset date.
    static func resetDate(from raw: String?, now: Date = Date()) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        if let epoch = Double(raw) {
            guard epoch.isFinite else { return nil }
            // Heuristic: values far in the future are absolute epochs; small
            // values are "seconds from now".
            return epoch > 10_000_000_000
                ? Date(timeIntervalSince1970: epoch / 1000)
                : (epoch > 1_000_000_000
                    ? Date(timeIntervalSince1970: epoch)
                    : now.addingTimeInterval(epoch))
        }
        if let seconds = duration(from: raw) { return now.addingTimeInterval(seconds) }
        return Format.parseISO8601(raw)
    }

    /// Parses Go-style durations such as `12ms`, `6m0s` or `1h2m3.5s`
    /// (OpenAI / xAI `x-ratelimit-reset-*` headers) into seconds.
    static func duration(from raw: String) -> TimeInterval? {
        let units: [String: Double] = ["ms": 0.001, "s": 1, "m": 60, "h": 3_600, "d": 86_400]
        let scanner = Scanner(string: raw)
        var total = 0.0
        var matched = false
        while !scanner.isAtEnd {
            guard let value = scanner.scanDouble(), value.isFinite,
                  let unit = scanner.scanCharacters(from: .letters),
                  let scale = units[unit] else { return nil }
            total += value * scale
            matched = true
        }
        return matched ? total : nil
    }

    /// Meter title for a rate-limit window of `seconds`: Session under a day,
    /// Weekly up to about a week, Monthly around a month, otherwise the length
    /// in days. A monthly limit is never labelled Weekly.
    static func windowTitle(seconds: Double) -> String {
        let day = 24.0 * 3_600
        if seconds < day { return "Session" }
        if seconds <= 8 * day { return "Weekly" }
        if seconds >= 28 * day, seconds <= 31 * day { return "Monthly" }
        return "\(Int((seconds / day).rounded()))-Day"
    }

    /// Short window length such as `90m`, `5h` or `30d`.
    static func windowLength(seconds: Double) -> String {
        let hours = seconds / 3_600
        if hours < 2 { return "\(Int((seconds / 60).rounded()))m" }
        if hours < 48 { return "\(Int(hours.rounded()))h" }
        return "\(Int((hours / 24).rounded()))d"
    }

    /// Builds a meter from a rate-limit "window" object of the shape returned
    /// by Codex's `wham/usage`:
    /// `{ used_percent, limit_window_seconds, reset_after_seconds, reset_at }`.
    /// The title comes from the window length (`windowTitle`); `fallbackTitle`
    /// applies when the length is absent. A zero-length window is the
    /// backend's "no such limit" placeholder and yields nil.
    static func windowSection(_ json: JSON, fallbackTitle: String, now: Date = Date()) -> UsageSection? {
        guard let percent = json["used_percent"].double else { return nil }
        let seconds = json["limit_window_seconds"].double
        if let seconds, seconds <= 0 { return nil }
        let fraction = min(max(percent / 100, 0), 1)
        var section = UsageSection(
            title: seconds.map(windowTitle(seconds:)) ?? fallbackTitle,
            fraction: fraction,
            leading: Format.percentUsed(fraction),
            trailing: nil
        )
        let resetAt = resetDate(from: json["reset_at"].string, now: now)
            ?? json["reset_after_seconds"].double.map({ now.addingTimeInterval($0) })
        if let resetAt {
            section.trailing = Format.resetCountdown(to: resetAt, now: now)
            section.resetAt = resetAt
        }
        section.meterID = UsageSection.semanticID(forTitle: section.title)
        return section
    }

    /// Builds a meter from `limit` / `remaining` / `reset` values (Anthropic's
    /// legacy rate-limit headers, still used for API-key callers).
    static func limitSection(title: String, limit: Double?, remaining: Double?, reset: String?, now: Date = Date()) -> UsageSection? {
        guard let limit, limit > 0, let remaining else { return nil }
        let used = max(0, limit - remaining)
        let fraction = min(max(used / limit, 0), 1)
        return utilizationSection(title: title, utilization: fraction, reset: reset, now: now)
    }

    /// Parses a numeric response header, rejecting non-finite values.
    static func headerNumber(_ result: HTTPResult, _ name: String) -> Double? {
        result.header(name).flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil }
    }

    /// Requests / Tokens meters from OpenAI-style `x-ratelimit-*` headers
    /// (shared by the OpenAI and xAI APIs).
    static func openAIRateLimitSections(_ result: HTTPResult, now: Date = Date()) -> [UsageSection] {
        [("Requests", "requests"), ("Tokens", "tokens")].compactMap { title, kind in
            limitSection(
                title: title,
                limit: headerNumber(result, "x-ratelimit-limit-\(kind)"),
                remaining: headerNumber(result, "x-ratelimit-remaining-\(kind)"),
                reset: result.header("x-ratelimit-reset-\(kind)"),
                now: now
            )
        }
    }

    /// Builds a meter from a single `utilization` fraction (0-1) and reset
    /// time — Anthropic's current Claude Code unified rate-limit headers
    /// (`anthropic-ratelimit-unified-{5h,7d}-utilization`).
    static func utilizationSection(title: String, utilization: Double?, reset: String?, now: Date = Date()) -> UsageSection? {
        guard let utilization, utilization.isFinite else { return nil }
        let fraction = min(max(utilization, 0), 1)
        var section = UsageSection(
            title: title,
            fraction: fraction,
            leading: Format.percentUsed(fraction),
            trailing: nil
        )
        if let resetAt = resetDate(from: reset, now: now) {
            section.trailing = Format.resetCountdown(to: resetAt, now: now)
            section.resetAt = resetAt
        }
        section.meterID = UsageSection.semanticID(forTitle: title)
        return section
    }
}
