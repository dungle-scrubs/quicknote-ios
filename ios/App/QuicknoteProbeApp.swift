import SwiftUI
import UIKit

@main
struct QuicknoteProbeApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate

    init() {
        RecordingFailureContext.protectedDataAvailable = { UIApplication.shared.isProtectedDataAvailable }
    }

    var body: some Scene {
        WindowGroup {
            RecordingScreen()
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Runs for every launch, including the background launch a Lock Screen press makes.
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        _ = try? SystemAudioRecorder.relaxOutboxProtection()
        BackgroundRefresh.shared.start()
        DeliveryRuntime.shared.start()
        RecordingControlRefresher.shared.start()
        IdleExit.shared.start()
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundURLSession.identifier else {
            completionHandler()
            return
        }
        DeliveryRuntime.shared.handleSessionEvents(completion: completionHandler)
    }
}
