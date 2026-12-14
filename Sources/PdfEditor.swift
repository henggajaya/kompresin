import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// Satu halaman di meja kerja. `doc` ikut disimpan karena PDFPage tidak menahan dokumennya sendiri.
struct PageItem: Identifiable {
    let id = UUID()
    let doc: PDFDocument
    let page: PDFPage
    let source: String
    let number: Int
    var turn = 0                // putaran tambahan dari pengguna: 0, 90, 180, 270
}

struct PdfOptions {
    var pageNumbers = false
    var watermark = ""
    var password = ""
}

// MARK: - Menyusun file (tanpa tampilan, jadi bisa diuji lewat Terminal)

enum PdfBuilder {
    /// PDFKit tidak aman dipakai bersamaan, jadi semua pembacaan dan penulisan lewat satu antrean.
    static let queue = DispatchQueue(label: "kompresin.pdf", qos: .userInitiated)

    static func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in queue.async { c.resume(with: Result(catching: work)) } }
    }

    static func load(_ url: URL) throws -> PDFDocument {
        if MediaKind.of(url) == .image {
            guard let img = NSImage(contentsOf: url), img.size.width > 0, img.size.height > 0 else {
                throw WorkError("\(url.lastPathComponent) tidak bisa dibaca")
            }
            // Lebar halaman disamakan dengan A4 (595 pt), tinggi mengikuti bentuk fotonya.
            let box = CGRect(x: 0, y: 0, width: 595, height: 595 * img.size.height / img.size.width)
            guard let page = PDFPage(image: img, options: [.mediaBox: NSValue(rect: box), .compressionQuality: 0.85])
            else { throw WorkError("\(url.lastPathComponent) tidak bisa dibaca") }
            let d = PDFDocument()
            d.insert(page, at: 0)
            guard let saved = d.dataRepresentation().flatMap(PDFDocument.init(data:)) else {
                throw WorkError("\(url.lastPathComponent) tidak bisa dijadikan halaman")
            }
            return saved        // dibaca ulang supaya halamannya punya isi PDF yang bisa disalin
        }
        guard let d = PDFDocument(url: url) else { throw WorkError("\(url.lastPathComponent) bukan PDF yang bisa dibaca") }
        return d
    }

    /// Susunan halaman saja, tanpa nomor dan tanda air.
    private static func arranged(_ items: [PageItem]) throws -> PDFDocument {
        let turn = { (i: PageItem) in ((i.page.rotation + i.turn) % 360 + 360) % 360 }
        let refs = items.compactMap { i in i.page.pageRef.map { (page: $0, rotation: turn(i)) } }
        if refs.count == items.count, let data = try? PdfWriter.data(refs), let d = PDFDocument(data: data),
           d.pageCount == items.count,
           textSimilarity(items.map { $0.page.string ?? "" }.joined(), d.string ?? "") >= 0.97 { return d }
        let out = PDFDocument()
        for (n, item) in items.enumerated() {
            guard let p = item.page.copy() as? PDFPage else { throw WorkError("Halaman \(n + 1) tidak bisa disalin") }
            p.rotation = turn(item)
            out.insert(p, at: n)
        }
        return out
    }

    static func document(_ items: [PageItem], _ o: PdfOptions) throws -> PDFDocument {
        let out = try arranged(items)
        let mark = o.watermark.trimmingCharacters(in: .whitespacesAndNewlines)
        for n in 0..<out.pageCount {
            guard let p = out.page(at: n) else { continue }
            if !mark.isEmpty {
                // Tanda air ditaruh paling bawah supaya tautan di halaman tetap bisa diklik.
                let old = p.annotations
                old.forEach(p.removeAnnotation)
                p.addAnnotation(Overlay(page: p, text: mark, isNumber: false))
                old.forEach(p.addAnnotation)
            }
            if o.pageNumbers { p.addAnnotation(Overlay(page: p, text: "\(n + 1)", isNumber: true)) }
        }
        return out
    }

    /// Ditulis ke file sementara dulu: aman walau yang ditimpa adalah salah satu file sumbernya.
    static func write(_ items: [PageItem], _ o: PdfOptions, to url: URL) throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: tmp) }
        var w: [PDFDocumentWriteOption: Any] = [:]
        if !o.password.isEmpty { w = [.userPasswordOption: o.password, .ownerPasswordOption: o.password] }
        guard try document(items, o).write(to: tmp, withOptions: w), let check = PDFDocument(url: tmp),
              check.isLocked ? check.unlock(withPassword: o.password) : true, check.pageCount == items.count
        else { throw WorkError("PDF tidak bisa disimpan di sana") }
        if FileManager.default.fileExists(atPath: url.path) { _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp) }
        else { try FileManager.default.moveItem(at: tmp, to: url) }
    }

    /// Satu file per halaman, sebagai PDF atau JPG 200 dpi.
    static func split(_ items: [PageItem], _ o: PdfOptions, name: String, asJPG: Bool, into folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let digits = String(items.count).count
        let whole = asJPG ? try document(items, o) : nil
        for (n, item) in items.enumerated() {
            let base = folder.appendingPathComponent("\(name) " + String(format: "%0\(digits)d", n + 1))
            guard let whole else { try write([item], o, to: base.appendingPathExtension("pdf")); continue }
            try autoreleasepool {
                let p = whole.page(at: n)!
                let b = p.bounds(for: .cropBox), side = p.rotation % 180 == 0
                let size = CGSize(width: (side ? b.width : b.height) * 200 / 72, height: (side ? b.height : b.width) * 200 / 72)
                guard let tiff = p.thumbnail(of: size, for: .cropBox).tiffRepresentation,
                      let jpg = NSBitmapImageRep(data: tiff)?.representation(using: .jpeg, properties: [.compressionFactor: 0.88])
                else { throw WorkError("Halaman \(n + 1) tidak bisa dijadikan JPG") }
                try jpg.write(to: base.appendingPathExtension("jpg"))
            }
        }
    }

    /// Nomor halaman atau tanda air, digambar sebagai lapisan di atas halaman sehingga isi aslinya tidak berubah.
    private final class Overlay: PDFAnnotation {
        private let text: String, isNumber: Bool, turn: Int, box: CGRect

        init(page: PDFPage, text: String, isNumber: Bool) {
            self.text = text
            self.isNumber = isNumber
            turn = page.rotation
            box = page.bounds(for: .cropBox)
            var area = box
            if isNumber {       // pita 36 pt di sisi yang terlihat sebagai bagian bawah setelah halaman diputar
                switch (turn + 360) % 360 {
                case 90: area = CGRect(x: box.maxX - 36, y: box.midY - 60, width: 36, height: 120)
                case 180: area = CGRect(x: box.midX - 60, y: box.maxY - 36, width: 120, height: 36)
                case 270: area = CGRect(x: box.minX, y: box.midY - 60, width: 36, height: 120)
                default: area = CGRect(x: box.midX - 60, y: box.minY, width: 120, height: 36)
                }
            }
            super.init(bounds: area, forType: .stamp, withProperties: nil)
        }
        required init?(coder: NSCoder) { nil }

        override func draw(with _: PDFDisplayBox, in c: CGContext) {
            c.saveGState()
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
            c.translateBy(x: bounds.midX, y: bounds.midY)
            c.rotate(by: CGFloat(turn) * .pi / 180)
            var size: CGFloat = 11
            var color = NSColor(white: 0.2, alpha: 1)
            if !isNumber {
                let w = turn % 180 == 0 ? box.width : box.height, h = turn % 180 == 0 ? box.height : box.width
                c.rotate(by: atan2(h, w))
                let unit = (text as NSString).size(withAttributes: [.font: NSFont.boldSystemFont(ofSize: 100)]).width
                size = min(0.7 * hypot(w, h) / max(unit, 1) * 100, min(w, h) / 5)
                color = NSColor(white: 0.45, alpha: 0.28)
            }
            let a: [NSAttributedString.Key: Any] = [
                .font: isNumber ? NSFont.systemFont(ofSize: size) : .boldSystemFont(ofSize: size), .foregroundColor: color]
            let s = (text as NSString).size(withAttributes: a)
            (text as NSString).draw(at: CGPoint(x: -s.width / 2, y: -s.height / 2), withAttributes: a)
            NSGraphicsContext.restoreGraphicsState()
            c.restoreGState()
        }
    }
}

