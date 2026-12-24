import SwiftUI

/// Address and pairing code of the Maketto server on the user's computer.
struct ServerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address = ServerSettings.savedAddress
    @State private var code = KeychainStore.read(.serverCode) ?? ""
    @State private var checking = false
    @State private var problem: String?
    @State private var health: ServerClient.Health?

    private var settings: ServerSettings? {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard let url = ServerSettings.parse(address), !code.isEmpty else { return nil }
        return ServerSettings(address: url, code: code)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Adres (örn. 192.168.1.5:8000)", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Eşleştirme kodu", text: $code)
                        .textInputAutocapitalization(.characters).autocorrectionDisabled()
                } footer: {
                    Text("Bilgisayarda sunucuyu başlatınca ikisi de ekranda yazar. Telefon ve bilgisayar aynı Wi-Fi'da olmalı.")
                }
                Section {
                    Button(action: connect) {
                        HStack {
                            Text("Bağlan ve Kaydet")
                            Spacer()
                            if checking { ProgressView() }
                        }
                    }
                    .disabled(settings == nil || checking)
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Brand.clay)
                    }
                    if let health {
                        Label("Bağlandı", systemImage: "checkmark.circle.fill").foregroundStyle(Brand.evergreenAdaptive)
                        if !health.gemini {
                            Text("Sunucuda Gemini anahtarı yok; yapay zekâ görselleri çalışmaz. Anahtarı bilgisayarda server/.env dosyasına ekleyin.")
                                .font(.system(size: 13.5)).foregroundStyle(Brand.textSecondary)
                        }
                    }
                }
            }
            .navigationTitle("Maketto Sunucusu")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Kapat") { dismiss() } } }
        }
        .tint(Brand.clay)
    }

    private func connect() {
        guard let settings else { return }
        checking = true
        problem = nil
        health = nil
        Task {
            do {
                let answer = try await ServerClient(settings: settings).health()
                if settings.save() { health = answer; Haptics.success() } else { problem = "Kaydedilemedi. Tekrar deneyin." }
            } catch { problem = serverMessage(error) }
            checking = false
        }
    }
}

/// Shown where a feature needs the server and none is set up.
struct ServerNeededCard: View {
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sunucu bağlantısı gerekli").font(.system(size: 16, weight: .bold))
            Text("Ağır hesaplar ve yapay zekâ, bilgisayarınızda çalışan Maketto sunucusunda yapılır.")
                .font(.system(size: 13.5)).foregroundStyle(Brand.textSecondary)
            Button("Sunucuya Bağlan", action: action).font(.system(size: 14, weight: .bold))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Brand.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}
