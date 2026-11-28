import CloudKit
import Foundation
import SwiftData
import WidgetKit

enum QuotaSync {
    static let containerIdentifier = "iCloud.dev.chr33s.status"
}

enum QuotaSchemaV1: VersionedSchema {
    static var versionIdentifier = Schema.Version(1, 0, 0)
    static var models: [any PersistentModel.Type] { [QuotaObservation.self] }
}

/// Immutable quota measurement. Attributes have defaults so a CloudKit-backed store can mirror them.
/// Logical duplicates are handled by the projection; there is no uniqueness constraint.
@Model
final class QuotaObservation {
    var observationID: UUID = UUID()
    var providerID: String = ""
    var accountScopeKey: String = ""
    var scopeResolved: Bool = false
    var originInstallationID: String = ""
    var originEpoch: UUID = UUID()
    var originSequence: Int64 = 0
    var observedAt: Date = Date(timeIntervalSince1970: 0)
    var providerObservedAt: Date? = nil
    var payloadVersion: Int64 = QuotaPayload.currentVersion
    var payload: Data = Data()
    var originLabel: String? = nil

    init(
        observationID: UUID,
        providerID: String,
        accountScopeKey: String,
        scopeResolved: Bool,
        originInstallationID: String,
        originEpoch: UUID,
        originSequence: Int64,
        observedAt: Date,
        providerObservedAt: Date?,
        payloadVersion: Int64,
        payload: Data,
        originLabel: String?
    ) {
        self.observationID = observationID
        self.providerID = providerID
        self.accountScopeKey = accountScopeKey
        self.scopeResolved = scopeResolved
        self.originInstallationID = originInstallationID
        self.originEpoch = originEpoch
        self.originSequence = originSequence
        self.observedAt = observedAt
        self.providerObservedAt = providerObservedAt
        self.payloadVersion = payloadVersion
        self.payload = payload
        self.originLabel = originLabel
    }

    convenience init(_ value: QuotaObservationValue) {
        self.init(
            observationID: value.observationID,
            providerID: value.providerID,
            accountScopeKey: value.accountScopeKey,
            scopeResolved: value.scopeResolved,
            originInstallationID: value.originInstallationID,
            originEpoch: value.originEpoch,
            originSequence: value.originSequence,
            observedAt: value.observedAt,
            providerObservedAt: value.providerObservedAt,
            payloadVersion: value.payloadVersion,
            payload: value.payload,
            originLabel: value.originLabel
        )
    }

    func snapshotValue() -> QuotaObservationValue {
        QuotaObservationValue(
            observationID: observationID,
            providerID: providerID,
            accountScopeKey: accountScopeKey,
            scopeResolved: scopeResolved,
            originInstallationID: originInstallationID,
            originEpoch: originEpoch,
            originSequence: originSequence,
            observedAt: observedAt,
            providerObservedAt: providerObservedAt,
            payloadVersion: payloadVersion,
            payload: payload,
            originLabel: originLabel
        )
    }
}

enum QuotaStoreError: Error, Equatable {
    case saveFailed(String)
}

/// Writes the widget JSON and reloads timelines only when the visible payload changes.
/// A generation stamp drops writes queued for a previous iCloud account.
@MainActor
final class QuotaPublication {
    private static let canonicalSectionID = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    private(set) var generation: UInt64 = 0
    private(set) var payload: SharedUsagePayload?
    /// Number of actual writes / timeline reloads emitted by `publish`.
    private(set) var publishCount: Int = 0
    private var lastComparable: Data?
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    @discardableResult
    func publish(_ payload: SharedUsagePayload, generation: UInt64) -> SharedUsagePayload? {
        guard generation == self.generation else { return nil }
        guard let comparable = comparableData(payload) else { return nil }
        if comparable == lastComparable { return self.payload }
        var stamped = payload
        stamped.updatedAt = Date()
        lastComparable = comparable
        self.payload = stamped
        publishCount += 1
        SharedUsage.write(stamped)
        WidgetCenter.shared.reloadTimelines(ofKind: SharedUsage.widgetKind)
        return stamped
    }

