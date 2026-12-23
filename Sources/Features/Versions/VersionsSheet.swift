import SwiftUI

/// Every saved layout of a room. Tap to switch; older versions stay exactly as
/// they were saved.
struct VersionsSheet: View {
    @Environment(RoomStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let roomID: UUID

    @State private var renaming: VersionSummary?
    @State private var renameText = ""
    @State private var deleting: VersionSummary?
    @State private var failed = false

    var body: some View {
        let versions = store.versions(for: roomID)
        NavigationStack {
            List {
                Section {
                    ForEach(versions) { version in
                        Button { activate(version) } label: { row(version) }
                            .swipeActions {
                                if versions.count > 1 {
                                    Button("Sil", role: .destructive) { deleting = version }.tint(.red)
                                }
                                Button("Adlandır") { beginRename(version) }.tint(Brand.evergreenSoft)
                            }
                            .contextMenu {
                                Button { beginRename(version) } label: {
                                    Label("Yeniden Adlandır", systemImage: "pencil")
                                }
                                if versions.count > 1 {
                                    Button(role: .destructive) { deleting = version } label: {
                                        Label("Sil", systemImage: "trash")
                                    }
                                }
                            }
                    }
                } footer: {
                    Text("Planı her kaydettiğinizde yeni bir versiyon oluşur; eskiler olduğu gibi kalır.")
                }
                Section("Yeni Versiyon") {
                    Button { create(keepingFurniture: true) } label: {
                        Label("Bu versiyonun kopyasıyla başla", systemImage: "plus.square.on.square")
                    }
                    Button { create(keepingFurniture: false) } label: {
                        Label("Eşyasız, boş odayla başla", systemImage: "square.dashed")
                    }
                }
            }
            .navigationTitle("Versiyonlar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Bitti") { dismiss() } }
            }
            .renameAlert("Versiyonu Adlandır", placeholder: "Versiyon adı",
                         isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
                         text: $renameText) {
                if let renaming { store.renameVersion(roomID: roomID, versionID: renaming.id, to: renameText) }
                renaming = nil
            }
            .confirmationDialog("\u{201C}\(deleting?.label ?? "")\u{201D} silinsin mi?",
                                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { version in
                Button("Versiyonu Sil", role: .destructive) {
                    failed = !store.deleteVersion(roomID: roomID, versionID: version.id)
                }
                Button("Vazgeç", role: .cancel) {}
            } message: { _ in
                Text("Yerleşimi ve görselleriyle birlikte silinir. Bu işlem geri alınamaz.")
            }
            .alert("İşlem tamamlanamadı", isPresented: $failed) {
                Button("Tamam", role: .cancel) {}
            } message: { Text("Lütfen tekrar deneyin.") }
        }
        .tint(Brand.clay)
        .presentationDetents([.medium, .large])
    }

    private func row(_ v: VersionSummary) -> some View {
        HStack(spacing: 12) {
            Image(systemName: v.isCurrent ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 20))
                .foregroundStyle(v.isCurrent ? Brand.clay : Brand.textFaint)
            VStack(alignment: .leading, spacing: 2) {
                Text(v.label).font(.system(size: 16, weight: .semibold)).foregroundStyle(Brand.textPrimary)
                Text(detail(v)).font(.system(size: 12.5)).foregroundStyle(Brand.textSecondary)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityAddTraits(v.isCurrent ? .isSelected : [])
    }

    private func detail(_ v: VersionSummary) -> String {
        var parts = [MeasurementFormat.shortDate(v.createdAt),
                     v.furnitureCount == 0 ? "eşyasız" : "\(v.furnitureCount) eşya"]
        if v.renderCount > 0 { parts.append("\(v.renderCount) görsel") }
        return parts.joined(separator: " · ")
    }

    private func activate(_ v: VersionSummary) {
        guard !v.isCurrent else { return }
        failed = !store.activateVersion(roomID: roomID, versionID: v.id)
        if !failed { Haptics.selection() }
    }

    private func beginRename(_ v: VersionSummary) {
        renameText = v.label
        renaming = v
    }

    private func create(keepingFurniture: Bool) {
        failed = !store.createVersion(roomID: roomID, keepingFurniture: keepingFurniture)
        if !failed { Haptics.success() }
    }
}
