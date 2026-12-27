import SwiftUI

@main
struct HyStreamApp: App {
    @StateObject private var viewModel = HyStreamViewModel()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        initLogging(level: "info")
    }

    var body: some Scene {
        WindowGroup {
            HomeView(viewModel: viewModel)
                .onOpenURL { url in
                    viewModel.handleIncomingURL(url)
                }
                .onChange(of: scenePhase) { newPhase in
                    viewModel.handleScenePhaseChange(newPhase)
                }
        }
    }
}