    /// Clears the published projection. Does not delete the local store or cloud records.
    @discardableResult
    func invalidate() -> UInt64 {
        generation &+= 1
        let empty = SharedUsagePayload(updatedAt: Date(), providers: [])
        payload = empty
        lastComparable = nil
        SharedUsage.write(empty)
        WidgetCenter.shared.reloadTimelines(ofKind: SharedUsage.widgetKind)
        return generation
    }

    /// Canonicalizes away ephemeral render fields (`updatedAt`, per-render `UsageSection.id`,
    /// and relative reset countdown text when `resetAt` is present) so unchanged projections
    /// do not rewrite `usage.json` or burn WidgetKit reload budgets.
    private func comparableData(_ payload: SharedUsagePayload) -> Data? {
        var copy = payload
        copy.updatedAt = .distantPast
        copy.providers = copy.providers.map { provider in
            var normalized = provider
            if var snapshot = normalized.snapshot {
                snapshot.sections = snapshot.sections.map { section in
                    var clean = section
                    clean.id = Self.canonicalSectionID
                    if clean.resetAt != nil {
                        clean.trailing = nil
                    }
                    return clean
                }
                normalized.snapshot = snapshot
            }
            return normalized
        }
        return try? encoder.encode(copy)
    }
}

extension SharedUsagePayload {
    /// Widget hand-off built from the same projection the menu uses, in menu order.
    static func fromProjection(
        _ scopes: [ProjectedScope],
        enabledProviderIDs: [String]?,
        needsAttention: (ProjectedScope) -> Bool,
        now: Date
    ) -> SharedUsagePayload {
        let menuOrder = Dictionary(uniqueKeysWithValues: Provider.allCases.enumerated().map { ($1.rawValue, $0) })
        let visible = scopes
            .filter { scope in
                enabledProviderIDs?.contains(scope.providerID) ?? true
            }
            .sorted { lhs, rhs in
                let leftRank = menuOrder[lhs.providerID] ?? Int.max
                let rightRank = menuOrder[rhs.providerID] ?? Int.max
                if leftRank != rightRank { return leftRank < rightRank }
                return lhs.accountScopeKey < rhs.accountScopeKey
            }
        let providers = visible.compactMap { scope -> SharedProviderUsage? in
            guard let provider = Provider(rawValue: scope.providerID) else { return nil }
            let meters = scope.observation?.payload.meters.map {
                SharedMeter(id: $0.id, title: $0.title, fraction: $0.fraction, resetAt: $0.resetAt)
            }
            return SharedProviderUsage(
                provider: provider,
                snapshot: scope.usageSnapshot(now: now),
                needsAttention: needsAttention(scope),
                originLabel: scope.originLabel,
                observedAt: scope.observedAt,
                freshness: scope.freshness,
                accountScopeKey: scope.accountScopeKey,
                meters: meters
            )
        }
        return SharedUsagePayload(updatedAt: now, providers: providers)
    }
}

/// The iCloud user a mirrored store belongs to. `unknown` is not a change:
/// a failed lookup must not detach the current account's file.
enum ICloudUserIdentity: Equatable, Sendable {
    case unknown
    case signedOut
    case user(String)
}

/// App-owned SwiftData store for sanitized quota observations.
///
/// Sync stays off until this installation opts in. Off passes `cloudKitDatabase: .none`.
/// The database file lives in Application Support, not in an iCloud Drive folder.
/// Each iCloud account uses its own store file under `accounts/<id>/`, so switching
/// iCloud users never renames an open SQLite database and never deletes cloud records.
@MainActor
final class QuotaRepository {
    private(set) var configuration: ModelConfiguration
    private var containerBox: ModelContainer?
    var container: ModelContainer {
        guard let containerBox else {
            preconditionFailure("quota store is not open")
        }
        return containerBox
    }
    let syncEnabled: Bool
    let prunesRetention: Bool
    let installationID: String
    let originEpoch: UUID
    let deviceLabel: String
    let publication = QuotaPublication()

