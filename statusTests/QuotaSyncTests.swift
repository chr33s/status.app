import Foundation
import SwiftData
import Testing
@testable import status

@MainActor
@Suite(.serialized)
struct QuotaSyncTests {
    private let epoch = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
    private let otherEpoch = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    private func makeSettings() -> AppSettings {
        let suite = "statusTests.quota.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return AppSettings(defaults: defaults)
    }

    private func makeRepository(
        allowsSave: Bool = true,
        label: String = "Mac Studio",
        url: URL? = nil,
        syncEnabled: Bool = false,
        retirementAge: TimeInterval? = nil,
        sink: @escaping QuotaPublication.Sink = { _ in }
    ) throws -> (QuotaRepository, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("status-quota-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let storeURL = url ?? directory.appendingPathComponent("observations.store")
        let suite = "statusTests.quota.store.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let repository = try QuotaRepository(
            storeURL: storeURL,
            defaults: defaults,
            syncEnabled: syncEnabled,
            allowsSave: allowsSave,
            deviceLabel: label,
            cloudContainerIdentifier: nil,
            retirementAge: retirementAge,
            publicationSink: sink
        )
        return (repository, storeURL)
    }

    private func observation(
        id: UUID = UUID(),
        provider: String = "codex",
        scope: String = "acct:work",
        resolved: Bool = true,
        installation: String = "install-a",
        epoch: UUID? = nil,
        sequence: Int64 = 1,
        observedAt: Date,
        providerObservedAt: Date? = nil,
        version: Int64 = QuotaPayload.currentVersion,
        fraction: Double? = 0.4,
        resetAt: Date? = nil,
        meterID: String = "weekly",
        plan: String? = "Pro",
        label: String? = "Mac Studio",
        rawPayload: Data? = nil
    ) throws -> QuotaObservationValue {
        let payload = QuotaPayload(
            version: version == QuotaPayload.currentVersion ? version : QuotaPayload.currentVersion,
            planName: plan,
            note: nil,
            meters: [
                UsageSection(
                    title: "Weekly",
                    fraction: fraction,
                    leading: "",
                    trailing: nil,
                    meterID: meterID,
                    resetAt: resetAt
                ),
            ]
        )
        let data = try rawPayload ?? QuotaPayloadCodec.encode(payload)
        return QuotaObservationValue(
            observationID: id,
            providerID: provider,
            accountScopeKey: scope,
            scopeResolved: resolved,
            originInstallationID: installation,
            originEpoch: epoch ?? self.epoch,
            originSequence: sequence,
            observedAt: observedAt,
            providerObservedAt: providerObservedAt,
            payloadVersion: version,
            payload: data,
            originLabel: label
        )
    }

    private func fraction(of scope: ProjectedScope) -> Double? {
        scope.payload?.meters.first?.fraction
    }

    @Test func reopeningStoreWithoutCredentialsProjectsTheSameReading() async throws {
        let observed = Date(timeIntervalSince1970: 1_700_000_000)
        let reset = Date(timeIntervalSince1970: 1_700_086_400)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("status-reopen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("observations.store")
        let saved: ProjectedScope = try {
            let (repository, _) = try makeRepository(url: url)
            let value = try observation(observedAt: observed, fraction: 0.37, resetAt: reset, label: "Mac Studio")
            try repository.save(value)
            let projected = try #require(repository.projectedScopes.first)
            #expect(projected.observedAt == observed)
            #expect(fraction(of: projected) == 0.37)
            return projected
        }()
        let (reopened, _) = try makeRepository(url: url)
        let again = try #require(reopened.projectedScopes.first)
        #expect(again == saved)
        #expect(again.observedAt == observed)
        #expect(again.payload?.meters.first?.resetAt == reset)
    }

    @Test func failedSaveKeepsPreviousProjectionAndReportsPersistenceSeparately() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("status-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("observations.store")
        let original = try observation(observedAt: Date(timeIntervalSince1970: 1_700_000_000), fraction: 0.25)
        do {
            let (repository, _) = try makeRepository(url: url)
            try repository.save(original)
        }
        let (frozen, _) = try makeRepository(allowsSave: false, url: url)
        let before = frozen.projectedScopes
        let replacement = try observation(observedAt: Date(timeIntervalSince1970: 1_700_003_600), fraction: 0.9)
        #expect(throws: QuotaStoreError.self) {
            try frozen.save(replacement)
        }
        #expect(frozen.projectedScopes == before)
        #expect(fraction(of: try #require(frozen.projectedScopes.first)) == 0.25)

        let store = UsageStore(
            settings: makeSettings(),
            loadCredential: { _ in .apiKey("ignored-secret") },
            fetchUsage: { _, _ in
                var snapshot = UsageSnapshot()
                snapshot.planName = "New"
                snapshot.sections = [UsageSection(title: "Weekly", fraction: 0.9, leading: "90% used")]
                return snapshot
            },
            repository: frozen
        )
        await store.refresh(.codex)
        #expect(store.persistenceFailure != nil)
        #expect(store.state(for: .codex).snapshot?.planName == "New")
        #expect(fraction(of: try #require(store.presentation(for: .codex).readings.first)) == 0.25)
    }

