import ARKit
import SwiftUI

/// Whole-home scan with our own pipeline: the phone only records, the server
/// turns the recording into a map and a measured plan.
struct SlamScanScreen: View {
    private enum Phase {
        case scanning, saving, working
        case review(ServerClient.Plan)
        case failed(String)
    }

    @Environment(RoomStore.self) private var store
    @Environment(Router.self) private var router
    @State private var session = ARSession()
    @State private var recorder = ScanRecorder()
    @State private var job = MapJob()
    @State private var phase: Phase = .scanning
    @State private var recorded: UUID?
    @State private var work: Task<Void, Never>?
    @State private var showExit = false
    @State private var showServer = false
    @State private var ceilingAssumed = false
    @State private var cameraRefused = false

    /// The phone must stay awake while it scans and while it waits for the map.
    private var busy: Bool {
        guard LiDARCamera.isSupported, !cameraRefused else { return false }
        switch phase {
        case .scanning, .saving, .working: return true
        case .review, .failed: return false
        }
    }

    var body: some View {
        content
            .toolbar(.hidden, for: .navigationBar)
            .navigationBarBackButtonHidden(true)
            .task { cameraRefused = await LiDARCamera.isRefused() }
            .onChange(of: busy, initial: true) { _, busy in UIApplication.shared.isIdleTimerDisabled = busy }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
            .sheet(isPresented: $showServer) { ServerSheet() }
            .alert("Tavan taramada görünmüyor", isPresented: $ceilingAssumed) {
                Button("Tamam", role: .cancel) {}
            } message: { Text("Tavan yüksekliği 2,50 m varsayıldı. Doğru ölçü için duvarları tavana kadar göstererek yeniden tarayın.") }
            .confirmationDialog("Taramadan çıkılsın mı?", isPresented: $showExit, titleVisibility: .visible) {
                Button("Çık", role: .destructive) { leave() }
                Button("Taramaya Devam", role: .cancel) {}
            } message: { Text("Bu tarama kaydedilmeden silinir.") }
    }

    @ViewBuilder
    private var content: some View {
        if !LiDARCamera.isSupported {
            message("LiDAR gerekli", "Ev taraması için LiDAR sensörlü bir cihaz gerekiyor (iPhone Pro / iPad Pro).") {
                Button("Geri") { router.pop() }.buttonStyle(EvergreenButtonStyle())
            }
        } else if cameraRefused {
            message(LiDARCamera.refusedTitle, LiDARCamera.refusedText) {
                Button("Ayarları Aç") { LiDARCamera.openSettings() }.buttonStyle(ClayButtonStyle())
                Button("Geri") { leave() }.font(.system(size: 15, weight: .semibold))
            }
        } else {
            switch phase {
            case .scanning: scanning
            case .saving, .working: progress
            case .review(let plan): review(plan)
            case .failed(let text):
                message("Harita hazırlanamadı", text) {
                    if recorded != nil {
                        Button("Tekrar Dene") { process() }.buttonStyle(ClayButtonStyle())
                        Button("Sunucu Ayarları") { showServer = true }.font(.system(size: 15, weight: .semibold))
                    }
                    Button("Yeniden Tara") { restart() }.font(.system(size: 15, weight: .semibold))
                    Button("Çık") { showExit = true }.font(.system(size: 15, weight: .semibold))
                }
            }
        }
    }

    // MARK: - Pieces

