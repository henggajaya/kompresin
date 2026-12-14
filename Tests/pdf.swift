// Pemeriksaan penyusun PDF. Jalankan:
// swiftc -D UJI -parse-as-library -swift-version 5 -target arm64-apple-macosx14.0 Sources/*.swift Tests/pdf.swift -o /tmp/kpdf && /tmp/kpdf
// Bisa diberi PDF sungguhan sebagai argumen; teks dan anotasinya harus tetap sama setelah disimpan.
import AppKit
import PDFKit

@main
struct PdfCheck {
    static func sample(_ name: String, _ n: Int) -> PDFDocument {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 400, height: 600)
        let c = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
        for i in 1...n {
            c.beginPDFPage(nil)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
            ("\(name)\(i)" as NSString).draw(at: CGPoint(x: 50, y: 300), withAttributes: [.font: NSFont.systemFont(ofSize: 30)])
            c.endPDFPage()
        }
        c.closePDF()
        let d = PDFDocument(data: data as Data)!
        let link = PDFAnnotation(bounds: CGRect(x: 50, y: 300, width: 80, height: 30), forType: .link, withProperties: nil)
        link.url = URL(string: "https://example.com/\(name)")
        d.page(at: 0)!.addAnnotation(link)
        return d
    }
    static func items(_ d: PDFDocument, _ s: String) -> [PageItem] {
        (0..<d.pageCount).map { PageItem(doc: d, page: d.page(at: $0)!, source: s, number: $0 + 1) }
    }
    static func texts(_ d: PDFDocument) -> [String] {
        (0..<d.pageCount).map { d.page(at: $0)!.string!.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    @MainActor static func main() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kpdf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var list = items(sample("A", 3), "a.pdf") + items(sample("B", 2), "b.pdf")

        // Urutan: menyeret ke kanan, ke kiri, dan berkelompok
        let ids = list.map(\.id)
        func order(_ l: [PageItem]) -> [Int] { l.map { ids.firstIndex(of: $0.id)! } }
        assert(order(PdfEditor.moved(list, group: [ids[0]], onto: ids[2])) == [1, 2, 0, 3, 4])
        assert(order(PdfEditor.moved(list, group: [ids[4]], onto: ids[0])) == [4, 0, 1, 2, 3])
        assert(order(PdfEditor.moved(list, group: [ids[0], ids[3]], onto: ids[4])) == [1, 2, 4, 0, 3])
        assert(order(PdfEditor.moved(list, group: [ids[1]], onto: ids[1])) == [0, 1, 2, 3, 4])

        // Gabung + urutan baru + putar; teks dan tautan ikut
        list = PdfEditor.moved(list, group: [ids[4]], onto: ids[0])
        list[1].turn = 90
        let out = dir.appendingPathComponent("gabung.pdf")
        try PdfBuilder.write(list, PdfOptions(), to: out)
        var d = PDFDocument(url: out)!
        assert(texts(d) == ["B2", "A1", "A2", "A3", "B1"], "\(texts(d))")
        assert(d.page(at: 1)!.rotation == 90 && d.page(at: 0)!.rotation == 0)
        assert(d.page(at: 1)!.annotations.first?.url?.absoluteString == "https://example.com/A")

        // Menimpa file, nomor, tanda air, kata sandi
        try PdfBuilder.write(list, PdfOptions(pageNumbers: true, watermark: "DRAF", password: "rahasia"), to: out)
        d = PDFDocument(url: out)!
        assert(d.isLocked && !d.unlock(withPassword: "salah") && d.unlock(withPassword: "rahasia"))
        assert(d.page(at: 1)!.annotations.map(\.type) == ["Stamp", "Link", "Stamp"], "tanda air di bawah, tautan tetap bisa diklik")

        let open = dir.appendingPathComponent("terbuka.pdf")
        try PdfBuilder.write(items(d, "kunci.pdf"), PdfOptions(), to: open)
        let o = PDFDocument(url: open)!
        assert(!o.isLocked && texts(o) == ["B2", "A1", "A2", "A3", "B1"], "PDF terkunci yang sudah dibuka bisa disimpan tanpa kunci")

        // Pisah
        try PdfBuilder.split(list, PdfOptions(), name: "x", asJPG: false, into: dir.appendingPathComponent("p"))
        try PdfBuilder.split(list, PdfOptions(), name: "x", asJPG: true, into: dir.appendingPathComponent("j"))
        let parts = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("p").path)
        assert(parts.count == 5)
        assert(texts(PDFDocument(url: dir.appendingPathComponent("p/x 1.pdf"))!) == ["B2"])
        let jpg = NSBitmapImageRep(data: try Data(contentsOf: dir.appendingPathComponent("j/x 2.jpg")))!
        assert(jpg.pixelsWide > jpg.pixelsHigh, "halaman yang diputar menjadi lanskap")

        for path in CommandLine.arguments.dropFirst() {
            let src = PDFDocument(url: URL(fileURLWithPath: path))!
            let o = URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("edit.pdf")
            let list = Array(items(src, path).reversed())
            let direct = (try? PdfWriter.data(list.map { ($0.page.pageRef!, $0.page.rotation) })) != nil
            try PdfBuilder.write(list, PdfOptions(pageNumbers: true, watermark: "CONTOH", password: ""), to: o)
            let r = PDFDocument(url: o)!
            let k = o.deletingPathExtension().appendingPathExtension("kunci.pdf")
            try PdfBuilder.write(list, PdfOptions(pageNumbers: false, watermark: "", password: "x"), to: k)
            let l = PDFDocument(url: k)!
            _ = l.unlock(withPassword: "x")
            print("salin langsung:", direct, "| terkunci mirip", textSimilarity(src.string!, l.string ?? ""), "|", terminator: " ")
            let an = { (d: PDFDocument) in (0..<d.pageCount).reduce(0) { $0 + d.page(at: $1)!.annotations.filter { $0.type != "Stamp" }.count } }
            print((path as NSString).lastPathComponent, "mirip", textSimilarity(src.string!, r.string!), "anotasi", an(src), an(r), "KB", fileSize(URL(fileURLWithPath: path)) / 1024, fileSize(o) / 1024)
        }
        print("semua pemeriksaan PDF lolos")
    }
}