    @Test func storedPayloadOmitsSecrets() async throws {
        let (repository, _) = try makeRepository()
        let token = "super-secret-access-token"
        let apiKey = "sk-live-secret-key"
        let email = "person@example.com"
        let credential = Credential.oauth(accessToken: token, accountID: "org-1", displayName: email)
        let scope = AccountScope.capture(
            providerID: "codex",
            accountID: credential.accountID,
            installationID: repository.installationID
        )
        #expect(scope.key == "acct:org-1")
        #expect(scope.resolved)
        #expect(!scope.key.contains(token))
        #expect(!scope.key.contains(email))
        let unresolved = AccountScope.capture(
            providerID: "grok",
            accountID: Credential.apiKey(apiKey).accountID,
            installationID: repository.installationID
        )
        #expect(unresolved.key == "unresolved:\(repository.installationID)")
        #expect(!unresolved.key.contains(apiKey))

        var snapshot = UsageSnapshot()
        snapshot.planName = "Pro"
        snapshot.note = "weekly pool"
        snapshot.fetchedAt = Date(timeIntervalSince1970: 1_700_000_000)
        snapshot.sections = [UsageSection(title: "Weekly", fraction: 0.2, leading: "20% used")]
        let value = try repository.makeObservation(provider: .codex, scope: scope, snapshot: snapshot)
        try repository.save(value)
        let stored = try #require(repository.storedValues().first)
        let blob = [
            stored.accountScopeKey,
            stored.providerID,
            stored.originLabel ?? "",
            String(data: stored.payload, encoding: .utf8) ?? "",
        ].joined(separator: "\n")
        #expect(!blob.contains(token))
        #expect(!blob.contains(apiKey))
        #expect(!blob.contains("refresh_token"))
        #expect(!blob.contains("bookmark"))
        #expect(!blob.localizedCaseInsensitiveContains(email))
    }

