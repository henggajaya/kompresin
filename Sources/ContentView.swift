import AppKit
import QuickLookThumbnailing
import SwiftUI

// Warna diambil dari portofolio henggajaya.site (globals.css) agar satu identitas.
enum Theme {
    static let bg = Color(hex: 0x080808)
    static let surface = Color(hex: 0x111111)
    static let raised = Color(hex: 0x181818)
    static let text = Color(hex: 0xF4F3EF)
    static let secondary = Color(hex: 0xAAA9A4)
    static let muted = Color(hex: 0x8A8984)        // sedikit lebih terang dari #777772 agar teks kecil tetap >= 4.5:1
    static let line = Color.white.opacity(0.08)
    static let lineStrong = Color.white.opacity(0.16)
    static let accent = Color(hex: 0xFF5A1F)
    static let onAccent = Color(hex: 0x080808)     // teks gelap di atas oranye: kontras ~6.7:1
    static let positive = Color(hex: 0x4CC38A)
    static let danger = Color(hex: 0xFF6B61)
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// Menerima file yang dibuka lewat Finder (Open With), diseret ke ikon Dock, atau `open -a Kompresin <path>`.
final class AppDelegate: NSObject, NSApplicationDelegate {
    // Model dibuat di sini (bukan @State): makro @State butuh Xcode penuh, sedangkan Mac ini hanya punya Command Line Tools.
    @MainActor let model = AppModel()

