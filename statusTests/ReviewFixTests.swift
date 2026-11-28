import Foundation
import SwiftData
import Testing
@testable import status

/// Regression tests for the whole-codebase review findings.
struct ReviewFixTests {
    // MARK: Formatting

    @Test func compactChoosesTheUnitAfterRounding() {
        #expect(Format.compact(999_950) == "1M")
        #expect(Format.compact(999_949) == "999.9K")
        #expect(Format.compact(999.5) == "1K")
        #expect(Format.compact(999.4) == "999")
        #expect(Format.compact(1_500) == "1.5K")
        #expect(Format.compact(218_000_000) == "218M")
        #expect(Format.compact(-999_950) == "-1M")
    }

    // MARK: Telemetry

    @Test func pullRequestCountIsNotAnAPIRequestCount() throws {
        let payload: [String: Any] = ["resourceMetrics": [["scopeMetrics": [["metrics": [
            ["name": "claude_code.pull_request.count", "sum": ["dataPoints": [["asInt": "3"]]]],
            ["name": "codex.api_request.count", "sum": ["dataPoints": [["asInt": "7"]]]],
        ]]]]]]
        let parsed = OTelMetricsParser.parse(try JSONSerialization.data(withJSONObject: payload))
        #expect(parsed[.claude]?.requests ?? 0 == 0)
        #expect(parsed[.codex]?.requests == 7)
    }

    // MARK: Codex windows

    private func window(percent: Double, seconds: Double) -> [String: Any] {
        ["used_percent": percent, "limit_window_seconds": seconds, "reset_after_seconds": 3_600]
    }

    @Test func weeklyAndMonthlyWindowsKeepDistinctTitlesAndIDs() {
        let json = JSON(["rate_limit": [
            "primary_window": window(percent: 20, seconds: 7 * 24 * 3_600),
            "secondary_window": window(percent: 60, seconds: 30 * 24 * 3_600),
        ]])
        let sections = CodexProvider.sections(in: json, now: testNow)
        #expect(sections.map(\.title) == ["Weekly", "Monthly"])
        #expect(Set(sections.map(\.id)).count == 2)
        #expect(sections.first { $0.title == "Monthly" }?.fraction == 0.6)
    }

    @Test func twoWindowsOnTheSameSideOfADayAreBothKept() {
        let json = JSON(["rate_limit": [
            "primary_window": window(percent: 10, seconds: 5 * 3_600),
            "secondary_window": window(percent: 30, seconds: 3_600),
        ]])
        let sections = CodexProvider.sections(in: json, now: testNow)
        #expect(sections.count == 2)
        #expect(Set(sections.map(\.id)).count == 2)
        #expect(Set(sections.map(\.title)).count == 2)
        // The shorter window sorts first and keeps the plain title.
        #expect(sections.first?.title == "Session")
        #expect(sections.first?.fraction == 0.3)
        #expect(sections.last?.title == "Session (5h)")
    }

    @Test func monthlyMeterIsTheLongWindowForWidgets() {
        var snapshot = UsageSnapshot()
        var session = UsageSection(title: "Session", fraction: 0.2, leading: "")
        session.meterID = "session"
        var monthly = UsageSection(title: "Monthly", fraction: 0.7, leading: "")
        monthly.meterID = "monthly"
        snapshot.sections = [session, monthly]
        let usage = SharedProviderUsage(provider: .codex, snapshot: snapshot, needsAttention: false)
        #expect(usage.weeklyFraction == 0.7)
        #expect(usage.sessionFraction == 0.2)
    }

    // MARK: Antigravity

