import SwiftUI

/// After a whole-home scan: ONE whole-home plan the user carves into rooms by
/// hand. Tap "Böl" and draw a line across a room to split it in two (vacuum-map
/// style); select a room (on the map or via its chip) to rename it and fix its
/// type; name the home; save.
struct ScanReviewView: View {
    let modelURLs: [UUID: URL]
    let onSave: ([RoomModel], String) -> Bool
    let onRescan: () -> Void

    @State private var rooms: [RoomModel]
    /// The auto-assigned name per room — a name still matching it was never
    /// touched by the user, so a kind change may refresh it.
    @State private var autoNames: [UUID: String]
    @State private var homeName = "Evim"
    @State private var selectedRoomID: UUID?
    @State private var saveFailed = false
    @State private var showRescanConfirm = false
    @State private var camera = PlanCamera()
    /// Divider-drawing mode + the snapshots that "Geri Al" pops back to. Each
    /// snapshot pairs the rooms with their auto-name baseline so undo restores
    /// BOTH — rebuilding the baseline from the restored names would let a
    /// user-typed name masquerade as auto and be overwritten on the next edit.
    @State private var splitMode = false
    @State private var history: [(rooms: [RoomModel], autoNames: [UUID: String])] = []

    init(rooms: [RoomModel], modelURLs: [UUID: URL],
         onSave: @escaping ([RoomModel], String) -> Bool, onRescan: @escaping () -> Void) {
        _rooms = State(initialValue: rooms)
        _autoNames = State(initialValue: Dictionary(uniqueKeysWithValues: rooms.map { ($0.id, $0.name) }))
        self.modelURLs = modelURLs
        self.onSave = onSave
        self.onRescan = onRescan
    }

    private var totalArea: Double { rooms.reduce(0) { $0 + PlanGeometry.area(of: $1) } }
    private var selectedIndex: Int? {
        selectedRoomID.flatMap { id in rooms.firstIndex { $0.id == id } }
    }

