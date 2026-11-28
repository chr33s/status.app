import Foundation
import Observation
import UIKit

/// Read-only import of quota observations. The phone does not collect provider usage.
@MainActor
@Observable
final class IOSQuotaModel {
    private(set) var scopes: [ProjectedScope] = []
    private(set) var availability: SyncAvailability = .cached
    private(set) var openError: String?
    /// Applies the next time the app opens. The open store keeps the value it was created with.
    var syncEnabled: Bool {
        didSet { defaults.set(syncEnabled, forKey: Self.syncKey) }
    }

    private let defaults: UserDefaults
    private var repository: QuotaRepository?
    /// Distinct from the Mac key. A missing value means import is on.
    static let syncKey = "statusIOS.iCloudImportEnabled"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Self.syncKey) == nil {
            syncEnabled = true
        } else {
            syncEnabled = defaults.bool(forKey: Self.syncKey)
        }
        openStore()
    }

    /// Re-reads the local store and republishes the widget snapshot.
    func reconcile() {
        // A lookup that failed at launch (offline, account not ready) is tried again.
        repository?.retryAccountLookupIfNeeded()
        repository?.publishCurrent()
        guard let repository else { return }
        scopes = repository.projectedScopes
        availability = repository.availability
    }

    var statusText: String {
        if let repository, syncEnabled != repository.syncEnabled {
            return syncEnabled
                ? "iCloud import will turn on the next time Status opens"
                : "iCloud import will turn off the next time Status opens"
        }
        return availability.statusText(device: Self.deviceNoun, collectsLocally: false)
    }

    private static var deviceNoun: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    }

    private func openStore() {
        do {
            let repository = try QuotaRepository(
                storeURL: QuotaRepository.productionURL(),
                defaults: defaults,
                syncEnabled: syncEnabled,
                prunesRetention: false,
                publishOnInit: false
            )
            scopes = repository.projectedScopes
            availability = repository.availability
            repository.onProjected = { [weak self] scopes in
                guard let self else { return nil }
                self.scopes = scopes
                self.availability = repository.availability
                return nil
            }
            repository.onAvailabilityChanged = { [weak self] availability in
                self?.availability = availability
            }
            self.repository = repository
            openError = nil
            repository.publishCurrent()
        } catch {
            openError = error.localizedDescription
        }
    }
}