// MARK: - Meja kerja

@MainActor
@Observable
final class PdfEditor {
    var items: [PageItem] = []
    var selected: Set<UUID> = []
    var options = PdfOptions()
    var busy: String?
    var error: String?
    var saved: URL?
    var dropOn: UUID?
    private var history: [[PageItem]] = []
    @ObservationIgnored private var loading: Task<Void, Never>?

    // PDF terkunci yang sedang menunggu kata sandi
    var locked: [(url: URL, doc: PDFDocument)] = []
    var askPassword = false
    var passwordInput = ""

    var canUndo: Bool { !history.isEmpty }
    var sourceCount: Int { Set(items.map { ObjectIdentifier($0.doc) }).count }

    private func change(_ edit: (inout [PageItem]) -> Void) {
        history.append(items)
        if history.count > 50 { history.removeFirst() }
        edit(&items)
        selected.formIntersection(items.map(\.id))
        saved = nil
    }

    func undo() {
        guard let last = history.popLast() else { return }
        items = last
        selected.formIntersection(items.map(\.id))
        saved = nil
    }

    func add(_ urls: [URL], before: UUID? = nil) {
        let files = urls.flatMap(AppModel.expand).filter { [.pdf, .image].contains(MediaKind.of($0)) }
        guard !files.isEmpty else { error = "Hanya PDF dan foto yang bisa dimasukkan ke sini"; return }
        // Finder bisa mengirim file satu per satu; setiap kiriman menunggu kiriman sebelumnya supaya tidak ada yang hilang.
        let previous = loading
        loading = Task {
            await previous?.value
            busy = "Membuka file…"
            error = nil
            var fresh: [PageItem] = [], failed: [String] = []
            for u in files {
                do {
                    let d = try await PdfBuilder.run { try PdfBuilder.load(u) }
                    if d.isLocked { locked.append((u, d)); continue }
                    fresh += Self.pages(d, u)
                } catch { failed.append(error.localizedDescription) }
            }
            busy = nil
            if !failed.isEmpty { error = failed.joined(separator: ". ") }
            insert(fresh, before: before)
            askNext()
        }
    }