    @MainActor func application(_ application: NSApplication, open urls: [URL]) {
        model.add(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Jangan tinggalkan ffmpeg yang sedang dijeda; antrean sudah tersimpan untuk dilanjutkan.
    @MainActor func applicationWillTerminate(_ notification: Notification) { model.cancel() }
}

struct KompresinApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        // Window tunggal (bukan WindowGroup): tetap tampil walau app dibuka dengan file/folder.
        Window("Kompresin", id: "main") {
            ContentView(model: delegate.model)
                .frame(minWidth: 780, minHeight: 660)
                .preferredColorScheme(.dark)   // identitas merek gelap, sama dengan portofolio
                .tint(Theme.accent)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 900, height: 780)
    }
}

struct ContentView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 16) {
            header
            if model.mode == .pdf {
                PdfView(app: model, editor: model.pdf)
            } else {
                if Tools.ffmpeg == nil { missingFFmpeg }
                if model.jobs.isEmpty { dropZone } else { jobList }
                options
                bottomBar
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 40)
        .padding(.bottom, 20)
        .foregroundStyle(Theme.text)
        .background(Theme.bg.ignoresSafeArea())
        .dropDestination(for: URL.self) { urls, _ in
            model.add(urls)
            return true
        } isTargeted: { model.dropTargeted = $0 }
        .sheet(isPresented: $model.showAI) { AISettingsView(ai: model.ai) }
        .alert("Pindahkan file asli ke Sampah?", isPresented: $model.confirmTrash) {
            Button("Batal", role: .cancel) {}
            Button("Ya, mulai") { Task { await model.start() } }
        } message: {
            Text("Setelah hasil kompres dicek utuh, file asli dipindah ke Sampah. Masih bisa dipulihkan selama Sampah belum dikosongkan.")
        }
    }

    // MARK: Kepala

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Kompresin")
                    .font(.system(size: 28, weight: .medium))
                Text("Semua diproses di Mac ini, tanpa unggah")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.secondary)
            }
            Spacer()
            Button {
                model.ai.reload()
                model.showAI = true
            } label: {
                HStack(spacing: 8) {
                    // hijau hanya kalau alamat, model, dan kunci sudah terisi
                    Circle().fill(model.ai.settings.ready ? Theme.positive : Theme.muted).frame(width: 8, height: 8)
                    Text("AI")
                }
            }
            .buttonStyle(QuietButton())
            .help(model.ai.settings.ready ? "Pengaturan AI (siap dipakai)" : "Pengaturan AI (belum lengkap)")
            .accessibilityLabel("Pengaturan AI")
            Picker("Mode", selection: $model.mode) {
                ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 340)
            .disabled(model.isRunning)
            .onChange(of: model.mode) { model.modeChanged() }
        }
    }

    private var missingFFmpeg: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
            Text("ffmpeg tidak ditemukan di dalam aplikasi maupun sistem. Pasang lewat Terminal: brew install ffmpeg")
        }
        .font(.system(size: 13))
        .foregroundStyle(Theme.danger)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel(radius: 12)
    }

    // MARK: Area seret (keadaan kosong)

    private var dropZone: some View {
        DropPanel(symbol: "tray.and.arrow.down",
                  title: model.mode == .enhance ? "Seret foto ke sini" : "Seret folder atau file ke sini",
                  detail: model.mode == .enhance ? "Foto buram jadi lebih tajam, foto kecil jadi lebih besar."
                      : model.mode == .convert ? "Video, audio, gambar, atau dokumen. Isi subfolder ikut terbaca."
                      : "Video, foto, PDF, audio, Word, PowerPoint, Excel. File jenis lain dijadikan ZIP.",
                  button: "Pilih File atau Folder", targeted: model.dropTargeted, action: pickFiles) {
            if let q = model.savedQueue {
                VStack(spacing: 4) {
                    Button("Lanjutkan antrean terakhir (\(q.paths.count) file)", action: model.resumeSaved)
                        .buttonStyle(QuietButton())
                    Text("mulai dari \(URL(fileURLWithPath: q.paths[0]).lastPathComponent)")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Theme.muted)
                }
                .padding(.top, 8)
            }
        }
    }

    // MARK: Daftar file

    private var jobList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("\(model.jobs.count) file").font(.system(size: 14, weight: .medium))
                if model.isRunning {
                    Text("\(model.processedCount) selesai").font(.system(size: 13)).foregroundStyle(Theme.secondary)
                }
                Spacer()
                Button("Tambah", action: pickFiles)
                    .buttonStyle(QuietButton())
                    .disabled(model.isRunning)
            }
            .padding(.horizontal, 16)
            .frame(height: 48)
            Divider().overlay(Theme.line)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.jobs) { job in
                        JobRow(job: job, model: model)
                        if job.id != model.jobs.last?.id {
                            Divider().overlay(Theme.line).padding(.leading, 72)
                        }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
        .panel(radius: 16)
    }

    // MARK: Pilihan

    private var options: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.mode == .enhance {
                enhanceOptions
            } else if model.mode == .compress {
                // Hanya pilihan yang berlaku untuk isi daftar yang ditampilkan; saat kosong, keduanya.
                if model.jobs.isEmpty || model.jobs.contains(where: { $0.kind == .video }) { videoOptions }
                if model.jobs.isEmpty || model.jobs.contains(where: { $0.kind != .video }) { fileOptions }
            } else {
                SectionLabel("Ubah ke")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 24) {
                        ForEach(Target.grouped(), id: \.0) { kind, targets in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(kind.label).font(.system(size: 12)).foregroundStyle(Theme.muted)
                                HStack(spacing: 4) {
                                    ForEach(targets) { t in
                                        Chip(title: t.label, selected: model.target == t, compact: true) { model.target = t }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            HStack(spacing: 8) {
                Text("Simpan di").foregroundStyle(Theme.muted)
                Menu(model.outputFolder?.lastPathComponent ?? "Folder yang sama dengan file asli") {
                    Button("Folder yang sama dengan file asli") { model.outputFolder = nil }
                    Button("Pilih folder…", action: pickOutputFolder)
                }
                .menuStyle(.borderlessButton)
                .tint(Theme.text)   // aksen oranye hanya untuk tombol utama, pilihan aktif, dan progres
                .fixedSize()
                if model.mode == .compress {
                    Spacer()
                    Toggle("Buang file asli ke Sampah setelah berhasil", isOn: $model.trashOriginals)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .foregroundStyle(Theme.secondary)
                }
            }
            .font(.system(size: 13))
        }
        .disabled(model.isRunning)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel(radius: 16)
    }

    @ViewBuilder
    private var videoOptions: some View {
        HStack {
            SectionLabel("Video")
            Spacer()
            Button(model.showManual ? "Tutup pengaturan" : "Atur sendiri") { model.showManual.toggle() }
                .buttonStyle(QuietButton())
        }
        HStack(spacing: 8) {
            ForEach(Preset.all) { p in
                Chip(title: p.name, subtitle: p.detail, forecast: model.forecast(video: true, settings: p.settings),
                     note: p.id == Preset.recommended.id ? "disarankan" : nil,
                     selected: model.settings == p.settings) { model.settings = p.settings }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        if model.showManual { ManualSettings(settings: $model.settings) }
    }

    @ViewBuilder
    private var fileOptions: some View {
        HStack(spacing: 8) {
            SectionLabel("Foto, PDF, dan lainnya")
            if model.isTrying {
                ProgressView().controlSize(.mini)
                Text("menghitung perkiraan").font(.system(size: 12)).foregroundStyle(Theme.muted)
            }
        }
        HStack(spacing: 8) {
            ForEach(Level.allCases) { l in
                Chip(title: l.label, subtitle: l.detail, forecast: model.forecast(video: false, level: l),
                     selected: model.level == l) { model.level = l }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var enhanceOptions: some View {
        HStack(spacing: 8) {
            ForEach(Enhance.allCases) { e in
                Chip(title: e.label, subtitle: e.detail, selected: model.enhance == e) { model.enhance = e }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        switch model.upscaler {
        case .ready:
            Text("Detail baru adalah perkiraan AI. Wajah yang sangat kecil atau buram bisa berubah, jadi bandingkan dulu dengan aslinya.")
                .font(.system(size: 12)).foregroundStyle(Theme.secondary)
        case .unsupported:
            Text("Fitur ini butuh macOS 26 ke atas dan chip Apple.")
                .font(.system(size: 13)).foregroundStyle(Theme.danger)
        default:
            HStack(spacing: 12) {
                if let p = model.downloadProgress {
                    ProgressView(value: p).frame(width: 160)
                    Text("Mengunduh model dari Apple, \(Int(p * 100))%").font(.system(size: 13))
                } else {
                    Button("Unduh Model Apple", action: model.downloadUpscaler).buttonStyle(QuietButton())
                    Text(model.downloadError ?? "Cukup sekali. Setelah itu jalan tanpa internet dan foto tidak diunggah.")
                        .font(.system(size: 13))
                        .foregroundStyle(model.downloadError == nil ? Theme.secondary : Theme.danger)
                }
            }
        }
    }

    // MARK: Bilah aksi (satu-satunya elemen kaca)

    private var bottomBar: some View {
        let s = model.summary
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if model.isPaused, let name = model.currentName {
                    Text("Dijeda").font(.system(size: 14, weight: .medium))
                    Text("di \(name), lanjutkan kapan saja")
                        .font(.system(size: 12)).foregroundStyle(Theme.secondary)
                } else if !model.isRunning, let d = model.doneTotals, !model.jobs.contains(where: { $0.state == .waiting }) {
                    SizeReadout(prefix: "\(d.count) selesai", before: d.before, after: d.after, exact: true)
                    if model.mode != .enhance, d.after < d.before {
                        Text("Hemat \(percentSaved(d.before, d.after))%, \(Fmt.bytes(d.before - d.after)) ruang kembali")
                            .font(.system(size: 12)).foregroundStyle(Theme.secondary)
                    }
                } else if s.count == 0 {
                    Text(model.jobs.isEmpty ? "Belum ada file" : "Tidak ada file yang cocok untuk pilihan ini")
                        .font(.system(size: 14, weight: .medium))
                } else {
                    SizeReadout(prefix: "\(s.count) file", before: s.before, after: s.after, exact: false)
                    if let after = s.after, after < s.before {
                        Text("Perkiraan hemat \(percentSaved(s.before, after))%, angka pasti muncul setelah selesai")
                            .font(.system(size: 12)).foregroundStyle(Theme.secondary)
                    } else if model.mode == .enhance {
                        Text("Hasil disimpan sebagai file baru, foto asli tidak diubah")
                            .font(.system(size: 12)).foregroundStyle(Theme.secondary)
                    } else if model.mode == .compress {
                        Text(model.isTrying ? "Menghitung perkiraan dari contoh file…" : "Sebagian file tidak bisa diperkirakan")
                            .font(.system(size: 12)).foregroundStyle(Theme.secondary)
                    } else {
                        Text("Perkiraan ukuran hanya untuk video dan audio")
                            .font(.system(size: 12)).foregroundStyle(Theme.secondary)
                    }
                }
            }
            Spacer()
            if !model.jobs.isEmpty {
                Button("Bersihkan", action: model.clear)
                    .buttonStyle(QuietButton())
                    .disabled(model.isRunning)
            }
            if model.isRunning {
                Button("Berhenti", action: model.cancel)
                    .buttonStyle(QuietButton())
                    .help("Hentikan; file yang belum selesai tersimpan di antrean untuk dilanjutkan")
                Button(model.isPaused ? "Lanjutkan" : "Jeda", action: model.togglePause)
                    .buttonStyle(AccentButton())
            } else {
                Button("Mulai \(model.mode.rawValue)") {
                    if model.mode == .compress && model.trashOriginals { model.confirmTrash = true }
                    else { Task { await model.start() } }
                }
                .buttonStyle(AccentButton())
                .disabled(s.count == 0 || Tools.ffmpeg == nil && model.mode == .compress
                          || model.mode == .enhance && model.upscaler != .ready)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glassPanel(radius: 16)
    }

    private func percentSaved(_ before: Int64, _ after: Int64) -> Int {
        max(0, 100 - Int(Double(after) / Double(max(before, 1)) * 100))
    }

    // MARK: Pemilih file

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Tambahkan"
        if panel.runModal() == .OK { model.add(panel.urls) }
    }

    private func pickOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Pilih"
        if panel.runModal() == .OK { model.outputFolder = panel.url }
    }
}

// MARK: - Komponen

extension View {
    /// Permukaan solid dengan garis tipis: kedalaman dari tingkat warna, bukan bayangan.
    func panel(radius: CGFloat) -> some View {
        background(Theme.surface, in: .rect(cornerRadius: radius))
            .overlay { RoundedRectangle(cornerRadius: radius).strokeBorder(Theme.line) }
    }

    /// Kaca macOS 26+ dengan cadangan material tipis untuk macOS 14–15.
    @ViewBuilder
    func glassPanel(radius: CGFloat) -> some View {
        if #available(macOS 26.0, *) {
            glassEffect(.regular, in: .rect(cornerRadius: radius))
        } else {
            background(.ultraThinMaterial, in: .rect(cornerRadius: radius))
                .overlay { RoundedRectangle(cornerRadius: radius).strokeBorder(Theme.lineStrong) }
        }
    }
}

/// Area seret saat daftar masih kosong; dipakai semua mode.
struct DropPanel<Extra: View>: View {
    let symbol: String, title: String, detail: String, button: String
    let targeted: Bool
    let action: () -> Void
    @ViewBuilder var extra: () -> Extra

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(targeted ? Theme.accent : Theme.secondary)
            Text(title).font(.system(size: 17, weight: .medium))
            Text(detail).font(.system(size: 13)).foregroundStyle(Theme.secondary)
            Button(button, action: action)
                .buttonStyle(AccentButton())
                .padding(.top, 8)
            extra()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(targeted ? Theme.raised : Theme.surface, in: .rect(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(targeted ? Theme.accent.opacity(0.8) : Theme.lineStrong,
                              style: StrokeStyle(lineWidth: 1, dash: [6, 6]))
        }
        .animation(.easeOut(duration: 0.15), value: targeted)
    }
}

extension DropPanel where Extra == EmptyView {
    init(symbol: String, title: String, detail: String, button: String, targeted: Bool, action: @escaping () -> Void) {
        self.init(symbol: symbol, title: title, detail: detail, button: button, targeted: targeted, action: action) { EmptyView() }
    }
}

struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.muted)
    }
}

/// Ciri khas Kompresin: ukuran sebelum → sesudah dalam angka mono dengan panah oranye.
struct SizeReadout: View {
    let prefix: String
    let before: Int64
    let after: Int64?
    let exact: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text(prefix).font(.system(size: 14, weight: .medium))
            HStack(spacing: 6) {
                Text(Fmt.bytes(before)).foregroundStyle(Theme.secondary)
                if let after {
                    Text("→").foregroundStyle(Theme.accent)
                    Text((exact ? "" : "± ") + Fmt.bytes(after))
                }
            }
            .font(.system(size: 14, design: .monospaced))
            .monospacedDigit()
        }
    }
}