    /// The SQLite file currently open in this repository.
    private(set) var activeStoreURL: URL
    private(set) var projectedScopes: [ProjectedScope] = []
    private(set) var availability: SyncAvailability {
        didSet {
            if availability != oldValue {
                onAvailabilityChanged?(availability)
            }
        }
    }
    /// Completions of `handleICloudAccountChange`, including a same-user no-op.
    private(set) var accountEvents: Int = 0
    /// While set, observer callbacks must not republish the previous account's rows.
    private var suppressObserverPublishes = false
    private var isCloudSynced = false
    private var publishTask: Task<Void, Never>? = nil
    private var pendingGeneration: UInt64 = 0
    private var accountObserver: NSObjectProtocol? = nil
    private var accountChangeTask: Task<Void, Never>? = nil
    private var observationTicket: ObservationTicket? = nil
    private var resultsObserver: ResultsObserver<QuotaObservation, Never>?
    private var openGeneration = 0
    private let baseStoreURL: URL
    private let allowsSave: Bool
    private let defaults: UserDefaults
    /// Production asks CloudKit. Tests supply the record name the container would report.
    var accountIdentity: @MainActor () async -> ICloudUserIdentity
    var onProjected: (([ProjectedScope]) -> SharedUsagePayload?)? = nil
    var onAvailabilityChanged: ((SyncAvailability) -> Void)? = nil

    static func productionURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let directory = base.appendingPathComponent("dev.chr33s.status/Quota", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("observations.store")
    }

    static func makeConfiguration(syncEnabled: Bool, url: URL, allowsSave: Bool) -> ModelConfiguration {
        let database: ModelConfiguration.CloudKitDatabase = syncEnabled
            ? .private(QuotaSync.containerIdentifier)
            : .none
        return ModelConfiguration(
            configurationName(for: url),
            schema: Schema(versionedSchema: QuotaSchemaV1.self),
            url: url,
            allowsSave: allowsSave,
            cloudKitDatabase: database
        )
    }

    /// One name per store file. Reopening the same file keeps the name, and a second
    /// container in this process does not collide with another file's configuration.
    static func configurationName(for url: URL) -> String {
        let directory = url.deletingLastPathComponent().lastPathComponent
        let file = url.deletingPathExtension().lastPathComponent
        return "QuotaObservations-\(directory)-\(file)"
    }

    init(
        storeURL: URL,
        defaults: UserDefaults = .standard,
        syncEnabled: Bool = false,
        allowsSave: Bool = true,
        prunesRetention: Bool = true,
        publishOnInit: Bool = true,
        deviceLabel: String? = nil
    ) throws {
        // Open local-only first. A private CloudKit container is attached only
        // after the user record is known, so the previous account's file is not
        // what the next account mirrors. Tests never open `.private`.
        self.baseStoreURL = storeURL
        self.allowsSave = allowsSave
        self.syncEnabled = syncEnabled
        self.prunesRetention = prunesRetention
        self.defaults = defaults
        let initialOwner = Self.loadMirrorOwner(defaults: defaults)
        let initialURL: URL
        if syncEnabled, initialOwner != .unassigned {
            initialURL = Self.accountStoreURL(base: storeURL, owner: initialOwner)
        } else {
            initialURL = storeURL
        }
        self.activeStoreURL = initialURL
        self.configuration = Self.makeConfiguration(syncEnabled: false, url: initialURL, allowsSave: allowsSave)
        self.deviceLabel = deviceLabel ?? Self.currentDeviceLabel()
        self.availability = SyncAvailabilityResolver.resolve(syncEnabled: syncEnabled, accountIsAvailable: nil)
        let origin = Self.loadOrigin(defaults: defaults)
        self.installationID = origin.installationID
        self.originEpoch = origin.epoch
        self.accountIdentity = Self.isRunningUnitTests
            ? { .unknown }
            : { await Self.cloudKitUserIdentity() }
        try openStore(at: initialURL, syncsWithCloud: false)
        if syncEnabled {
            observeAccountChanges()
            if !Self.isRunningUnitTests {
                _ = enqueueAccountChange()
            }
        }
        if publishOnInit {
            publishCurrent()
        } else {
            refreshProjectedScopesWithoutPublishing()
        }
    }

