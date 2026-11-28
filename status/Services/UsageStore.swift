import Foundation
import os
import SwiftUI
import WidgetKit

private let log = Logger(subsystem: "app.status", category: "store")

/// Owns per-provider load state, the selected tab, and the refresh schedule.
///
/// Uses `@Observable` so views only invalidate when properties they actually
/// read change — `MenuBarLabel` (reads `peakFraction`) stays put while you
/// click between tabs, avoiding the status-bar IPC churn that otherwise queues
/// up across rapid clicks.
@MainActor
@Observable
final class UsageStore {
    private(set) var states: [Provider: LoadState] = [:]
    private(set) var lastRefresh: Date?
    private(set) var isRefreshing = false
    var selected: Provider = .codex

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var didStart = false
    @ObservationIgnored private var didAutoSelect = false
    @ObservationIgnored private var activeRefreshCount = 0
    @ObservationIgnored private var refreshTasks: [Provider: Task<Void, Never>] = [:]
    @ObservationIgnored private let loadCredential: (Provider) async throws -> Credential?
    @ObservationIgnored private let fetchUsage: (Provider, Credential) async throws -> UsageSnapshot
    @ObservationIgnored let repository: QuotaRepository?
    /// Projection selected from the local store. Independent of `states`.
    private(set) var projectedScopes: [ProjectedScope] = []
    /// Account scope captured for the credential a request actually used.
    @ObservationIgnored private var activeScopes: [Provider: AccountScope] = [:]
    /// Per-provider durable save failures. Local fetch state is left unchanged.
    private(set) var persistenceFailures: [Provider: String] = [:]
    /// Any active persistence failure across providers.
    var persistenceFailure: String? { persistenceFailures.values.first }
    /// Non-nil when opening the local quota store failed at launch.
    private(set) var storeOpenError: String?
    /// Observed sync availability from the repository.
    private(set) var syncAvailability: SyncAvailability = .off

    init(
        settings: AppSettings = .shared,
        loadCredential: @escaping (Provider) async throws -> Credential? = { try await LocalCredentials.credential(for: $0) },
        fetchUsage: @escaping (Provider, Credential) async throws -> UsageSnapshot = {
            try await ProviderFactory.make($0).fetch(ProviderRequest(credential: $1))
        },
        repository: QuotaRepository? = nil
    ) {
        self.settings = settings
        self.loadCredential = loadCredential
        self.fetchUsage = fetchUsage
        var createdRepository = false
        if let repository {
            self.repository = repository
        } else if !Self.isRunningUnitTests {
            do {
                self.repository = try QuotaRepository(
                    storeURL: QuotaRepository.productionURL(),
                    syncEnabled: settings.iCloudSyncEnabled,
                    publishOnInit: false
                )
                createdRepository = true
            } catch {
                log.error("quota store open failed: \(error.localizedDescription, privacy: .public)")
                self.storeOpenError = error.localizedDescription
                self.repository = nil
            }
        } else {
            self.repository = nil
        }
        // Seed as loading without touching the Keychain/disk on the main thread;
        // the first refresh resolves real state asynchronously.
        for provider in Provider.allCases where settings.isEnabled(provider) {
            states[provider] = .loading
        }
        if !settings.isEnabled(selected), let first = settings.enabledProviders.first {
            selected = first
        }
        wireRepository()
        if createdRepository {
            publishToWidgets()
        }
    }

    private static var isRunningUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    private func wireRepository() {
        guard let repository else { return }
        // Copy the current projection directly. The callback below captures self
        // weakly, and a weak reference is nil until this initializer returns, so
        // a synchronous publish during init cannot assign through that callback.
        projectedScopes = repository.projectedScopes
        syncAvailability = repository.availability
        repository.onProjected = { [weak self] scopes in
            guard let self else { return nil }
            self.projectedScopes = scopes
            self.syncAvailability = repository.availability
            return self.makeWidgetPayload(from: scopes)
        }
        repository.onAvailabilityChanged = { [weak self] availability in
            self?.syncAvailability = availability
        }
    }

