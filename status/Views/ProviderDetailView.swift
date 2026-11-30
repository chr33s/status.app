import SwiftUI

/// The scrolling detail panel for the selected provider: header, meters, cost.
struct ProviderDetailView: View {
    let provider: Provider
    var presentation: ProviderPresentation

    private var state: LoadState { presentation.localFetchState }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch state {
            case .authorizationRequired(let resource, let lost):
                header(plan: nil, subtitle: lost ? "Access needs to be granted again" : "Access required")
                FolderAccessPrompt(resource: resource, lost: lost)
            case .notConfigured:
                reauthPrompt(
                    subtitle: "Not signed in",
                    message: "No \(provider.cliName) login found. \(provider.cliSignInHint)"
                )
            case .loading:
                header(plan: nil, subtitle: "Updating…")
                ProgressView().controlSize(.small)
            case .needsReauth(let message, let stale):
                reauthPrompt(subtitle: "Session expired", message: message)
                if presentation.readings.isEmpty, let stale {
                    staleUsage(stale)
                }
            case .failed(let message, let stale):
                header(plan: nil, subtitle: "Couldn't update")
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if presentation.readings.isEmpty, let stale {
                    staleUsage(stale)
                }
            case .loaded(let snapshot):
                if presentation.readings.isEmpty {
                    loaded(snapshot)
                } else if readingsFollowHeader {
                    // Tighter than the panel spacing so the origin line reads as part of the header.
                    VStack(alignment: .leading, spacing: 6) {
                        loadedHeader(snapshot: snapshot)
                        storedReadings
                    }
                } else {
                    loadedHeader(snapshot: snapshot)
                }
            }

            if let failure = presentation.persistenceFailure {
                Text(failure)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !readingsFollowHeader {
                storedReadings
            }

            // Only surface sync when it's noteworthy — not when it's off or in its normal saved state.
            if ![SyncAvailability.off, .savedLocally].map(\.statusText).contains(presentation.syncStatus) {
                Text(presentation.syncStatus)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            TelemetrySection(provider: provider)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }

    // MARK: Stored readings

    /// Loaded with saved readings and nothing to report in between: the readings
    /// sit directly under the header instead of after the persistence warning.
    private var readingsFollowHeader: Bool {
        guard case .loaded = state else { return false }
        return !presentation.readings.isEmpty && presentation.persistenceFailure == nil
    }

    /// A single reading directly under the header: its origin line becomes the header subtitle.
    private var originInHeader: Bool {
        readingsFollowHeader && presentation.readings.count == 1
            && presentation.readings.first?.usageSnapshot(now: Date()) != nil
    }

    /// Readings from this Mac's store, including ones collected on another device.
    /// Local sign-in state above does not remove them.
    @ViewBuilder
    private var storedReadings: some View {
        let multiple = presentation.readings.count > 1
        ForEach(Array(presentation.readings.enumerated()), id: \.element.id) { index, reading in
            if index > 0 {
                Divider()
            }
            if reading.freshness == .incompatible {
                Text("A reading from \(reading.originLabel ?? "another device") was saved by a newer version of Status and can't be shown.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let snapshot = reading.usageSnapshot(now: Date()) {
                VStack(alignment: .leading, spacing: 8) {
                    // A lone reading under the header already has its origin folded into the subtitle.
                    if !originInHeader {
                        Text(originLine(reading, includeAccount: multiple))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if reading.freshness == .expiredWindow {
                        Text("Quota window expired — needs refresh")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    if let note = snapshot.note, !note.isEmpty {
                        Text(note)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(snapshot.sections) { section in
                        SectionView(section: section, tint: provider.accentColor)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func loadedHeader(snapshot: UsageSnapshot) -> some View {
        let primary = presentation.readings.first
        if presentation.persistenceFailure != nil {
            header(plan: snapshot.planName, subtitle: "Fetched on this Mac — showing last saved reading")
        } else if originInHeader, let primary {
            header(plan: primary.payload?.planName ?? snapshot.planName, subtitle: originLine(primary, includeAccount: false))
        } else if let localID = presentation.localInstallationID,
                  primary?.originInstallationID == localID {
            header(plan: snapshot.planName, subtitle: "Updated from this Mac")
        } else if let origin = primary?.originLabel {
            header(plan: primary?.payload?.planName ?? snapshot.planName, subtitle: "Latest reading from \(origin)")
        } else {
            header(plan: primary?.payload?.planName ?? snapshot.planName, subtitle: "Showing latest reading")
        }
    }

    private func originLine(_ reading: ProjectedScope, includeAccount: Bool) -> String {
        var parts: [String] = []
        if let localID = presentation.localInstallationID, reading.originInstallationID == localID {
            parts.append("From this Mac")
        } else {
            parts.append(reading.originLabel.map { "From \($0)" } ?? "Saved reading")
        }
        if includeAccount, let account = SharedProviderUsage.accountCaption(for: reading.accountScopeKey) {
            parts.append(account)
        }
        if let observed = reading.observedAt {
            parts.append(Format.updated(observed))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: States

    private func reauthPrompt(subtitle: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            header(plan: nil, subtitle: subtitle)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ReauthCommandPrompt(provider: provider)
        }
    }

    /// The last good snapshot, shown under the re-auth prompt so expired
    /// credentials don't blank out the meters.
    @ViewBuilder
    private func staleUsage(_ snapshot: UsageSnapshot) -> some View {
        Divider()
        HStack(alignment: .firstTextBaseline) {
            Text("Last known usage")
                .font(.headline)
            Spacer()
            Text(Format.updated(snapshot.fetchedAt))
                .font(.footnote)
                .foregroundStyle(.tertiary)
        }
        ForEach(snapshot.sections) { section in
            SectionView(section: section, tint: provider.accentColor)
        }
    }

    @ViewBuilder
    private func loaded(_ snapshot: UsageSnapshot) -> some View {
        header(plan: snapshot.planName, subtitle: Format.updated(snapshot.fetchedAt))

        if let note = snapshot.note {
            Text(note)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        ForEach(snapshot.sections) { section in
            Divider()
            SectionView(section: section, tint: provider.accentColor)
        }
    }

    // MARK: Header

    private func header(plan: String?, subtitle: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            if let plan, !plan.isEmpty {
                Text(plan)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Live usage streamed from the CLI over OpenTelemetry. Kept as its own view so
/// the high-frequency telemetry updates only invalidate this block — not the
/// whole detail panel with its meters.
private struct TelemetrySection: View {
    let provider: Provider
    @Environment(TelemetryStore.self) private var telemetry

    var body: some View {
        let usage = telemetry.usage(for: provider)
        if usage.hasData {
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("Telemetry").font(.headline)
                if usage.totalTokens > 0 {
                    row("Tokens", tokenSummary(usage))
                }
                if usage.cost > 0 {
                    row("Cost", Format.currency(usage.cost))
                }
                if usage.requests > 0 {
                    row("Requests", Format.compact(usage.requests))
                }
                Text("Live from \(provider.cliName) since launch")
                    .font(.footnote).foregroundStyle(.tertiary)
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
        }
        .font(.callout)
    }

    private func tokenSummary(_ usage: TelemetryUsage) -> String {
        var parts = ["\(Format.compact(usage.inputTokens)) in", "\(Format.compact(usage.outputTokens)) out"]
        if usage.cacheTokens > 0 { parts.append("\(Format.compact(usage.cacheTokens)) cache") }
        return "\(Format.compact(usage.totalTokens)) · " + parts.joined(separator: " · ")
    }
}
