import SwiftUI
import UIKit
import AVFoundation

/// iOS wakes the app here when a background download finishes while the app is not running.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        Downloads.shared.backgroundCompletion = completionHandler
    }
}

@main
struct NovaStormApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var session = Session()

    init() {
        // Keep audio going when the screen locks / app backgrounds (UIBackgroundModes: audio).
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        _ = Downloads.shared   // reconnect to downloads iOS kept running in the background
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(session)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
    }
}
