import SwiftUI

/// The full-screen room editor: the maket fills the screen, chrome floats over
/// it. No measurement tables — tap a wall and its measure appears on the model.
/// Zoom/fit dock at the trailing edge; 2D/3D and stats live in the bottom dock.
struct RoomDetailView: View {
    @Environment(RoomStore.self) private var store
    @Environment(Router.self) private var router
    let roomID: UUID

    enum PlanMode: String, CaseIterable { case twoD = "2D", threeD = "3D" }
    @State private var planMode: PlanMode = .twoD
    @State private var camera = PlanCamera()
    @State private var showRender = false
    @State private var showVersions = false
    @State private var showCatalog = false
    @State private var resizing: PlacedFurniture?
    @State private var showLength = false
    @State private var lengthText = ""
    @State private var lengthRejected = false
    /// Objects RoomPlan detected during the scan (existing furniture).
    @State private var showDetected = false
    @State private var editable: EditableRoom?        // non-nil = edit mode
    @State private var editTool: PlanTool = .move
    @State private var showDiscard = false
    @State private var saveFailed = false
    @State private var showRename = false
    @State private var renameText = ""

    private var isEditing: Bool { editable != nil }

    var body: some View {
        let layout = store.layout(for: roomID)
        ZStack {
            Brand.surface.ignoresSafeArea()
            if let layout {
                editor(layout)
            } else {
                ContentUnavailableView("Oda bulunamadı", systemImage: "exclamationmark.triangle")
            }
        }
        .task(id: NoticeTiming(notice: store.neighbourNotice, covered: showVersions)) {
            // The countdown starts once nothing covers the banner.
            guard let notice = store.neighbourNotice, notice.roomID == roomID, !showVersions else { return }
            AccessibilityNotification.Announcement(noticeLines(notice).joined(separator: " ")).post()
            try? await Task.sleep(for: .seconds(notice.blocked.isEmpty ? 5 : 9))
            if !Task.isCancelled { withAnimation(.maketto) { store.clearNeighbourNotice() } }
        }
        .onDisappear { store.clearNeighbourNotice() }
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        .sheet(isPresented: $showRender) { RenderSheet(roomID: roomID) }
        .sheet(isPresented: $showVersions) { VersionsSheet(roomID: roomID) }
        .sheet(isPresented: $showCatalog) {
            FurnitureCatalogSheet { name, kind, size, catalogID in
                place(name: name, kind: kind, size: size, catalogID: catalogID)
            }
        }
        .sheet(item: $resizing) { item in
            PlacedFurnitureForm(item: item) { name, size in
                editable?.updateFurniture(item.id) {
                    $0.name = name
                    $0.width = size.width
                    $0.depth = size.depth
                    $0.height = size.height
                }
            }
        }
        .alert("Duvar Uzunluğu", isPresented: $showLength) {
            TextField("Uzunluk (cm)", text: $lengthText).keyboardType(.decimalPad)
            Button("Uygula", action: applyLength)
            Button("Vazgeç", role: .cancel) {}
        } message: {
            Text("Santimetre olarak yazın. Bitişik duvarlar buna göre kayar.")
        }
        .alert("Bu uzunluk uygulanamadı", isPresented: $lengthRejected) {
            Button("Tamam", role: .cancel) {}
        } message: {
            Text("20 cm ile 50 m arasında, odayı ters çevirmeyecek bir değer girin.")
        }
        .alert("Kaydedilemedi", isPresented: $saveFailed) {
            Button("Tamam", role: .cancel) {}
        } message: {
            Text("Düzenlemen kaydedilemedi. Lütfen tekrar dene.")
        }
        .renameAlert("Odayı Yeniden Adlandır", placeholder: "Oda adı",
                     isPresented: $showRename, text: $renameText) {
            store.renameRoom(id: roomID, to: renameText)
        }
        .confirmationDialog("Değişiklikleri at?", isPresented: $showDiscard, titleVisibility: .visible) {
            Button("At", role: .destructive) { closeEditor() }
            Button("Düzenlemeye dön", role: .cancel) {}
        } message: {
            Text("Kaydedilmemiş değişikliklerin kaybolacak.")
        }
    }

