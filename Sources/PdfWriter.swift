import CoreGraphics
import Foundation
import PDFKit

/// Menyusun PDF baru dengan menyalin objek halaman apa adanya.
/// PDFKit menggambar ulang halaman setiap kali susunannya berubah, dan teks PDF buatan Chrome ikut menjadi gambar.
/// ponytail: dipertahankan hanya daftar isi dan formulir dari file pertama; gabungkan pohon Names bila file lain perlu juga.
struct PdfWriter {
    private enum Ref: Hashable { case dict(CGPDFDictionaryRef), stream(CGPDFStreamRef) }

    private var numbers: [Ref: Int] = [:]
    private var queue: [(Int, Ref)] = []
    private var pages: [CGPDFDictionaryRef: Int] = [:]     // halaman sumber → nomor halaman baru, untuk tautan antarhalaman
    private var count = 2                                   // 1 = katalog, 2 = pohon halaman
    private var plain: [(Int, Data)] = []                   // objek biasa, dipadatkan ke object stream
    private var file = Data("%PDF-1.5\n%\u{E2}\u{E3}\u{CF}\u{D3}\n".utf8)
    private var offsets: [Int: Int] = [:]

    static func data(_ list: [(page: CGPDFPage, rotation: Int)]) throws -> Data {
        var w = PdfWriter()
        return try w.build(list)
    }

    private mutating func build(_ list: [(page: CGPDFPage, rotation: Int)]) throws -> Data {
        var kids: [(Int, CGPDFDictionaryRef, Int)] = []
        for (p, rotation) in list {
            guard let d = p.dictionary else { throw WorkError("Halaman tidak bisa dibaca") }
            count += 1
            kids.append((count, d, rotation))
            if pages[d] == nil { pages[d] = count }
        }
        for (n, d, rotation) in kids {
            var body = "<</Type/Page/Parent 2 0 R/Rotate \(rotation)"
            // Atribut ini boleh diwarisi dari induk halaman, jadi dicari sampai ke atas.
            for key in ["Resources", "MediaBox", "CropBox"] {
                if let o = inherited(d, key) { body += "/\(key) " + (try text(o)) }
            }
            for (k, o) in entries(d) where !["Type", "Parent", "Rotate", "Resources", "MediaBox", "CropBox", "StructParents", "B"].contains(k) {
                body += name(k) + " " + (try text(o))
            }
            plain.append((n, Data((body + ">>").utf8)))
        }
        var catalog = "<</Type/Catalog/Pages 2 0 R"
        if let c = list.first?.page.document?.catalog {
            for (k, o) in entries(c) where ["Names", "Dests", "Outlines", "AcroForm", "Lang", "OCProperties"].contains(k) {
                catalog += name(k) + " " + (try text(o))
            }
        }
        plain.append((1, Data((catalog + ">>").utf8)))
        plain.append((2, Data("<</Type/Pages/Count \(kids.count)/Kids[\(kids.map { "\($0.0) 0 R" }.joined(separator: " "))]>>".utf8)))

        while let (n, ref) = queue.popLast() {      // antrean, bukan rekursi: daftar isi bisa ribuan tingkat
            switch ref {
            case .dict(let d): plain.append((n, Data(try dict(d).utf8)))
            case .stream(let s): try stream(n, s)
            }
        }
        return finish()
    }

    // MARK: Membaca objek

    private func entries(_ d: CGPDFDictionaryRef) -> [(String, CGPDFObjectRef)] {
        var out: [(String, CGPDFObjectRef)] = []
        CGPDFDictionaryApplyBlock(d, { k, o, _ in out.append((String(cString: k), o)); return true }, nil)
        return out
    }

    private func inherited(_ d: CGPDFDictionaryRef, _ key: String) -> CGPDFObjectRef? {
        var node = d
        for _ in 0..<64 {
            var o: CGPDFObjectRef?
            if CGPDFDictionaryGetObject(node, key, &o) { return o }
            var up: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(node, "Parent", &up), let up else { return nil }
            node = up
        }
        return nil
    }

    private mutating func reference(_ r: Ref) -> String {
        if let n = numbers[r] { return "\(n) 0 R" }
        count += 1
        numbers[r] = count
        queue.append((count, r))
        return "\(count) 0 R"
    }

