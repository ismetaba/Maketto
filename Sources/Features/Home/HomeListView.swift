import SwiftUI

/// Home library — "Evlerim": every home you've scanned, with a hero map
/// thumbnail per card. Long-press a card to rename or delete; the scan CTA is
/// pinned at the bottom, thumb-reach first.
struct HomeListView: View {
    @Environment(RoomStore.self) private var store
    @Environment(Router.self) private var router

    @State private var renameTarget: HomeSummary?
    @State private var renameText = ""
    @State private var deleteTarget: HomeSummary?
    @State private var chooseScan = false
    @State private var showServer = false

    var body: some View {
        ZStack(alignment: .bottom) {
            Brand.surfaceAlt.ignoresSafeArea()

            VStack(spacing: 0) {
                header
                if store.homes.isEmpty {
                    emptyState
                } else {
                    homeList
                }
            }

            if !store.homes.isEmpty {
                scanBar
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showServer) { ServerSheet() }
        .confirmationDialog("Nasıl taransın?", isPresented: $chooseScan, titleVisibility: .visible) {
            Button("SLAM ile (Maketto sunucusu)") {
                if ServerSettings.load() == nil { showServer = true } else { router.push(.scanSlam) }
            }
            Button("RoomPlan ile (yalnızca telefon)") { router.push(.scanHome) }
            Button("Vazgeç", role: .cancel) {}
        } message: {
            Text("SLAM, haritayı kendi hattımızla bilgisayarınızda çıkarır. RoomPlan, Apple'ın hazır taramasıdır.")
        }
        .renameAlert("Evi Yeniden Adlandır", placeholder: "Ev adı",
                     isPresented: renamePresented, text: $renameText) {
            if let target = renameTarget { store.renameHome(id: target.id, to: renameText) }
            renameTarget = nil
        }
        .deleteHomeDialog("\u{201C}\(deleteTarget?.name ?? "")\u{201D} silinsin mi?",
                          isPresented: deletePresented) {
            if let target = deleteTarget { store.deleteHome(id: target.id) }
            deleteTarget = nil
        }
    }

    // MARK: - Alert plumbing

    private var renamePresented: Binding<Bool> {
        Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })
    }

    private var deletePresented: Binding<Bool> {
        Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } })
    }

    private func beginRename(_ home: HomeSummary) {
        renameText = home.name
        renameTarget = home
    }

    // MARK: - Pieces

    private var header: some View {
        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 3) {
                Overline("Maketto", color: Brand.clay)
                Text("Evlerim").font(.display(34)).foregroundStyle(Brand.textPrimary)
            }
            Spacer()
            CircleIconButton("desktopcomputer", accessibilityLabel: "Sunucu ayarları") { showServer = true }
            MakettoLogo(size: 40)
        }
        .padding(.horizontal, 22)
        .padding(.top, 6)
        .padding(.bottom, 14)
    }

    private var homeList: some View {
        ScrollView {
            // Cards are plain views with a tap gesture (not Buttons) so the
            // ellipsis Menu inside each card stays independently tappable.
            LazyVStack(spacing: 16) {
                ForEach(store.homes) { home in
                    HomeRow(home: home,
                            onRename: { beginRename(home) },
                            onDelete: { deleteTarget = home })
                        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .onTapGesture { router.push(.homeDetail(home.id)) }
                        .contextMenu {
                            Button { beginRename(home) } label: {
                                Label("Yeniden Adlandır", systemImage: "pencil")
                            }
                            Button(role: .destructive) { deleteTarget = home } label: {
                                Label("Evi Sil", systemImage: "trash")
                            }
                        }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 6)
            .padding(.bottom, 128)
            .frame(maxWidth: 560)            // single readable column on iPad
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
    }

    private var emptyState: some View {
        ScrollView {
            VStack(spacing: 0) {
                MakettoLogo(size: 56)
                    .padding(.top, 48)
                Text("Henüz ev yok")
                    .font(.display(33)).foregroundStyle(Brand.textPrimary).padding(.top, 20)
                Text("Evinizi birkaç dakikada tarayın; Maketto haritasını çıkarsın, odalara siz bölün.")
                    .font(.system(size: 15.5)).foregroundStyle(Brand.textSecondary)
                    .multilineTextAlignment(.center).padding(.horizontal, 44).padding(.top, 10)

                VStack(alignment: .leading, spacing: 14) {
                    step("figure.walk", "Telefonla evi oda oda dolaşın")
                    step("scissors", "Haritayı çizgiyle odalara siz bölün")
                    step("pencil.and.ruler", "Haritayı düzenleyin, tasarlayın")
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Brand.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Brand.hairline, lineWidth: 1)
                )
                .frame(maxWidth: 480)
                .padding(.horizontal, 34)
                .padding(.top, 28)

                Button { chooseScan = true } label: {
                    Label("Evi Tara", systemImage: "viewfinder")
                }
                .buttonStyle(ClayButtonStyle()).padding(.top, 28)
                Overline("LiDAR · iPhone Pro", color: Brand.textFaint).padding(.top, 16)
                Button("Örnek evle deneyin") {
                    if let id = store.addSampleHome() { router.push(.homeDetail(id)) }
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Brand.evergreenAdaptive)
                .padding(.vertical, 18)
            }
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
    }

    private func step(_ icon: String, _ text: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Brand.evergreenAdaptive)
                .frame(width: 34, height: 34)
                .background(Brand.evergreenSoft.opacity(0.15), in: Circle())
            Text(text)
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(Brand.textPrimary)
        }
    }

    private var scanBar: some View {
        Button { chooseScan = true } label: {
            Label("Evi Tara", systemImage: "viewfinder")
        }
        .buttonStyle(ClayButtonStyle())
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity)
        .background(alignment: .bottom) {
            LinearGradient(
                colors: [Brand.surfaceAlt.opacity(0), Brand.surfaceAlt],
                startPoint: .top, endPoint: .bottom
            )
            .frame(height: 130)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
    }
}

#Preview {
    NavigationStack { HomeListView() }
        .environment(RoomStore.preview)
        .environment(Router())
}