    @Test func totalNetworkFailureThrowsInsteadOfReportingNoQuota() async {
        let provider = AntigravityProvider(
            transport: { _, _, _ in throw URLError(.notConnectedToInternet) },
            now: { testNow }
        )
        await #expect(throws: URLError.self) {
            _ = try await provider.fetch(.oauth)
        }
    }

    @Test func oneReachableBaseStillProducesAReading() async throws {
        let summary: [String: Any] = ["groups": [["buckets": [
            ["bucketId": "gemini-weekly", "remainingFraction": 0.25],
        ]]]]
        let provider = AntigravityProvider(
            transport: { url, _, _ in
                if url.host() == AntigravityProvider.baseURLs[0].host() { throw URLError(.timedOut) }
                if url.absoluteString.hasSuffix(AntigravityProvider.loadPath) {
                    return .stub(["cloudaicompanionProject": "proj-1"])
                }
                return .stub(summary)
            },
            now: { testNow }
        )
        let snapshot = try await provider.fetch(.oauth)
        #expect(snapshot.sections.first?.fraction == 0.75)
        #expect(snapshot.accountID == "proj-1")
    }

    // MARK: gh hosts.yml

    @Test func ghHostsUsesTheActiveLoginNotANestedAccount() throws {
        let yaml = """
        github.com:
            git_protocol: https
            users:
                alice:
                    oauth_token: token-alice
                bob:
                    oauth_token: token-bob
            oauth_token: token-alice
            user: alice
        example.com:
            oauth_token: token-other
            user: carol
        """
        let parsed = try #require(LocalCredentials.parseGHHosts(yaml))
        #expect(parsed.0 == "token-alice")
        #expect(parsed.1 == "alice")

        let activeFirst = """
        github.com:
            user: alice
            oauth_token: token-alice
            users:
                alice:
                    oauth_token: token-alice
                bob:
                    oauth_token: token-bob
        """
        #expect(LocalCredentials.parseGHHosts(activeFirst)?.0 == "token-alice")

        let nestedOnly = """
        github.com:
            user: bob
            users:
                alice:
                    oauth_token: token-alice
                bob:
                    oauth_token: token-bob
        """
        let nested = try #require(LocalCredentials.parseGHHosts(nestedOnly))
        #expect(nested.0 == "token-bob")
        #expect(nested.1 == "bob")

        #expect(LocalCredentials.parseGHHosts("github.com:\n    user: alice\n") == nil)
    }

    // MARK: Symlinked CLI files

    @Test func writingThroughASymlinkKeepsTheLinkAndTheTargetsMode() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory
            .appendingPathComponent("status-symlink-\(UUID().uuidString)", isDirectory: true)
        let dotfiles = directory.appendingPathComponent("dotfiles", isDirectory: true)
        let home = directory.appendingPathComponent("home", isDirectory: true)
        try manager.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }

        let target = dotfiles.appendingPathComponent("auth.json")
        try Data("old".utf8).write(to: target)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        let link = home.appendingPathComponent("auth.json")
        try manager.createSymbolicLink(at: link, withDestinationURL: target)

        try SecurityScopedAccess.write(Data("new".utf8), to: link)

        let linkType = try manager.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType
        #expect(linkType == .typeSymbolicLink)
        #expect(try String(contentsOf: target, encoding: .utf8) == "new")
        let mode = try manager.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)

        // A dangling link is written through, not replaced.
        let missing = dotfiles.appendingPathComponent("settings.json")
        let dangling = home.appendingPathComponent("settings.json")
        try manager.createSymbolicLink(at: dangling, withDestinationURL: missing)
        #expect(SecurityScopedAccess.itemExists(at: dangling))
        #expect(!manager.fileExists(atPath: dangling.path))
        try SecurityScopedAccess.write(Data("{}".utf8), to: dangling)
        let danglingType = try manager.attributesOfItem(atPath: dangling.path)[.type] as? FileAttributeType
        #expect(danglingType == .typeSymbolicLink)
        #expect(try String(contentsOf: missing, encoding: .utf8) == "{}")

        // A regular file is still replaced in place with its mode kept.
        let plain = home.appendingPathComponent("plain.json")
        try Data("a".utf8).write(to: plain)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: plain.path)
        try SecurityScopedAccess.write(Data("b".utf8), to: plain)
        #expect(try String(contentsOf: plain, encoding: .utf8) == "b")
        let plainMode = try manager.attributesOfItem(atPath: plain.path)[.posixPermissions] as? NSNumber
        #expect(plainMode?.intValue == 0o600)
    }

    // MARK: Projection

    private let epoch = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

    private func observation(
        scope: String,
        installation: String = "install-a",
        sequence: Int64,
        observedAt: Date,
        fraction: Double = 0.4,
        resetAt: Date? = nil
    ) throws -> QuotaObservationValue {
        var meter = UsageSection(title: "Weekly", fraction: fraction, leading: "")
        meter.meterID = "weekly"
        meter.resetAt = resetAt
        let payload = QuotaPayload(planName: "Pro", note: nil, meters: [meter])
        return QuotaObservationValue(
            observationID: UUID(),
            providerID: "codex",
            accountScopeKey: scope,
            scopeResolved: !scope.hasPrefix("unresolved:"),
            originInstallationID: installation,
            originEpoch: epoch,
            originSequence: sequence,
            observedAt: observedAt,
            providerObservedAt: nil,
            payloadVersion: payload.version,
            payload: try QuotaPayloadCodec.encode(payload),
            originLabel: "Mac"
        )
    }

    @Test func aScopeThisInstallationMovedOffLeavesTheProjection() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = try observation(scope: "acct:old", sequence: 1, observedAt: now.addingTimeInterval(-3_600), fraction: 0.97)
        let ghost = try observation(scope: "unresolved:install-a", sequence: 2, observedAt: now.addingTimeInterval(-1_800))
        let current = try observation(scope: "acct:new", sequence: 3, observedAt: now.addingTimeInterval(-60), fraction: 0.1)
        let projected = QuotaProjection.project([old, ghost, current], now: now)
        #expect(projected.map(\.accountScopeKey) == ["acct:new"])
    }

    @Test func anotherInstallationsReadingForTheOldScopeIsKept() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let mine = try observation(scope: "acct:old", sequence: 1, observedAt: now.addingTimeInterval(-3_600))
        let theirs = try observation(scope: "acct:old", installation: "install-b", sequence: 1, observedAt: now.addingTimeInterval(-7_200))
        let current = try observation(scope: "acct:new", sequence: 2, observedAt: now.addingTimeInterval(-60))
        let projected = QuotaProjection.project([mine, theirs, current], now: now)
        #expect(projected.map(\.accountScopeKey) == ["acct:new", "acct:old"])
        #expect(projected.last?.originInstallationID == "install-b")
    }

    @Test func aScopeThatStoppedReportingIsRetired() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day: TimeInterval = 24 * 3_600
        let dead = try observation(
            scope: "acct:retired", installation: "old-mac", sequence: 1,
            observedAt: now.addingTimeInterval(-20 * day), fraction: 0.97,
            resetAt: now.addingTimeInterval(-15 * day)
        )
        let openWindow = try observation(
            scope: "acct:monthly", installation: "quiet-mac", sequence: 1,
            observedAt: now.addingTimeInterval(-20 * day),
            resetAt: now.addingTimeInterval(5 * day)
        )
        let recent = try observation(
            scope: "acct:recent", installation: "new-mac", sequence: 1,
            observedAt: now.addingTimeInterval(-2 * day),
            resetAt: now.addingTimeInterval(-day)
        )
        let projected = QuotaProjection.project([dead, openWindow, recent], now: now)
        #expect(projected.map(\.accountScopeKey) == ["acct:monthly", "acct:recent"])
        // Retirement can be turned off by the caller.
        let unretired = QuotaProjection.project([dead], now: now, retirementAge: nil)
        #expect(unretired.count == 1)
    }

    @Test func peakIgnoresAMeterWhoseWindowHasEnded() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var ended = UsageSection(title: "Weekly", fraction: 0.97, leading: "")
        ended.meterID = "weekly"
        ended.resetAt = now.addingTimeInterval(-60)
        var open = UsageSection(title: "Session", fraction: 0.3, leading: "")
        open.meterID = "session"
        open.resetAt = now.addingTimeInterval(3_600)
        var scope = ProjectedScope(
            providerID: "claude", accountScopeKey: "acct:a", scopeResolved: true, freshness: .expiredWindow,
            observationID: UUID(), originInstallationID: "i", originSequence: 1, observedAt: now,
            providerObservedAt: nil, originLabel: nil,
            payload: QuotaPayload(planName: nil, note: nil, meters: [ended, open]),
            incompatibleVersion: nil
        )
        #expect(scope.peakFraction(at: now) == 0.3)
        scope.payload = QuotaPayload(planName: nil, note: nil, meters: [ended])
        #expect(scope.peakFraction(at: now) == nil)
    }

    // MARK: Widget

    private func usage(_ provider: Provider, weekly: Double, observedAt: Date, freshness: ReadingFreshness = .current) -> SharedProviderUsage {
        var snapshot = UsageSnapshot()
        var section = UsageSection(title: "Weekly", fraction: weekly, leading: "")
        section.meterID = "weekly"
        snapshot.sections = [section]
        return SharedProviderUsage(
            provider: provider, snapshot: snapshot, needsAttention: false,
            observedAt: observedAt, freshness: freshness
        )
    }

    @Test func featuredProviderDoesNotDependOnWhichRequestFinishedLast() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = [
            usage(.codex, weekly: 0.2, observedAt: now.addingTimeInterval(-0.3)),
            usage(.claude, weekly: 0.62, observedAt: now.addingTimeInterval(-0.2)),
            usage(.grok, weekly: 0.12, observedAt: now.addingTimeInterval(-0.1)),
        ]
        let second = [
            usage(.codex, weekly: 0.2, observedAt: now.addingTimeInterval(-0.1)),
            usage(.claude, weekly: 0.62, observedAt: now.addingTimeInterval(-0.3)),
            usage(.grok, weekly: 0.12, observedAt: now.addingTimeInterval(-0.2)),
        ]
        #expect(first.featured(at: now)?.provider == .claude)
        #expect(second.featured(at: now)?.provider == .claude)
        // An unreadable reading never wins; with nothing rankable the first in menu order shows.
        let incompatible = [usage(.codex, weekly: 0.99, observedAt: now, freshness: .incompatible)]
        #expect(incompatible.featured(at: now)?.provider == .codex)
        #expect((first + incompatible).featured(at: now)?.provider == .claude)
        #expect([SharedProviderUsage]().featured(at: now) == nil)
    }
}