    private static var isRunningUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    func storedValues() -> [QuotaObservationValue] {
        (try? container.mainContext.fetch(FetchDescriptor<QuotaObservation>()))?.map { $0.snapshotValue() } ?? []
    }

    func makeObservation(provider: Provider, scope: AccountScope, snapshot: UsageSnapshot) throws -> QuotaObservationValue {
        let payload = QuotaPayload(snapshot: snapshot)
        let data = try QuotaPayloadCodec.encode(payload)
        return QuotaObservationValue(
            observationID: UUID(),
            providerID: provider.rawValue,
            accountScopeKey: scope.key,
            scopeResolved: scope.resolved,
            originInstallationID: installationID,
            originEpoch: originEpoch,
            originSequence: allocateSequence(),
            observedAt: snapshot.fetchedAt,
            providerObservedAt: snapshot.providerObservedAt,
            payloadVersion: payload.version,
            payload: data,
            originLabel: deviceLabel
        )
    }

    /// Inserts and explicitly saves. The save is durable only after `context.save()` returns.
    /// A failure leaves previously saved rows in place.
    func save(_ value: QuotaObservationValue) throws {
        do {
            try insertAndSave(value)
        } catch {
            container.mainContext.rollback()
            do {
                try insertAndSave(value)
            } catch {
                container.mainContext.rollback()
                throw QuotaStoreError.saveFailed(error.localizedDescription)
            }
        }
        suppressObserverPublishes = false
        publishCurrent()
    }

    func updateSyncAvailability(accountIsAvailable: Bool?) {
        availability = SyncAvailabilityResolver.resolve(syncEnabled: syncEnabled, accountIsAvailable: accountIsAvailable)
    }

    /// Local file that holds `recordName`'s observations. Each account stays at its own path.
    func preservedStoreURL(forUserRecordName recordName: String) -> URL {
        Self.accountStoreURL(base: baseStoreURL, owner: .user(recordName))
    }

    /// Switches to the signed-in user's store only when the iCloud user record changes.
    /// The same user keeps the same file. Cloud records are not deleted.
    func handleICloudAccountChange() async {
        guard syncEnabled else { return }
        await enqueueAccountChange().value
    }

    func publishCurrent() {
        applyProjected(generation: publication.generation)
    }

    private func insertAndSave(_ value: QuotaObservationValue) throws {
        let context = container.mainContext
        let id = value.observationID
        var descriptor = FetchDescriptor<QuotaObservation>(
            predicate: #Predicate { $0.observationID == id }
        )
        descriptor.fetchLimit = 1
        if try context.fetch(descriptor).isEmpty {
            context.insert(QuotaObservation(value))
        }
        try context.save()
    }

    @discardableResult
    private func enforceRetention() throws -> [QuotaObservationValue] {
        let context = container.mainContext
        let models = try context.fetch(FetchDescriptor<QuotaObservation>())
        let values = models.map { $0.snapshotValue() }
        let doomed = QuotaRetention.idsToDelete(values)
        guard !doomed.isEmpty else { return values }
        for model in models where doomed.contains(model.observationID) {
            context.delete(model)
        }
        try context.save()
        return values.filter { !doomed.contains($0.observationID) }
    }

    private func startObserving() {
        // Capture the observer directly. A weak `self` is nil while this runs from
        // `init`, and the registration pass would otherwise track no properties.
        guard let observer = resultsObserver else { return }
        let storeGeneration = openGeneration
        let ticket = ObservationTicket(
            withContinuousObservation(options: [.didSet]) { [weak self] _ in
                // Touch `results` before using `self`. During `init` self is nil,
                // and the registration pass would otherwise track no properties.
                _ = observer.results
                guard let self, self.openGeneration == storeGeneration else { return }
                // Publish the open store, not this snapshot. A didSet can still
                // see the previous account's rows after switching stores.
                self.schedulePublish(generation: self.publication.generation)
            }
        )
        observationTicket = ticket
    }

