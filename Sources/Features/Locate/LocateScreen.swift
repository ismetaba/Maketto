import SwiftUI

/// "Konumumu Bul": the phone's place on the plan, then a photo of the area the
/// user wants to furnish.
struct LocateScreen: View {
    @Environment(RoomStore.self) private var store
    @Environment(Router.self) private var router
    let homeID: UUID

    private enum Phase { case checking, needsMap, mapping, live, failed(String) }

    @State private var phase: Phase = .checking
    @State private var job = MapJob()
    @State private var work: Task<Void, Never>?
    @State private var locator: Locator?
    @State private var capture: Locator.Capture?
    @State private var problem: String?
    @State private var showServer = false
    @State private var cameraRefused = false

    private var link: ScanLink? { ScanLibrary.link(for: homeID) }

    /// The phone must stay awake while the map is made, while it looks for
    /// itself, and while the design sheet waits for its picture.
    private var busy: Bool {
        guard !cameraRefused else { return false }
        switch phase {
        case .mapping, .live: return true
        case .checking, .needsMap, .failed: return false
        }
    }

    var body: some View {
        ZStack {
            Brand.surface.ignoresSafeArea()
            if !LiDARCamera.isSupported {
                note("LiDAR gerekli", "Konum bulmak için LiDAR sensörlü bir cihaz gerekiyor (iPhone Pro / iPad Pro).") {}
            } else if link == nil {
                note("Bu evin haritası yok", "Konum bulma için evin tarama kaydı gerekir; bu evde kayıt yok. Evi \u{201C}SLAM ile\u{201D} seçeneğiyle yeniden tarayın.") {}
            } else if cameraRefused {
                note(LiDARCamera.refusedTitle, LiDARCamera.refusedText) {
                    Button("Ayarları Aç") { LiDARCamera.openSettings() }.buttonStyle(ClayButtonStyle())
                }
            } else {
                content
            }
            VStack {
                HStack {
                    CircleIconButton("chevron.left", dark: locator != nil, accessibilityLabel: "Geri") { router.pop() }
                    Spacer()
                }
                Spacer()
            }
            .padding(.horizontal, 16).padding(.top, 6)
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        .task { if link != nil, LiDARCamera.isSupported { await check() } }
        .task { cameraRefused = await LiDARCamera.isRefused() }
        .onChange(of: busy, initial: true) { _, busy in UIApplication.shared.isIdleTimerDisabled = busy }
        .onDisappear {
            work?.cancel()
            locator?.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .sheet(isPresented: $showServer, onDismiss: { work = Task { await check() } }) { ServerSheet() }
        .sheet(item: $capture, onDismiss: { locator?.start() }) { shot in
            if let link, let client = ServerClient.current() {
                AreaDesignSheet(capture: shot, scanID: link.scanID, client: client, rooms: rooms,
                                marker: display(shot.marker))
            }
        }
        .alert("Fotoğraf kullanılamadı", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("Tamam", role: .cancel) {}
        } message: { Text(problem ?? "") }
    }

    private var rooms: [RoomModel] { store.homeModel(for: homeID)?.roomsInHomeFrame ?? [] }

    /// Map frame -> what the plan on screen is drawn in.
    private func display(_ marker: PlanMarker) -> PlanMarker {
        guard let link else { return marker }
        return marker.transformed(by: store.displayPose(homeID: homeID).after(link.mapToHome))
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .checking:
            ProgressView().controlSize(.large).tint(Brand.clay)
        case .needsMap:
            note("Harita hazırlanmalı", "Taramanız sunucuya gönderilip haritası çıkarılacak. Bir kez yapılır, birkaç dakika sürebilir.") {
                Button("Haritayı Hazırla", action: prepare).buttonStyle(ClayButtonStyle())
            }
        case .mapping:
            VStack(spacing: 18) {
                Text(job.stage).font(.display(26)).foregroundStyle(Brand.textPrimary)
                ProgressView(value: job.share).tint(Brand.clay).frame(maxWidth: 260)
            }
        case .failed(let text):
            note("Konum bulma başlatılamadı", text) {
                Button("Tekrar Dene") { work = Task { await check() } }.buttonStyle(ClayButtonStyle())
                Button("Sunucu Ayarları") { showServer = true }.font(.system(size: 15, weight: .semibold))
            }
        case .live:
            if let locator { live(locator) }
        }
    }

    private func live(_ locator: Locator) -> some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                ARCameraView(session: locator.session)
                VStack(spacing: 12) {
                    hint(locator)
                    if locator.found {
                        Button { shoot(locator) } label: {
                            Label(locator.capturing ? "Bakılan alan bulunuyor…" : "Bu Alanı Çek", systemImage: "camera")
                        }
                        .buttonStyle(ClayButtonStyle())
                        .disabled(locator.capturing)
                    }
                }
                .padding(.bottom, 16)
            }
            .ignoresSafeArea(edges: .top)
            WholeHomePlanView(rooms: rooms, interactive: false, marker: locator.marker.map(display))
                .frame(height: 280)
                .overlay {
                    if locator.marker == nil { Brand.surface.opacity(0.6) }
                }
                .accessibilityLabel(locator.found ? "Plan, konumunuz işaretli" : "Plan, konum aranıyor")
        }
    }

    private func hint(_ locator: Locator) -> some View {
        let text: String
        if let problem = locator.problem { text = problem }
        else if locator.found { text = "Konumunuz bulundu. Tasarlamak istediğiniz duvara dönün." }
        else if locator.attempts > 6 { text = "Hâlâ aranıyor. Tablo, mobilya gibi ayırt edici yerlere bakın." }
        else { text = "Konumunuz aranıyor. Telefonu yavaşça odada gezdirin." }
        return Text(text)
            .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white).multilineTextAlignment(.center)
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(.horizontal, 20)
    }

    private func note(_ title: String, _ text: String, @ViewBuilder buttons: () -> some View) -> some View {
        VStack(spacing: 14) {
            MakettoLogo(size: 48)
            Text(title).font(.display(30)).foregroundStyle(Brand.textPrimary).multilineTextAlignment(.center)
            Text(text).font(.system(size: 15)).foregroundStyle(Brand.textSecondary)
                .multilineTextAlignment(.center).padding(.horizontal, 40)
            VStack(spacing: 16) { buttons() }.padding(.top, 8)
        }
    }

    // MARK: - Steps

    private func check() async {
        guard let link else { return }
        guard let client = ServerClient.current() else {
            phase = .failed("Önce bilgisayarınızdaki Maketto sunucusuna bağlanın.")
            return
        }
        phase = .checking
        do {
            switch try await client.status(of: link.scanID).state {
            case .ready: try await begin(client)
            case .processing: prepare()
            case .empty, .uploading, .failed: phase = .needsMap
            }
        } catch { if let text = serverMessage(error) { phase = .failed(text) } }
    }

    private func prepare() {
        guard let link, let client = ServerClient.current() else { return }
        phase = .mapping
        work = Task {
            do {
                _ = try await job.run(link.scanID, client: client)
                try await begin(client)
            } catch { if let text = serverMessage(error) { phase = .failed(text) } }
        }
    }

    /// Hand the server the plan as the user corrected it, then go live.
    private func begin(_ client: ServerClient) async throws {
        guard let link else { return }
        let toMap = link.mapToHome.inverse
        try await client.send(plan: store.storedRooms(homeID: homeID).map { HomeGeometry.transform($0, by: toMap) },
                              for: link.scanID)
        try Task.checkCancellation()                // the screen may have been left meanwhile
        let locator = Locator(scan: link.scanID, client: client)
        self.locator = locator
        phase = .live
        locator.start()
    }

    private func shoot(_ locator: Locator) {
        Task {
            do {
                let shot = try await locator.capture()
                Haptics.success()
                locator.stop()
                capture = shot
            } catch { problem = serverMessage(error) }
        }
    }
}