@MainActor
@Suite(.serialized)
struct ReviewFixStoreTests {
    private func makeDefaults() -> UserDefaults {
        let suite = "statusTests.review.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeStoreURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("status-review-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("observations.store")
    }

    private func makeRepository(url: URL, defaults: UserDefaults, syncEnabled: Bool) throws -> QuotaRepository {
        try QuotaRepository(
            storeURL: url,
            defaults: defaults,
            syncEnabled: syncEnabled,
            deviceLabel: "Mac",
            cloudContainerIdentifier: nil,
            retirementAge: nil,
            publicationSink: { _ in }
        )
    }

    private func reading(_ repository: QuotaRepository, account: String, fraction: Double) throws -> QuotaObservationValue {
        var snapshot = UsageSnapshot()
        var section = UsageSection(title: "Weekly", fraction: fraction, leading: "")
        section.meterID = "weekly"
        snapshot.sections = [section]
        return try repository.makeObservation(
            provider: .codex,
            scope: AccountScope.capture(providerID: "codex", accountID: account, installationID: repository.installationID),
            snapshot: snapshot
        )
    }

    private func waitFor(_ condition: () -> Bool) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !condition(), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func turningSyncOffKeepsTheSameStoreAndMergesStrandedRows() async throws {
        let url = try makeStoreURL()
        let defaults = makeDefaults()
        var whileOn: UUID?
        var stranded: UUID?
        do {
            // Sync on: the first known user adopts an account store.
            let repository = try makeRepository(url: url, defaults: defaults, syncEnabled: true)
            repository.accountIdentity = { .user("user-a") }
            await repository.handleICloudAccountChange()
            let value = try reading(repository, account: "work", fraction: 0.5)
            try repository.save(value)
            whileOn = value.observationID
            #expect(repository.activeStoreURL != url)
        }
        do {
            // What earlier versions did with sync off: write to the base store.
            let legacyDefaults = makeDefaults()
            let legacy = try makeRepository(url: url, defaults: legacyDefaults, syncEnabled: false)
            #expect(legacy.activeStoreURL == url)
            let value = try reading(legacy, account: "work", fraction: 0.6)
            try legacy.save(value)
            stranded = value.observationID
        }
        defaults.removeObject(forKey: "quotaBaseStoreMerged")

        let off = try makeRepository(url: url, defaults: defaults, syncEnabled: false)
        #expect(off.activeStoreURL == off.preservedStoreURL(forUserRecordName: "user-a"))
        #expect(off.configuration.cloudKitContainerIdentifier == nil)
        let ids = Set(off.storedValues().map(\.observationID))
        #expect(ids.contains(try #require(whileOn)))
        #expect(ids.contains(try #require(stranded)))
        #expect(!off.projectedScopes.isEmpty)
    }

