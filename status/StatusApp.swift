import SwiftUI

@main
struct StatusApp: App {
    @State private var store = StatusApp.makeStore()
    @State private var settings = AppSettings.shared
    @State private var telemetry = TelemetryStore()

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
                .environment(store)
                .environment(settings)
                .environment(telemetry)
        } label: {
            MenuBarLabel()
                .environment(store)
                .environment(settings)
                .environment(telemetry)
        }
        .menuBarExtraStyle(.window)
    }

    /// True when this process is the host app of a unit-test run.
    static var isTestHost: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    /// The one place that decides between the live store and an inert one.
    /// A test host must not open the user's quota store or write the real
    /// App Group file, so it gets a store with no repository and no widget sink.
    @MainActor
    private static func makeStore() -> UsageStore {
        isTestHost ? UsageStore(widgetSink: { _ in }) : UsageStore.live()
    }
}