    // MARK: - Layout

    @ViewBuilder
    private func editor(_ layout: VersionSnapshot) -> some View {
        ZStack {
            canvas(layout)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar(layout)
                if !isEditing, let notice = store.neighbourNotice, notice.roomID == roomID {
                    neighbourBanner(notice)
                }
                // Controls live in the free region between the bars so they
                // can never collide with the docks or the FAB.
                Spacer()
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .trailing) {
                        if isEditing || planMode == .twoD {
                            MapControlStack(camera: camera)
                                .padding(.trailing, 12)
                        }
                    }
                if isEditing {
                    VStack(spacing: 10) {
                        editPanel
                        editDock
                    }
                    .padding(.bottom, 14)
                } else {
                    VStack(spacing: 12) {
                        HStack(alignment: .bottom) {
                            Spacer()
                            VStack(spacing: 12) {
                                Button { enterEdit(.furnish); showCatalog = true } label: {
                                    Image(systemName: "sofa")
                                        .font(.system(size: 19, weight: .semibold))
                                        .foregroundStyle(Brand.textPrimary)
                                        .frame(width: 56, height: 56)
                                        .background(Brand.card, in: Circle())
                                        .overlay(Circle().strokeBorder(Brand.hairline, lineWidth: 1))
                                }
                                .accessibilityLabel("Eşya ekle")
                                VisualizeFAB { showRender = true }
                            }
                        }
                        .padding(.horizontal, 18)
                        viewDock(layout)
                    }
                    .padding(.bottom, 14)
                }
            }
        }
    }

    /// Regions of the full-bleed canvas covered by floating chrome (status bar
    /// + top bar above, docks + home indicator below) — keeps the measurement
    /// pill clamped into the visible map.
    private var chromeInsets: EdgeInsets {
        EdgeInsets(top: 112, leading: 10, bottom: 200, trailing: 10)
    }

    @ViewBuilder
    private func canvas(_ layout: VersionSnapshot) -> some View {
        if let editable {
            FloorPlanView(room: layout.room, showFurniture: showDetected, camera: camera,
                          chromeInsets: chromeInsets, editing: editable, editTool: editTool)
        } else {
            switch planMode {
            case .twoD:
                FloorPlanView(room: layout.room, furniture: layout.furniture,
                              showFurniture: showDetected, camera: camera, chromeInsets: chromeInsets)
            case .threeD:
                Room3DView(content: SceneContent(rooms: [layout.room], furniture: layout.furniture))
            }
        }
    }

    // MARK: - Shared wall notice

    private struct NoticeTiming: Equatable { let notice: NeighbourNotice?; let covered: Bool }

    private func noticeLines(_ notice: NeighbourNotice) -> [String] {
        var lines: [String] = []
        if !notice.updated.isEmpty {
            lines.append("Ortak duvar taşındı. Güncellenen: \(notice.updated.joined(separator: ", ")).")
        }
        if !notice.blocked.isEmpty {
            lines.append("Yer kalmadığı için güncellenmedi: \(notice.blocked.joined(separator: ", ")).")
        }
        return lines
    }

    private func neighbourBanner(_ notice: NeighbourNotice) -> some View {
        HStack(spacing: 10) {
            Image(systemName: notice.blocked.isEmpty ? "rectangle.split.2x1" : "exclamationmark.triangle.fill")
                .foregroundStyle(Brand.clay)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(noticeLines(notice), id: \.self) { Text($0).fixedSize(horizontal: false, vertical: true) }
            }
            .foregroundStyle(Brand.textPrimary)
        }
        .font(.system(size: 13.5, weight: .semibold))
        .padding(.horizontal, 16).padding(.vertical, 11)
        .glassPanel(cornerRadius: 20)
        .padding(.horizontal, 14).padding(.top, 8)
        .transition(.opacity)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Top bar

    private func topBar(_ layout: VersionSnapshot) -> some View {
        let room = layout.room
        return HStack(spacing: 8) {
            if isEditing {
                CircleIconButton("xmark", accessibilityLabel: "Düzenlemeden çık") { attemptCancel() }
            } else {
                CircleIconButton("chevron.left", accessibilityLabel: "Geri") { router.pop() }
            }
            Spacer()
            if isEditing {
                saveButton
            } else {
                HStack(spacing: 6) {
                    Menu {
                        Button {
                            renameText = room.name
                            showRename = true
                        } label: {
                            Label("Yeniden Adlandır", systemImage: "pencil")
                        }
                        Button { camera.reset() } label: {
                            Label("Plana Sığdır", systemImage: "viewfinder")
                        }
                        if !room.detectedObjects.isEmpty {
                            Toggle(isOn: $showDetected) {
                                Label("Taranan Eşyaları Göster", systemImage: "eye")
                            }
                        }
                        Divider()
                        ShareLink(item: RoomExport(room: room, furniture: layout.furniture),
                                  preview: SharePreview("\(room.name).json")) {
                            Label("Planı Dışa Aktar (JSON)", systemImage: "square.and.arrow.up")
                        }
                        ShareLink(item: PlanImage(title: room.name, rooms: [room], furniture: layout.furniture),
                                  preview: SharePreview("\(room.name).png")) {
                            Label("Planı Dışa Aktar (PNG)", systemImage: "photo")
                        }
                    } label: {
                        CircleIcon(systemName: "ellipsis")
                    }
                    .accessibilityLabel("Oda seçenekleri")

                    CircleIconButton("pencil.and.ruler", accessibilityLabel: "Planı düzenle") { enterEdit(.move) }
                }
            }
        }
        // Overlay with symmetric padding keeps the title truly centred even
        // though the two button sides have different widths.
        .overlay {
            VStack(spacing: 1) {
                Overline(isEditing ? "Düzenleniyor" : (room.kind ?? .unidentified).displayName,
                         color: isEditing ? Brand.clay : Brand.textSecondary, size: 9)
                HStack(spacing: 7) {
                    Text(room.name)
                        .font(.display(19))
                        .foregroundStyle(Brand.textPrimary)
                        .lineLimit(1)
                    if !isEditing {
                        Button { showVersions = true } label: {
                            HStack(spacing: 3) {
                                Text(store.currentVersionBadge(for: roomID)).lineLimit(1)
                                Image(systemName: "chevron.down").font(.system(size: 8, weight: .heavy))
                            }
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Color(hex: 0x453516))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Brand.gold, in: Capsule())
                            .contentShape(Rectangle().inset(by: -10))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Versiyonlar")
                    }
                }
            }
            .padding(.horizontal, 96)
        }
        .padding(.horizontal, 8)
        .frame(height: 52)
        .frostedChip(cornerRadius: 20)
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    private var saveButton: some View {
        let dirty = editable?.isDirty ?? false
        return Button { save() } label: {
            Text("Kaydet")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .frame(height: 40)
                .background(dirty ? Brand.clay : Brand.clay.opacity(0.4), in: Capsule())
        }
        .disabled(!dirty)
    }

    // MARK: - Bottom docks

    /// View mode: 2D/3D switch + live room stats in one glass dock.
    private func viewDock(_ layout: VersionSnapshot) -> some View {
        let room = layout.room
        return HStack(spacing: 12) {
            segment
            Rectangle().fill(Brand.hairline).frame(width: 1, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(MeasurementFormat.squareMeters(PlanGeometry.area(of: room)))
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Brand.textPrimary)
                Text("\(room.walls.count) duvar · \(layout.furniture.count) eşya")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Brand.textSecondary)
            }
            .padding(.trailing, 6)
        }
        .padding(6)
        .glassPanel(cornerRadius: 22)
    }

    private var segment: some View {
        HStack(spacing: 4) {
            ForEach(PlanMode.allCases, id: \.self) { mode in
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) { planMode = mode }
                    Haptics.selection()
                } label: {
                    Text(mode.rawValue)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(planMode == mode ? .white : Brand.textSecondary)
                        .padding(.vertical, 8).padding(.horizontal, 16)
                        .background {
                            if planMode == mode { Capsule().fill(Brand.clay) }
                        }
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// Edit mode: what's selected and what can be done with it, or a hint.
    @ViewBuilder
    private var editPanel: some View {
        if editTool == .furnish, let item = editable?.selectedFurniture {
            furniturePanel(item)
        } else if editTool == .move || editTool == .draw, let wall = editable?.selectedWall {
            wallPanel(wall)
        } else {
            editHint
        }
    }

    private func wallPanel(_ wall: Wall) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 1) {
                Overline("Seçili Duvar", size: 9)
                Text(MeasurementFormat.metersAndCentimeters(wall.length))
                    .font(.system(size: 15, weight: .bold)).foregroundStyle(Brand.textPrimary)
            }
            Button("Uzunluğu Yaz") {
                lengthText = MeasurementFormat.centimeterField(wall.length)
                showLength = true
            }
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14).frame(height: 38)
            .background(Brand.clay, in: Capsule())
        }
        .padding(.leading, 16).padding([.vertical, .trailing], 10)
        .glassPanel(cornerRadius: 20)
    }

    private func furniturePanel(_ item: PlacedFurniture) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                FurnitureThumb(kind: item.kind,
                               photo: store.catalog.first { $0.id == item.catalogItemID }?.photo)
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.name).font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Brand.textPrimary).lineLimit(1)
                    Text(item.sizeText).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Brand.textSecondary)
                }
                Spacer(minLength: 0)
                if let editable, !PlanGeometry.outsideRoom([item], editable.flattened()).isEmpty {
                    Label("Sığmıyor", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .bold)).foregroundStyle(Brand.clay)
                }
            }
            HStack(spacing: 2) {
                dockIcon("rotate.left", label: "15 derece sola döndür", enabled: true) { rotate(item, by: -15) }
                dockIcon("rotate.right", label: "15 derece sağa döndür", enabled: true) { rotate(item, by: 15) }
                Button("90°") { rotate(item, by: 90) }
                    .font(.system(size: 14, weight: .bold)).foregroundStyle(Brand.textPrimary)
                    .frame(width: 42, height: 38)
                    .accessibilityLabel("90 derece döndür")
                if item.kind == .lSofa {
                    dockIcon("arrow.left.and.right.righttriangle.left.righttriangle.right",
                             label: "Köşeyi diğer tarafa al", enabled: true) {
                        editable?.updateFurniture(item.id) { $0.mirrored.toggle() }
                    }
                }
                Spacer(minLength: 0)
                dockIcon("ruler", label: "Ölçüleri değiştir", enabled: true) { resizing = item }
                dockIcon("plus.square.on.square", label: "Çoğalt", enabled: true) {
                    editable?.duplicateFurniture(item.id)
                }
                dockIcon("trash", label: "Eşyayı sil", enabled: true) {
                    withAnimation(.maketto) { editable?.deleteFurniture(item.id) }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: 380)
        .glassPanel(cornerRadius: 20)
        .padding(.horizontal, 14)
    }

    private func rotate(_ item: PlacedFurniture, by degrees: Double) {
        editable?.updateFurniture(item.id) { $0.rotation += degrees * .pi / 180 }
        Haptics.selection()
    }

    /// A one-line hint so the active tool is never a mystery.
    /// (Exhaustive switch — a future tool cannot ship without hint copy.)
    private var editHint: some View {
        let text: String
        switch editTool {
        case .move: text = "Köşeyi ya da duvarı sürükleyin, ölçü için dokunun"
        case .draw: text = "Yeni duvar için parmağınızı sürükleyin"
        case .furnish: text = "Eşyayı sürükleyin, seçenekler için dokunun"
        case .delete: text = "Silmek için bir eşyaya ya da duvara dokunun"
        }
        return HStack(spacing: 8) {
            Text(text)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Brand.textSecondary)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .frostedChip()
            if editTool == .furnish {
                Button { showCatalog = true } label: {
                    Label("Ekle", systemImage: "plus").font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(Brand.clay, in: Capsule())
                }
            }
        }
        .padding(.horizontal, 12)
    }

    private var editDock: some View {
        HStack(spacing: 2) {
            toolButton(.move, icon: "square.dashed", label: "Duvar")
            toolButton(.draw, icon: "pencil.line", label: "Çiz")
            toolButton(.furnish, icon: "sofa", label: "Eşya")
            toolButton(.delete, icon: "trash", label: "Sil")
            Rectangle().fill(Brand.hairline).frame(width: 1, height: 22).padding(.horizontal, 2)
            dockIcon("arrow.uturn.backward", label: "Geri al",
                     enabled: editable?.canUndo ?? false) { editable?.undo() }
            dockIcon("arrow.uturn.forward", label: "Yinele",
                     enabled: editable?.canRedo ?? false) { editable?.redo() }
        }
        .padding(4)
        .glassPanel(cornerRadius: 16)
    }

    private func toolButton(_ tool: PlanTool, icon: String, label: String) -> some View {
        let on = editTool == tool
        return Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
                editTool = tool
                editable?.selectWall(nil)      // also clears selected furniture
            }
            Haptics.selection()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 13, weight: .bold))
                if on { Text(label).font(.system(size: 13, weight: .bold)) }
            }
            .foregroundStyle(on ? .white : Brand.textSecondary)
            .padding(.vertical, 8).padding(.horizontal, 11)
            .background { if on { Capsule().fill(tool == .delete ? Brand.clay : Brand.evergreen) } }
            .contentShape(Capsule())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
        }
        .buttonStyle(.plain)
    }

    private func dockIcon(_ icon: String, label: String, enabled: Bool,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(enabled ? Brand.textPrimary : Brand.textSecondary.opacity(0.35))
                .frame(width: 38, height: 38)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    // MARK: - Edit lifecycle

    private func enterEdit(_ tool: PlanTool) {
        guard let layout = store.layout(for: roomID) else { return }
        planMode = .twoD
        editTool = tool
        camera.reset()   // always start editing from the fitted plan, handles on-screen
        Haptics.light()
        withAnimation(.maketto) {
            editable = EditableRoom(layout.room, furniture: layout.furniture)
        }
    }

    private func place(name: String, kind: FurnitureKind, size: FurnitureSize, catalogID: UUID?) {
        guard let editable else { return }
        editable.addFurniture(PlacedFurniture(
            name: name, kind: kind, center: PlanGeometry.roomCenter(editable.flattened()) ?? Point2D(x: 0, z: 0),
            width: size.width, depth: size.depth, height: size.height, catalogItemID: catalogID))
    }

    private func applyLength() {
        guard let editable, let id = editable.selectedWallID,
              let meters = MeasurementFormat.parseCentimeters(lengthText),
              editable.setWallLength(id, to: meters) else {
            lengthRejected = true
            return
        }
        Haptics.success()
    }

    private func save() {
        guard let editable else { return }
        guard editable.isDirty else { closeEditor(); return }
        if store.saveEditedRoom(id: roomID, editedDisplayRoom: editable.flattened(),
                                furniture: editable.furniture) {
            Haptics.success()
            closeEditor()
        } else {
            saveFailed = true
        }
    }

    private func attemptCancel() {
        if editable?.isDirty ?? false {
            showDiscard = true
        } else {
            closeEditor()
        }
    }

    /// Leave edit mode and return to the fitted overview.
    private func closeEditor() {
        withAnimation(.maketto) { editable = nil }
        camera.reset()
    }
}