    private func schedulePublish(generation: UInt64) {
        guard !suppressObserverPublishes else { return }
        pendingGeneration = generation
        guard publishTask == nil else { return }
        publishTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let generation = self.pendingGeneration
            self.publishTask = nil
            guard generation == self.publication.generation, !self.suppressObserverPublishes else { return }
            self.applyProjected(generation: generation)
        }
    }

    private func refreshProjectedScopesWithoutPublishing() {
        let values = storedValues()
        projectedScopes = QuotaProjection.project(values, now: Date())
    }

    /// Projects whatever the open store file contains. Rows belonging to another
    /// iCloud user live in a separate store file, so they cannot be exported.
    private func applyProjected(generation: UInt64) {
        guard generation == publication.generation, !suppressObserverPublishes else { return }
        let shouldPrune = allowsSave && prunesRetention
        let values = (shouldPrune ? (try? enforceRetention()) : nil) ?? storedValues()
        let scopes = QuotaProjection.project(values, now: Date())
        projectedScopes = scopes
        let payload = onProjected?(scopes) ?? SharedUsagePayload.fromProjection(
            scopes,
            enabledProviderIDs: nil,
            needsAttention: { (_: ProjectedScope) in false },
            now: Date()
        )
        publication.publish(payload, generation: generation)
    }

    private func observeAccountChanges() {
        accountObserver = NotificationCenter.default.addObserver(
            forName: .CKAccountChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.enqueueAccountChange()
            }
        }
    }

    deinit {
        if let accountObserver {
            NotificationCenter.default.removeObserver(accountObserver)
        }
    }

    private func allocateSequence() -> Int64 {
        let current = Int64(defaults.string(forKey: OriginKey.sequence) ?? "") ?? 0
        let next = current + 1
        defaults.set(String(next), forKey: OriginKey.sequence)
        return next
    }

    private static func loadOrigin(defaults: UserDefaults) -> (installationID: String, epoch: UUID) {
        let installationID: String
        if let existing = defaults.string(forKey: OriginKey.installation), !existing.isEmpty {
            installationID = existing
        } else {
            installationID = UUID().uuidString
            defaults.set(installationID, forKey: OriginKey.installation)
        }
        let epoch: UUID
        if let raw = defaults.string(forKey: OriginKey.epoch), let existing = UUID(uuidString: raw) {
            epoch = existing
        } else {
            epoch = UUID()
            defaults.set(epoch.uuidString, forKey: OriginKey.epoch)
        }
        return (installationID, epoch)
    }

    private static func currentDeviceLabel() -> String {
        #if os(macOS)
        if let name = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        let host = ProcessInfo.processInfo.hostName
        return host.isEmpty ? "This Mac" : host
        #else
        return "This iPhone"
        #endif
    }

    private enum OriginKey {
        static let installation = "quotaOriginInstallationID"
        static let epoch = "quotaOriginEpoch"
        static let sequence = "quotaOriginSequence"
        static let mirrorOwner = "quotaMirroredUserRecordName"
    }

    @discardableResult
    private func enqueueAccountChange() -> Task<Void, Never> {
        let previous = accountChangeTask
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await self?.performICloudAccountChange()
        }
        accountChangeTask = task
        return task
    }

    private func performICloudAccountChange() async {
        guard syncEnabled else { return }
        let identity = await accountIdentity()
        defer { accountEvents += 1 }
        guard identity != .unknown else {
            updateSyncAvailability(accountIsAvailable: false)
            return
        }
        let owner = mirrorOwner
        if shouldDetach(owner: owner, identity: identity) {
            do {
                try await switchStore(to: identity)
            } catch {
                suppressObserverPublishes = false
                if containerBox == nil {
                    try? openStore(at: activeStoreURL, syncsWithCloud: false)
                }
                availability = .unavailable
                publishCurrent()
            }
            return
        }
        if case .unassigned = owner, case .user = identity {
            // First known user adopts any pre-existing local rows into its own store file.
            do {
                try await adoptUnassignedStore(for: identity)
            } catch {
                suppressObserverPublishes = false
                if containerBox == nil {
                    try? openStore(at: activeStoreURL, syncsWithCloud: false)
                }
                updateSyncAvailability(accountIsAvailable: false)
                return
            }
        }
        do {
            try ensurePrivateCloud(for: identity)
            updateSyncAvailability(accountIsAvailable: identity != .signedOut)
        } catch {
            updateSyncAvailability(accountIsAvailable: false)
        }
    }

    /// True only when the user record is different from the file's owner.
    /// The same record, an unknown lookup, and the first adoption are not switches.
    private func shouldDetach(owner: MirrorOwner, identity: ICloudUserIdentity) -> Bool {
        switch (owner, identity) {
        case (.unassigned, _), (.signedOut, .signedOut):
            return false
        case (.user(let current), .user(let next)) where current == next:
            return false
        case (.signedOut, .user), (.user, .signedOut), (.user, .user):
            return true
        default:
            return false
        }
    }

    /// Copies rows collected while local-only into the first signed-in user's dedicated store file
    /// without moving or renaming any open SQLite database.
    private func adoptUnassignedStore(for identity: ICloudUserIdentity) async throws {
        let targetOwner = identity.mirrorOwner
        let targetURL = Self.accountStoreURL(base: baseStoreURL, owner: targetOwner)
        let seedRows = storedValues()
        let previousURL = activeStoreURL
        suppressObserverPublishes = true
        defer { suppressObserverPublishes = false }
        publishTask?.cancel()
        publishTask = nil
        await releaseStore()
        do {
            try openStore(at: targetURL, syncsWithCloud: false)
        } catch {
            try? openStore(at: previousURL, syncsWithCloud: false)
            throw error
        }
        if allowsSave && !seedRows.isEmpty {
            for row in seedRows {
                try? insertAndSave(row)
            }
        }
        mirrorOwner = targetOwner
        suppressObserverPublishes = false
        publishCurrent()
    }

    /// Opens the new user's dedicated store file and invalidates the previous publication.
    /// The previous user's store file remains untouched in place; nothing is renamed or deleted.
    private func switchStore(to identity: ICloudUserIdentity) async throws {
        let targetOwner = identity.mirrorOwner
        let targetURL = Self.accountStoreURL(base: baseStoreURL, owner: targetOwner)
        let previousURL = activeStoreURL
        suppressObserverPublishes = true
        defer { suppressObserverPublishes = false }
        publishTask?.cancel()
        publishTask = nil
        await releaseStore()
        do {
            try openStore(at: targetURL, syncsWithCloud: false)
        } catch {
            try? openStore(at: previousURL, syncsWithCloud: false)
            throw error
        }
        mirrorOwner = targetOwner
        projectedScopes = []
        publication.invalidate()
        let accountIsAvailable: Bool? = identity == .signedOut ? false : true
        availability = SyncAvailabilityResolver.resolve(syncEnabled: true, accountIsAvailable: accountIsAvailable)
        suppressObserverPublishes = false
        _ = onProjected?([])
        publishCurrent()
        try ensurePrivateCloud(for: identity)
    }

    private func ensurePrivateCloud(for identity: ICloudUserIdentity) throws {
        guard syncEnabled, !Self.isRunningUnitTests, case .user = identity else { return }
        guard !isCloudSynced else { return }
        suppressObserverPublishes = true
        defer { suppressObserverPublishes = false }
        releaseStoreWithoutWaiting()
        do {
            try openStore(at: activeStoreURL, syncsWithCloud: true)
        } catch {
            try? openStore(at: activeStoreURL, syncsWithCloud: false)
            throw error
        }
        suppressObserverPublishes = false
        applyProjected(generation: publication.generation)
    }

    private func openStore(at url: URL, syncsWithCloud: Bool) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        openGeneration += 1
        let useCloud = syncsWithCloud && syncEnabled && !Self.isRunningUnitTests
        let database: ModelConfiguration.CloudKitDatabase = useCloud
            ? .private(QuotaSync.containerIdentifier)
            : .none
        let configuration = ModelConfiguration(
            "\(Self.configurationName(for: url))#\(openGeneration)",
            schema: Schema(versionedSchema: QuotaSchemaV1.self),
            url: url,
            allowsSave: allowsSave,
            cloudKitDatabase: database
        )
        let schema = Schema(versionedSchema: QuotaSchemaV1.self)
        let opened = try ModelContainer(for: schema, configurations: configuration)
        self.configuration = configuration
        self.activeStoreURL = url
        self.isCloudSynced = useCloud
        self.containerBox = opened
        resultsObserver = try ResultsObserver<QuotaObservation, Never>(
            fetchDescriptor: FetchDescriptor<QuotaObservation>(),
            modelContext: opened.mainContext
        )
        startObserving()
    }

    private func releaseStore() async {
        releaseStoreWithoutWaiting()
        await Task.yield()
    }

    private func releaseStoreWithoutWaiting() {
        observationTicket = nil
        resultsObserver = nil
        containerBox = nil
        isCloudSynced = false
    }

    private static func accountStoreURL(base: URL, owner: MirrorOwner) -> URL {
        base
            .deletingLastPathComponent()
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(parkingDirectoryName(for: owner), isDirectory: true)
            .appendingPathComponent(base.lastPathComponent)
    }

    private static func parkingDirectoryName(for owner: MirrorOwner) -> String {
        switch owner {
        case .unassigned:
            return "unassigned"
        case .signedOut:
            return "signed-out"
        case .user(let name):
            return parkingDirectoryName(forUserRecordName: name)
        }
    }

    private static func parkingDirectoryName(forUserRecordName name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let safe = name.unicodeScalars.allSatisfy { allowed.contains($0) }
        if safe && !name.isEmpty && name.count < 80 {
            return name
        }
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in name.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }

    private var mirrorOwner: MirrorOwner {
        get { Self.loadMirrorOwner(defaults: defaults) }
        set { Self.store(newValue, defaults: defaults) }
    }

    private static func loadMirrorOwner(defaults: UserDefaults) -> MirrorOwner {
        guard defaults.object(forKey: OriginKey.mirrorOwner) != nil else { return .unassigned }
        let raw = defaults.string(forKey: OriginKey.mirrorOwner) ?? ""
        if raw.isEmpty { return .signedOut }
        return .user(raw)
    }

    private static func store(_ owner: MirrorOwner, defaults: UserDefaults) {
        switch owner {
        case .unassigned:
            defaults.removeObject(forKey: OriginKey.mirrorOwner)
        case .signedOut:
            defaults.set("", forKey: OriginKey.mirrorOwner)
        case .user(let name):
            defaults.set(name, forKey: OriginKey.mirrorOwner)
        }
    }

    private static func cloudKitUserIdentity() async -> ICloudUserIdentity {
        guard let container = CloudKitAccess.open(QuotaSync.containerIdentifier) else { return .unknown }
        do {
            let status = try await container.accountStatus()
            switch status {
            case .available:
                let recordName = try await container.userRecordID().recordName
                if recordName.isEmpty || recordName == CKCurrentUserDefaultName {
                    return .unknown
                }
                return .user(recordName)
            case .noAccount, .restricted:
                return .signedOut
            case .couldNotDetermine, .temporarilyUnavailable:
                return .unknown
            @unknown default:
                return .unknown
            }
        } catch {
            return .unknown
        }
    }
}

private enum MirrorOwner: Equatable {
    case unassigned
    case signedOut
    case user(String)
}

private extension ICloudUserIdentity {
    var mirrorOwner: MirrorOwner {
        switch self {
        case .unknown:
            return .unassigned
        case .signedOut:
            return .signedOut
        case .user(let name):
            return .user(name)
        }
    }
}

/// Retains the observation token for the repository lifetime. Releasing the ticket
/// ends the subscription; `Token` is noncopyable and is not consumed from `deinit`.
private final class ObservationTicket {
    private let token: ObservationTracking.Token

    init(_ token: consuming ObservationTracking.Token) {
        self.token = token
    }
}
