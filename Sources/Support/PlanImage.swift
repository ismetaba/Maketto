import SwiftUI
import UniformTypeIdentifiers

/// The plan as a picture with every wall's length on it, always on white paper.
struct PlanImage: Transferable, Sendable {
    let title: String
    let rooms: [RoomModel]
    let furniture: [PlacedFurniture]

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { try await $0.png() }
            .suggestedFileName { "\($0.title).png" }
    }

    @MainActor
    func png() throws -> Data {
        let renderer = ImageRenderer(content: PlanSheet(plan: self).environment(\.colorScheme, .light))
        renderer.scale = 2
        guard let data = renderer.uiImage?.pngData() else { throw CocoaError(.fileWriteUnknown) }
        return data
    }
}

private struct PlanSheet: View {
    let plan: PlanImage
    private static let width: CGFloat = 900

    /// The paper takes the plan's proportions, within reason.
    private var height: CGFloat {
        guard let b = PlanGeometry.worldBounds(plan.rooms), b.width > 0 else { return 700 }
        return min(max(Self.width * b.height / b.width, 480), 1400)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(plan.title).font(.display(34)).foregroundStyle(Brand.evergreen)
            let area = plan.rooms.reduce(0.0) { $0 + PlanGeometry.area(of: $1) }
            Text("\(MeasurementFormat.squareMeters(area)) · ölçüler metre")
                .font(.system(size: 16)).foregroundStyle(.gray)
            Canvas { context, size in draw(context, size: size) }
                .frame(width: Self.width, height: height)
        }
        .padding(36)
        .background(.white)
    }

    private func draw(_ context: GraphicsContext, size: CGSize) {
        guard let t = PlanGeometry.fit(plan.rooms, in: size, padding: 60, maxScale: 240) else { return }
        for (i, room) in plan.rooms.enumerated() {
            FloorPlanRenderer.drawFloor(room, into: context, t: t, floor: RoomPalette.tint(i).fill)
        }
        FloorPlanRenderer.drawFurniture(plan.furniture, labels: true, into: context, t: t)
        let ink = PlanInk(paper: .white, floor: .clear, wall: Brand.evergreen,
                          door: Color(hex: 0x99793A), window: Color(hex: 0x5E7E61))
        let structure = PlanGeometry.structure(of: plan.rooms)
        FloorPlanRenderer.drawStructure(walls: structure.walls, openings: structure.openings,
                                        centroid: HomeGeometry.bboxCenter(of: plan.rooms),
                                        objects: [], into: context, t: t, ink: ink, showFurniture: false)
        // Room names go where the floor is clearest, off the furniture and its names.
        let labels = PlanGeometry.labelLayout(for: plan.rooms, furniture: plan.furniture)
        for room in plan.rooms {
            let centre = PlanGeometry.centroid(room)
            for wall in room.walls where t.points(wall.length) > 34 {
                let d = PlanGeometry.dimensionLabel(for: wall, interiorReference: centre,
                                                    text: MeasurementFormat.meters(wall.length))
                let mid = t.apply(d.midpoint), out = t.apply(d.midpoint + d.outwardNormal)
                let n = hypot(out.x - mid.x, out.y - mid.y)
                guard n > 0 else { continue }
                // Inside the room, so labels of neighbours never land on each other.
                var side = CGVector(dx: (mid.x - out.x) / n, dy: (mid.y - out.y) / n)
                if let floor = PlanGeometry.floorPolygon(room),
                   PlanGeometry.contains(floor, d.midpoint + d.outwardNormal * 0.2) {
                    side = CGVector(dx: -side.dx, dy: -side.dy)
                }
                let gap = t.points(wall.thickness) / 2 + (abs(side.dx) > abs(side.dy) ? 28 : 13)
                context.draw(Text(d.text).font(.system(size: 13, weight: .bold)).foregroundColor(Brand.evergreen),
                             at: CGPoint(x: mid.x + side.dx * gap, y: mid.y + side.dy * gap))
            }
            if plan.rooms.count > 1, let c = labels.spots[room.id] ?? PlanGeometry.roomCenter(room) {
                context.draw(Text(room.name).font(.system(size: 17, weight: .bold)).foregroundColor(Brand.evergreen), at: t.apply(c))
            }
        }
    }
}
