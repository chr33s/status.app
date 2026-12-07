import SwiftUI

/// Root popover content: tab strip, provider detail, and the action menu.
struct MenuContentView: View {
    @Environment(UsageStore.self) private var store
    @Environment(\.openURL) private var openURL
    @State private var showingSettings = false
    /// Measured height of the detail content, so the scroll area hugs it
    /// instead of leaving empty space above the action menu.
    @State private var detailHeight: CGFloat = 0

    /// Tallest the detail area grows before it scrolls.
    private static let maxDetailHeight: CGFloat = 360

    var body: some View {
        Group {
            if showingSettings {
                settingsScreen
            } else {
                mainScreen
            }
        }
        .frame(width: 320)
    }

    private var mainScreen: some View {
        VStack(spacing: 0) {
            if store.enabledProviders.isEmpty {
                VStack(spacing: 8) {
                    Text("No services enabled")
                        .font(.headline)
                    Text("Enable at least one service in Settings to track usage.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(24)
            } else {
                ProviderTabBar()

                Divider()

                ScrollView {
                    ProviderDetailView(
                        provider: store.selected,
                        presentation: store.presentation(for: store.selected)
                    )
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { detailHeight = $0 }
                }
                .frame(height: min(detailHeight, Self.maxDetailHeight))

                Divider()
                actionMenu
            }
            Divider()
            footer
        }
    }

    private var settingsScreen: some View {
        VStack(spacing: 0) {
            ZStack {
                Text("Settings").font(.headline)
                HStack {
                    Button {
                        showingSettings = false
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                            Text("Back")
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()
            SettingsView()
        }
    }

    // MARK: Action menu

    private var actionMenu: some View {
        VStack(spacing: 0) {
            MenuRow(
                title: store.isRefreshing ? "Refreshing…" : "Refresh",
                systemImage: "arrow.clockwise",
                isBusy: store.isRefreshing
            ) {
                Task { await store.refreshAll(resetCache: true) }
            }
            MenuRow(title: "Usage", systemImage: "chart.bar.doc.horizontal") {
                openURL(store.selected.dashboardURL)
            }
            MenuRow(title: "Status", systemImage: "waveform.path.ecg") {
                openURL(store.selected.statusURL)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 0) {
            MenuRow(title: "Settings…", systemImage: "gearshape") {
                showingSettings = true
            }
            MenuRow(title: "Quit", systemImage: "power") {
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(.vertical, 4)
    }
}

/// A clickable, hover-highlighting row used throughout the menu.
struct MenuRow: View {
    let title: String
    let systemImage: String
    var isBusy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            MenuRowLabel(title: title, systemImage: systemImage, isBusy: isBusy)
        }
        .buttonStyle(.plain)
    }
}

struct MenuRowLabel: View {
    let title: String
    let systemImage: String
    var isBusy = false
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            // The spinner overlays a hidden icon so the row keeps the icon's exact size.
            Image(systemName: systemImage)
                .opacity(isBusy ? 0 : 1)
                .overlay {
                    if isBusy {
                        ProgressView().controlSize(.mini)
                    }
                }
                .frame(width: 18)
                .foregroundStyle(.secondary)
            Text(title)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(hovering ? Color.primary.opacity(0.08) : Color.clear)
                .padding(.horizontal, 6)
        )
        .onHover { hovering = $0 }
    }
}