    func state(for provider: Provider) -> LoadState {
        states[provider] ?? .notConfigured
    }

    /// Local authorization and the stored reading are separate. A missing credential
    /// does not remove a reading already in the store.
    func presentation(for provider: Provider) -> ProviderPresentation {
        ProviderPresentation(
            localFetchState: state(for: provider),
            readings: readings(for: provider),
            persistenceFailure: persistenceFailures[provider],
            syncStatus: syncStatusText,
            localInstallationID: repository?.installationID
        )
    }

    /// All projected scopes for `provider`, with this Mac's active account first when configured.
    func readings(for provider: Provider) -> [ProjectedScope] {
        let matches = projectedScopes.filter { $0.providerID == provider.rawValue }
        guard let active = activeScopes[provider], state(for: provider).isConfigured else {
            return matches
        }
        let local = matches.filter { $0.accountScopeKey == active.key }
        let others = matches.filter { $0.accountScopeKey != active.key }
        return local + others
    }

    var syncStatusText: String {
        if let repository {
            if settings.iCloudSyncEnabled != repository.syncEnabled {
                return settings.iCloudSyncEnabled
                    ? "iCloud sync will turn on the next time Status opens"
                    : "iCloud sync will turn off the next time Status opens"
            }
            return syncAvailability.statusText
        }
        if storeOpenError != nil {
            return "Local quota store unavailable — showing live readings only"
        }
        return SyncAvailability.off.statusText
    }

    func handleICloudAccountChange() async {
        await repository?.handleICloudAccountChange()
    }

    // MARK: Enabled providers

    var enabledProviders: [Provider] {
        settings.enabledProviders
    }

    func isEnabled(_ provider: Provider) -> Bool {
        settings.isEnabled(provider)
    }

    func setEnabled(_ enabled: Bool, for provider: Provider) {
        guard settings.isEnabled(provider) != enabled else { return }
        settings.setEnabled(enabled, for: provider)
        if enabled {
            if !enabledProviders.contains(selected) || !state(for: selected).isConfigured {
                selected = provider
            }
            reload(provider)
        } else {
            refreshTasks[provider]?.cancel()
            refreshTasks[provider] = nil
            if selected == provider {
                selected = enabledProviders.first(where: { state(for: $0).isConfigured })
                    ?? enabledProviders.first
                    ?? provider
            }
            publishToWidgets()
        }
    }

    // MARK: Refresh

    func refreshAll(resetCache: Bool = false) async {
        guard !isRefreshing || resetCache else { return }
        activeRefreshCount += 1
        isRefreshing = true
        defer {
            activeRefreshCount -= 1
            isRefreshing = activeRefreshCount > 0
        }

        await withTaskGroup(of: Void.self) { group in
            for provider in enabledProviders {
                group.addTask { await self.refresh(provider, resetCache: resetCache) }
            }
        }
        lastRefresh = Date()
        autoSelectFirstConfigured()
        publishToWidgets()
    }

    /// Mirrors the latest snapshots into the App Group container and pokes the
    /// widget. The widget can't fetch on its own (separate sandbox, no way to
    /// show the Keychain consent dialog), so it renders whatever the app last
    /// published.
    private func publishToWidgets() {
        if repository != nil {
            repository?.publishCurrent()
            return
        }
        let providers = enabledProviders.compactMap { provider -> SharedProviderUsage? in
            let state = state(for: provider)
            guard state.isConfigured else { return nil }
            return SharedProviderUsage(
                provider: provider,
                snapshot: state.snapshot,
                needsAttention: state.needsAttention
            )
        }
        SharedUsage.write(SharedUsagePayload(updatedAt: Date(), providers: providers))
        WidgetCenter.shared.reloadTimelines(ofKind: SharedUsage.widgetKind)
    }