    private func askNext() {
        passwordInput = ""
        askPassword = !locked.isEmpty
    }

    /// `open` salah berarti pengguna membatalkan; lanjut ke PDF terkunci berikutnya bila ada.
    func answerPassword(open: Bool) {
        guard !locked.isEmpty else { return }
        let l = locked.removeFirst()
        if open {
            if l.doc.unlock(withPassword: passwordInput) { insert(Self.pages(l.doc, l.url), before: nil); error = nil }
            else { error = "Kata sandi \(l.url.lastPathComponent) tidak cocok" }
        }
        // Dialog yang sedang menutup harus selesai dulu sebelum yang berikutnya bisa tampil.
        Task { try? await Task.sleep(for: .milliseconds(400)); askNext() }
    }

    private static func pages(_ d: PDFDocument, _ u: URL) -> [PageItem] {
        (0..<d.pageCount).compactMap { i in
            d.page(at: i).map { PageItem(doc: d, page: $0, source: u.lastPathComponent, number: i + 1) }
        }
    }

    private func insert(_ fresh: [PageItem], before: UUID?) {
        guard !fresh.isEmpty else { return }
        let at = items.firstIndex { $0.id == before } ?? items.count
        change { $0.insert(contentsOf: fresh, at: at) }
    }

    func toggle(_ id: UUID) { if selected.remove(id) == nil { selected.insert(id) } }

    func selectFile(of item: PageItem) { selected = Set(items.filter { $0.doc === item.doc }.map(\.id)) }

    func rotate(_ degrees: Int) {
        change { for i in $0.indices where selected.contains($0[i].id) { $0[i].turn = ($0[i].turn + degrees + 360) % 360 } }
    }

