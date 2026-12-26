import SwiftUI
import UIKit

/// Whole-home map: many rooms in one shared frame, each with its own soft tint
/// (robot-vacuum-map style, tuned to the Maketto palette) and a centred
/// name + area label. Walls and openings are drawn once from the de-duplicated
/// union. Tap a room to select it; tap empty paper to deselect.
///
/// Pan/zoom live in a `PlanCamera` that the SCREEN owns, so floating chrome
/// (zoom buttons, fit) and the canvas gestures drive one shared camera.
/// Reuses FloorPlanRenderer.
struct WholeHomePlanView: View {
    let rooms: [RoomModel]
    /// Placed furniture of every room, in the same frame as `rooms`.
    var furniture: [PlacedFurniture] = []
    /// Interactive maps get gestures, the metric grid and room labels; a
    /// non-interactive plan is a calm static thumbnail.
    var interactive: Bool = true
    var selectedRoomID: UUID?
    /// The phone's place on the plan.
    var marker: PlanMarker?
    /// External camera; when nil (thumbnails, previews) an internal one is used.
    var camera: PlanCamera?
    /// The part of this view to fit the plan into, in the view's own
    /// coordinates: what the screen's floating controls leave free. Nil fits
    /// the whole view.
    var fitRegion: CGRect?
    /// Split mode: a drag draws a divider line (no pan/zoom, no tap-select).
    var splitMode: Bool = false
    /// Called with the tapped room, or nil when empty paper was tapped.
    var onSelect: ((UUID?) -> Void)?
    /// Called with a drawn divider's world endpoints (split mode only).
    var onSplitLine: ((Point2D, Point2D) -> Void)?

    @State private var fallbackCamera = PlanCamera()
    @State private var labels = LabelCache()
    @GestureState private var pinch: CGFloat = 1
    @GestureState private var dragLive: CGSize = .zero
    @GestureState private var splitStroke: SplitStroke?
    @Environment(\.colorScheme) private var colorScheme

    /// In-progress divider stroke in screen points.
    private struct SplitStroke: Equatable { var start: CGPoint; var current: CGPoint }

    private var cam: PlanCamera { camera ?? fallbackCamera }
    private var dark: Bool { colorScheme == .dark }

    private var cWall: Color { Color(light: Brand.evergreen, dark: Color(hex: 0xD9C088)) }
    private var cDoor: Color { Color(light: Color(hex: 0x99793A), dark: Color(hex: 0xC8A862)) }
    private var cWindow: Color { Color(light: Color(hex: 0x5E7E61), dark: Color(hex: 0xA8BFAB)) }
    private var cPaper: Color { Brand.surface }

    var body: some View {
        if PlanGeometry.worldBounds(rooms) == nil {
            if interactive {
                ContentUnavailableView("Plan yok", systemImage: "square.dashed")
            } else {
                Color.clear
            }
        } else if interactive {
            // Read the camera at BODY level so observation ties re-rendering to
            // it; the canvas then interpolates plain values.
            let zoom = cam.zoom * pinch
            let pan = CGSize(width: cam.pan.width + dragLive.width,
                             height: cam.pan.height + dragLive.height)
            GeometryReader { geo in
                let canvas = AnimatedPlanCanvas(zoom: zoom, pan: pan) { context, size, z, p in
                    draw(context, size: size, zoom: z, pan: p)
                }
                .contentShape(Rectangle())

                if splitMode {
                    ZStack {
                        canvas
                        splitOverlay
                    }
                    .contentShape(Rectangle())
                    .gesture(splitGesture(in: geo.size))
                } else {
                    canvas
                        .gesture(navigationGesture)
                        .simultaneousGesture(
                            SpatialTapGesture().onEnded { value in
                                selectRoom(at: value.location, in: geo.size)
                            }
                        )
                }
            }
        } else {
            Canvas { context, size in
                draw(context, size: size, zoom: 1, pan: .zero)
            }
            .allowsHitTesting(false)
        }
    }