struct AccentButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Theme.onAccent)
            .padding(.horizontal, 16)
            .frame(height: 36)
            .background(Theme.accent.opacity(enabled ? (configuration.isPressed ? 0.85 : 1) : 0.35),
                        in: .rect(cornerRadius: 10))
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct QuietButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(enabled ? Theme.text : Theme.muted)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(configuration.isPressed ? Theme.lineStrong : Theme.raised, in: .rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line) }
    }
}

struct Chip: View {
    let title: String
    var subtitle: String? = nil
    var forecast: (before: Int64, after: Int64)? = nil
    var note: String? = nil
    let selected: Bool
    var compact = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: compact ? 12 : 14, weight: .medium))
                        .lineLimit(1)
                        .fixedSize()
                    if let note {
                        Text(note).font(.system(size: 11)).foregroundStyle(Theme.muted)
                    }
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                if let f = forecast {
                    Text("± \(Fmt.bytes(f.after)), " + (f.after < f.before
                        ? "hemat \(100 - Int(Double(f.after) / Double(max(f.before, 1)) * 100))%" : "tidak mengecil"))
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(f.after < f.before ? Theme.positive : Theme.muted)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .padding(.horizontal, compact ? 12 : 12)
            .padding(.vertical, compact ? 8 : 10)
            .frame(maxWidth: compact ? nil : .infinity, maxHeight: compact ? nil : .infinity, alignment: .topLeading)
            .background(selected ? Theme.accent.opacity(0.12) : Theme.raised, in: .rect(cornerRadius: compact ? 8 : 10))
            .overlay {
                RoundedRectangle(cornerRadius: compact ? 8 : 10)
                    .strokeBorder(selected ? Theme.accent.opacity(0.7) : Theme.line)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .animation(.easeOut(duration: 0.15), value: selected)
    }
}