    func deleteSelected() { change { $0.removeAll { selected.contains($0.id) } } }

    /// Memindahkan halaman yang diseret (beserta halaman terpilih lain, bila ia terpilih) ke posisi `target`.
    func move(_ id: UUID, onto target: UUID) {
        let group = selected.contains(id) ? selected : [id]
        change { $0 = Self.moved($0, group: group, onto: target) }
    }

    static func moved(_ list: [PageItem], group: Set<UUID>, onto target: UUID) -> [PageItem] {
        guard !group.contains(target), let t = list.firstIndex(where: { $0.id == target }),
              let first = list.firstIndex(where: { group.contains($0.id) }) else { return list }
        var rest = list.filter { !group.contains($0.id) }
        // Menyeret ke kanan menaruh sesudah target, ke kiri menaruh sebelumnya: halaman mendarat di tempat yang ditunjuk.
        let at = rest.firstIndex { $0.id == target }! + (first < t ? 1 : 0)
        rest.insert(contentsOf: list.filter { group.contains($0.id) }, at: at)
        return rest
    }

    /// Geser halaman terpilih satu langkah (untuk keyboard dan yang tidak nyaman menyeret).
    func nudge(_ d: Int) {
        let idx = items.indices.filter { selected.contains(items[$0].id) }
        guard let a = idx.first, let b = idx.last else { return }
        let t = d < 0 ? a - 1 : b + 1
        guard items.indices.contains(t) else { return }
        let group = selected, target = items[t].id
        change { list in
            var rest = list.filter { !group.contains($0.id) }
            rest.insert(contentsOf: list.filter { group.contains($0.id) },
                        at: rest.firstIndex { $0.id == target }! + (d > 0 ? 1 : 0))
            list = rest
        }
    }

    func clear() {
        change { $0.removeAll() }
        error = nil
    }

    // MARK: Menyimpan

    private var baseName: String {
        let n = items.first.map { ($0.source as NSString).deletingPathExtension } ?? "Dokumen"
        return sourceCount > 1 ? "\(n) (gabungan)" : "\(n) (edit)"
    }

    func save(onlySelected: Bool) {
        let list = onlySelected ? items.filter { selected.contains($0.id) } : items
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = baseName + ".pdf"
        panel.prompt = "Simpan"
        guard !list.isEmpty, panel.runModal() == .OK, let url = panel.url else { return }
        export("Menyimpan PDF…", url) { [options] in try PdfBuilder.write(list, options, to: url) }
    }

    func split(asJPG: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.message = "Folder baru berisi \(items.count) file akan dibuat di dalam folder yang dipilih"
        panel.prompt = "Simpan di Sini"
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        let name = items.first.map { ($0.source as NSString).deletingPathExtension } ?? "Halaman"
        var folder = parent.appendingPathComponent("\(name) (\(asJPG ? "JPG" : "per halaman"))")
        var n = 2
        while FileManager.default.fileExists(atPath: folder.path) {
            folder = parent.appendingPathComponent("\(name) (\(asJPG ? "JPG" : "per halaman")) \(n)")
            n += 1
        }
        export(asJPG ? "Membuat JPG…" : "Memisah halaman…", folder) { [items, options, folder] in
            try PdfBuilder.split(items, options, name: name, asJPG: asJPG, into: folder)
        }
    }

    private func export(_ label: String, _ result: URL, _ work: @escaping () throws -> Void) {
        busy = label
        error = nil
        saved = nil
        let previous = loading
        loading = Task {
            await previous?.value
            busy = label
            do { try await PdfBuilder.run(work); saved = result } catch { self.error = error.localizedDescription }
            busy = nil
        }
    }
}

// MARK: - Tampilan

struct PdfView: View {
    let app: AppModel
    @Bindable var editor: PdfEditor