    var body: some View {
        ZStack {
            Brand.surface.ignoresSafeArea()

            WholeHomePlanView(
                rooms: rooms, selectedRoomID: selectedRoomID, camera: camera,
                splitMode: splitMode,
                onSelect: { id in
                    withAnimation(.maketto) { selectedRoomID = id }
                    if id != nil { Haptics.selection() }
                },
                onSplitLine: { a, b in performSplit(from: a, to: b) }
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topRow
                // The controls live between the bars so they can never collide
                // with the chips/card on short screens. Hidden while drawing a
                // divider so the whole map stays reachable for the stroke.
                Spacer()
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .trailing) {
                        if !splitMode {
                            MapControlStack(camera: camera).padding(.trailing, 12)
                        }
                    }
                VStack(spacing: 12) {
                    if splitMode {
                        splitBar
                    } else {
                        chipsRow
                        bottomCard
                    }
                }
                .frame(maxWidth: 468)   // don't stretch edge-to-edge on iPad
                .padding(.bottom, 6)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        .alert("Kaydedilemedi", isPresented: $saveFailed) {
            Button("Tamam", role: .cancel) {}
        } message: {
            Text("Bir sorun oluştu. Lütfen tekrar deneyin.")
        }
        .confirmationDialog("Yeniden taransın mı?", isPresented: $showRescanConfirm,
                            titleVisibility: .visible) {
            Button("Yeniden Tara", role: .destructive) { onRescan() }
            Button("Vazgeç", role: .cancel) {}
        } message: {
            Text("Bu tarama ve yaptığınız tüm düzenlemeler silinir.")
        }
    }

    // MARK: - Pieces

    /// Rescan on the left, scan summary centred, split toggle on the right.
    private var topRow: some View {
        HStack(spacing: 8) {
            CircleIconButton("arrow.counterclockwise", accessibilityLabel: "Yeniden tara") {
                showRescanConfirm = true
            }
            Spacer()
            summaryPill
            Spacer()
            if splitMode {
                CircleIconButton("checkmark", dark: true, accessibilityLabel: "Bölmeyi bitir") {
                    withAnimation(.maketto) { splitMode = false }
                }
            } else {
                CircleIconButton("scissors", accessibilityLabel: "Odaları böl") {
                    withAnimation(.maketto) {
                        selectedRoomID = nil
                        splitMode = true
                    }
                    Haptics.light()
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    private var summaryPill: some View {
        VStack(spacing: 2) {
            Overline("Tarama Sonucu", color: Brand.clay, size: 9)
            Text("\(rooms.count) oda · \(MeasurementFormat.squareMeters(totalArea))")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(Brand.textPrimary)
        }
        .padding(.horizontal, 18).padding(.vertical, 8)
        .frostedChip(cornerRadius: 18)
    }

    private var chipsRow: some View {
        RoomChipsRow(
            entries: rooms.enumerated().map { i, room in
                RoomChipsRow.Entry(id: room.id, name: room.name, tint: RoomPalette.tint(i))
            },
            selectedID: selectedRoomID
        ) { id in
            withAnimation(.maketto) { selectedRoomID = id }
        }
    }

    private var bottomCard: some View {
        VStack(spacing: 12) {
            if let idx = selectedIndex {
                HStack(spacing: 10) {
                    field(icon: "pencil", placeholder: "Oda adı", text: roomName(idx))
                    kindMenu(idx)
                }
            } else {
                Text("Bir odaya dokunup adını ve türünü düzenleyin")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Brand.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
            }

            field(icon: "house", placeholder: "Ev adı", text: $homeName)

            Button {
                if onSave(rooms, homeName) {
                    Haptics.success()
                } else {
                    saveFailed = true
                }
            } label: {
                HStack(spacing: 9) {
                    Text("Evi Kaydet")
                    Image(systemName: "checkmark").font(.system(size: 15, weight: .bold))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(EvergreenButtonStyle())
        }
        .padding(18)
        .glassPanel(cornerRadius: 26)
        .padding(.horizontal, 14)
    }

    /// Split-mode dock: the how-to hint plus an undo for the last cut.
    private var splitBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "scissors")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(Brand.clay)
            Text("Bir odanın üzerine çizgi çizerek ikiye bölün")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Brand.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                undoSplit()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(history.isEmpty ? Brand.textSecondary.opacity(0.35) : Brand.textPrimary)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.plain)
            .disabled(history.isEmpty)
            .accessibilityLabel("Son bölmeyi geri al")
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .glassPanel(cornerRadius: 22)
        .padding(.horizontal, 14)
    }

    // MARK: - Splitting

    /// Cut the room the stroke lands on into two, re-number names, and remember
    /// the pre-split state for undo. A stroke that fails to separate any room is
    /// a no-op (the user simply redraws).
    private func performSplit(from a: Point2D, to b: Point2D) {
        guard let (idx, halves) = splitTarget(from: a, to: b) else { return }
        history.append((rooms, autoNames))

        // Names the user has personally typed must survive re-numbering.
        let custom: [UUID: String] = Dictionary(uniqueKeysWithValues:
            rooms.compactMap { r in
                guard let auto = autoNames[r.id], r.name != auto, !r.name.isEmpty else { return nil }
                return (r.id, r.name)
            })

        var next = rooms
        next.remove(at: idx)
        next.insert(contentsOf: halves, at: idx)

        // Fresh defaults number the new halves against the set; user-typed names
        // are then restored, and become the auto baseline for kind refreshes.
        let defaults = RoomNaming.assignNames(next)
        rooms = defaults.map { r in
            var r = r
            if let name = custom[r.id] { r.name = name }
            return r
        }
        autoNames = Dictionary(uniqueKeysWithValues: defaults.map { ($0.id, $0.name) })
        selectedRoomID = nil
        Haptics.success()
    }

    /// The room the divider cuts and the two halves it yields: the smallest room
    /// whose footprint actually holds the stroke midpoint AND that the line
    /// separates into two. A stroke that lands on no room — or on one the cut
    /// can't split — is a no-op; we never fall through to a room the user never
    /// drew across (the split classifies by the INFINITE line, so without this
    /// guard a stray stroke would silently slice a distant room the line grazes).
    private func splitTarget(from a: Point2D, to b: Point2D) -> (index: Int, halves: [RoomModel])? {
        let mid = a.midpoint(to: b)
        let candidates = rooms.indices
            .filter { roomContains(rooms[$0], mid) }
            .sorted { PlanGeometry.area(of: rooms[$0]) < PlanGeometry.area(of: rooms[$1]) }
        for i in candidates {
            if let halves = RoomSplitter.split(rooms[i], from: a, to: b) { return (i, halves) }
        }
        return nil
    }

    /// Whether a world point lands on a room: its floor polygon when the walls
    /// close, else its bounding box (with a little slop) for soup rooms that
    /// never form one — the same resolution tap-selection uses.
    private func roomContains(_ room: RoomModel, _ p: Point2D) -> Bool {
        if let poly = PlanGeometry.floorPolygon(room) { return PlanGeometry.contains(poly, p) }
        guard let b = PlanGeometry.worldBounds(room) else { return false }
        return b.insetBy(dx: -0.4, dy: -0.4).contains(CGPoint(x: p.x, y: p.z))
    }

    private func undoSplit() {
        guard let prev = history.popLast() else { return }
        withAnimation(.maketto) { rooms = prev.rooms }
        autoNames = prev.autoNames
        selectedRoomID = nil
        Haptics.selection()
    }

    private func roomName(_ idx: Int) -> Binding<String> {
        Binding(get: { rooms[idx].name }, set: { rooms[idx].name = $0 })
    }

    /// Room-type picker. Fixing the type also refreshes the auto default name —
    /// but never a name the user already customised.
    private func kindMenu(_ idx: Int) -> some View {
        let kind = rooms[idx].kind ?? .unidentified
        return Menu {
            ForEach(RoomKind.allCases, id: \.self) { k in
                Button { setKind(k, at: idx) } label: {
                    Label(k.displayName, systemImage: k.icon)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: kind.icon).font(.system(size: 15, weight: .semibold))
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .bold))
            }
            .foregroundStyle(Brand.textPrimary)
            .padding(.horizontal, 13)
            .frame(height: 50)
            .background(Brand.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Brand.hairline, lineWidth: 1)
            )
        }
        .accessibilityLabel("Oda türü")
    }

    private func setKind(_ kind: RoomKind, at idx: Int) {
        let room = rooms[idx]
        rooms[idx].kind = kind
        // Refresh the default name only while it is still the auto-assigned
        // one — a name the user typed is never overwritten.
        if room.name == autoNames[room.id] {
            let fresh = RoomNaming.defaultName(for: kind)
            rooms[idx].name = fresh
            autoNames[room.id] = fresh
        }
        Haptics.selection()
    }

    private func field(icon: String, placeholder: String, text: Binding<String>) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 14)).foregroundStyle(Brand.textFaint)
            TextField(placeholder, text: text)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Brand.textPrimary)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .background(Brand.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Brand.hairline, lineWidth: 1)
        )
    }
}

#Preview {
    ScanReviewView(
        rooms: RoomNaming.assignNames([
            { var r = RoomModel.mockLShaped; r.kind = .livingRoom; return r }(),
            { var r = HomeGeometry.transform(.mock, by: Pose2D(translation: Point2D(x: 5.2, z: 0))); r.kind = .bedroom; return r }()
        ]),
        modelURLs: [:], onSave: { _, _ in true }, onRescan: {}
    )
}
