import Foundation

// MARK: - Jenis file

enum MediaKind: String {
    case video, audio, image, pdf, document, office, other

    static let videoExts: Set<String> = ["mov", "mp4", "m4v", "mkv", "avi", "webm", "mts", "m2ts", "3gp", "wmv", "flv", "mpg", "mpeg"]
    static let audioExts: Set<String> = ["mp3", "m4a", "aac", "wav", "flac", "aiff", "aif", "ogg", "opus", "wma", "caf"]
    static let imageExts: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "tiff", "tif", "gif", "bmp", "webp"]
    static let docExts: Set<String> = ["docx", "doc", "rtf", "txt", "html", "htm", "odt", "wordml", "webarchive"]
    static let officeExts: Set<String> = ["pptx", "xlsx"]
    static let archiveExts: Set<String> = ["zip", "rar", "7z", "gz", "tgz", "bz2", "xz", "zst", "dmg"]

    static func of(_ url: URL) -> MediaKind {
        let e = url.pathExtension.lowercased()
        if videoExts.contains(e) { return .video }
        if audioExts.contains(e) { return .audio }
        if imageExts.contains(e) { return .image }
        if e == "pdf" { return .pdf }
        if docExts.contains(e) { return .document }
        if officeExts.contains(e) { return .office }
        return .other
    }

    var symbol: String {
        switch self {
        case .video: "film"
        case .audio: "waveform"
        case .image: "photo"
        case .pdf: "doc.richtext"
        case .document: "doc.text"
        case .office: "tablecells"
        case .other: "doc.zipper"
        }
    }

    var label: String {
        switch self {
        case .video: "Video"
        case .audio: "Audio"
        case .image: "Gambar"
        case .pdf: "PDF"
        case .document: "Dokumen"
        case .office: "Presentasi & tabel"
        case .other: "Lainnya"
        }
    }
}

// MARK: - Mode & pilihan

enum Mode: String, CaseIterable, Identifiable {
    case compress = "Kompres"
    case convert = "Konversi"
    case enhance = "Perjelas"
    case pdf = "Edit PDF"
    var id: String { rawValue }
}

enum Codec: String, CaseIterable, Identifiable, Codable {
    case hevcHW, x265, h264HW, av1
    var id: String { rawValue }

    var label: String {
        switch self {
        case .hevcHW: "HEVC hardware (cepat)"
        case .x265: "HEVC x265 (lambat, paling rapi)"
        case .h264HW: "H.264 (paling kompatibel)"
        case .av1: "AV1 (paling kecil, lambat)"
        }
    }

    /// Kualitas memakai skala bawaan encoder: hardware q (besar = bagus), x265/AV1 CRF (kecil = bagus).
    var higherIsBetter: Bool { self == .hevcHW || self == .h264HW }
    var qualityRange: ClosedRange<Double> {
        switch self {
        case .hevcHW, .h264HW: 30...90
        case .x265: 14...32
        case .av1: 20...45
        }
    }
    var defaultQuality: Int {
        switch self {
        case .hevcHW, .h264HW: 60
        case .x265: 20
        case .av1: 30
        }
    }
    var supportsTenBit: Bool { self != .h264HW }
}

struct EncodeSettings: Hashable, Codable {
    var codec: Codec = .hevcHW {
        didSet { if codec != oldValue { quality = codec.defaultQuality } }
    }
    var useQuality = true       // true: kualitas tetap (bitrate mengikuti isi gambar); false: bitrate tetap
    var quality = 60
    var videoKbps = 8000
    var shortSide = 0           // sisi terpendek maksimal, 0 = resolusi asli; tidak pernah memperbesar
    var tenBit = true           // pertahankan 10-bit bila sumbernya 10-bit
    var audioKbps = 160
}

struct Preset: Identifiable {
    let id: String
    let name: String
    let detail: String
    let settings: EncodeSettings

    static let all: [Preset] = [
        .init(id: "4k-hemat", name: "4K Hemat", detail: "resolusi asli · HEVC q60", settings: EncodeSettings()),
        .init(id: "4k-arsip", name: "4K Arsip", detail: "resolusi asli · x265 RF 18", settings: {
            var s = EncodeSettings(); s.codec = .x265; s.quality = 18; s.audioKbps = 192; return s
        }()),
        // Mode kualitas, bukan 8 Mbps tetap: video yang sudah 1080p tidak lagi pecah.
        .init(id: "1080p", name: "1080p", detail: "1080p · HEVC q60", settings: {
            var s = EncodeSettings(); s.shortSide = 1080; s.audioKbps = 128; return s
        }()),
        .init(id: "kirim", name: "Kirim cepat", detail: "720p · H.264 · 2,5 Mbps", settings: {
            var s = EncodeSettings(); s.codec = .h264HW; s.useQuality = false; s.videoKbps = 2500
            s.shortSide = 720; s.tenBit = false; s.audioKbps = 96; return s
        }()),
    ]
    static let recommended = all[0]
}