    private var navigationGesture: some Gesture {
        MagnifyGesture()
            .updating($pinch) { value, state, _ in state = value.magnification }
            .onEnded { value in cam.commitPinch(value.magnification) }
            .simultaneously(with:
                DragGesture()
                    .updating($dragLive) { value, state, _ in state = value.translation }
                    .onEnded { value in cam.commitPan(value.translation) }
            )
    }

    // MARK: - Split mode

    /// Draw a divider: the drag records a screen stroke, then reports its two
    /// world endpoints through the SAME transform the canvas draws with.
    private func splitGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .updating($splitStroke) { value, state, _ in
                state = SplitStroke(start: value.startLocation, current: value.location)
            }
            .onEnded { value in
                guard let onSplitLine,
                      let t = planTransform(in: size, zoom: cam.zoom, pan: cam.pan)
                else { return }
                onSplitLine(t.unapply(value.startLocation), t.unapply(value.location))
            }
    }

    /// The screen↔world transform for the current fit, composed with a camera.
    /// `draw` passes its animated zoom/pan; the gestures pass the settled camera
    /// — one definition of the fit frame so drawing, tap hit-testing and split
    /// strokes can never drift apart.
    private func planTransform(in size: CGSize, zoom: CGFloat, pan: CGSize) -> PlanGeometry.Transform? {
        guard let region = fitRegion else {
            return PlanGeometry.fit(rooms, in: size, padding: 28, maxScale: 120)?
                .composed(in: size, zoom: zoom, pan: pan)
        }
        // The region already stands clear of the controls, so it needs less
        // margin; zooming turns about its middle, where the plan is.
        return PlanGeometry.fit(rooms, in: region, padding: 14, maxScale: 120)?
            .composed(about: CGPoint(x: region.midX, y: region.midY), zoom: zoom, pan: pan)
    }

    @ViewBuilder
    private var splitOverlay: some View {
        if let s = splitStroke {
            ZStack {
                Path { p in p.move(to: s.start); p.addLine(to: s.current) }
                    .stroke(Brand.clay,
                            style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [9, 7]))
                dot(at: s.start)
                dot(at: s.current)
            }
            .allowsHitTesting(false)
        }
    }

    private func dot(at p: CGPoint) -> some View {
        Circle()
            .fill(Brand.clay)
            .frame(width: 13, height: 13)
            .overlay(Circle().stroke(.white, lineWidth: 2))
            .position(p)
    }

    private func selectRoom(at point: CGPoint, in size: CGSize) {
        guard let onSelect else { return }
        guard let t = planTransform(in: size, zoom: cam.zoom, pan: cam.pan) else { return }
        let world = t.unapply(point)

        // Among rooms whose polygon contains the tap, pick the smallest (innermost).
        var hit: (id: UUID, area: Double)?
        for room in rooms {
            if let poly = PlanGeometry.floorPolygon(room), PlanGeometry.contains(poly, world) {
                let a = PlanGeometry.area(of: room)
                if hit == nil || a < hit!.area { hit = (room.id, a) }
            }
        }
        if let hit { onSelect(hit.id); return }

        // Rooms whose walls never closed into a polygon stay reachable across
        // their whole footprint (bbox + a little slop); a tap on empty paper
        // deselects.
        var boxHit: (id: UUID, area: Double)?
        for room in rooms {
            guard PlanGeometry.floorPolygon(room) == nil,
                  let b = PlanGeometry.worldBounds(room) else { continue }
            guard b.insetBy(dx: -0.4, dy: -0.4).contains(CGPoint(x: world.x, y: world.z))
            else { continue }
            let a = Double(b.width * b.height)
            if boxHit == nil || a < boxHit!.area { boxHit = (room.id, a) }
        }
        onSelect(boxHit?.id)
    }

    private func draw(_ context: GraphicsContext, size: CGSize, zoom: CGFloat, pan: CGSize) {
        context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(cPaper))
        guard let t = planTransform(in: size, zoom: zoom, pan: pan) else { return }

        if interactive {
            FloorPlanRenderer.drawGrid(context, size: size, t: t, dark: dark)
        }

        // Every room gets its own soft tint, stable by position in the home.
        for (i, room) in rooms.enumerated() {
            FloorPlanRenderer.drawFloor(room, into: context, t: t,
                                        floor: RoomPalette.tint(i).fill)
        }

        FloorPlanRenderer.drawFurniture(furniture, labels: false, into: context, t: t)

        // Walls + openings drawn ONCE from the de-duplicated union, so a shared
        // wall never doubles up into a crossing sliver.
        let ink = PlanInk(paper: cPaper, floor: .clear, wall: cWall, door: cDoor, window: cWindow)
        let structure = PlanGeometry.structure(of: rooms)
        FloorPlanRenderer.drawStructure(
            walls: PlanGeometry.dropOffAxisOutliers(structure.walls),
            openings: structure.openings,
            centroid: HomeGeometry.bboxCenter(of: rooms),
            objects: [], into: context, t: t, ink: ink, showFurniture: false
        )

        // Selection: soft glow + crisp outline in the room's own accent.
        if let id = selectedRoomID,
           let idx = rooms.firstIndex(where: { $0.id == id }),
           let poly = PlanGeometry.floorPolygon(rooms[idx]) {
            let accent = RoomPalette.tint(idx).accent
            var p = Path(); p.addLines(poly.map { t.apply($0) }); p.closeSubpath()
            context.stroke(p, with: .color(accent.opacity(0.30)),
                           style: StrokeStyle(lineWidth: 10, lineJoin: .round))
            context.stroke(p, with: .color(accent),
                           style: StrokeStyle(lineWidth: 3.5, lineJoin: .round))
        }

        // Labels last, so neighbouring fills never cover text (skipped on
        // static thumbnails, where they'd be unreadably small anyway).
        if interactive {
            let layout = labels.layout(for: rooms, furniture: furniture)
            for (i, room) in rooms.enumerated() {
                drawLabel(context, room: room, tint: RoomPalette.tint(i), layout: layout, t: t)
            }
        }
        marker?.draw(context, t: t)
    }

    /// A room's name and area at the clearest spot of its floor, in the fullest
    /// form that touches nothing drawn there — no wall, door swing or furniture:
    /// the area large, then small, then left out, and only then the name small.
    /// A name of several words may put them one above the other, and a small
    /// name may run upwards, which suits a narrow room. Where the bare floor
    /// has no room for it the small name goes on a piece of furniture, inside
    /// its outline. A room with no room even there goes unnamed: its chip below
    /// the plan still names it. In this order the name never grows, and the
    /// area never comes back, as the map zooms out, and no label ever lies
    /// across a line.
    private func drawLabel(_ context: GraphicsContext, room: RoomModel, tint: RoomTint,
                           layout: PlanGeometry.LabelLayout, t: PlanGeometry.Transform) {
        // The room's shorter side on screen: an area line wants a room of some
        // size, however clear the spot.
        let extent = (PlanGeometry.worldBounds(room).map { min($0.width, $0.height) } ?? 0) * t.scale

        typealias Line = (text: GraphicsContext.ResolvedText, size: CGSize)
        func line(_ text: Text) -> Line {
            let resolved = context.resolve(text)
            return (resolved, resolved.measure(in: CGSize(width: 2000, height: 200)))
        }
        let title = room.name.uppercased(with: MeasurementFormat.locale)
        let words = title.split(separator: " ").map(String.init)
        /// The name on one line, or a word to a line.
        func name(_ size: CGFloat, stacked: Bool = false) -> [Line] {
            (stacked ? words : [title]).map {
                line(Text($0).font(.system(size: size, weight: .bold)).foregroundColor(tint.accent))
            }
        }
        func area(_ size: CGFloat) -> Line {
            line(Text(MeasurementFormat.squareMeters(PlanGeometry.area(of: room)))
                .font(.display(size)).foregroundColor(Brand.textPrimary))
        }
        func block(_ lines: [Line]) -> CGSize {
            CGSize(width: lines.map { $0.size.width }.max() ?? 0,
                   height: lines.reduce(0) { $0 + $1.size.height })
        }
        /// The lines one under the other, centred on `p`; `upright` turns the
        /// whole block to read upwards.
        func draw(_ lines: [Line], at p: Point2D, upright: Bool = false) {
            var turned = context
            let centre = t.apply(p)
            turned.translateBy(x: centre.x, y: centre.y)
            if upright { turned.rotate(by: .degrees(-90)) }
            var y = -block(lines).height / 2
            for line in lines {
                turned.draw(line.text, at: CGPoint(x: 0, y: y + line.size.height / 2), anchor: .center)
                y += line.size.height
            }
        }

        // A room whose walls never closed has no spot, and nothing to test:
        // name and area in its middle, unless it is tiny at this zoom.
        guard let spot = layout.spots[room.id] else {
            guard extent >= 26, let middle = PlanGeometry.roomCenter(room) else { return }
            return draw(name(11) + (extent >= 54 ? [area(22)] : []), at: middle)
        }
        /// Whether the lines, centred on `p`, touch nothing — with a little
        /// air, most at the ends of the lines, where the letters come closest.
        func fits(_ lines: [Line], at p: Point2D, upright: Bool = false, onFurniture: Bool = false) -> Bool {
            let size = block(lines)
            let along = Double((size.width / 2 + 3) / t.scale), across = Double((size.height / 2 + 1) / t.scale)
            return layout.isFree(around: p, halfWidth: upright ? across : along,
                                 halfHeight: upright ? along : across, onFurniture: onFurniture)
        }

        let stackings = words.count > 1 ? [false, true] : [false]
        if extent >= 54 {
            for areaSize in [22, 16] as [CGFloat] {
                let areaLine = area(areaSize)
                for stacked in stackings {
                    let lines = name(11, stacked: stacked) + [areaLine]
                    if fits(lines, at: spot) { return draw(lines, at: spot) }
                }
            }
        }
        for size in [11, 9] as [CGFloat] {
            for stacked in stackings {
                let lines = name(size, stacked: stacked)
                if fits(lines, at: spot) { return draw(lines, at: spot) }
            }
        }
        let small = name(9)
        if let run = layout.uprightSpots[room.id], fits(small, at: run, upright: true) {
            return draw(small, at: run, upright: true)
        }
        // No bare floor is large enough: on a piece of furniture.
        guard let piece = layout.furnitureSpots[room.id] else { return }
        for stacked in stackings {
            let lines = name(9, stacked: stacked)
            if fits(lines, at: piece, onFurniture: true) { return draw(lines, at: piece) }
        }
    }
}

@MainActor
private final class LabelCache {
    private var rooms: [RoomModel] = []
    private var furniture: [PlacedFurniture] = []
    private var layout = PlanGeometry.LabelLayout()

    func layout(for rooms: [RoomModel], furniture: [PlacedFurniture]) -> PlanGeometry.LabelLayout {
        if rooms != self.rooms || furniture != self.furniture {
            self.rooms = rooms
            self.furniture = furniture
            layout = PlanGeometry.labelLayout(for: rooms, furniture: furniture)
        }
        return layout
    }
}

#Preview {
    WholeHomePlanView(rooms: [
        RoomModel.mockLShaped,
        HomeGeometry.transform(.mock, by: Pose2D(translation: Point2D(x: 5.2, z: 0)))
    ])
    .frame(height: 420)
    .background(Brand.surface)
}