struct JobRow: View {
    let job: Job
    let model: AppModel

    var body: some View {
        HStack(spacing: 12) {
            Thumbnail(url: job.url, kind: job.kind)
            VStack(alignment: .leading, spacing: 4) {
                Text(job.url.lastPathComponent)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                detail
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 16)
        .frame(height: 64)
        .opacity(model.skipReason(job) != nil && job.state == .waiting ? 0.5 : 1)
    }

    @ViewBuilder
    private var detail: some View {
        Group {
            switch job.state {
            case .running(let p):
                if p >= 0 {
                    ProgressView(value: p).progressViewStyle(.linear)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            case .done(let url, let size):
                HStack(spacing: 6) {
                    Text(Fmt.bytes(job.size)).foregroundStyle(Theme.secondary)
                    Text("→").foregroundStyle(Theme.accent)
                    Text(Fmt.bytes(size))
                    if model.mode != .enhance, job.size > 0, size < job.size {
                        Text("hemat \(100 - Int(Double(size) / Double(job.size) * 100))%").foregroundStyle(Theme.positive)
                    }
                    Text(url.lastPathComponent).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.middle)
                }
            case .failed(let msg):
                Text(msg).foregroundStyle(Theme.danger).lineLimit(2)
            case .skipped(let msg):
                Text(msg).foregroundStyle(Theme.muted)
            case .waiting:
                HStack(spacing: 6) {
                    Text(Fmt.bytes(job.size)).foregroundStyle(Theme.secondary)
                    if let i = job.info {
                        if !Fmt.resolution(i).isEmpty { Text(Fmt.resolution(i)).foregroundStyle(Theme.muted) }
                        if i.duration > 0 { Text(Fmt.duration(i.duration)).foregroundStyle(Theme.muted) }
                    } else if job.kind == .video || job.kind == .audio {
                        Text("membaca info…").foregroundStyle(Theme.muted)
                    }
                    if let reason = model.skipReason(job) {
                        Text(reason).foregroundStyle(Theme.muted)
                    } else if let est = model.estimate(job) {
                        if est < job.size || model.mode == .convert {
                            Text("→").foregroundStyle(Theme.accent)
                            Text("± \(Fmt.bytes(est))")
                        } else {
                            Text("kemungkinan tidak mengecil").foregroundStyle(Theme.muted)
                        }
                    }
                }
            }
        }
        .font(.system(size: 12, design: .monospaced))
        .monospacedDigit()
    }

    @ViewBuilder
    private var trailing: some View {
        switch job.state {
        case .done(let url, _):
            Button("Tampilkan") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                .buttonStyle(QuietButton())
                .help("Tampilkan hasil di Finder")
        case .failed:
            Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.danger)
                .accessibilityLabel("Gagal")
        case .running:
            EmptyView()
        default:
            Button { model.remove(job) } label: {
                Image(systemName: "xmark").font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.muted)
                    .frame(width: 28, height: 28)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(model.isRunning)
            .help("Hapus dari daftar")
            .accessibilityLabel("Hapus \(job.url.lastPathComponent) dari daftar")
        }
    }
}

