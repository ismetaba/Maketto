import SwiftUI

/// Furnish only the photographed area, with pieces that fit its real size.
struct AreaDesignSheet: View {
    @Environment(RoomStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let capture: Locator.Capture
    let scanID: UUID
    let client: ServerClient
    let rooms: [RoomModel]
    let marker: PlanMarker

    @State private var chosen: Set<String> = []
    @State private var style: RenderStyle = .modern
    @State private var note = ""
    @State private var consent = false
    @State private var job: Task<Void, Never>?
    @State private var result: ServerClient.Design?
    /// The result as a picture, decoded once.
    @State private var after: UIImage?
    @State private var showBefore = false
    @State private var saved = false
    @State private var problem: String?

    private var area: ServerClient.Area { capture.area }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    picture
                    measures
                    if let result { outcome(result) }
                    pieces
                    styles
                    TextField("İsteğe bağlı not (örn. ceviz rengi, bej tonlar)", text: $note, axis: .vertical)
                        .lineLimit(1...3).padding(14)
                        .background(Brand.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    Toggle(isOn: $consent) {
                        Text("Bu fotoğrafın ve notumun Google Gemini'ye gönderilmesini onaylıyorum. Ücret, sunucudaki API hesabına yansıyabilir.")
                            .font(.system(size: 13)).foregroundStyle(Brand.textSecondary)
                    }
                    Button(action: generate) {
                        Label(result == nil ? "Tasarla" : "Yeniden Tasarla", systemImage: "sparkles").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(ClayButtonStyle())
                    .disabled(!consent || chosen.isEmpty || tooWide || job != nil)
                }
                .padding(18)
            }
            .background(Brand.surfaceAlt)
            .navigationTitle("Bu Alanı Tasarla")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Kapat") { dismiss() } } }
            .alert("Tasarım oluşturulamadı", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("Tamam", role: .cancel) {}
            } message: { Text(problem ?? "") }
        }
        .tint(Brand.clay)
        .interactiveDismissDisabled(job != nil)
        .onDisappear { job?.cancel() }
    }

    // MARK: - Pieces

    private var picture: some View {
        ZStack {
            if let shown = (showBefore ? nil : after) ?? capture.photo {
                Image(uiImage: shown).resizable().scaledToFit()
                    .accessibilityLabel(result == nil || showBefore ? "Çektiğiniz fotoğraf" : "Tasarlanmış alan")
            }
            if job != nil {
                Color.black.opacity(0.45)
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text("Alan tasarlanıyor…").font(.system(size: 14, weight: .semibold))
                    Button("İptal") { job?.cancel(); job = nil }.font(.system(size: 14, weight: .bold))
                }
                .foregroundStyle(.white)
            }
        }
        .frame(maxWidth: .infinity).frame(maxHeight: 460)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var measures: some View {
        HStack(spacing: 14) {
            WholeHomePlanView(rooms: rooms, interactive: false, marker: marker)
                .frame(width: 130, height: 130)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            VStack(alignment: .leading, spacing: 5) {
                Overline("Bakılan Alan", color: Brand.clay)
                Text(rooms.first { $0.id == area.roomID }?.name ?? "Oda").font(.display(22)).foregroundStyle(Brand.textPrimary)
                Text("Genişlik \(MeasurementFormat.meters(area.width)) · yükseklik \(MeasurementFormat.meters(area.height))")
                Text("Duvar önünde boş yer \(MeasurementFormat.meters(area.freeWidth))")
            }
            .font(.system(size: 13.5, weight: .medium)).foregroundStyle(Brand.textSecondary)
        }
    }

    private func outcome(_ design: ServerClient.Design) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Görünüm", selection: $showBefore) {
                Text("Önce").tag(true)
                Text("Sonra").tag(false)
            }
            .pickerStyle(.segmented)
            if let width = design.paintedWidth {
                let over = width > design.areaWidth + 0.05
                Label("Görselde kaplanan genişlik yaklaşık \(MeasurementFormat.meters(width)), alan \(MeasurementFormat.meters(design.areaWidth))",
                      systemImage: over ? "exclamationmark.triangle" : "checkmark.circle")
                    .font(.system(size: 13)).foregroundStyle(over ? Brand.clay : Brand.textSecondary)
            }
            Button(saved ? "Odanın Görsellerine Eklendi" : "Odanın Görsellerine Ekle", action: save)
                .font(.system(size: 14, weight: .bold)).disabled(saved)
        }
    }

    private var used: Double {
        area.suggestions.filter { chosen.contains($0.id) && $0.on == "floor" }.reduce(0) { $0 + $1.width + 0.05 }
    }
    private var tooWide: Bool { used > area.freeWidth && used > 0 }

    private var pieces: some View {
        VStack(alignment: .leading, spacing: 10) {
            Overline("Sığan Eşyalar")
            let fitting = area.suggestions.filter(\.fits)
            if fitting.isEmpty {
                Text("Bu alana kataloğumuzdan sığan eşya yok.").font(.system(size: 14)).foregroundStyle(Brand.textSecondary)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                ForEach(fitting) { piece($0) }
            }
            if tooWide {
                Label("Seçilenler yan yana sığmıyor: \(MeasurementFormat.meters(used)) gerekli.", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(Brand.clay)
            }
            let refused = area.suggestions.filter { !$0.fits }
            if !refused.isEmpty {
                DisclosureGroup("Sığmayanlar (\(refused.count))") {
                    ForEach(refused) { s in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(s.name).font(.system(size: 14, weight: .semibold))
                            Text(s.reason ?? "").font(.system(size: 12.5)).foregroundStyle(Brand.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                    }
                }
                .font(.system(size: 14, weight: .semibold))
            }
        }
    }

    private func piece(_ s: ServerClient.Suggestion) -> some View {
        let on = chosen.contains(s.id)
        return Button {
            if on { chosen.remove(s.id) } else if chosen.count < 8 { chosen.insert(s.id) }
            Haptics.selection()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(s.name).font(.system(size: 14.5, weight: .bold))
                Text("\(Int((s.width * 100).rounded())) × \(Int((s.depth * 100).rounded())) × \(Int((s.height * 100).rounded())) cm")
                    .font(.system(size: 12)).opacity(0.8)
            }
            .foregroundStyle(on ? .white : Brand.textPrimary)
            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            .background(on ? Brand.clay : Brand.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var styles: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(RenderStyle.allCases) { s in
                    Button { style = s; Haptics.selection() } label: {
                        Text(s.title).font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(style == s ? .white : Brand.textPrimary)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .background(style == s ? Brand.clay : Brand.card, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(style == s ? .isSelected : [])
                }
            }
        }
    }

    // MARK: - Actions

    private func generate() {
        job = Task {
            do {
                let made = try await client.design(photo: area.photo, items: chosen.sorted(), style: style,
                                                   note: String(note.prefix(500)), in: scanID)
                try Task.checkCancellation()
                result = made
                after = UIImage(data: made.image)
                saved = false
                showBefore = false
                Haptics.success()
            } catch {
                if Task.isCancelled { return }
                problem = serverMessage(error)
            }
            job = nil
        }
    }

    private func save() {
        guard let result, let version = store.currentVersionID(for: area.roomID),
              store.addRender(roomID: area.roomID, versionID: version, image: result.image, fileExtension: "png") else {
            problem = "Görsel kaydedilemedi."
            return
        }
        saved = true
    }
}
