import ClipNestCore
import SwiftUI
import UIKit

@MainActor
final class IOSAppDelegate: NSObject, UIApplicationDelegate {
    static var onCloudKitRemoteNotification: (@MainActor () async -> Bool)?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        application.registerForRemoteNotifications()
        return true
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        guard CloudKitTransport.isCloudKitRemoteNotification(userInfo) else {
            return .noData
        }
        guard let handler = Self.onCloudKitRemoteNotification else {
            return .noData
        }
        let received = await handler()
        return received ? .newData : .noData
    }
}

@main
struct ClipNestIOSApp: App {
    @UIApplicationDelegateAdaptor(IOSAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