extension EncodeSettings {
    func downscales(_ i: MediaInfo) -> Bool { shortSide > 0 && min(i.width, i.height) > shortSide }

    private func sourceVideoKbps(_ i: MediaInfo) -> Double {
        Double(i.videoKbps > 0 ? i.videoKbps : max(i.totalKbps - i.audioKbps, 0))
    }

    /// Bitrate untuk mode bitrate tetap; tidak pernah lebih besar dari sumbernya.
    func bitrateKbps(_ i: MediaInfo) -> Int {
        let src = sourceVideoKbps(i)
        return src > 0 ? min(videoKbps, max(400, Int(src * 0.85))) : videoKbps
    }

    /// Perkiraan ukuran hasil (video + audio).
    /// ponytail: rasio mode kualitas diambil dari uji satu klip 4K 10-bit (20 Nov 2026); hasil nyata tergantung adegan.
    func estimateBytes(_ i: MediaInfo) -> Int64? {
        guard i.duration > 0 else { return nil }
        let src = sourceVideoKbps(i)
        let vk: Double
        if useQuality {
            guard src > 0 else { return nil }
            let q = Double(quality)
            let ratio = switch codec {
            case .hevcHW: 0.22 * exp(0.1 * (q - 60))
            case .h264HW: 0.30 * exp(0.1 * (q - 60))
            case .x265: 0.125 * exp(-0.25 * (q - 22))
            case .av1: 0.066 * exp(-0.12 * (q - 30))
            }
            let srcShort = Double(min(i.width, i.height))
            let pixels = downscales(i) && srcShort > 0 ? pow(Double(shortSide) / srcShort, 2) : 1
            vk = min(src, src * ratio * pixels)
        } else {
            vk = Double(bitrateKbps(i))
        }
        return Int64(i.duration * (vk + (i.hasAudio ? Double(audioKbps) : 0)) * 1000 / 8 * 1.02)
    }

    /// Argumen ffmpeg setelah `-i <sumber>` dan sebelum nama file hasil.
    func ffmpegArgs(_ i: MediaInfo) -> [String] {
        var a = ["-map", "0:v:0", "-map", "0:a:0?"]
        if shortSide > 0, min(i.width, i.height) == 0 || downscales(i) {
            let s = shortSide
            // Batasi sisi terpendek (portrait tetap tajam), ukuran genap, lanczos agar lebih rapi dari bawaan.
            a += ["-vf", "scale='if(gte(iw,ih),-2,trunc(min(\(s),iw)/2)*2)':'if(gte(iw,ih),trunc(min(\(s),ih)/2)*2,-2)':flags=lanczos"]
        }
        let ten = tenBit && codec.supportsTenBit && i.tenBit
        switch codec {
        case .hevcHW:
            a += ["-c:v", "hevc_videotoolbox", "-tag:v", "hvc1"]
                + (ten ? ["-profile:v", "main10", "-pix_fmt", "p010le"] : ["-pix_fmt", "yuv420p"])
        case .h264HW:
            a += ["-c:v", "h264_videotoolbox", "-pix_fmt", "yuv420p"]
        case .x265:
            a += ["-c:v", "libx265", "-preset", "medium", "-tag:v", "hvc1", "-x265-params", "log-level=error",
                  "-pix_fmt", ten ? "yuv420p10le" : "yuv420p"]
        case .av1:
            a += ["-c:v", "libsvtav1", "-preset", "6", "-pix_fmt", ten ? "yuv420p10le" : "yuv420p"]
        }
        a += useQuality ? [codec.higherIsBetter ? "-q:v" : "-crf", "\(quality)"] : ["-b:v", "\(bitrateKbps(i))k"]
        return a + ["-c:a", "aac", "-b:a", "\(audioKbps)k", "-map_metadata", "0", "-movflags", "+faststart"]
    }
}

// MARK: - Kompres selain video

/// Cara sebuah file dikompres.
enum Route {
    case video, audio, image, pdf, office, zip

    static func of(_ url: URL) -> Route {
        switch MediaKind.of(url) {
        case .video: .video
        case .audio: .audio
        case .image: .image
        case .pdf: .pdf
        case .office: .office
        case .document: url.pathExtension.lowercased() == "docx" ? .office : .zip
        case .other: .zip
        }
    }

    func outputExt(for url: URL, transparent: Bool = false) -> String {
        let e = url.pathExtension.lowercased()
        return switch self {
        case .video: "mp4"
        case .audio: "m4a"
        case .image: ["jpg", "jpeg", "heic", "heif"].contains(e) ? e : transparent ? "webp" : "jpg"
        case .pdf, .office: e
        case .zip: "zip"
        }
    }
}

