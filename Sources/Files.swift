import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

// Kompres selain video. Foto dan isi dokumen Office dikerjakan di proses terpisah (app ini sendiri dengan
// argumen --kerja), supaya Jeda/Berhenti milik Runner tetap berlaku dan file rusak tidak menjatuhkan app.

#if !UJI        // Tests/pdf.swift punya pintu masuknya sendiri
@main
#endif
enum Entry {
    static func main() {
        let a = Array(CommandLine.arguments.dropFirst())
        guard a.first == "--kerja" else { KompresinApp.main(); return }
        do {
            guard a.count == 5 else { throw WorkError("Perintah tidak dikenal") }
            let src = URL(fileURLWithPath: a[2]), out = URL(fileURLWithPath: a[3])
            if a[1] == "perjelas", let mode = Enhance(rawValue: a[4]) {
                Task.detached {
                    do { try await Upscaler.run(src, to: out, mode: mode); exit(0) }
                    catch { FileHandle.standardError.write(Data(error.localizedDescription.utf8)); exit(1) }
                }
                dispatchMain()
            }
            guard let level = Level(rawValue: a[4]) else { throw WorkError("Perintah tidak dikenal") }
            if a[1] == "foto" {
                try Worker.photo(src, to: out, quality: level.photoQuality, maxPixel: level.photoMaxPixel)
            } else {
                try Worker.office(src, to: out, level: level)
            }
        } catch {
            FileHandle.standardError.write(Data(error.localizedDescription.utf8))
            exit(error is NothingToDo ? 0 : 1)      // 0 tanpa file hasil = dilewati, bukan gagal
        }
    }
}

struct NothingToDo: LocalizedError { let errorDescription: String? }

struct WorkError: LocalizedError {
    let errorDescription: String?
    init(_ m: String) { errorDescription = m }
}

