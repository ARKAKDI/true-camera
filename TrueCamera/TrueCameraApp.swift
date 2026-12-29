import SwiftUI

@main
struct TrueCameraApp: App {
    @StateObject private var capture = CaptureController()

    var body: some Scene {
        WindowGroup {
            CameraScreen()
                .environmentObject(capture)
                .preferredColorScheme(.dark)
        }
    }
}