    @Test func anUnknownICloudIdentityIsRetried() async throws {
        let repository = try makeRepository(url: try makeStoreURL(), defaults: makeDefaults(), syncEnabled: true)
        var lookups = 0
        repository.accountIdentity = {
            lookups += 1
            return lookups < 3 ? .unknown : .user("user-a")
        }
        repository.identityRetryDelay = .milliseconds(10)
        await repository.handleICloudAccountChange()
        #expect(repository.availability == .unavailable)
        let recovered = try await waitFor { repository.availability == .savedLocally }
        #expect(recovered)
        #expect(lookups == 3)
        #expect(repository.activeStoreURL == repository.preservedStoreURL(forUserRecordName: "user-a"))

        // Without a timer, a natural retry point performs the lookup.
        let manual = try makeRepository(url: try makeStoreURL(), defaults: makeDefaults(), syncEnabled: true)
        var known = false
        manual.accountIdentity = { known ? .user("user-b") : .unknown }
        await manual.handleICloudAccountChange()
        #expect(manual.availability == .unavailable)
        known = true
        manual.retryAccountLookupIfNeeded()
        let retried = try await waitFor { manual.availability == .savedLocally }
        #expect(retried)
    }

    @Test func aSaveDuringAnAccountSwitchDoesNotHitAClosedStore() async throws {
        let repository = try makeRepository(url: try makeStoreURL(), defaults: makeDefaults(), syncEnabled: true)
        var identity = ICloudUserIdentity.user("user-a")
        repository.accountIdentity = { identity }
        await repository.handleICloudAccountChange()

        identity = .user("user-b")
        var finished = false
        let switching = Task {
            await repository.handleICloudAccountChange()
            finished = true
        }
        // Saves interleave with every suspension point of the switch.
        var rounds = 0
        while !finished, rounds < 10_000 {
            try repository.save(try reading(repository, account: "work", fraction: 0.1))
            rounds += 1
            await Task.yield()
        }
        await switching.value
        #expect(finished)
        #expect(repository.activeStoreURL == repository.preservedStoreURL(forUserRecordName: "user-b"))
        let after = try reading(repository, account: "work", fraction: 0.2)
        try repository.save(after)
        #expect(repository.storedValues().contains { $0.observationID == after.observationID })
    }

    @Test func disablingAProviderDoesNotCancelItsInFlightRefresh() async {
        let suite = "statusTests.review.settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = AppSettings(defaults: defaults)
        var release: CheckedContinuation<Void, Never>?
        var wasCancelled: Bool?
        var fetches = 0
        let store = UsageStore(
            settings: settings,
            loadCredential: { _ in .apiKey("test") },
            fetchUsage: { _, _ in
                fetches += 1
                if fetches == 1 {
                    await withCheckedContinuation { release = $0 }
                    wasCancelled = Task.isCancelled
                }
                return .notice(plan: nil, "fetch \(fetches)")
            },
            widgetSink: { _ in }
        )
        let first = Task { await store.refresh(.grok) }
        while release == nil { await Task.yield() }

        store.setEnabled(false, for: .grok)
        store.setEnabled(true, for: .grok)
        // The re-enable waits for the in-flight request instead of overlapping it.
        for _ in 0..<10 { await Task.yield() }
        #expect(fetches == 1)

        release?.resume()
        await first.value
        #expect(wasCancelled == false)
        for _ in 0..<200 where fetches < 2 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(fetches == 2)
    }
}