    private func makeWidgetPayload(from scopes: [ProjectedScope]) -> SharedUsagePayload {
        let enabled = enabledProviders
        let localInstallID = repository?.installationID
        var payload = SharedUsagePayload.fromProjection(
            scopes,
            enabledProviderIDs: enabled.map(\.rawValue),
            needsAttention: { scope in
                guard scope.freshness != .incompatible,
                      let provider = Provider(rawValue: scope.providerID) else { return false }
                let localError: Bool
                switch self.state(for: provider) {
                case .needsReauth, .failed: localError = true
                default: localError = false
                }
                guard localError else { return false }
                let isFromThisMac = localInstallID != nil
                    && scope.observation?.originInstallationID == localInstallID
                return isFromThisMac || scope.freshness == .expiredWindow || scope.observation == nil
            },
            now: Date()
        )
        let represented = Set(payload.providers.map(\.provider))
        let missingAttention = enabled.compactMap { provider -> SharedProviderUsage? in
            guard !represented.contains(provider) else { return nil }
            let localState = state(for: provider)
            switch localState {
            case .needsReauth, .failed:
                return SharedProviderUsage(
                    provider: provider,
                    snapshot: localState.snapshot,
                    needsAttention: true
                )
            default:
                return nil
            }
        }
        if !missingAttention.isEmpty {
            let order = Dictionary(uniqueKeysWithValues: Provider.allCases.enumerated().map { ($1, $0) })
            payload.providers = (payload.providers + missingAttention).sorted { lhs, rhs in
                let left = order[lhs.provider] ?? Int.max
                let right = order[rhs.provider] ?? Int.max
                if left != right { return left < right }
                return lhs.id < rhs.id
            }
        }
        return payload
    }

    /// The first time any provider is signed in, switch to it if the current
    /// selection isn't configured.
    private func autoSelectFirstConfigured() {
        if !isEnabled(selected), let firstEnabled = enabledProviders.first {
            selected = firstEnabled
        }
        guard !didAutoSelect,
              let firstConfigured = enabledProviders.first(where: { state(for: $0).isConfigured }) else { return }
        didAutoSelect = true
        if !isEnabled(selected) || !state(for: selected).isConfigured {
            selected = firstConfigured
        }
    }

    func refresh(_ provider: Provider, resetCache: Bool = false) async {
        guard isEnabled(provider) else { return }
        // Timer refreshes join an existing request. A user re-check waits for
        // it to finish, then reads the credentials again. OAuth exchanges for
        // one provider must never overlap (refresh tokens can be single-use).
        while let task = refreshTasks[provider] {
            await task.value
            if !resetCache { return }
        }
        guard isEnabled(provider) else { return }
        let task = Task {
            if resetCache { LocalCredentials.resetCache(for: provider) }
            await performRefresh(provider)
            refreshTasks[provider] = nil
        }
        refreshTasks[provider] = task
        await task.value
    }

