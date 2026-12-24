import SwiftUI

/// "Görselleştir": turns the current layout into a photorealistic picture with
/// Gemini, through the Maketto server (which holds the API key). The 3D view stays the source of truth for measurements; this is a
/// mood image.
struct RenderSheet: View {
    @Environment(RoomStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let roomID: UUID

    @State private var angle: SceneSnapshot.Angle = .interior
    @State private var style: RenderStyle = .modern
    @State private var note = ""
    @State private var preview: UIImage?
    @State private var hasServer = ServerSettings.load() != nil
    @State private var showServer = false
    @State private var job: Task<Void, Never>?
    @State private var problem: String?
    @State private var viewing: RenderImage?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    previewCard
                    Picker("Açı", selection: $angle) {
                        ForEach(SceneSnapshot.Angle.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    styles
                    TextField("İsteğe bağlı not (örn. ahşap zemin, bej tonlar)", text: $note, axis: .vertical)
                        .lineLimit(1...3)
                        .padding(14)
                        .background(Brand.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    if hasServer { generateButton } else { serverCard }
                    gallery
                }
                .padding(18)
            }
            .background(Brand.surfaceAlt)
            .navigationTitle("Görselleştir")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Kapat") { dismiss() } }
            }
            .sheet(isPresented: $showServer, onDismiss: { hasServer = ServerSettings.load() != nil }) { ServerSheet() }
            .task(id: angle) {
                if let content = layoutContent { preview = SceneSnapshot.image(of: content, angle: angle) }
            }
            .alert("Görsel oluşturulamadı", isPresented: Binding(get: { problem != nil },
                                                                set: { if !$0 { problem = nil } })) {
                Button("Tamam", role: .cancel) {}
            } message: { Text(problem ?? "") }
            .fullScreenCover(item: $viewing) { image in
                RenderViewer(image: image) { store.deleteRender(roomID: roomID, renderID: image.id) }
            }
        }
        .tint(Brand.clay)
        .interactiveDismissDisabled(job != nil)
        .onChange(of: job != nil) { _, waiting in UIApplication.shared.isIdleTimerDisabled = waiting }
        .onDisappear {
            job?.cancel()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private var layoutContent: SceneContent? {
        store.layout(for: roomID).map { SceneContent(rooms: [$0.room], furniture: $0.furniture) }
    }

    // MARK: - Pieces

    private var previewCard: some View {
        ZStack {
            Brand.surface
            if let preview {
                Image(uiImage: preview).resizable().scaledToFit()
                    .accessibilityLabel("Gemini'ye gönderilecek 3D görüntü")
            }
            if job != nil {
                Color.black.opacity(0.45)
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text("Görsel hazırlanıyor…").font(.system(size: 14, weight: .semibold))
                    Button("İptal") { job?.cancel(); job = nil }.font(.system(size: 14, weight: .bold))
                }
                .foregroundStyle(.white)
            }
        }
        .aspectRatio(4 / 3, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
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

    private var generateButton: some View {
        VStack(spacing: 10) {
            Button(action: generate) {
                Label("Görsel Oluştur", systemImage: "sparkles").frame(maxWidth: .infinity)
            }
            .buttonStyle(ClayButtonStyle())
            .disabled(job != nil || preview == nil)
            Text("Yukarıdaki görüntü, eşya listesi ve notunuz Google Gemini'ye gönderilir. Ücret, sunucudaki API hesabına yansıyabilir.")
                .font(.system(size: 12)).foregroundStyle(Brand.textSecondary)
                .multilineTextAlignment(.center).frame(maxWidth: .infinity)
        }
    }

    private var serverCard: some View { ServerNeededCard { showServer = true } }

    @ViewBuilder
    private var gallery: some View {
        let renders = store.renders(for: roomID)
        if !renders.isEmpty {
            Overline("Bu Versiyonun Görselleri")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                ForEach(renders) { render in
                    Button { viewing = render } label: {
                        Color.clear.aspectRatio(4 / 3, contentMode: .fit)
                            .overlay { AsyncImage(url: render.url) { $0.resizable().scaledToFill() } placeholder: { Brand.surface } }
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Görsel, \(MeasurementFormat.shortDate(render.createdAt))")
                }
            }
        }
    }

    // MARK: - Generate

    private func generate() {
        guard let client = ServerClient.current() else { hasServer = false; return }
        // The version is pinned now, so the image lands on the layout it shows.
        guard let layout = store.layout(for: roomID), let versionID = store.currentVersionID(for: roomID),
              let png = preview?.pngData() else { return }
        let prompt = RenderPrompt.text(room: layout.room, furniture: layout.furniture, style: style, note: note)
        job = Task {
            do {
                let image = try await client.render(prompt: prompt, layoutPNG: png)
                try Task.checkCancellation()
                if store.addRender(roomID: roomID, versionID: versionID, image: image, fileExtension: "png") {
                    Haptics.success()
                    viewing = store.renders(for: roomID).first
                } else {
                    problem = "Görsel kaydedilemedi."
                }
            } catch {
                if Task.isCancelled { return }
                problem = serverMessage(error)
            }
            job = nil
        }
    }
}

/// Full-screen render with share and delete.
private struct RenderViewer: View {
    @Environment(\.dismiss) private var dismiss
    let image: RenderImage
    let onDelete: () -> Void
    @State private var confirmDelete = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            AsyncImage(url: image.url) { $0.resizable().scaledToFit() } placeholder: { ProgressView().tint(.white) }
            VStack {
                HStack(spacing: 10) {
                    CircleIconButton("xmark", dark: true, accessibilityLabel: "Kapat") { dismiss() }
                    Spacer()
                    ShareLink(item: image.url) { CircleIcon(systemName: "square.and.arrow.up", dark: true) }
                        .accessibilityLabel("Paylaş")
                    CircleIconButton("trash", dark: true, accessibilityLabel: "Görseli sil") { confirmDelete = true }
                }
                .padding(16)
                Spacer()
            }
        }
        .confirmationDialog("Görsel silinsin mi?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Görseli Sil", role: .destructive) { onDelete(); dismiss() }
            Button("Vazgeç", role: .cancel) {}
        }
    }
}