/// Satu tingkat kualitas untuk semua file selain video.
enum Level: String, CaseIterable, Identifiable {
    case small, balanced, sharp
    var id: String { rawValue }

    var label: String {
        switch self {
        case .sharp: "Paling Tajam"
        case .balanced: "Seimbang"
        case .small: "Paling Hemat"
        }
    }
    var photoQuality: Double { pick(0.85, 0.7, 0.55) }
    var photoMaxPixel: Int { pick(0, 0, 2048) }         // 0 = resolusi asli
    var officeMaxPixel: Int { pick(2560, 1920, 1280) }
    var pdfDPI: Int { pick(220, 150, 96) }
    var pdfQFactor: Double { pick(0.15, 0.4, 0.76) }
    var audioKbps: Int { pick(192, 128, 96) }

    var detail: String {
        switch self {
        case .small: "foto maks 2048 px, PDF 96 dpi"
        case .balanced: "resolusi foto asli, PDF 150 dpi"
        case .sharp: "detail terjaga, PDF 220 dpi"
        }
    }

    private func pick<T>(_ a: T, _ b: T, _ c: T) -> T {
        switch self {
        case .sharp: a
        case .balanced: b
        case .small: c
        }
    }
}

/// Kemiripan isi dua teks (0...1) dari jumlah tiap huruf; urutan dan spasi boleh berbeda.
func textSimilarity(_ a: String, _ b: String) -> Double {
    func count(_ s: String) -> [Unicode.Scalar: Int] {
        s.precomposedStringWithCompatibilityMapping.unicodeScalars
            .filter { !$0.properties.isWhitespace }
            .reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }
    let x = count(a), y = count(b)
    let total = max(x.values.reduce(0, +), y.values.reduce(0, +))
    guard total > 0 else { return 1 }
    return Double(x.reduce(0) { $0 + min($1.value, y[$1.key] ?? 0) }) / Double(total)
}

enum Target: String, CaseIterable, Identifiable {
    case mp4, mov, mp3, m4a, wav, flac, jpg, png, heic, tiff, docx, rtf, txt, html, odt
    var id: String { rawValue }
    var label: String { rawValue.uppercased() }

    var group: MediaKind {
        switch self {
        case .mp4, .mov: .video
        case .mp3, .m4a, .wav, .flac: .audio
        case .jpg, .png, .heic, .tiff: .image
        case .docx, .rtf, .txt, .html, .odt: .document
        }
    }

    /// Jenis file sumber yang bisa diubah ke target ini.
    func accepts(_ kind: MediaKind) -> Bool {
        switch group {
        case .video: kind == .video
        case .audio: kind == .video || kind == .audio
        case .image: kind == .image
        case .document: kind == .document
        default: false
        }
    }

    static func grouped() -> [(MediaKind, [Target])] {
        [.video, .audio, .image, .document].map { k in (k, allCases.filter { $0.group == k }) }
    }
}

// MARK: - Info media & status pekerjaan

struct MediaInfo {
    var duration: Double = 0
    var width = 0
    var height = 0
    var videoKbps = 0
    var audioKbps = 0
    var totalKbps = 0
    var hasAudio = false
    var tenBit = false
}

enum JobState: Equatable {
    case waiting
    case running(Double)        // 0...1, atau -1 bila tidak diketahui
    case done(URL, Int64)
    case failed(String)
    case skipped(String)

    var isFinished: Bool {
        switch self {
        case .done, .failed, .skipped: true
        default: false
        }
    }
}

@Observable
final class Job: Identifiable {
    let id = UUID()
    let url: URL
    let kind: MediaKind
    let size: Int64
    let direct: Bool            // diseret langsung, bukan ditemukan di dalam folder
    var info: MediaInfo?
    var state: JobState = .waiting
    var trials: [Level: Int64] = [:]    // ukuran hasil percobaan sungguhan per tingkat

    init(url: URL, direct: Bool = true) {
        self.url = url
        self.direct = direct
        self.kind = MediaKind.of(url)
        self.size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
}

// MARK: - Format tampilan

enum Fmt {
    static func bytes(_ b: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
    }

    static func duration(_ s: Double) -> String {
        guard s > 0 else { return "" }
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
                         : String(format: "%d:%02d", t / 60, t % 60)
    }

    static func resolution(_ i: MediaInfo) -> String {
        let short = min(i.width, i.height)
        guard short > 0 else { return "" }
        switch short {
        case 2000...: return "4K"
        case 1400..<2000: return "1440p"
        case 1000..<1400: return "1080p"
        case 700..<1000: return "720p"
        default: return "\(short)p"
        }
    }
}