    var body: some View {
        VStack(spacing: 16) {
            if editor.items.isEmpty { empty } else { desk; extras }
            bar
        }
        .disabled(editor.busy != nil)
        .alert("PDF ini memakai kata sandi", isPresented: $editor.askPassword) {
            SecureField("Kata sandi", text: $editor.passwordInput)
            Button("Batal", role: .cancel) { editor.answerPassword(open: false) }
            Button("Buka") { editor.answerPassword(open: true) }
        } message: {
            Text("Isi kata sandi \(editor.locked.first?.url.lastPathComponent ?? ""). Hasil simpanannya tidak terkunci, kecuali Anda mengisi kata sandi baru.")
        }
    }

    private var empty: some View {
        DropPanel(symbol: "doc.on.doc", title: "Seret PDF atau foto ke sini",
                  detail: "Gabungkan, urutkan, putar, hapus, atau pisahkan halamannya.",
                  button: "Pilih PDF atau Foto", targeted: app.dropTargeted, action: pick)
    }

    private var desk: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(editor.selected.isEmpty ? "\(editor.items.count) halaman" : "\(editor.selected.count) dipilih")
                    .font(.system(size: 14, weight: .medium))
                if editor.selected.isEmpty {
                    Text("Klik untuk memilih, seret untuk mengurutkan, klik kanan untuk satu file")
                        .font(.system(size: 12)).foregroundStyle(Theme.muted).lineLimit(1)
                } else {
                    icon("arrow.left", "Geser ke depan") { editor.nudge(-1) }
                    icon("arrow.right", "Geser ke belakang") { editor.nudge(1) }
                    icon("rotate.left", "Putar ke kiri") { editor.rotate(-90) }
                    icon("rotate.right", "Putar ke kanan") { editor.rotate(90) }
                    icon("trash", "Hapus halaman terpilih", editor.deleteSelected)
                    Button("Simpan yang dipilih") { editor.save(onlySelected: true) }.buttonStyle(QuietButton())
                }
                Spacer()
                Button("Urungkan", action: editor.undo)
                    .buttonStyle(QuietButton())
                    .disabled(!editor.canUndo)
                    .keyboardShortcut("z", modifiers: .command)
                Button("Tambah", action: pick).buttonStyle(QuietButton())
            }
            .padding(.horizontal, 16)
            .frame(height: 48)
            Divider().overlay(Theme.line)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 124), spacing: 12)], spacing: 12) {
                    ForEach(Array(editor.items.enumerated()), id: \.element.id) { n, item in
                        PageCell(item: item, position: n + 1, editor: editor)
                    }
                }
                .padding(16)
            }
        }
        .frame(maxHeight: .infinity)
        .panel(radius: 16)
    }

    private func icon(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(QuietButton())
            .help(label)
            .accessibilityLabel(label)
    }

    private var extras: some View {
        HStack(spacing: 16) {
            Toggle("Nomor halaman", isOn: $editor.options.pageNumbers).toggleStyle(.switch).controlSize(.small).fixedSize()
            HStack(spacing: 8) {
                Text("Tanda air")
                TextField("Tanda air", text: $editor.options.watermark, prompt: Text("kosong = tanpa tanda air"))
            }
            HStack(spacing: 8) {
                Text("Kata sandi")
                SecureField("Kata sandi", text: $editor.options.password, prompt: Text("kosong = tidak dikunci"))
            }
        }
        .textFieldStyle(.roundedBorder)
        .font(.system(size: 13))
        .foregroundStyle(Theme.secondary)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel(radius: 16)
    }

    private var bar: some View {
        HStack(spacing: 12) {
            if editor.busy != nil { ProgressView().controlSize(.small) }
            VStack(alignment: .leading, spacing: 4) {
                if let busy = editor.busy {
                    Text(busy).font(.system(size: 14, weight: .medium))
                } else if let e = editor.error {
                    Text(e).font(.system(size: 13)).foregroundStyle(Theme.danger).lineLimit(2)
                } else if let u = editor.saved {
                    Text("Tersimpan").font(.system(size: 14, weight: .medium))
                    Text(u.lastPathComponent).font(.system(size: 12)).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
                } else if editor.items.isEmpty {
                    Text("Belum ada halaman").font(.system(size: 14, weight: .medium))
                } else {
                    Text("\(editor.items.count) halaman dari \(editor.sourceCount) file").font(.system(size: 14, weight: .medium))
                    Text("File asli tidak diubah").font(.system(size: 12)).foregroundStyle(Theme.secondary)
                }
            }
            Spacer()
            if let u = editor.saved {
                Button("Tampilkan") { NSWorkspace.shared.activateFileViewerSelecting([u]) }.buttonStyle(QuietButton())
                if u.pathExtension == "pdf", editor.options.password.isEmpty {
                    Button("Kompres") { app.mode = .compress; app.add([u]) }
                        .buttonStyle(QuietButton())
                        .disabled(app.isRunning)
                        .help("Buka hasil ini di tab Kompres")
                }
            }
            if !editor.items.isEmpty {
                if editor.saved == nil {
                    Button("Kosongkan", action: editor.clear).buttonStyle(QuietButton())
                }
                Menu("Pisah") {
                    Button("Satu PDF per halaman") { editor.split(asJPG: false) }
                    Button("Satu JPG per halaman") { editor.split(asJPG: true) }
                }
                .menuStyle(.borderlessButton)
                .tint(Theme.text)
                .fixedSize()
                Button("Simpan PDF") { editor.save(onlySelected: false) }
                    .buttonStyle(AccentButton())
                    .keyboardShortcut("s", modifiers: .command)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glassPanel(radius: 16)
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf, .image]
        panel.allowsMultipleSelection = true
        panel.prompt = "Tambahkan"
        if panel.runModal() == .OK { editor.add(panel.urls) }
    }
}

