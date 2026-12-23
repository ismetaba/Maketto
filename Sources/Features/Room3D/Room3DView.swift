import SwiftUI
import SceneKit

/// Interactive dollhouse view: orbit with a finger, pinch to zoom, two fingers
/// to pan. Walls between the camera and the room turn see-through.
struct Room3DView: UIViewRepresentable {
    let content: SceneContent

    func makeCoordinator() -> WallFader { WallFader() }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.antialiasingMode = .multisampling4X
        view.backgroundColor = UIColor(Brand.surface)
        view.allowsCameraControl = true
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.minimumVerticalAngle = 4
        view.defaultCameraController.maximumVerticalAngle = 89
        view.delegate = context.coordinator
        view.isAccessibilityElement = true
        view.accessibilityLabel = "3D oda görünümü"
        show(in: view, context.coordinator)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        if context.coordinator.content != content { show(in: view, context.coordinator) }
    }

    private func show(in view: SCNView, _ fader: WallFader) {
        let built = SceneBuilder.build(content)
        let camera = SceneCamera.dollhouse(built)
        built.scene.rootNode.addChildNode(camera)
        fader.content = content
        fader.set(built.walls)
        view.scene = built.scene
        view.pointOfView = camera
        view.defaultCameraController.target = built.center
    }
}

/// Runs on SceneKit's render thread; the wall list is swapped under a lock.
final class WallFader: NSObject, SCNSceneRendererDelegate, @unchecked Sendable {
    @MainActor var content: SceneContent?
    private let lock = NSLock()
    private var walls: [SceneBuilder.FadingWall] = []

    func set(_ walls: [SceneBuilder.FadingWall]) { lock.withLock { self.walls = walls } }

    func renderer(_ renderer: any SCNSceneRenderer, updateAtTime time: TimeInterval) {
        guard let pov = renderer.pointOfView else { return }
        let position = pov.presentation.simdWorldPosition
        lock.withLock { SceneBuilder.fade(walls, camera: position) }
    }
}

/// Camera set-ups shared by the live view and the stills sent to the AI.
enum SceneCamera {
    /// Three-quarter view from above that frames the whole model.
    static func dollhouse(_ built: SceneBuilder.Built, landscape: Bool = false) -> SCNNode {
        let node = SCNNode()
        let camera = SCNCamera()
        // The field of view applies to the picture's SHORT side, so nothing crops.
        camera.projectionDirection = landscape ? .vertical : .horizontal
        camera.fieldOfView = 45
        camera.zNear = 0.05
        camera.zFar = 500
        node.camera = camera
        let distance = built.radius / sin(22.5 * .pi / 180) * (landscape ? 1.08 : 0.95)
        let elevation = 52 * Double.pi / 180, azimuth = 28 * Double.pi / 180
        node.position = SCNVector3(
            built.center.x + Float(distance * cos(elevation) * sin(azimuth)),
            built.center.y + Float(distance * sin(elevation)),
            built.center.z + Float(distance * cos(elevation) * cos(azimuth)))
        node.look(at: built.center)
        return node
    }

    /// Eye-level view from whichever corner sees the most of the room and its
    /// furniture (in an L-shaped room many corners only see a wall).
    static func interior(of room: RoomModel, furniture: [PlacedFurniture] = []) -> SCNNode? {
        guard let poly = PlanGeometry.floorPolygon(room),
              let mid = PlanGeometry.polygonCentroid(poly) else { return nil }
        let targets = poly.map { ($0 + (mid - $0) * 0.05, 1.0) } + furniture.map { ($0.center, 2.0) }
        let solid = furniture.filter { $0.kind != .rug }

        func sees(_ a: Point2D, _ b: Point2D) -> Bool {
            (1..<40).allSatisfy { PlanGeometry.contains(poly, a + (b - a) * (Double($0) / 40)) }
        }
        var best: (eye: Point2D, look: Point2D, score: Double)?
        for corner in poly {
            let eye = corner + (mid - corner) * 0.14
            guard PlanGeometry.contains(poly, eye),
                  !solid.contains(where: { PlanGeometry.contains($0.footprint, eye) }) else { continue }
            let seen = targets.filter { $0.0.distance(to: eye) > 0.8 && sees(eye, $0.0) }
            let weight = seen.reduce(0) { $0 + $1.1 }
            guard weight > 0 else { continue }
            let look = seen.reduce(Point2D(x: 0, z: 0)) { $0 + $1.0 * $1.1 } * (1 / weight)
            // Distance breaks ties: stand back to fit more in.
            let score = weight + look.distance(to: eye) * 0.2
            if look.distance(to: eye) > 0.3, best == nil || score > best!.score { best = (eye, look, score) }
        }
        guard let best else { return nil }
        let node = SCNNode()
        let camera = SCNCamera()
        camera.projectionDirection = .horizontal
        camera.fieldOfView = 78
        camera.zNear = 0.05
        camera.zFar = 100
        node.camera = camera
        node.position = SCNVector3(Float(best.eye.x), 1.6, Float(best.eye.z))
        node.look(at: SCNVector3(Float(best.look.x), 1.05, Float(best.look.z)))
        return node
    }
}

/// Offscreen stills of a layout.
enum SceneSnapshot {
    enum Angle: String, CaseIterable, Identifiable, Sendable {
        case interior, dollhouse
        var id: String { rawValue }
        var title: String { self == .interior ? "Oda içinden" : "Kuş bakışı" }
    }

    @MainActor
    static func image(of content: SceneContent, angle: Angle,
                      size: CGSize = CGSize(width: 1344, height: 1008)) -> UIImage {
        let built = SceneBuilder.build(content)
        built.scene.background.contents = UIColor(red: 0.93, green: 0.91, blue: 0.87, alpha: 1)
        let interior = angle == .interior ? content.rooms.first.flatMap {
            SceneCamera.interior(of: $0, furniture: content.furniture)
        } : nil
        let camera = interior ?? SceneCamera.dollhouse(built, landscape: size.width > size.height)
        built.scene.rootNode.addChildNode(camera)
        if interior != nil { SceneBuilder.addCeilings(to: built.scene.rootNode, content.rooms) }
        if interior == nil { SceneBuilder.fade(built.walls, camera: camera.simdWorldPosition) }
        let renderer = SCNRenderer(device: nil, options: nil)
        renderer.scene = built.scene
        renderer.pointOfView = camera
        return renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
    }
}