    private func performRefresh(_ provider: Provider) async {
        if case .needsReauth = states[provider] {
            LocalCredentials.resetCache(for: provider)
        }
        // Kept so a fetch that ends in needsReauth can still show the last
        // good usage (marked stale) instead of dropping to an empty prompt.
        let lastSnapshot = states[provider]?.snapshot
        let found: Credential?
        do {
            found = try await loadCredential(provider)
        } catch let error as SecurityScopedAccessError {
            // No permission to look isn't the same as not signed in.
            states[provider] = .authorizationRequired(error.resource, lost: error == .accessLost(error.resource))
            return
        } catch {
            states[provider] = .failed(error.localizedDescription, stale: lastSnapshot)
            return
        }
        guard let credential = found else {
            states[provider] = .notConfigured
            return
        }
        states[provider] = .loading

        let scope = AccountScope.capture(
            providerID: provider.rawValue,
            accountID: credential.accountID,
            installationID: repository?.installationID ?? "local"
        )
        activeScopes[provider] = scope

        do {
            let snapshot = try await fetchUsage(provider, credential)
            let resolvedScope = AccountScope.capture(
                providerID: provider.rawValue,
                accountID: credential.accountID ?? snapshot.accountID,
                installationID: repository?.installationID ?? "local"
            )
            activeScopes[provider] = resolvedScope
            states[provider] = .loaded(snapshot)
            persist(snapshot, provider: provider, scope: resolvedScope)
        } catch let error as ProviderError where error.isUnauthorized {
            // Token expired/invalid: try one forced refresh + retry, else prompt re-auth.
            if let refreshed = await LocalCredentials.forceRefresh(provider, after: credential) {
                let refreshedScope = AccountScope.capture(
                    providerID: provider.rawValue,
                    accountID: refreshed.accountID,
                    installationID: repository?.installationID ?? "local"
                )
                activeScopes[provider] = refreshedScope
                do {
                    let snapshot = try await fetchUsage(provider, refreshed)
                    let resolvedScope = AccountScope.capture(
                        providerID: provider.rawValue,
                        accountID: refreshed.accountID ?? snapshot.accountID,
                        installationID: repository?.installationID ?? "local"
                    )
                    activeScopes[provider] = resolvedScope
                    states[provider] = .loaded(snapshot)
                    persist(snapshot, provider: provider, scope: resolvedScope)
                } catch let retry as ProviderError where retry.isUnauthorized {
                    states[provider] = .needsReauth(reauthMessage(provider), stale: lastSnapshot)
                } catch {
                    states[provider] = .failed(error.localizedDescription, stale: lastSnapshot)
                }
            } else {
                states[provider] = .needsReauth(reauthMessage(provider), stale: lastSnapshot)
            }
        } catch {
            states[provider] = .failed(error.localizedDescription, stale: lastSnapshot)
        }
    }

    /// Saves under the scope captured for the credential this response was fetched with.
    private func persist(_ snapshot: UsageSnapshot, provider: Provider, scope: AccountScope) {
        guard let repository else { return }
        do {
            let value = try repository.makeObservation(provider: provider, scope: scope, snapshot: snapshot)
            try repository.save(value)
            persistenceFailures[provider] = nil
        } catch {
            persistenceFailures[provider] = "Couldn't save the latest reading on this Mac."
        }
    }

    private func reauthMessage(_ provider: Provider) -> String {
        if provider == .claude {
            // We never refresh Claude's single-use token ourselves; any CLI
            // session rotates it and the next refresh picks it up.
            return "Claude Code's session token has expired. Using \(provider.cliName) refreshes it automatically — or sign in again using your CLI."
        }
        return "Your \(provider.cliName) session has expired or is invalid. Sign in again using your CLI."
    }

    /// Called by the settings UI / re-check actions.
    func reload(_ provider: Provider) {
        Task {
            await refresh(provider, resetCache: true)
            publishToWidgets()
        }
    }

    // MARK: Auto refresh

    func startAutoRefresh() {
        guard !didStart else { return }
        didStart = true
        Task { await refreshAll() }
        scheduleTimer()
    }

    func rescheduleTimer() {
        scheduleTimer()
    }

    private func scheduleTimer() {
        timer?.invalidate()
        let interval = TimeInterval(max(1, settings.refreshMinutes) * 60)
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { await self?.refreshAll() }
        }
    }

    /// Peak meter fill across configured providers, for the optional badge.
    /// With a store, this follows the projection so a saved reading survives a missing login.
    var peakFraction: Double? {
        if repository != nil {
            let enabled = Set(enabledProviders.map(\.rawValue))
            return projectedScopes.filter { enabled.contains($0.providerID) }.compactMap(\.peakFraction).max()
        }
        return enabledProviders.compactMap { states[$0]?.snapshot?.peakFraction }.max()
    }
}

struct ProviderPresentation: Sendable {
    var localFetchState: LoadState
    var readings: [ProjectedScope]
    var persistenceFailure: String?
    var syncStatus: String
    var localInstallationID: String? = nil
}
