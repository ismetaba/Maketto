import SwiftUI

/// Pick something to place: the user's own measured items first, then ready-made
/// pieces in typical sizes.
struct FurnitureCatalogSheet: View {
    @Environment(RoomStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let onPick: (_ name: String, _ kind: FurnitureKind, _ size: FurnitureSize, _ catalogID: UUID?) -> Void

    @State private var editing: CatalogEntry?
    @State private var deleting: CatalogEntry?

    private let columns = [GridItem(.adaptive(minimum: 104), spacing: 12)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Overline("Benim Eşyalarım")
                    LazyVGrid(columns: columns, spacing: 12) {
                        Button { editing = Self.blank } label: { newTile }.buttonStyle(.plain)
                        ForEach(store.catalog) { entry in
                            Button {
                                pick(entry.name, entry.kind, entry.size, entry.id)
                            } label: {
                                tile(name: entry.name, kind: entry.kind, size: entry.size, photo: entry.photo)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button { editing = entry } label: { Label("Düzenle", systemImage: "pencil") }
                                Button(role: .destructive) { deleting = entry } label: {
                                    Label("Sil", systemImage: "trash")
                                }
                            }
                        }
                    }
                    Overline("Hazır Eşyalar").padding(.top, 10)
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(FurnitureKind.allCases.filter { $0 != .other }, id: \.self) { kind in
                            Button { pick(kind.displayName, kind, kind.defaultSize, nil) } label: {
                                tile(name: kind.displayName, kind: kind, size: kind.defaultSize, photo: nil)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(18)
            }
            .background(Brand.surfaceAlt)
            .navigationTitle("Eşya Ekle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Kapat") { dismiss() } }
            }
            .sheet(item: $editing) { CatalogItemForm(entry: $0) }
            .confirmationDialog("\u{201C}\(deleting?.name ?? "")\u{201D} silinsin mi?",
                                isPresented: Binding(get: { deleting != nil },
                                                     set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { entry in
                Button("Sil", role: .destructive) { store.deleteCatalogEntry(id: entry.id) }
                Button("Vazgeç", role: .cancel) {}
            } message: { _ in
                Text("Odalara daha önce yerleştirdikleriniz yerinde kalır, fotoğrafı silinir.")
            }
        }
        .tint(Brand.clay)
    }

    private static var blank: CatalogEntry {
        CatalogEntry(id: UUID(), name: "", kind: .sofa, size: FurnitureKind.sofa.defaultSize, photo: nil)
    }

    private func pick(_ name: String, _ kind: FurnitureKind, _ size: FurnitureSize, _ id: UUID?) {
        onPick(name, kind, size, id)
        Haptics.light()
        dismiss()
    }

    private var newTile: some View {
        VStack(spacing: 8) {
            Image(systemName: "plus").font(.system(size: 22, weight: .semibold))
            Text("Yeni Eşya").font(.system(size: 13, weight: .semibold))
        }
        .foregroundStyle(Brand.clay)
        .frame(maxWidth: .infinity, minHeight: 128)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(Brand.clay.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])))
        .contentShape(Rectangle())
    }

    private func tile(name: String, kind: FurnitureKind, size: FurnitureSize, photo: Data?) -> some View {
        VStack(spacing: 6) {
            FurnitureThumb(kind: kind, photo: photo).frame(height: 62)
            Text(name).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Brand.textPrimary).lineLimit(1).minimumScaleFactor(0.8)
            Text("\(MeasurementFormat.centimeterField(size.width)) × \(MeasurementFormat.centimeterField(size.depth)) cm")
                .font(.system(size: 11, weight: .medium)).foregroundStyle(Brand.textSecondary)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .padding(8)
        .frame(maxWidth: .infinity, minHeight: 128)
        .background(Brand.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Brand.hairline))
        .accessibilityElement(children: .combine)
    }
}

/// The item's photo, or its kind's icon.
struct FurnitureThumb: View {
    let kind: FurnitureKind
    let photo: Data?

    var body: some View {
        if let photo, let image = UIImage(data: photo) {
            Color.clear
                .overlay(Image(uiImage: image).resizable().scaledToFill())
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else {
            Image(systemName: kind.icon)
                .font(.system(size: 26))
                .foregroundStyle(Brand.evergreenAdaptive)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
