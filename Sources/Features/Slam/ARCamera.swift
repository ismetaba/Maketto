import ARKit
import AVFoundation
import SwiftUI

/// Plain camera picture of an AR session.
struct ARCameraView: UIViewRepresentable {
    let session: ARSession

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView()
        view.session = session
        view.rendersContinuously = true
        return view
    }

    func updateUIView(_ view: ARSCNView, context: Context) {}
}

enum LiDARCamera {
    static var isSupported: Bool { ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) }

    @MainActor
    static func run(_ session: ARSession) {
        guard isSupported else { return }
        let c = ARWorldTrackingConfiguration()
        c.frameSemantics = .sceneDepth
        c.worldAlignment = .gravity
        session.run(c, options: [.resetTracking, .removeExistingAnchors])
    }

    @MainActor
    static func stop(_ session: ARSession) {
        session.pause()
    }

    static let refusedTitle = "Kamera izni gerekli"
    static let refusedText = "Tarama ve konum bulma için kamera gerekiyor. Ayarlar'da Maketto için Kamera'yı açın."

    /// True once the user has refused the camera. ARKit asks by itself the first
    /// time; this only waits for the answer.
    static func isRefused() async -> Bool {
        while AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return false }
        }
        return AVCaptureDevice.authorizationStatus(for: .video) != .authorized
    }

    @MainActor
    static func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }
}
