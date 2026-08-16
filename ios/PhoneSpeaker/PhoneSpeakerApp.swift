import AVFoundation
import SwiftUI
import UIKit

@main
struct PhoneSpeakerApp: App {

    init() {
        // Claim playback up front so the ringer switch doesn't silence us and
        // audio keeps running when the screen locks.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        UIApplication.shared.isIdleTimerDisabled = true
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