    @Test func duplicatesCountOnceAndSameScopeIsNotSummed() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let shared = UUID()
        let first = try observation(id: shared, sequence: 1, observedAt: now.addingTimeInterval(-100), fraction: 0.2)
        let duplicate = try observation(id: shared, sequence: 2, observedAt: now.addingTimeInterval(-50), fraction: 0.25)
        let other = try observation(
            installation: "install-b",
            epoch: otherEpoch,
            sequence: 1,
            observedAt: now,
            fraction: 0.3,
            label: "MacBook"
        )
        let projected = QuotaProjection.project([first, duplicate, other], now: now)
        #expect(projected.count == 1)
        #expect(fraction(of: try #require(projected.first)) == 0.3)
        #expect(fraction(of: try #require(projected.first)) != 0.2 + 0.25 + 0.3)
    }

    @Test func differentScopesAndUnresolvedScopesStaySeparate() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let work = try observation(scope: "acct:work", observedAt: now, fraction: 0.2, plan: "Pro")
        let personal = try observation(scope: "acct:personal", observedAt: now, fraction: 0.8, plan: "Pro")
        let unresolvedA = try observation(
            scope: "unresolved:install-a",
            resolved: false,
            installation: "install-a",
            observedAt: now,
            fraction: 0.1,
            plan: "Pro",
            label: "Mac Studio"
        )
        let unresolvedB = try observation(
            scope: "unresolved:install-b",
            resolved: false,
            installation: "install-b",
            epoch: otherEpoch,
            observedAt: now,
            fraction: 0.6,
            plan: "Pro",
            label: "MacBook"
        )
        let projected = QuotaProjection.project([work, personal, unresolvedA, unresolvedB], now: now)
        #expect(projected.count == 4)
        #expect(Set(projected.map(\.accountScopeKey)) == ["acct:work", "acct:personal", "unresolved:install-a", "unresolved:install-b"])
        let fractions = projected.compactMap { fraction(of: $0) }
        #expect(fractions.contains(0.2))
        #expect(fractions.contains(0.8))
        #expect(fractions.contains(0.1))
        #expect(fractions.contains(0.6))
        #expect(!projected.contains { !$0.scopeResolved && !$0.accountScopeKey.hasPrefix("unresolved:") })
    }

    @Test func lateOlderRowDoesNotReplaceNewerOrRewriteObservedAt() throws {
        let newer = Date(timeIntervalSince1970: 1_800_000_100)
        let older = Date(timeIntervalSince1970: 1_800_000_000)
        let current = try observation(sequence: 5, observedAt: newer, fraction: 0.2)
        let late = try observation(sequence: 1, observedAt: older.addingTimeInterval(500), fraction: 0.9)
        let projected = QuotaProjection.project([late, current], now: newer.addingTimeInterval(10))
        let selected = try #require(projected.first)
        #expect(fraction(of: selected) == 0.2)
        #expect(selected.observedAt == newer)
        #expect(selected.originSequence == 5)
    }

    @Test func farFutureObservedAtDoesNotBecomeTheSelectedMeter() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let plausible = try observation(installation: "install-a", observedAt: now.addingTimeInterval(-60), fraction: 0.22)
        let future = try observation(
            installation: "install-b",
            epoch: otherEpoch,
            observedAt: now.addingTimeInterval(86400 * 400),
            fraction: 0.99,
            label: "Fast clock"
        )
        let projected = QuotaProjection.project([future, plausible], now: now)
        #expect(fraction(of: try #require(projected.first)) == 0.22)
    }

    @Test func trustworthyProviderTimeOrdersAcrossInstallations() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let withProvider = try observation(
            installation: "install-a",
            observedAt: now.addingTimeInterval(-86_400),
            providerObservedAt: now,
            fraction: 0.41
        )
        let localOnly = try observation(
            installation: "install-b",
            epoch: otherEpoch,
            observedAt: now.addingTimeInterval(-3_600),
            fraction: 0.7
        )
        let projected = QuotaProjection.project([localOnly, withProvider], now: now)
        #expect(fraction(of: try #require(projected.first)) == 0.41)
    }

    @Test func lowerUsageInNewerWindowReplacesOlderHigherUsage() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let older = try observation(
            installation: "install-a",
            observedAt: now.addingTimeInterval(-7_200),
            fraction: 0.9,
            resetAt: now.addingTimeInterval(-60)
        )
        let newer = try observation(
            installation: "install-b",
            epoch: otherEpoch,
            observedAt: now.addingTimeInterval(-30),
            fraction: 0.1,
            resetAt: now.addingTimeInterval(6 * 86_400)
        )
        let projected = QuotaProjection.project([older, newer], now: now)
        #expect(fraction(of: try #require(projected.first)) == 0.1)
    }

    @Test func expiredResetIsNotAFreshZero() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expired = try observation(
            observedAt: now.addingTimeInterval(-3_600),
            fraction: 0.42,
            resetAt: now.addingTimeInterval(-60)
        )
        let selected = try #require(QuotaProjection.project([expired], now: now).first)
        #expect(selected.freshness == .expiredWindow)
        #expect(fraction(of: selected) == 0.42)
        #expect(selected.payload?.meters.contains { $0.fraction == 0 } != true)
    }

    @Test func unsupportedPayloadVersionIsCompatibilityNotEmptySuccess() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let future = try observation(
            observedAt: now,
            version: 99,
            fraction: nil,
            rawPayload: Data("{}".utf8)
        )
        let selected = try #require(QuotaProjection.project([future], now: now).first)
        #expect(selected.freshness == .incompatible)
        #expect(selected.payload == nil)
        #expect(selected.incompatibleVersion == 99)
        #expect(selected.freshness != .current)
    }

    @Test func inFlightAccountChangeDoesNotRetargetTheOldResponse() async throws {
        let (repository, _) = try makeRepository()
        var account = "acct-a"
        var release: CheckedContinuation<Void, Never>?
        let store = UsageStore(
            settings: makeSettings(),
            loadCredential: { _ in
                .oauth(accessToken: "token-\(account)", accountID: account, displayName: "person@example.com")
            },
            fetchUsage: { _, credential in
                guard case let .oauth(token, _, _) = credential else {
                    return .notice(plan: nil, "")
                }
                if token == "token-acct-a" {
                    await withCheckedContinuation { release = $0 }
                }
                var snapshot = UsageSnapshot()
                snapshot.planName = token
                snapshot.note = token == "token-acct-a" ? "from-a" : "from-b"
                snapshot.sections = [UsageSection(
                    title: "Weekly",
                    fraction: token == "token-acct-a" ? 0.2 : 0.7,
                    leading: ""
                )]
                return snapshot
            },
            repository: repository
        )
        let first = Task { await store.refresh(.codex) }
        while release == nil { await Task.yield() }
        account = "acct-b"
        let second = Task { await store.refresh(.codex, resetCache: true) }
        for _ in 0..<10 { await Task.yield() }
        release?.resume()
        await first.value
        await second.value

        let stored = repository.storedValues()
        let fromA = stored.first { (String(data: $0.payload, encoding: .utf8) ?? "").contains("from-a") }
        let fromB = stored.first { (String(data: $0.payload, encoding: .utf8) ?? "").contains("from-b") }
        let savedA = try #require(fromA)
        let savedB = try #require(fromB)
        #expect(savedA.accountScopeKey == "acct:acct-a")
        #expect(savedB.accountScopeKey == "acct:acct-b")
        #expect(store.state(for: .codex).snapshot?.planName == "token-acct-b")
    }

    @Test func missingCredentialAndLaterFailureStillShowStoredObservation() async throws {
        let (repository, _) = try makeRepository(label: "Mac Studio")
        let observed = Date(timeIntervalSince1970: 1_700_000_000)
        try repository.save(try observation(observedAt: observed, fraction: 0.37, label: "Mac Studio"))
        var credential: Credential? = nil
        let store = UsageStore(
            settings: makeSettings(),
            loadCredential: { _ in credential },
            fetchUsage: { _, _ in .notice(plan: "Pro", "unused") },
            repository: repository
        )
        await store.refresh(.codex)
        let shown = try #require(store.presentation(for: .codex).readings.first)
        if case .notConfigured = store.state(for: .codex) {
        } else {
            Issue.record("Expected a missing credential to stay not configured")
        }
        #expect(shown.originLabel == "Mac Studio")
        #expect(shown.observedAt == observed)
        #expect(fraction(of: shown) == 0.37)

        credential = .apiKey("temporary")
        await store.refresh(.codex)
        credential = nil
        await store.refresh(.codex)
        let still = try #require(store.presentation(for: .codex).readings.first)
        #expect(!store.state(for: .codex).isConfigured)
        #expect(still.observedAt == observed)
        #expect(fraction(of: still) == 0.37)
    }

    @Test func publicationRunsWithoutMenuUIAndCarriesAbsoluteResetSourceAndAge() async throws {
        var written: [SharedUsagePayload] = []
        let (repository, _) = try makeRepository(label: "Mac Studio", sink: { written.append($0) })
        let observed = Date(timeIntervalSince1970: 1_700_000_000)
        let reset = Date(timeIntervalSince1970: 1_700_086_400)
        let store = UsageStore(
            settings: makeSettings(),
            loadCredential: { _ in .oauth(accessToken: "token", accountID: "org-1", displayName: nil) },
            fetchUsage: { _, _ in
                var snapshot = UsageSnapshot()
                snapshot.fetchedAt = observed
                snapshot.planName = "Pro"
                var section = UsageSection(title: "Weekly", fraction: 0.37, leading: "37% used")
                section.meterID = "weekly"
                section.resetAt = reset
                snapshot.sections = [section]
                return snapshot
            },
            repository: repository
        )
        await store.refresh(.codex)
        let payload = try #require(repository.publication.payload)
        let provider = try #require(payload.providers.first { $0.provider == .codex })
        #expect(provider.originLabel == "Mac Studio")
        #expect(provider.observedAt == observed)
        #expect(provider.sections.first?.resetAt == reset)
        #expect(provider.snapshot?.fetchedAt == observed)
        #expect(payload.updatedAt != observed)
        let age = Format.updated(provider.observedAt ?? .distantPast, now: observed.addingTimeInterval(120))
        #expect(age == "Updated 2m ago")
        // The widget hand-off goes through the injected sink, never the real App Group file.
        let handedOff = try #require(written.last)
        let decoded = try SharedUsage.decoder().decode(
            SharedUsagePayload.self,
            from: SharedUsage.encoder().encode(handedOff)
        )
        #expect(decoded.providers.contains { $0.observedAt == observed && $0.sections.first?.resetAt == reset })
    }

    @Test func accountChangeClearsPublishedProjectionAndDropsQueuedWrites() async throws {
        let (repository, _) = try makeRepository(label: "Mac Studio", syncEnabled: true)
        var identity = ICloudUserIdentity.user("user-a")
        repository.accountIdentity = { identity }
        try await postAccountChange(on: repository)
        let previousID = UUID()
        let previousAt = Date(timeIntervalSince1970: 1_700_010_000)
        try repository.save(try observation(
            id: previousID,
            observedAt: previousAt,
            fraction: 0.9
        ))
        let queuedGeneration = repository.publication.generation
        let queued = try #require(repository.publication.payload)
        #expect(!queued.providers.isEmpty)

        // The same user record is not a switch. The reading stays in the mirrored store.
        try await postAccountChange(on: repository)
        #expect(repository.storedValues().contains { $0.observationID == previousID })
        #expect(projectedIDs(repository) == [previousID])
        #expect(try observationIDs(copying: repository.activeStoreURL).contains(previousID))

        identity = .user("user-b")
        try await postAccountChange(on: repository)
        #expect(!repository.storedValues().contains { $0.observationID == previousID })
        #expect(repository.projectedScopes.isEmpty)
        #expect(repository.publication.payload?.providers.isEmpty == true)
        #expect(try !observationIDs(copying: repository.activeStoreURL).contains(previousID))
        let preserved = repository.preservedStoreURL(forUserRecordName: "user-a")
        let preservedIDs = try observationIDs(at: preserved)
        #expect(preservedIDs.contains(previousID))
        let accepted = repository.publication.publish(queued, generation: queuedGeneration)
        #expect(accepted == nil)
        #expect(repository.publication.payload?.providers.isEmpty == true)
        #expect(!repository.availability.statusText.localizedCaseInsensitiveContains("all devices"))

        let savedID = UUID()
        let savedAt = Date(timeIntervalSince1970: 1_700_000_000)
        try repository.save(try observation(id: savedID, observedAt: savedAt, fraction: 0.2))
        let afterSave = projectedIDs(repository)
        #expect(afterSave == [savedID])
        #expect(!repository.storedValues().contains { $0.observationID == previousID })
        #expect(try !observationIDs(copying: repository.activeStoreURL).contains(previousID))
        #expect(repository.publication.payload?.providers.contains { $0.observedAt == previousAt } == false)
        #expect(repository.publication.payload?.providers.contains { $0.observedAt == savedAt } == true)

        let insertedID = UUID()
        let insertedAt = Date(timeIntervalSince1970: 1_700_020_000)
        let inserted = try observation(
            id: insertedID,
            scope: "acct:imported",
            observedAt: insertedAt,
            fraction: 0.55
        )
        let context = ModelContext(repository.container)
        context.insert(QuotaObservation(inserted))
        try context.save()
        let deadline = Date().addingTimeInterval(3)
        while !projectedIDs(repository).contains(insertedID), Date() < deadline {
            await Task.yield()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let afterInsert = projectedIDs(repository)
        #expect(afterInsert.contains(savedID))
        #expect(afterInsert.contains(insertedID))
        #expect(!afterInsert.contains(previousID))
        #expect(!repository.storedValues().contains { $0.observationID == previousID })
        let published = try #require(repository.publication.payload)
        #expect(!published.providers.contains { $0.observedAt == previousAt })
        #expect(published.providers.contains { $0.accountScopeKey == "acct:imported" && $0.observedAt == insertedAt })

        // The same account is not blacklisted. Its dedicated file is the active store again.
        identity = .user("user-a")
        try await postAccountChange(on: repository)
        #expect(repository.storedValues().contains { $0.observationID == previousID })
        #expect(!repository.storedValues().contains { $0.observationID == savedID })
        #expect(try observationIDs(copying: repository.activeStoreURL).contains(previousID))
        #expect(try !observationIDs(copying: repository.activeStoreURL).contains(savedID))
        #expect(projectedIDs(repository).contains(previousID))
    }

    private func postAccountChange(on repository: QuotaRepository) async throws {
        let mark = repository.accountEvents
        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        let deadline = Date().addingTimeInterval(3)
        while repository.accountEvents == mark, Date() < deadline {
            await Task.yield()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(repository.accountEvents > mark)
    }

    /// IDs in a copy of the file the signed-in account would mirror.
    private func observationIDs(copying storeURL: URL) throws -> Set<UUID> {
        let copyDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("status-mirror-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: copyDirectory, withIntermediateDirectories: true)
        let prefix = storeURL.lastPathComponent
        let siblings = try FileManager.default.contentsOfDirectory(
            at: storeURL.deletingLastPathComponent(),
            includingPropertiesForKeys: nil
        )
        var copiedMain = false
        for file in siblings where file.lastPathComponent.hasPrefix(prefix) {
            try FileManager.default.copyItem(
                at: file,
                to: copyDirectory.appendingPathComponent(file.lastPathComponent)
            )
            copiedMain = copiedMain || file.lastPathComponent == prefix
        }
        guard copiedMain else { return [] }
        return try observationIDs(at: copyDirectory.appendingPathComponent(prefix))
    }

    private func observationIDs(at storeURL: URL) throws -> Set<UUID> {
        let suite = "statusTests.quota.copy.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let reader = try QuotaRepository(
            storeURL: storeURL,
            defaults: defaults,
            syncEnabled: false,
            cloudContainerIdentifier: nil,
            retirementAge: nil,
            publicationSink: { _ in }
        )
        return Set(reader.storedValues().map(\.observationID))
    }

    @Test func widgetIdentityKeepsTwoScopesForOneProviderSeparate() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let work = try observation(scope: "acct:work", observedAt: now, fraction: 0.2)
        let personal = try observation(scope: "acct:personal", observedAt: now, fraction: 0.8)
        let projected = QuotaProjection.project([work, personal], now: now)
        let payload = SharedUsagePayload.fromProjection(
            projected,
            enabledProviderIDs: nil,
            needsAttention: { _ in false },
            now: now
        )
        #expect(payload.providers.count == 2)
        #expect(Set(payload.providers.map(\.id)) == ["codex|acct:work", "codex|acct:personal"])
    }

    private func projectedIDs(_ repository: QuotaRepository) -> Set<UUID> {
        Set(repository.projectedScopes.compactMap(\.observationID))
    }

    @Test func syncOffUsesLocalConfigurationAndUnavailableStaysHonest() throws {
        let (repository, _) = try makeRepository()
        #expect(repository.syncEnabled == false)
        #expect(repository.configuration.cloudKitContainerIdentifier == nil)
        #expect(String(describing: repository.configuration.cloudKitDatabase).contains("none"))
        #expect(repository.availability == .off)
        #expect(repository.availability.statusText == "iCloud sync is off on this Mac")
        let enabled = QuotaRepository.makeConfiguration(
            syncEnabled: true,
            url: FileManager.default.temporaryDirectory.appendingPathComponent("unused-\(UUID().uuidString).store"),
            allowsSave: true
        )
        #expect(enabled.cloudKitContainerIdentifier == QuotaSync.containerIdentifier)
        // Sync is off, so an account-status update must not claim iCloud delivery.
        repository.updateSyncAvailability(accountIsAvailable: false)
        #expect(repository.availability == .off)
        #expect(!repository.availability.statusText.localizedCaseInsensitiveContains("all devices"))
        let unavailable = SyncAvailabilityResolver.resolve(syncEnabled: true, accountIsAvailable: false)
        #expect(unavailable == .unavailable)
        #expect(unavailable.statusText.localizedCaseInsensitiveContains("unavailable"))
        #expect(!unavailable.statusText.localizedCaseInsensitiveContains("all devices"))
        let savedLocally = SyncAvailabilityResolver.resolve(syncEnabled: true, accountIsAvailable: true)
        #expect(savedLocally == .savedLocally)
        #expect(!savedLocally.statusText.localizedCaseInsensitiveContains("all devices"))
        #expect(!QuotaRepository.productionURL().path.contains("Mobile Documents"))
        #expect(QuotaRepository.productionURL().path.contains("Application Support"))
        try repository.save(try observation(observedAt: Date(timeIntervalSince1970: 1_700_000_000), fraction: 0.4))
        #expect(repository.projectedScopes.count == 1)
        NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
        #expect(repository.projectedScopes.count == 1)
    }

    @Test func retentionKeepsBoundedHistoryAndTheOnlyOfflineReading() async throws {
        let (repository, _) = try makeRepository()
        for sequence in 1...12 {
            let value = try observation(
                sequence: Int64(sequence),
                observedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(sequence)),
                fraction: Double(sequence) / 100
            )
            try repository.save(value)
        }
        let offline = try observation(
            installation: "offline-mac",
            epoch: otherEpoch,
            sequence: 1,
            observedAt: Date(timeIntervalSince1970: 1_600_000_000),
            fraction: 0.15,
            label: "Offline"
        )
        try repository.save(offline)
        let stored = repository.storedValues()
        let online = stored.filter { $0.originInstallationID == "install-a" }
        #expect(online.count == QuotaRetention.maxPerStream)
        #expect(online.map(\.originSequence).max() == 12)
        #expect(stored.contains { $0.originInstallationID == "offline-mac" && $0.originSequence == 1 })
    }

    @Test func observerUpdatesAfterInsertWithNoViewOpen() async throws {
        let (repository, _) = try makeRepository(label: "Mac Studio")
        #expect(repository.projectedScopes.isEmpty)
        let context = ModelContext(repository.container)
        let value = try observation(
            observedAt: Date(timeIntervalSince1970: 1_700_000_000),
            fraction: 0.55,
            label: "Mac Studio"
        )
        context.insert(QuotaObservation(value))
        try context.save()
        let deadline = Date().addingTimeInterval(3)
        while repository.projectedScopes.isEmpty, Date() < deadline {
            await Task.yield()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let selected = try #require(repository.projectedScopes.first)
        #expect(fraction(of: selected) == 0.55)
        #expect(selected.originLabel == "Mac Studio")
        #expect(repository.publication.payload?.providers.contains { $0.observedAt == value.observedAt } == true)
    }

    @Test func nonPercentageMeterLabelsStatusesAndNotesRoundTripThroughProjection() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(3_600)
        var snapshot = UsageSnapshot()
        snapshot.planName = "Copilot & Codex"
        snapshot.note = "Informational note"
        snapshot.fetchedAt = now
        var premium = UsageSection(
            title: "Premium requests",
            fraction: 0.25,
            leading: "225 / 300 left",
            trailing: "Resets in 99h"
        )
        premium.meterID = "premium-requests"
        premium.resetAt = reset
        var credits = UsageSection(
            title: "Credits",
            fraction: nil,
            leading: "42.5 credits",
            trailing: "Limit reached"
        )
        credits.meterID = "credits"
        var extra = UsageSection(
            title: "Extra Usage",
            fraction: nil,
            leading: "Disabled",
            trailing: nil
        )
        extra.meterID = "extra-usage"
        snapshot.sections = [premium, credits, extra]

        let (repository, _) = try makeRepository()
        let scope = AccountScope.capture(providerID: "codex", accountID: "acct-1", installationID: repository.installationID)
        let obs = try repository.makeObservation(provider: .codex, scope: scope, snapshot: snapshot)
        let projected = try #require(QuotaProjection.project([obs], now: now).first)
        let rebuilt = try #require(projected.usageSnapshot(now: now))
        #expect(rebuilt.note == "Informational note")
        #expect(rebuilt.sections.count == 3)
        #expect(rebuilt.sections[0].leading == "225 / 300 left")
        #expect(rebuilt.sections[0].trailing == "Resets in 1h 0m")
        #expect(rebuilt.sections[1].leading == "42.5 credits")
        #expect(rebuilt.sections[1].trailing == "Limit reached")
        #expect(rebuilt.sections[2].leading == "Disabled")
        #expect(rebuilt.sections[2].trailing == nil)
    }

    @Test func farFutureSequenceInSameStreamFallsBackToPlausibleEarlierSequence() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let validEarlier = try observation(
            installation: "install-a",
            sequence: 1,
            observedAt: now.addingTimeInterval(-120),
            fraction: 0.33
        )
        let skewedLater = try observation(
            installation: "install-a",
            sequence: 2,
            observedAt: now.addingTimeInterval(86_400),
            fraction: 0.99
        )
        let projected = QuotaProjection.project([validEarlier, skewedLater], now: now)
        let selected = try #require(projected.first)
        #expect(fraction(of: selected) == 0.33)
        #expect(selected.originSequence == 1)
    }

    @Test func auxiliaryMetersAreNotMisclassifiedAsSessionInWidget() {
        let grok = SharedProviderUsage(
            provider: .grok,
            snapshot: UsageSnapshot(sections: [
                UsageSection(title: "Weekly", fraction: 0.42, leading: "42% used", meterID: "weekly"),
                UsageSection(title: "Extra Usage", fraction: nil, leading: "Disabled", meterID: "extra-usage"),
            ]),
            needsAttention: false
        )
        #expect(grok.weeklyFraction == 0.42)
        #expect(grok.sessionFraction == nil)
        #expect(grok.meter(weekly: false) == nil)

        let codexWeeklyOnly = SharedProviderUsage(
            provider: .codex,
            snapshot: UsageSnapshot(sections: [
                UsageSection(title: "Weekly", fraction: 0.15, leading: "15% used", meterID: "weekly"),
                UsageSection(title: "Credits", fraction: nil, leading: "No credits", meterID: "credits"),
                UsageSection(title: "Spend Limit", fraction: 1.0, leading: "Limit set", meterID: "spend-limit"),
            ]),
            needsAttention: false
        )
        #expect(codexWeeklyOnly.weeklyFraction == 0.15)
        #expect(codexWeeklyOnly.sessionFraction == nil)
        #expect(codexWeeklyOnly.meter(weekly: false) == nil)
    }

    @Test func retentionPrunesImportedRowsAndSnapshotAccountIDResolvesScope() async throws {
        let (repository, _) = try makeRepository(label: "Mac Studio", syncEnabled: true)
        repository.accountIdentity = { .user("user-1") }
        try await postAccountChange(on: repository)
        #expect(repository.availability == .savedLocally)

        let context = ModelContext(repository.container)
        for sequence in 1...11 {
            let imported = try observation(
                installation: "remote-mac",
                sequence: Int64(sequence),
                observedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(sequence)),
                fraction: 0.5
            )
            context.insert(QuotaObservation(imported))
        }
        try context.save()
        repository.publishCurrent()
        let remoteStored = repository.storedValues().filter { $0.originInstallationID == "remote-mac" }
        #expect(remoteStored.count == QuotaRetention.maxPerStream)

        let settings = makeSettings()
        let store = UsageStore(
            settings: settings,
            loadCredential: { _ in .oauth(accessToken: "t", accountID: nil, displayName: "Antigravity Pro") },
            fetchUsage: { _, _ in
                var snapshot = UsageSnapshot(planName: "Antigravity Pro")
                snapshot.accountID = "proj-123"
                snapshot.sections = [UsageSection(title: "Weekly", fraction: 0.3, leading: "30% used")]
                return snapshot
            },
            repository: repository
        )
        await store.refresh(.antigravity)
        let reading = try #require(store.readings(for: .antigravity).first)
        #expect(reading.accountScopeKey == "acct:proj-123")
        #expect(reading.scopeResolved)
        #expect(store.syncAvailability == .savedLocally)
        settings.iCloudSyncEnabled = false
        #expect(store.syncStatusText.contains("next time Status opens"))
    }

    @Test func publicationDeduplicatesUnchangedProjections() async throws {
        let (repository, _) = try makeRepository(label: "Mac Studio")
        let observed = Date(timeIntervalSince1970: 1_700_000_000)
        let reset = Date().addingTimeInterval(3_600)
        try repository.save(try observation(observedAt: observed, fraction: 0.45, resetAt: reset))
        let countAfterSave = repository.publication.publishCount
        repository.publishCurrent()
        repository.publishCurrent()
        #expect(repository.publication.publishCount == countAfterSave)
    }

    @Test func partiallyExpiredWindowMarksExpiredAndFormatsWindowEnded() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let payload = QuotaPayload(
            planName: "Claude Max",
            note: nil,
            meters: [
                UsageSection(
                    title: "Session",
                    fraction: 0.85,
                    leading: "",
                    trailing: nil,
                    meterID: "session",
                    resetAt: now.addingTimeInterval(-300)
                ),
                UsageSection(
                    title: "Weekly",
                    fraction: 0.30,
                    leading: "",
                    trailing: nil,
                    meterID: "weekly",
                    resetAt: now.addingTimeInterval(4 * 86_400)
                ),
            ]
        )
        let obs = QuotaObservationValue(
            observationID: UUID(),
            providerID: "claude",
            accountScopeKey: "acct:org-1",
            scopeResolved: true,
            originInstallationID: "install-a",
            originEpoch: epoch,
            originSequence: 1,
            observedAt: now.addingTimeInterval(-3_600),
            providerObservedAt: nil,
            payloadVersion: QuotaPayload.currentVersion,
            payload: try QuotaPayloadCodec.encode(payload),
            originLabel: "Mac Studio"
        )
        let projected = try #require(QuotaProjection.project([obs], now: now).first)
        #expect(projected.freshness == .expiredWindow)
        let snapshot = try #require(projected.usageSnapshot(now: now))
        #expect(snapshot.sections[0].trailing == "Window ended")
        #expect(snapshot.sections[1].trailing?.hasPrefix("Resets in") == true)

        let shared = SharedUsagePayload.fromProjection(
            [projected],
            enabledProviderIDs: nil,
            needsAttention: { (_: ProjectedScope) in false },
            now: now
        )
        let provider = try #require(shared.providers.first)
        #expect(provider.windowEnded(at: now) == true)
    }

    @Test func legacyV1QuotaMeterValuePayloadDecodesCleanly() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let json = """
        {
          "version": 1,
          "planName": "Pro",
          "meters": [
            {
              "id": "weekly",
              "title": "Weekly",
              "fraction": 0.42,
              "unit": "fraction",
              "resetAt": "2027-01-15T12:00:00Z"
            },
            {
              "id": "credits",
              "title": "Credits",
              "leading": "No credits",
              "status": "Limit reached",
              "unit": "count"
            }
          ]
        }
        """
        let decoded = QuotaPayloadCodec.decode(Data(json.utf8), declaredVersion: 1)
        guard case let .success(payload) = decoded else {
            Issue.record("Expected legacy v1 payload to decode, got \(decoded)")
            return
        }
        #expect(payload.planName == "Pro")
        #expect(payload.meters.count == 2)
        #expect(payload.meters[0].meterID == "weekly")
        #expect(payload.meters[0].displayLeading == "42% used")
        #expect(payload.meters[0].resetAt != nil)
        #expect(payload.meters[1].meterID == "credits")
        #expect(payload.meters[1].displayLeading == "No credits")
        #expect(payload.meters[1].trailingText(at: now) == "Limit reached")
    }

    @Test func newerUnsupportedPayloadSupersedesOlderV1Reading() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let olderV1 = try observation(
            installation: "install-a",
            sequence: 10,
            observedAt: now.addingTimeInterval(-3_600),
            version: 1,
            fraction: 0.25
        )
        let newerV99 = try observation(
            installation: "install-b",
            epoch: otherEpoch,
            sequence: 1,
            observedAt: now.addingTimeInterval(-60),
            version: 99,
            fraction: nil,
            label: "Newer Mac",
            rawPayload: Data("{}".utf8)
        )
        let projected = try #require(QuotaProjection.project([olderV1, newerV99], now: now).first)
        #expect(projected.freshness == .incompatible)
        #expect(projected.incompatibleVersion == 99)
        #expect(projected.originLabel == "Newer Mac")
    }

    @Test func widgetPayloadRespectsMenuOrderAndNeedsAttention() async throws {
        let (repository, _) = try makeRepository(label: "Mac Studio")
        let now = Date()
        try repository.save(try observation(provider: "grok", scope: "acct:g", observedAt: now, fraction: 0.2))
        try repository.save(try observation(provider: "codex", scope: "acct:c", observedAt: now, fraction: 0.4))
        try repository.save(try observation(provider: "claude", scope: "acct:cl", observedAt: now, fraction: 0.6))
        let ordered = SharedUsagePayload.fromProjection(
            repository.projectedScopes,
            enabledProviderIDs: nil,
            needsAttention: { (_: ProjectedScope) in false },
            now: now
        )
        #expect(ordered.providers.map(\.provider) == [.codex, .claude, .grok])

        // Local reauth on a provider whose reading came from this Mac surfaces needsAttention.
        let settings = makeSettings()
        let store = UsageStore(
            settings: settings,
            loadCredential: { provider in
                switch provider {
                case .codex:
                    return .oauth(accessToken: "expired", accountID: "c", displayName: nil)
                case .copilot:
                    return .oauth(accessToken: "expired-unpersisted", accountID: "gh", displayName: nil)
                default:
                    return nil
                }
            },
            fetchUsage: { _, _ in
                throw URLError(.timedOut)
            },
            repository: repository
        )
        // Save a reading from *this* installation for Codex so the scope matches localInstallationID.
        var snap = UsageSnapshot(planName: "Pro")
        snap.sections = [UsageSection(title: "Weekly", fraction: 0.4, leading: "40% used")]
        try repository.save(try repository.makeObservation(
            provider: .codex,
            scope: AccountScope.capture(providerID: "codex", accountID: "c", installationID: repository.installationID),
            snapshot: snap
        ))
        await store.refresh(.codex)
        await store.refresh(.copilot)
        repository.publishCurrent()

        let published = try #require(repository.publication.payload)
        let codexItem = try #require(published.providers.first { $0.provider == .codex })
        #expect(codexItem.needsAttention == true)
        // Copilot failed with 401 before ever saving a reading; it still appears with needsAttention.
        let copilotItem = try #require(published.providers.first { $0.provider == .copilot })
        #expect(copilotItem.needsAttention == true)
        // Claude has a remote reading and is notConfigured locally — must NOT flag needsAttention.
        let claudeItem = try #require(published.providers.first { $0.provider == .claude })
        #expect(claudeItem.needsAttention == false)
    }

    @Test func readOnlyStyleRepositoryDoesNotPruneImportedRows() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("status-noprune-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("observations.store")
        let suite = "statusTests.quota.noprune.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let reader = try QuotaRepository(
            storeURL: url,
            defaults: defaults,
            syncEnabled: false,
            allowsSave: true,
            prunesRetention: false,
            publishOnInit: false,
            cloudContainerIdentifier: nil,
            retirementAge: nil,
            publicationSink: { _ in }
        )
        let context = ModelContext(reader.container)
        for sequence in 1...12 {
            let obs = try observation(
                installation: "remote-mac",
                sequence: Int64(sequence),
                observedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(sequence)),
                fraction: 0.5
            )
            context.insert(QuotaObservation(obs))
        }
        try context.save()
        reader.publishCurrent()
        #expect(reader.storedValues().count == 12)
    }

    @Test func multipleSyncedAccountsRemainVisibleAndPersistenceFailureIsPerProvider() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("status-multi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("observations.store")
        let now = Date()
        do {
            let (writer, _) = try makeRepository(url: url)
            try writer.save(try observation(provider: "codex", scope: "acct:work", observedAt: now, fraction: 0.2))
            try writer.save(try observation(provider: "codex", scope: "acct:personal", observedAt: now, fraction: 0.8))
        }
        let (frozen, _) = try makeRepository(allowsSave: false, url: url)
        let store = UsageStore(
            settings: makeSettings(),
            loadCredential: { provider in
                provider == .codex
                    ? .oauth(accessToken: "t", accountID: "personal", displayName: nil)
                    : nil
            },
            fetchUsage: { _, _ in
                var snapshot = UsageSnapshot(planName: "Pro")
                snapshot.sections = [UsageSection(title: "Weekly", fraction: 0.85, leading: "85% used")]
                return snapshot
            },
            repository: frozen
        )
        await store.refresh(.codex)
        let readings = store.readings(for: .codex)
        #expect(readings.count == 2)
        #expect(readings.first?.accountScopeKey == "acct:personal")
        #expect(store.presentation(for: .codex).persistenceFailure != nil)
        #expect(store.presentation(for: .claude).persistenceFailure == nil)
    }

    @Test func formattedAccountIDCompactsLongOpaqueIdentifiers() {
        #expect(SharedProviderUsage.formattedAccountID("chr33s") == "chr33s")
        #expect(SharedProviderUsage.formattedAccountID("work") == "work")
        #expect(SharedProviderUsage.formattedAccountID("7f4e9c12-34ab-56cd-78ef-901234567890") == "7f4e9c…7890")
        #expect(SharedProviderUsage.formattedAccountID("   ") == nil)
    }
}