    private mutating func text(_ o: CGPDFObjectRef) throws -> String {
        switch CGPDFObjectGetType(o) {
        case .null: return "null"
        case .boolean:
            var v: CGPDFBoolean = 0
            CGPDFObjectGetValue(o, .boolean, &v)
            return v != 0 ? "true" : "false"
        case .integer:
            var v: CGPDFInteger = 0
            CGPDFObjectGetValue(o, .integer, &v)
            return "\(v)"
        case .real:
            var v: CGPDFReal = 0
            CGPDFObjectGetValue(o, .real, &v)
            return String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), v)
        case .name:
            var v: UnsafePointer<CChar>?
            guard CGPDFObjectGetValue(o, .name, &v), let v else { return "null" }
            return name(String(cString: v))
        case .string:
            var v: CGPDFStringRef?
            guard CGPDFObjectGetValue(o, .string, &v), let v, let p = CGPDFStringGetBytePtr(v) else { return "()" }
            return "<" + UnsafeBufferPointer(start: p, count: CGPDFStringGetLength(v)).map { String(format: "%02X", $0) }.joined() + ">"
        case .array:
            var v: CGPDFArrayRef?
            guard CGPDFObjectGetValue(o, .array, &v), let v else { return "null" }
            var parts: [String] = []
            for i in 0..<CGPDFArrayGetCount(v) {
                var e: CGPDFObjectRef?
                parts.append(CGPDFArrayGetObject(v, i, &e) ? try text(e!) : "null")
            }
            return "[" + parts.joined(separator: " ") + "]"
        case .dictionary:
            var v: CGPDFDictionaryRef?
            guard CGPDFObjectGetValue(o, .dictionary, &v), let v else { return "null" }
            if let n = pages[v] { return "\(n) 0 R" }
            var t: UnsafePointer<CChar>?
            if CGPDFDictionaryGetName(v, "Type", &t), let t, ["Page", "Pages"].contains(String(cString: t)) {
                return "null"       // tautan ke halaman yang tidak ikut disimpan
            }
            return reference(.dict(v))
        case .stream:
            var v: CGPDFStreamRef?
            guard CGPDFObjectGetValue(o, .stream, &v), let v else { return "null" }
            return reference(.stream(v))
        @unknown default: return "null"
        }
    }

    private func name(_ s: String) -> String {
        "/" + s.utf8.map { (0x21...0x7E).contains($0) && !"#()<>[]{}/%".utf8.contains($0)
            ? String(UnicodeScalar($0)) : String(format: "#%02X", $0) }.joined()
    }

    private mutating func dict(_ d: CGPDFDictionaryRef, skip: Set<String> = []) throws -> String {
        var s = "<<"
        for (k, o) in entries(d) where !skip.contains(k) { s += name(k) + " " + (try text(o)) }
        return s + ">>"
    }

    // MARK: Menulis

    private mutating func stream(_ n: Int, _ s: CGPDFStreamRef) throws {
        guard let d = CGPDFStreamGetDictionary(s) else { throw WorkError("Isi PDF tidak bisa dibaca") }
        var filters: [String] = []
        var f: CGPDFObjectRef?
        if CGPDFDictionaryGetObject(d, "Filter", &f), let f { filters = try text(f).split { "/[] ".contains($0) }.map(String.init) }
        // Pindaian hitam-putih: datanya tidak dijamin terurai, biarkan PDFKit yang mengerjakan.
        if filters.contains(where: { ["CCITTFaxDecode", "CCF", "JBIG2Decode", "Crypt"].contains($0) }) { throw WorkError("Format gambar tidak didukung") }
        var format = CGPDFDataFormat.raw
        guard let raw = CGPDFStreamCopyData(s, &format) as Data? else { throw WorkError("Isi PDF tidak bisa dibaca") }
        var head = try dict(d, skip: ["Length", "Filter", "DecodeParms", "F", "FFilter", "FDecodeParms", "DL"])
        head.removeLast(2)
        let body: Data
        switch format {
        case .jpegEncoded, .JPEG2000:
            body = raw
            head += format == .JPEG2000 ? "/Filter/JPXDecode" : "/Filter/DCTDecode"
            var p: CGPDFObjectRef?      // misalnya ColorTransform pada JPEG CMYK
            if filters.count == 1, CGPDFDictionaryGetObject(d, "DecodeParms", &p), let p { head += "/DecodeParms " + (try text(p)) }
        default:
            body = Self.deflate(raw)
            head += "/Filter/FlateDecode"
        }
        put(n, head + "/Length \(body.count)>>", body)
    }

    private mutating func put(_ n: Int, _ head: String, _ body: Data) {
        offsets[n] = file.count
        file.append(Data("\(n) 0 obj\n\(head)\nstream\n".utf8))
        file.append(body)
        file.append(Data("\nendstream\nendobj\n".utf8))
    }

    private mutating func finish() -> Data {
        var packed: [Int: (Int, Int)] = [:]         // objek → (nomor object stream, urutan di dalamnya)
        for start in stride(from: 0, to: plain.count, by: 200) {
            let group = plain[start..<min(start + 200, plain.count)]
            count += 1
            var index = "", body = Data()
            for (i, (n, d)) in group.enumerated() {
                index += "\(n) \(body.count) "
                body.append(d); body.append(10)
                packed[n] = (count, i)
            }
            let z = Self.deflate(Data(index.utf8) + body)
            put(count, "<</Type/ObjStm/N \(group.count)/First \(index.utf8.count)/Filter/FlateDecode/Length \(z.count)>>", z)
        }
        count += 1
        let start = file.count
        offsets[count] = start
        var x = Data()
        func row(_ t: UInt8, _ a: Int, _ b: Int) {
            x.append(t)
            for s in stride(from: 32, through: 0, by: -8) { x.append(UInt8(a >> s & 0xFF)) }
            x.append(UInt8(b >> 8 & 0xFF)); x.append(UInt8(b & 0xFF))
        }
        row(0, 0, 65535)
        for n in 1...count {
            if let p = packed[n] { row(2, p.0, p.1) } else { row(1, offsets[n] ?? 0, 0) }
        }
        let z = Self.deflate(x)
        put(count, "<</Type/XRef/Size \(count + 1)/W[1 5 2]/Root 1 0 R/Filter/FlateDecode/Length \(z.count)>>", z)
        file.append(Data("startxref\n\(start)\n%%EOF\n".utf8))
        return file
    }

    /// Format zlib: kepala 2 byte + deflate + Adler-32.
    static func deflate(_ d: Data) -> Data {
        let z = d.isEmpty ? Data([3, 0]) : (try? (d as NSData).compressed(using: .zlib) as Data) ?? Data([3, 0])
        var a: UInt32 = 1, b: UInt32 = 0
        d.withUnsafeBytes { p in
            var i = 0
            while i < p.count {
                let end = min(i + 5552, p.count)
                while i < end { a &+= UInt32(p[i]); b &+= a; i += 1 }
                a %= 65521; b %= 65521
            }
        }
        return Data([0x78, 0x9C]) + z + withUnsafeBytes(of: (b << 16 | a).bigEndian) { Data($0) }
    }
}
