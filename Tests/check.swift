// Pemeriksaan logika encode. Jalankan: swiftc -parse-as-library Sources/Models.swift Tests/check.swift -o /tmp/kcheck && /tmp/kcheck
import Foundation

@main
struct Check {
    static func main() {
        let uhd10 = MediaInfo(duration: 10, width: 3840, height: 2160, videoKbps: 190_000, audioKbps: 128,
                              totalKbps: 190_128, hasAudio: true, tenBit: true)
        let fhd8 = MediaInfo(duration: 10, width: 1920, height: 1080, videoKbps: 16_000, audioKbps: 128,
                             totalKbps: 16_128, hasAudio: true, tenBit: false)
        let preset = { (id: String) in Preset.all.first { $0.id == id }!.settings }

        // 4K Hemat: resolusi asli, mode kualitas q60, 10-bit tetap 10-bit
        let hemat = preset("4k-hemat").ffmpegArgs(uhd10)
        assert(!hemat.contains("-vf"), "4K Hemat tidak boleh memperkecil")
        assert(hemat.contains("main10") && hemat.contains("p010le"), "sumber 10-bit harus tetap 10-bit")
        assert(hemat.split(separator: "-q:v").count == 2 && hemat[hemat.firstIndex(of: "-q:v")! + 1] == "60")
        assert(preset("4k-hemat").ffmpegArgs(fhd8).contains("yuv420p"), "sumber 8-bit tetap 8-bit")

        // 1080p: 4K diperkecil dengan lanczos; video yang sudah 1080p tidak diskala dan memakai mode kualitas
        let p1080 = preset("1080p")
        assert(p1080.ffmpegArgs(uhd10).contains { $0.contains("flags=lanczos") })
        assert(!p1080.ffmpegArgs(fhd8).contains("-vf"), "1080p tidak diskala ulang")
        assert(!p1080.ffmpegArgs(fhd8).contains("-b:v"), "1080p memakai kualitas tetap, bukan bitrate tetap")

        // 4K Arsip memakai CRF x265
        let arsip = preset("4k-arsip").ffmpegArgs(uhd10)
        assert(arsip.contains("libx265") && arsip[arsip.firstIndex(of: "-crf")! + 1] == "18")

        // Kirim cepat: bitrate tidak melebihi sumber
        let kecil = MediaInfo(duration: 10, width: 1280, height: 720, videoKbps: 1_000, audioKbps: 96,
                              totalKbps: 1_096, hasAudio: true, tenBit: false)
        assert(preset("kirim").bitrateKbps(kecil) <= 1_000)

        // Perkiraan: lebih kecil dari sumber dan masuk akal (4K Hemat ~22% dari klip uji)
        let est = Double(preset("4k-hemat").estimateBytes(uhd10)!)
        let srcBytes = 10.0 * 190_128 * 1000 / 8
        assert(est < srcBytes && est > srcBytes * 0.15 && est < srcBytes * 0.3, "perkiraan 4K Hemat \(est / srcBytes)")
        assert(Double(p1080.estimateBytes(uhd10)!) < est, "1080p lebih kecil dari 4K Hemat")

        // Ganti codec mengembalikan kualitas ke nilai bawaan codec itu
        var s = EncodeSettings()
        s.codec = .av1
        assert(s.quality == Codec.av1.defaultQuality)

        // Antrean tersimpan bisa dibaca ulang
        let data = try! JSONEncoder().encode(s)
        assert(try! JSONDecoder().decode(EncodeSettings.self, from: data) == s)

        // Jalur kompres per jenis file
        let out = { (n: String, t: Bool) in
            let u = URL(fileURLWithPath: "/x/\(n)"); return Route.of(u).outputExt(for: u, transparent: t)
        }
        assert(out("a.MOV", false) == "mp4" && out("a.wav", false) == "m4a" && out("a.PDF", false) == "pdf")
        assert(out("a.HEIC", false) == "heic" && out("a.png", false) == "jpg" && out("a.png", true) == "webp")
        assert(out("a.docx", false) == "docx" && out("a.pptx", false) == "pptx")
        assert(out("a.txt", false) == "zip" && out("a.psd", false) == "zip")

        // Teks PDF yang rusak harus ketahuan; beda spasi dan ligatur tidak dianggap rusak
        assert(textSimilarity("efisien  sekali", "e\u{FB01}sien\nsekali") == 1)
        assert(textSimilarity("Media sosial Utrujah sedang tumbuh", "15=5F413F.F43FF4E5=1T5E5T=.") < 0.5)
        assert(textSimilarity("ada teks", "") == 0 && textSimilarity("", "") == 1)

        print("semua pemeriksaan lolos")
    }
}
