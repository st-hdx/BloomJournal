import SwiftUI
import RevenueCat

@main
struct BloomJournalApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var wasInBackground = false
    @StateObject private var store = VisionStore()
    @StateObject private var purchaseManager = PurchaseManager()

    init() {
        Purchases.configure(withAPIKey: "appl_fdvMKdthCeUHnKpudNJBWUPbPpi")
        #if DEBUG
        Purchases.logLevel = .debug
        #endif
    }

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(store)
                .environmentObject(purchaseManager)
                .onAppear { Analytics.shared.track(AnalyticsEvent.appOpened) }
                // onAppearは起動時の一度しか呼ばれないので、ここで数えないと
                // 「バックグラウンドから戻って使った回数」がまるごと計測から落ちる。
                // (2026-12-29に実機で確認: シートの開閉も詳細からの戻りも
                //  onAppearを再発火させない。TodoStreak / mellow と同じ作りに揃える)
                .onChange(of: scenePhase) { newPhase in
                    switch newPhase {
                    case .background:
                        wasInBackground = true
                    case .active:
                        if wasInBackground {
                            wasInBackground = false
                            Analytics.shared.track(AnalyticsEvent.appOpened)
                        }
                    default:
                        break
                    }
                }
        }
    }
}
