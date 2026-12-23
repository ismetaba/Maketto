import SwiftUI
import PhotosUI

/// Create or edit a catalog item: name, type, measurements and a photo.
struct CatalogItemForm: View {
    @Environment(RoomStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    private let entry: CatalogEntry

    @State private var name: String
    @State private var kind: FurnitureKind
    @State private var width: String
    @State private var depth: String
    @State private var height: String
    @State private var photo: Data?
    @State private var pickerItem: PhotosPickerItem?
    @State private var problem: String?

    init(entry: CatalogEntry) {
        self.entry = entry
        _name = State(initialValue: entry.name)
        _kind = State(initialValue: entry.kind)
        _width = State(initialValue: MeasurementFormat.centimeterField(entry.size.width))
        _depth = State(initialValue: MeasurementFormat.centimeterField(entry.size.depth))
        _height = State(initialValue: MeasurementFormat.centimeterField(entry.size.height))
        _photo = State(initialValue: entry.photo)
    }

    private var size: FurnitureSize? { FurnitureSizeInput.parse(width, depth, height) }
    private var canSave: Bool {
        size != nil && !name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Ad (örn. Gri L koltuk)", text: $name)
                    Picker("Tür", selection: $kind) {
                        ForEach(FurnitureKind.allCases, id: \.self) {
                            Label($0.displayName, systemImage: $0.icon).tag($0)
                        }
                    }
                }
                Section {
                    FurnitureSizeInput(width: $width, depth: $depth, height: $height)
                } header: {
                    Text("Ölçüler (cm)")
                } footer: {
                    if size == nil { Text("Her ölçü 1 ile 1000 cm arasında olmalı.") }
                }
                Section("Fotoğraf") {
                    if let photo, let image = UIImage(data: photo) {
                        Image(uiImage: image).resizable().scaledToFit()
                            .frame(maxHeight: 180).frame(maxWidth: .infinity)
                        Button("Fotoğrafı Kaldır", role: .destructive) { self.photo = nil; pickerItem = nil }
                    }
                    let isEmpty = photo == nil
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        Label(isEmpty ? "Fotoğraf Seç" : "Fotoğrafı Değiştir", systemImage: "photo")
                    }
                }
            }
            .navigationTitle(entry.name.isEmpty ? "Yeni Eşya" : "Eşyayı Düzenle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Vazgeç") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Kaydet", action: save).disabled(!canSave)
                }
            }
            .onChange(of: kind) { old, new in
                // Follow the type's typical size until the user types their own.
                if size == old.defaultSize { fill(new.defaultSize) }
            }
            .task(id: pickerItem) { await loadPhoto() }
            .alert("Olmadı", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("Tamam", role: .cancel) {}
            } message: { Text(problem ?? "") }
        }
        .tint(Brand.clay)
    }

    private func fill(_ s: FurnitureSize) {
        width = MeasurementFormat.centimeterField(s.width)
        depth = MeasurementFormat.centimeterField(s.depth)
        height = MeasurementFormat.centimeterField(s.height)
    }

    private func loadPhoto() async {
        guard let pickerItem else { return }
        guard let data = try? await pickerItem.loadTransferable(type: Data.self),
              let image = UIImage(data: data) else {
            if !Task.isCancelled { problem = "Fotoğraf okunamadı. Başka bir fotoğraf deneyin." }
            return
        }
        // Thumbnails and a detail panel never need the 48 MP original.
        let scale = min(1, 1200 / max(image.size.width, image.size.height))
        let target = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        photo = await image.byPreparingThumbnail(ofSize: target)?.jpegData(compressionQuality: 0.8)
    }

    private func save() {
        guard let size else { return }
        if store.saveCatalogEntry(CatalogEntry(id: entry.id, name: name, kind: kind, size: size, photo: photo)) {
            Haptics.success()
            dismiss()
        } else {
            problem = "Eşya kaydedilemedi. Lütfen tekrar deneyin."
        }
    }
}

/// Three centimeter rows, shared by the catalog form and the placed-item editor.
struct FurnitureSizeInput: View {
    @Binding var width: String
    @Binding var depth: String
    @Binding var height: String

    var body: some View {
        row("Genişlik", $width)
        row("Derinlik", $depth)
        row("Yükseklik", $height)
    }

    private func row(_ label: String, _ text: Binding<String>) -> some View {
        LabeledContent(label) {
            TextField(label, text: text)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
        }
    }

    static func parse(_ width: String, _ depth: String, _ height: String) -> FurnitureSize? {
        let values = [width, depth, height].compactMap(MeasurementFormat.parseCentimeters)
        guard values.count == 3, values.allSatisfy({ (0.01...10).contains($0) }) else { return nil }
        return FurnitureSize(width: values[0], depth: values[1], height: values[2])
    }
}

/// Resize one placed piece without touching the catalog.
struct PlacedFurnitureForm: View {
    @Environment(\.dismiss) private var dismiss
    let item: PlacedFurniture
    let onSave: (String, FurnitureSize) -> Void

    @State private var name: String
    @State private var width: String
    @State private var depth: String
    @State private var height: String

    init(item: PlacedFurniture, onSave: @escaping (String, FurnitureSize) -> Void) {
        self.item = item
        self.onSave = onSave
        _name = State(initialValue: item.name)
        _width = State(initialValue: MeasurementFormat.centimeterField(item.width))
        _depth = State(initialValue: MeasurementFormat.centimeterField(item.depth))
        _height = State(initialValue: MeasurementFormat.centimeterField(item.height))
    }

    var body: some View {
        let size = FurnitureSizeInput.parse(width, depth, height)
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        NavigationStack {
            Form {
                Section { TextField("Ad", text: $name) }
                Section("Ölçüler (cm)") {
                    FurnitureSizeInput(width: $width, depth: $depth, height: $height)
                }
            }
            .navigationTitle("Eşya Ölçüleri")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Vazgeç") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Uygula") {
                        if let size { onSave(trimmed, size) }
                        dismiss()
                    }
                    .disabled(size == nil || trimmed.isEmpty)
                }
            }
        }
        .tint(Brand.clay)
        .presentationDetents([.medium, .large])
    }
}
