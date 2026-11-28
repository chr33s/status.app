import SwiftUI

struct IOSQuotaView: View {
    @Bindable var model: IOSQuotaModel

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let openError = model.openError {
                        Text(openError)
                            .foregroundStyle(.secondary)
                    } else if model.scopes.isEmpty {
                        Text("No readings yet. Status on your Mac collects usage. This iPhone imports the latest observation and does not sign in to providers.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.scopes) { scope in
                            ScopeRow(scope: scope)
                        }
                    }
                } footer: {
                    Text("Latest available reading, with the time it was observed. A sleeping Mac cannot publish a new reading. Each percent is one stored meter.")
                }

                Section {
                    Toggle("Import readings with iCloud", isOn: $model.syncEnabled)
                    Text(model.statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Import is on until you turn it off. The change applies the next time Status opens. This iPhone does not collect provider usage. Turning import off leaves readings already in iCloud in place.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Status")
        }
    }
}

private struct ScopeRow: View {
    let scope: ProjectedScope

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let provider {
                    Image(provider.assetIcon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 16, height: 16)
                        .foregroundStyle(provider.accentColor)
                    Text(provider.displayName)
                } else {
                    Text(scope.providerID)
                }
                Spacer()
                Text(accountLabel)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(.headline)

            Text(provenance)
                .font(.caption)
                .foregroundStyle(.secondary)

            if scope.freshness == .incompatible {
                Text("This reading uses a payload this version cannot show.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let snapshot = scope.usageSnapshot(now: Date()) {
                ForEach(snapshot.sections) { section in
                    MeterLine(section: section)
                }
                if snapshot.sections.isEmpty, let note = snapshot.note, !note.isEmpty {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if scope.freshness == .expiredWindow {
                    Text("The stored window has ended. The percent is the last observation.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private var provider: Provider? {
        Provider(rawValue: scope.providerID)
    }

    private var accountLabel: String {
        let key = scope.accountScopeKey
        if key.hasPrefix("acct:") {
            return SharedProviderUsage.formattedAccountID(String(key.dropFirst(5))) ?? "Account"
        }
        if key.hasPrefix("unresolved:") {
            return "Unresolved on one Mac"
        }
        return key.isEmpty ? "Account" : key
    }

    private var provenance: String {
        let who = scope.originLabel.map { "Observed on \($0)" } ?? "Observed"
        guard let observed = scope.observedAt else { return who }
        return "\(who) · \(Format.updated(observed))"
    }
}

private struct MeterLine: View {
    let section: UsageSection

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(section.title)
                Spacer()
                Text(!section.leading.isEmpty ? section.leading : (section.fraction.map { Format.percentUsed($0) } ?? section.title))
            }
            .font(.subheadline)
            if let fraction = section.fraction {
                ProgressView(value: min(max(fraction, 0), 1))
            }
            if let resetAt = section.resetAt {
                Text(resetAt <= Date() ? "Window ended" : Format.resetCountdown(to: resetAt))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if let trailing = section.trailing, !trailing.isEmpty {
                Text(trailing)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