    private var scanning: some View {
        ZStack {
            ARCameraView(session: session).ignoresSafeArea()
            VStack(spacing: 14) {
                HStack {
                    CircleIconButton("chevron.left", dark: true, accessibilityLabel: "Geri") { showExit = true }
                    Spacer()
                }
                Spacer()
                Text(advice)
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16).padding(.vertical, 9)
                    .background(recorder.lost || recorder.tooFast ? Brand.clay : .black.opacity(0.5), in: Capsule())
                Text("\(recorder.frameCount) kare")
                    .font(.system(size: 13, weight: .bold)).monospacedDigit().foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.black.opacity(0.5), in: Capsule())
                Button(action: finish) { Label("Taramayı Bitir", systemImage: "checkmark") }
                    .buttonStyle(ClayButtonStyle())
                    .disabled(recorder.frameCount < 10)
                    .padding(.bottom, 24)
            }
            .padding(.horizontal, 16).padding(.top, 6)
        }
        .onAppear {
            LiDARCamera.run(session)
            recorder.start(session)
        }
        .onDisappear { LiDARCamera.stop(session) }
    }

    private var advice: String {
        if recorder.lost { return "Konum kayboldu. Az önce gösterdiğiniz yere geri dönün" }
        return recorder.tooFast ? "Biraz daha yavaş" : "Duvarları tavana kadar gösterin, başladığınız yere dönün"
    }

    private var progress: some View {
        ZStack {
            Brand.surface.ignoresSafeArea()
            VStack(spacing: 18) {
                MakettoLogo(size: 46)
                Text(job.stage).font(.display(26)).foregroundStyle(Brand.textPrimary).multilineTextAlignment(.center)
                ProgressView(value: job.share).tint(Brand.clay).frame(maxWidth: 260)
                Text("Haritayı bilgisayarınız çıkarıyor. Uygulamayı açık tutun.")
                    .font(.system(size: 15)).foregroundStyle(Brand.textSecondary).multilineTextAlignment(.center)
                Button("Vazgeç") {
                    work?.cancel()
                    phase = .failed("İşlem durduruldu. Kaydınız telefonda duruyor.")
                }
                .font(.system(size: 15, weight: .semibold))
                .opacity(recorded == nil ? 0 : 1)
            }
            .padding(30)
        }
    }

    private func review(_ plan: ServerClient.Plan) -> some View {
        let pose = HomeGeometry.straighteningPose(of: plan.rooms)
        return ScanReviewView(
            rooms: plan.rooms.map { HomeGeometry.transform($0, by: pose) }, modelURLs: [:],
            onSave: { rooms, name in
                guard let id = store.saveScannedHome(rooms, homeName: name) else { return false }
                if let recorded { ScanLibrary.set(ScanLink(scanID: recorded, mapToHome: pose), for: id) }
                router.popToRoot()
                router.push(.homeDetail(id))
                return true
            },
            onRescan: restart)
    }

    private func message(_ title: String, _ text: String, @ViewBuilder buttons: () -> some View) -> some View {
        ZStack {
            Brand.surface.ignoresSafeArea()
            VStack(spacing: 14) {
                MakettoLogo(size: 48)
                Text(title).font(.display(30)).foregroundStyle(Brand.textPrimary)
                Text(text).font(.system(size: 15)).foregroundStyle(Brand.textSecondary)
                    .multilineTextAlignment(.center).padding(.horizontal, 40)
                VStack(spacing: 16) { buttons() }.padding(.top, 8)
            }
        }
    }

    // MARK: - Steps

    private func finish() {
        phase = .saving
        Task {
            recorded = await recorder.finish()
            if recorded == nil {
                phase = .failed("Tarama telefona kaydedilemedi. Telefonda boş yer açıp yeniden tarayın.")
            } else { process() }
        }
    }

    private func process() {
        guard let recorded else { return }
        guard let client = ServerClient.current() else {
            phase = .failed("Sunucu bağlantısı kurulmamış. Kaydınız telefonda duruyor.")
            return
        }
        phase = .working
        work = Task {
            do {
                let plan = try await job.run(recorded, client: client)
                phase = .review(plan)
                ceilingAssumed = plan.stats.ceilingMeasured == false
            } catch {
                if let text = serverMessage(error) { phase = .failed(text) }
            }
        }
    }

    private func dropRecording() {
        work?.cancel()
        recorder.discard()
        if let recorded, let client = ServerClient.current() { Task { try? await client.delete(recorded) } }
        recorded = nil
    }

    private func restart() {
        dropRecording()
        recorder = ScanRecorder()
        job = MapJob()
        phase = .scanning
    }

    private func leave() {
        dropRecording()
        router.pop()
    }
}
