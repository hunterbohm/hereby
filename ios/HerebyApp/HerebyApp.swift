import SwiftUI
import UIKit
import UserNotifications

@main
struct HerebyApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = AppStore.shared

    var body: some Scene {
        WindowGroup {
            HomeScreen()
                .environment(store)
                .tint(Palette.accent)
                .onOpenURL { url in
                    Task { await store.receivePairingURL(url.absoluteString) }
                }
                .task { store.launched() }
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active else { return }
                    Task {
                        await store.refreshNotifications()
                        await store.syncNow()
                    }
                }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { await AppStore.shared.pushTokenArrived(hex) }
    }

    /// "A review is ready" opens that review.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["review_id"] as? String
        Task { @MainActor in
            if let id { await AppStore.shared.openReview(id) } else { await AppStore.shared.syncNow() }
        }
        completionHandler()
    }

    /// With the app open, the review appears on Home as the banner shows.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        Task { @MainActor in await AppStore.shared.syncNow() }
        completionHandler([.banner, .sound])
    }
}