enum Worker {
    /// Menyalin gambar dengan kualitas dan ukuran baru; EXIF, orientasi, profil warna, dan HDR ikut terbawa.
    static func photo(_ src: URL, to out: URL, quality: Double, maxPixel: Int) throws {
        let ext = out.pathExtension.lowercased()
        guard let type = UTType(filenameExtension: ext == "heif" ? "heic" : ext),     // .heif hanya bisa ditulis sebagai HEIC
              let source = CGImageSourceCreateWithURL(src as CFURL, nil), CGImageSourceGetCount(source) > 0,
              let dest = CGImageDestinationCreateWithURL(out as CFURL, type.identifier as CFString, 1, nil)
        else { throw WorkError("Gambar tidak bisa dibaca") }
        var o: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality,
                                  kCGImageDestinationPreserveGainMap: true]
        if maxPixel > 0 { o[kCGImageDestinationImageMaxPixelSize] = maxPixel }
        CGImageDestinationAddImageFromSource(dest, source, CGImageSourceGetPrimaryImageIndex(source), o as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw WorkError("Gambar tidak bisa dikompres") }
    }

    /// docx/pptx/xlsx adalah arsip ZIP: hanya gambar di dalamnya yang diganti, sisanya tidak disentuh.
    static func office(_ src: URL, to out: URL, level: Level) throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("kompresin-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let code = sh("/usr/bin/unzip", ["-qq", "-o", src.path, "*/media/*", "-d", dir.path])
        if code == 11 { throw NothingToDo(errorDescription: "Tidak ada gambar di dalamnya untuk dikecilkan") }
        guard code == 0 else { throw WorkError("Dokumen terkunci atau rusak") }

        var changed = 0
        for case let f as URL in fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey])! {
            guard (try? f.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let small = f.appendingPathExtension("baru.\(f.pathExtension)")
            let isPhoto = ["jpg", "jpeg", "png"].contains(f.pathExtension.lowercased())
            if isPhoto, !hasManyFrames(f),
               (try? photo(f, to: small, quality: level.photoQuality, maxPixel: level.officeMaxPixel)) != nil,
               fileSize(small) > 0, fileSize(small) < fileSize(f) {
                _ = try fm.replaceItemAt(f, withItemAt: small)
                changed += 1
            } else {
                try? fm.removeItem(at: small)
                try fm.removeItem(at: f)        // yang tersisa di folder ini hanya gambar pengganti
            }
        }
        guard changed > 0 else { throw NothingToDo(errorDescription: "Gambar di dalamnya sudah kecil") }
        try fm.copyItem(at: src, to: out)
        guard sh("/usr/bin/zip", ["-q", "-X", "-D", "-r", out.path, "."], in: dir) == 0
        else { throw WorkError("Dokumen tidak bisa disusun ulang") }
    }
}

func fileSize(_ u: URL) -> Int64 {
    ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? Int64) ?? 0
}

/// Animasi atau TIFF banyak halaman: hanya gambar pertama yang akan selamat, jadi jangan disentuh.
func hasManyFrames(_ u: URL) -> Bool {
    CGImageSourceCreateWithURL(u as CFURL, nil).map { CGImageSourceGetCount($0) > 1 } ?? false
}

@discardableResult
private func sh(_ exe: String, _ args: [String], in dir: URL? = nil) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.currentDirectoryURL = dir
    p.standardInput = FileHandle.nullDevice     // dokumen berkata sandi tidak boleh menunggu ketikan
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return -1 }
    p.waitUntilExit()
    return p.terminationStatus
}

// MARK: - Pemeriksaan sebelum & sesudah

enum Inspect {
    /// Alasan isi file ini tidak boleh dikompres, atau nil bila aman.
    static func blocker(_ u: URL, _ route: Route) -> String? {
        switch route {
        case .image:
            return hasManyFrames(u) ? "Berisi beberapa gambar atau animasi, tidak diubah" : nil
        case .pdf:
            guard let d = PDFDocument(url: u) else { return "PDF tidak bisa dibaca" }
            if d.isEncrypted { return "PDF berkata sandi, tidak diubah" }
            if let data = try? Data(contentsOf: u, options: .mappedIfSafe), data.range(of: Data("/ByteRange".utf8)) != nil {
                return "PDF bertanda tangan digital, tidak diubah"
            }
            for i in 0..<d.pageCount where d.page(at: i)?.annotations.contains(where: { $0.type == "Widget" }) == true {
                return "Formulir PDF, tidak diubah agar tetap bisa diisi"
            }
            return nil
        default: return nil
        }
    }

    /// Masalah pada hasil kompres, atau nil bila isinya utuh.
    static func problem(_ src: URL, _ out: URL, _ route: Route) -> String? {
        switch route {
        case .pdf:
            guard let a = PDFDocument(url: src), let b = PDFDocument(url: out), a.pageCount == b.pageCount
            else { return "Halaman PDF tidak lengkap setelah dikompres" }
            return textSimilarity(a.string ?? "", b.string ?? "") >= 0.97 ? nil
                : "Teksnya akan rusak bila dikompres"
        case .image:
            guard let a = pixels(src), let b = pixels(out), abs(a.width / a.height - b.width / b.height) < 0.02
            else { return "Gambar tidak utuh setelah dikompres" }
            return nil
        case .office, .zip:
            return sh("/usr/bin/unzip", ["-tqq", out.path]) == 0 ? nil : "Arsip tidak utuh setelah dikompres"
        case .video, .audio: return nil         // durasinya dicek lewat ffprobe
        }
    }

    /// Alasan foto ini tidak bisa diperjelas, atau nil.
    static func enhanceBlocker(_ u: URL, _ mode: Enhance) -> String? {
        if hasManyFrames(u) { return "Berisi beberapa gambar atau animasi" }
        if isTransparent(u) { return "Latar transparan belum didukung" }
        guard let s = CGImageSourceCreateWithURL(u as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int
        else { return "Gambar tidak bisa dibaca" }
        return mode.tooBig(width: w, height: h) ? "Sudah \(w) × \(h) px, terlalu besar untuk \(mode.label)" : nil
    }

    private static func pixels(_ u: URL) -> CGSize? {
        guard let s = CGImageSourceCreateWithURL(u as CFURL, nil),
              let i = CGImageSourceCreateImageAtIndex(s, CGImageSourceGetPrimaryImageIndex(s), nil) else { return nil }
        return CGSize(width: i.width, height: i.height)
    }

    /// Transparansi dilihat dari pikselnya: tangkapan layar Mac mengaku punya alfa walau seluruhnya padat.
    static func isTransparent(_ u: URL) -> Bool {
        let o = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 512] as CFDictionary
        guard let s = CGImageSourceCreateWithURL(u as CFURL, nil), let i = CGImageSourceCreateThumbnailAtIndex(s, 0, o),
              ![.none, .noneSkipFirst, .noneSkipLast].contains(i.alphaInfo) else { return false }
        var px = [UInt8](repeating: 0, count: i.width * i.height)
        guard let c = CGContext(data: &px, width: i.width, height: i.height, bitsPerComponent: 8, bytesPerRow: i.width,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
        else { return true }
        c.draw(i, in: CGRect(x: 0, y: 0, width: i.width, height: i.height))
        return px.contains { $0 < 255 }
    }
}

// MARK: - Ghostscript

enum Ghostscript {
    static let sandbox = "/usr/bin/sandbox-exec"

    /// PDF bisa berasal dari siapa saja, jadi gs dikurung: tanpa internet, hanya boleh menulis hasil dan file sementara.
    static func args(gs: String, src: URL, out: URL, level: Level) -> [String] {
        let real = { (u: URL) in realpath(u.path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? u.path }
        let outPath = real(out.deletingLastPathComponent()) + "/" + out.lastPathComponent
        let dct = "<< /QFactor \(level.pdfQFactor) /Blend 1 /HSamples [2 1 1 2] /VSamples [2 1 1 2] >>"
        return ["-p", """
                (version 1)(allow default)(deny network*)(deny file-write*)
                (allow file-write* (literal (param "OUT")) (subpath (param "TMP")) (literal "/dev/null"))
                """,
                "-D", "OUT=\(outPath)", "-D", "TMP=\(real(FileManager.default.temporaryDirectory))",
                gs, "-dSAFER", "-dBATCH", "-dNOPAUSE", "-dQUIET", "-sDEVICE=pdfwrite", "-dCompatibilityLevel=1.7",
                "-dPreserveMarkedContent=true", "-dPassThroughJPEGImages=false",
                "-dDownsampleColorImages=true", "-dColorImageDownsampleType=/Bicubic",
                "-dColorImageResolution=\(level.pdfDPI)", "-dColorImageDownsampleThreshold=1.1",
                "-dDownsampleGrayImages=true", "-dGrayImageDownsampleType=/Bicubic",
                "-dGrayImageResolution=\(level.pdfDPI)", "-dGrayImageDownsampleThreshold=1.1",
                "-sOutputFile=\(outPath.replacingOccurrences(of: "%", with: "%%"))",   // % adalah nomor halaman bagi gs
                "-c", "<< /ColorACSImageDict \(dct) /GrayACSImageDict \(dct) >> setdistillerparams",
                "-f", src.path]
    }
}
