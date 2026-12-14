import SwiftUI

/// Keadaan layar Pengaturan AI. Disimpan di class (bukan @State) karena makro @State butuh Xcode penuh.
@MainActor
@Observable
final class AISettingsModel {
    var baseURL = ""
    var model = ""
    var key = ""
    var showKey = false
    var settings = AIConfig.Settings()
    var models: [String] = []
    var status = ""
    var statusOK = true
    var busy = false
    var confirmDelete = false

    init() { reload() }

    /// Baca ulang dari disk/Keychain (dipanggil tiap layar dibuka, karena Sortirin bisa saja mengubahnya).
    func reload() {
        settings = AIConfig.load()
        baseURL = settings.baseURL
        model = settings.model
        key = ""
        showKey = false
        status = ""
    }

    private func say(_ text: String, ok: Bool) { status = text; statusOK = ok }

    func save() {
        do {
            settings = try AIConfig.save(baseURL: baseURL, model: model, key: key)
            key = ""
            baseURL = settings.baseURL
            model = settings.model
            let missing = [settings.baseURL.isEmpty ? "alamat" : nil, settings.hasKey ? nil : "kunci",
                           settings.model.isEmpty ? "model" : nil].compactMap { $0 }
            say(settings.ready ? "Tersimpan. AI siap dipakai." : "Tersimpan, tapi belum lengkap: \(missing.joined(separator: ", ")) belum diisi.",
                ok: settings.ready)
        } catch { say(error.localizedDescription, ok: false) }
    }

    func test() async {
        busy = true
        say("Menghubungi…", ok: true)
        defer { busy = false }
        do {
            let r = try await AIConfig.test(baseURL: baseURL, model: model, key: key)
            say(r.message, ok: r.ok)
            if !r.models.isEmpty { models = r.models }
        } catch { say(error.localizedDescription, ok: false) }
    }

    func deleteKey() {
        AIConfig.deleteKey()
        settings = AIConfig.load()
        say("Kunci dihapus.", ok: true)
    }
}

struct AISettingsView: View {
    @Bindable var ai: AISettingsModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Pengaturan AI").font(.system(size: 20, weight: .medium))
            Text("Isi sekali. Alamat dan model juga dibaca Sortirin di Mac yang sama. Kunci disimpan di Keychain, bukan di file.")
                .font(.system(size: 13)).foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)

            field("Alamat API (base URL)",
                  help: "Biasanya berakhiran /v1. Kalau yang ditempel alamat lengkap (…/chat/completions), bagian akhirnya dibuang otomatis.") {
                TextField(text: $ai.baseURL, prompt: hint("https://contoh.com/v1")) { Text("Alamat API") }
                    .textFieldStyle(.plain).aiInput().autocorrectionDisabled()
            }

            field("Kunci API",
                  help: ai.settings.hasKey ? "Kunci sudah tersimpan. Kosongkan kolom ini kalau tidak mau menggantinya."
                                           : "Belum ada kunci tersimpan.") {
                HStack(spacing: 8) {
                    Group {
                        if ai.showKey {
                            TextField(text: $ai.key, prompt: hint(keyPlaceholder)) { Text("Kunci API") }
                        } else {
                            SecureField(text: $ai.key, prompt: hint(keyPlaceholder)) { Text("Kunci API") }
                        }
                    }
                    .textFieldStyle(.plain).aiInput().autocorrectionDisabled()
                    Button(ai.showKey ? "Sembunyikan" : "Tampilkan") { ai.showKey.toggle() }
                        .buttonStyle(QuietButton())
                }
            }

            field("Model", help: "Daftar model muncul setelah tes koneksi berhasil.") {
                HStack(spacing: 8) {
                    TextField(text: $ai.model, prompt: hint("nama model yang bisa membaca gambar")) { Text("Model") }
                        .textFieldStyle(.plain).aiInput().autocorrectionDisabled()
                    if !ai.models.isEmpty {
                        Menu("Daftar") {
                            ForEach(ai.models, id: \.self) { m in Button(m) { ai.model = m } }
                        }
                        .menuStyle(.button)
                        .fixedSize()
                    }
                }
            }

            Text("Foto atau file yang dikirim ke AI keluar dari Mac ini dan diproses penyedia API. Kirim hanya yang boleh dilihat pihak lain.")
                .font(.system(size: 12)).foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surface, in: .rect(cornerRadius: 8))

            Text(ai.status.isEmpty ? " " : ai.status)
                .font(.system(size: 13))
                .foregroundStyle(ai.statusOK ? Theme.positive : Theme.danger)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button("Hapus kunci") { ai.confirmDelete = true }
                    .buttonStyle(QuietButton()).disabled(!ai.settings.hasKey)
                Spacer()
                Button("Tes koneksi") { Task { await ai.test() } }
                    .buttonStyle(QuietButton()).disabled(ai.busy)
                Button("Simpan") { ai.save() }
                    .buttonStyle(AccentButton()).keyboardShortcut(.defaultAction)
                Button("Tutup") { dismiss() }
                    .buttonStyle(QuietButton()).keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 540)
        .foregroundStyle(Theme.text)
        .background(Theme.bg)
        .preferredColorScheme(.dark)
        .confirmationDialog("Hapus kunci API yang tersimpan?", isPresented: $ai.confirmDelete) {
            Button("Hapus kunci", role: .destructive) { ai.deleteKey() }
            Button("Batal", role: .cancel) {}
        } message: {
            Text("Alamat dan model tetap ada.")
        }
    }

    private func hint(_ text: String) -> Text { Text(text).foregroundStyle(Theme.muted) }   // #8A8984 di atas #080808: ~5.6:1

    private var keyPlaceholder: String {
        ai.settings.hasKey ? "Tersimpan (\(ai.settings.keyTail))" : "tempel kunci di sini"
    }

    private func field<Content: View>(_ label: String, help: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 13, weight: .medium))
            content()
            Text(help).font(.system(size: 12)).foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private extension View {
    func aiInput() -> some View {
        font(.system(size: 14))
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(Theme.bg, in: .rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.lineStrong) }
    }
}