/// Pengaturan manual ala HandBrake. Mengubah apa pun membuat chip preset tidak lagi terpilih.
struct ManualSettings: View {
    @Binding var settings: EncodeSettings

    private let resolutions: [(String, Int)] = [("Asli", 0), ("4K", 2160), ("1440p", 1440), ("1080p", 1080), ("720p", 720)]
    private let audioOptions = [96, 128, 160, 192, 256]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            row("Codec") {
                Picker("Codec", selection: $settings.codec) {
                    ForEach(Codec.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            row("Resolusi") {
                Picker("Resolusi", selection: $settings.shortSide) {
                    ForEach(resolutions, id: \.1) { Text($0.0).tag($0.1) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 320)
                Text("tidak pernah diperbesar").font(.system(size: 12)).foregroundStyle(Theme.muted)
            }
            row("Mode") {
                Picker("Mode", selection: $settings.useQuality) {
                    Text("Kualitas tetap").tag(true)
                    Text("Bitrate tetap").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
            }
            if settings.useQuality {
                row(settings.codec.higherIsBetter ? "Kualitas q" : "Kualitas RF") {
                    Slider(value: Binding(get: { Double(settings.quality) }, set: { settings.quality = Int($0) }),
                           in: settings.codec.qualityRange, step: 1)
                        .frame(width: 220)
                        .accessibilityLabel("Kualitas")
                    Text("\(settings.quality)").font(.system(size: 13, design: .monospaced)).frame(width: 28, alignment: .leading)
                    Text(settings.codec.higherIsBetter ? "angka besar = lebih tajam, file lebih besar"
                                                       : "angka kecil = lebih tajam, file lebih besar")
                        .font(.system(size: 12)).foregroundStyle(Theme.muted)
                }
            } else {
                row("Bitrate") {
                    Stepper(value: $settings.videoKbps, in: 500...80000, step: 500) {
                        Text(String(format: "%.1f Mbps", Double(settings.videoKbps) / 1000))
                            .font(.system(size: 13, design: .monospaced))
                    }
                    .fixedSize()
                }
            }
            row("Warna") {
                Toggle("Pertahankan 10-bit bila sumbernya 10-bit", isOn: $settings.tenBit)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(!settings.codec.supportsTenBit)
            }
            row("Audio") {
                Picker("Audio", selection: $settings.audioKbps) {
                    ForEach(audioOptions, id: \.self) { Text("AAC \($0) kbps").tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
        .font(.system(size: 13))
        .padding(12)
        .background(Theme.raised, in: .rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line) }
    }

    private func row<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(label).foregroundStyle(Theme.secondary).frame(width: 88, alignment: .leading)
            content()
        }
    }
}

final class ThumbLoader: ObservableObject {
    @Published var image: NSImage?
}

struct Thumbnail: View {
    let url: URL
    let kind: MediaKind
    @StateObject private var loader = ThumbLoader()

    var body: some View {
        ZStack {
            Theme.raised
            if let image = loader.image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: kind.symbol).font(.system(size: 16)).foregroundStyle(Theme.muted)
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(.rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line) }
        .task(id: url) {
            let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 88, height: 88),
                                                   scale: 2, representationTypes: .thumbnail)
            loader.image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req).nsImage
        }
    }
}
