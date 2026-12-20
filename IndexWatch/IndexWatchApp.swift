import SwiftUI
import UserNotifications

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}

@main
struct IndexWatchApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = MonitorModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
        .onChange(of: scenePhase) { _, newPhase in
            model.scenePhaseChanged(newPhase)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var model: MonitorModel

    var body: some View {
        TabView {
            MonitorView()
                .tabItem { Label("监控", systemImage: "waveform.path.ecg") }
            ReportsView()
                .tabItem { Label("报告", systemImage: "doc.text.magnifyingglass") }
            InterveneView()
                .tabItem { Label("干预", systemImage: "hand.raised.fill") }
            AccessView()
                .tabItem { Label("接入", systemImage: "wrench.and.screwdriver") }
        }
        .onAppear { model.start() }
    }
}
