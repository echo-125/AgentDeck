import SwiftUI

@main
struct AgentDeckModernApp: App {
    @StateObject private var store: AppStore
    @Environment(\.scenePhase) private var scenePhase

    init() {
        CrashRecorder.install()
        CrashRecorder.recordBootStage("app_init")
        _store = StateObject(wrappedValue: AppStore())
    }

    var body: some Scene {
        WindowGroup {
            MainView()
                .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
                .environmentObject(store)
                .environmentObject(store.meter)
                .onOpenURL { url in
                    store.handleURL(url)
                }
                .onChange(of: scenePhase) { newPhase in
                    switch newPhase {
                    case .active:
                        store.handleScenePhaseChanged(to: .active)
                    case .inactive:
                        store.handleScenePhaseChanged(to: .inactive)
                    case .background:
                        store.handleScenePhaseChanged(to: .background)
                    @unknown default:
                        break
                    }
                }
        }
    }
}
