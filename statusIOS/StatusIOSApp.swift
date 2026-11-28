import SwiftUI

@main
struct StatusIOSApp: App {
    @State private var model = IOSQuotaModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            IOSQuotaView(model: model)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        model.reconcile()
                    }
                }
        }
    }
}