private struct PageCell: View {
    let item: PageItem
    let position: Int
    let editor: PdfEditor
    @StateObject private var loader = ThumbLoader()

    private static let scheme = "kompresin-halaman"

    var body: some View {
        let on = editor.selected.contains(item.id), target = editor.dropOn == item.id
        // Bukan Button, karena Button di macOS bisa menahan gerakan seret.
        VStack(spacing: 6) {
            ZStack {
                if let i = loader.image {
                    Image(nsImage: i).resizable().scaledToFit().rotationEffect(.degrees(Double(item.turn)))
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: 108, height: 108)
            HStack(spacing: 4) {
                Text("\(position)").font(.system(size: 12, weight: .semibold, design: .monospaced))
                Text(item.source).font(.system(size: 11)).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: 108)
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .background(on ? Theme.accent.opacity(0.12) : Theme.raised, in: .rect(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(target ? Theme.text : on ? Theme.accent.opacity(0.8) : Theme.line, lineWidth: target ? 2 : 1)
        }
        .contentShape(.rect)
        .onTapGesture { editor.toggle(item.id) }
        .focusable()
        .onKeyPress(keys: [.space, .return]) { _ in editor.toggle(item.id); return .handled }
        .contextMenu {
            Button("Pilih semua halaman \(item.source)") { editor.selectFile(of: item) }
            Button("Pilih semua halaman") { editor.selected = Set(editor.items.map(\.id)) }
            Button("Batalkan pilihan") { editor.selected = [] }
        }
        .help("\(item.source), halaman \(item.number)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Halaman \(position), dari \(item.source) halaman \(item.number)")
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { editor.toggle(item.id) }
        .draggable(URL(string: "\(Self.scheme):\(item.id.uuidString)")!)
        .dropDestination(for: URL.self) { urls, _ in
            if let u = urls.first, u.scheme == Self.scheme {
                guard let id = UUID(uuidString: String(u.absoluteString.dropFirst(Self.scheme.count + 1))) else { return false }
                editor.move(id, onto: item.id)
            } else {
                editor.add(urls, before: item.id)
            }
            return true
        } isTargeted: { on in
            if on { editor.dropOn = item.id } else if editor.dropOn == item.id { editor.dropOn = nil }
        }
        .task(id: item.id) {
            let page = item.page
            loader.image = try? await PdfBuilder.run { page.thumbnail(of: CGSize(width: 216, height: 216), for: .cropBox) }
        }
    }
}
