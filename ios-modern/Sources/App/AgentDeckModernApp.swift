import SwiftUI

@main
struct AgentDeckModernApp: App {
    @StateObject private var store: AppStore
    @Environment(\.scenePhase) private var scenePhase

    init() {
        CrashRecorder.install()
        _store = StateObject(wrappedValue: AppStore())
    }

    var body: some Scene {
        WindowGroup {
            MainView()
                .environmentObject(store)
                .environmentObject(store.meter)
                .onOpenURL { url in
                    store.handleURL(url)
                }
                .onChange(of: scenePhase) { newPhase in
                    store.handleScenePhaseChanged(to: newPhase == .active)
                }
        }
    }
}
