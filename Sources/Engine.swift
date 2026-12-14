import AppKit
import Foundation

// MARK: - Alat bantu lokal

enum Tools {
    static func find(_ name: String) -> String? {
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("bin/\(name)").path
        let candidates = (bundled.map { [$0] } ?? []) + ["/opt/homebrew/bin/", "/usr/local/bin/", "/usr/bin/"].map { $0 + name }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    static let ffmpeg = find("ffmpeg")
    static let ffprobe = find("ffprobe")
    static let gs = find("gs")
    static let sips = "/usr/bin/sips"
    static let textutil = "/usr/bin/textutil"
}

/// Menjalankan program dan mengembalikan stdout (untuk keluaran kecil seperti ffprobe).
func runCapture(_ exe: String, _ args: [String]) async -> String? {
    await withCheckedContinuation { cont in
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { cont.resume(returning: nil); return }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            cont.resume(returning: p.terminationStatus == 0 ? String(data: data, encoding: .utf8) : nil)
        }
    }
}

func probe(_ url: URL) async -> MediaInfo? {
    guard let fp = Tools.ffprobe,
          let json = await runCapture(fp, ["-v", "error", "-show_entries",
                                           "format=duration,bit_rate:stream=codec_type,width,height,bit_rate,pix_fmt",
                                           "-of", "json", url.path]),
          let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
    else { return nil }

    var info = MediaInfo()
    if let f = obj["format"] as? [String: Any] {
        info.duration = Double(f["duration"] as? String ?? "") ?? 0
        info.totalKbps = (Int(f["bit_rate"] as? String ?? "") ?? 0) / 1000
    }
    for s in obj["streams"] as? [[String: Any]] ?? [] {
        let kbps = (Int(s["bit_rate"] as? String ?? "") ?? 0) / 1000
        switch s["codec_type"] as? String {
        case "video" where info.width == 0:
            info.width = s["width"] as? Int ?? 0
            info.height = s["height"] as? Int ?? 0
            info.videoKbps = kbps
            info.tenBit = (s["pix_fmt"] as? String ?? "").contains("10")
        case "audio" where !info.hasAudio:
            info.hasAudio = true
            info.audioKbps = kbps
        default: break
        }
    }
    return info
}

/// Menjalankan satu proses konversi; progres dibaca dari `-progress pipe:1` milik ffmpeg.
final class Runner {
    private var process: Process?
    private(set) var cancelled = false
    private var paused = false

    func reset() { cancelled = false; paused = false }

    /// Jeda di tengah file (SIGSTOP); file yang dimulai saat jeda langsung ikut dijeda.
    func pause() { paused = true; process?.suspend() }
    func resume() { paused = false; process?.resume() }

    func cancel() {
        cancelled = true
        paused = false
        process?.resume()       // proses yang dijeda tidak menerima SIGTERM sebelum dilanjutkan
        process?.terminate()
    }

    func run(_ exe: String, _ args: [String], duration: Double,
             progress: @escaping (Double) -> Void) async -> (ok: Bool, error: String) {
        await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            p.standardInput = FileHandle.nullDevice

            var errText = ""
            let lock = NSLock()
            out.fileHandleForReading.readabilityHandler = { h in
                guard duration > 0, let s = String(data: h.availableData, encoding: .utf8) else { return }
                for line in s.split(separator: "\n") where line.hasPrefix("out_time_us=") {
                    if let us = Double(line.dropFirst("out_time_us=".count)) {
                        progress(min(max(us / 1_000_000 / duration, 0), 1))
                    }
                }
            }
            err.fileHandleForReading.readabilityHandler = { h in
                if let s = String(data: h.availableData, encoding: .utf8) {
                    lock.lock(); errText = String((errText + s).suffix(600)); lock.unlock()
                }
            }
            p.terminationHandler = { p in
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                lock.lock(); let e = errText; lock.unlock()
                cont.resume(returning: (p.terminationStatus == 0, e.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            do {
                try p.run()
                self.process = p
                if paused { p.suspend() }
            } catch {
                cont.resume(returning: (false, error.localizedDescription))
            }
        }
    }
}

// MARK: - Antrean tersimpan (untuk melanjutkan setelah app ditutup)

struct SavedQueue: Codable {
    var mode: String
    var target: String
    var settings: EncodeSettings
    var level: String?          // kosong pada antrean dari versi 1.0
    var enhance: String?
    var output: String?
    var paths: [String]
}

// MARK: - Model aplikasi

@MainActor
@Observable
final class AppModel {
    var jobs: [Job] = []
    var mode: Mode = .compress
    var settings = Preset.recommended.settings
    var level: Level = .balanced { didSet { if level != oldValue { reopen { $0.kind != .video } } } }
    var enhance: Enhance = .clear { didSet { if enhance != oldValue { reopen { _ in true } } } }
    var target: Target = .mp3
    var trashOriginals = false
    var outputFolder: URL?
    var isRunning = false
    var isPaused = false
    var currentName: String?
    @ObservationIgnored private var currentTmp: URL?   // dihapus saat dibatalkan, termasuk saat app ditutup
    var savedQueue: SavedQueue?

    // Status tampilan kecil (disimpan di sini karena @State tidak tersedia tanpa Xcode)
    var dropTargeted = false
    var confirmTrash = false
    var showAI = false
    var showManual = false
    let ai = AISettingsModel()
    let pdf = PdfEditor()

    // Model perjelas foto milik Apple
    var upscaler = Upscaler.Status.unsupported
    var downloadProgress: Double?
    var downloadError: String?

    func refreshUpscaler() { upscaler = Upscaler.status }

    func downloadUpscaler() {
        guard downloadProgress == nil else { return }
        downloadProgress = 0
        downloadError = nil
        Task {
            do { try await Upscaler.download { p in Task { @MainActor in if self.downloadProgress != nil { self.downloadProgress = p } } } }
            catch { downloadError = "Model gagal diunduh: \(error.localizedDescription)" }
            downloadProgress = nil
            refreshUpscaler()
        }
    }

    private let runner = Runner()
    private static let marker = "(Kompresin)"
    private static let queueFile = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Kompresin/antrean.json")

    init() {
        if let data = try? Data(contentsOf: Self.queueFile),
           var q = try? JSONDecoder().decode(SavedQueue.self, from: data) {
            q.paths = q.paths.filter { FileManager.default.fileExists(atPath: $0) }
            savedQueue = q.paths.isEmpty ? nil : q
        }
    }

    /// Menyimpan file yang belum selesai; dihapus bila semuanya sudah beres.
    private func saveQueue() {
        let pending = jobs.filter { !$0.state.isFinished && skipReason($0) == nil }.map(\.url.path)
        guard !pending.isEmpty else { try? FileManager.default.removeItem(at: Self.queueFile); return }
        let q = SavedQueue(mode: mode.rawValue, target: target.rawValue, settings: settings,
                           level: level.rawValue, enhance: enhance.rawValue, output: outputFolder?.path, paths: pending)
        try? FileManager.default.createDirectory(at: Self.queueFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(q).write(to: Self.queueFile)
    }

    func resumeSaved() {
        guard let q = savedQueue else { return }
        mode = Mode(rawValue: q.mode) ?? .compress
        target = Target(rawValue: q.target) ?? target
        settings = q.settings
        level = q.level.flatMap(Level.init) ?? level
        outputFolder = q.output.map { URL(fileURLWithPath: $0) }
        savedQueue = nil
        if let e = q.enhance.flatMap(Enhance.init) { enhance = e }
        refreshUpscaler()
        add(q.paths.map { URL(fileURLWithPath: $0) })
        Task { await start() }
    }

    /// Pilihan berganti: file yang sudah selesai boleh diproses lagi, selama file aslinya masih ada.
    private func reopen(_ which: (Job) -> Bool) {
        guard !isRunning else { return }
        for job in jobs where job.state.isFinished && which(job) && FileManager.default.fileExists(atPath: job.url.path) {
            job.state = .waiting
        }
    }

    func modeChanged() {
        reopen { _ in true }
        if mode == .enhance { refreshUpscaler() }
        if mode == .compress { runTrials() } else { stopTrials() }
    }

    func togglePause() {
        guard isRunning else { return }
        if isPaused { runner.resume() } else { runner.pause() }
        isPaused.toggle()
    }

    // MARK: Menambah file

    func add(_ urls: [URL]) {
        if mode == .pdf { pdf.add(urls); return }
        guard !isRunning else { return }
        var known = Set(jobs.map { $0.url.standardizedFileURL.path })
        var fresh: [Job] = []
        for url in urls {
            for file in Self.expand(url) where !known.contains(file.standardizedFileURL.path) {
                let job = Job(url: file, direct: file == url)
                guard job.kind != .other || job.direct else { continue }
                known.insert(file.standardizedFileURL.path)
                fresh.append(job)
            }
        }
        jobs.append(contentsOf: fresh)
        Task {
            for job in fresh where job.kind == .video || job.kind == .audio {
                job.info = await probe(job.url)
            }
            runTrials()
        }
    }

    /// Folder dibaca sampai ke subfolder; file tersembunyi dan file sementara dilewati.
    static func expand(_ url: URL) -> [URL] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return [] }
        guard isDir.boolValue else { return [url] }
        let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey],
                                               options: [.skipsHiddenFiles, .skipsPackageDescendants])
        var files: [URL] = []
        while let f = e?.nextObject() as? URL {
            if (try? f.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
               !f.lastPathComponent.contains(".part.") {
                files.append(f)
            }
        }
        return files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    func remove(_ job: Job) {
        guard !isRunning else { return }
        jobs.removeAll { $0.id == job.id }
        runTrials()
    }

    func clear() {
        guard !isRunning else { return }
        stopTrials()
        jobs.removeAll()
        savedQueue = nil
        try? FileManager.default.removeItem(at: Self.queueFile)
    }

    // MARK: Perkiraan

    private func videoKbps(_ i: MediaInfo, cap: Int) -> Int {
        let src = i.videoKbps > 0 ? i.videoKbps : max(i.totalKbps - i.audioKbps, 0)
        guard src > 0 else { return cap }
        return min(cap, max(400, Int(Double(src) * 0.85)))   // tidak pernah lebih besar dari sumbernya
    }

    /// Alasan sebuah file tidak akan diproses pada pilihan sekarang, atau nil bila akan diproses.
    func skipReason(_ job: Job) -> String? {
        switch mode {
        case .compress:
            if job.url.lastPathComponent.contains(Self.marker) { return "Sudah hasil Kompresin" }
            let ext = job.url.pathExtension.lowercased()
            switch Route.of(job.url) {
            case .image where ["webp", "gif"].contains(ext): return "\(ext.uppercased()) tidak dikompres"
            case .pdf where Tools.gs == nil: return "Kompres PDF butuh Mac dengan chip Apple"
            case .zip where MediaKind.archiveExts.contains(ext): return "Sudah berupa arsip"
            case .zip where !job.direct: return "Seret filenya langsung untuk dijadikan ZIP"
            default: break
            }
            if job.kind == .video || job.kind == .audio, let est = estimate(job), est >= Int64(Double(job.size) * 0.9) { return "Sudah efisien" }
        case .convert:
            if !target.accepts(job.kind) { return "Tidak bisa ke \(target.label)" }
            if job.url.pathExtension.lowercased() == target.rawValue,
               target.group != .audio && target.group != .video { return "Sudah \(target.label)" }
            if target.group == .audio, job.kind == .video, job.info?.hasAudio == false { return "Tidak ada suara" }
        case .enhance:
            if job.kind != .image { return "Bukan foto" }
        case .pdf:
            return nil
        }
        return nil
    }

    func estimate(_ job: Job) -> Int64? {
        switch mode {
        case .compress: return estimate(job, settings: settings, level: level)
        case .enhance, .pdf: return nil
        case .convert:
            guard let i = job.info, i.duration > 0, target.accepts(job.kind) else { return nil }
            let kbps: Int
            switch target {
            case .mp4, .mov: kbps = videoKbps(i, cap: 12000) + (i.hasAudio ? 160 : 0)
            case .mp3, .m4a: kbps = 192
            case .wav: kbps = 1411
            case .flac: kbps = 850
            default: return nil
            }
            return Int64(i.duration * Double(kbps) * 1000 / 8 * 1.02)
        }
    }

    private func estimate(_ job: Job, settings: EncodeSettings, level: Level) -> Int64? {
        switch job.kind {
        case .video: return job.info.flatMap(settings.estimateBytes)
        case .audio:
            guard let i = job.info, i.duration > 0 else { return nil }
            return Int64(i.duration * Double(level.audioKbps) * 1000 / 8 * 1.02)
        default:
            if let t = job.trials[level] { return t }
            // Belum dicoba sendiri: pakai rata-rata penghematan file sejenis yang sudah dicoba.
            let ext = job.url.pathExtension.lowercased()
            var before: Int64 = 0, after: Int64 = 0
            for j in jobs where j.url.pathExtension.lowercased() == ext {
                if let t = j.trials[level] { before += j.size; after += t }
            }
            return before > 0 ? Int64(Double(job.size) * Double(after) / Double(before)) : nil
        }
    }

    /// Jumlah sebelum dan perkiraan sesudah untuk kelompok video atau non-video pada satu pilihan.
    func forecast(video: Bool, settings: EncodeSettings? = nil, level: Level? = nil) -> (before: Int64, after: Int64)? {
        let list = jobs.filter { ($0.kind == .video) == video && skipReason($0) == nil }
        let ests = list.map { estimate($0, settings: settings ?? self.settings, level: level ?? self.level) }
        guard !list.isEmpty, !ests.contains(where: { $0 == nil }) else { return nil }
        return (list.reduce(0) { $0 + $1.size }, ests.reduce(0) { $0 + $1! })
    }

    // MARK: Percobaan untuk perkiraan

    @ObservationIgnored private var trialTask: Task<Void, Never>?
    @ObservationIgnored private var trialRunner = Runner()
    var isTrying = false

    private func stopTrials() {
        trialTask?.cancel()
        trialRunner.cancel()
        isTrying = false
    }

    /// Foto, PDF, dan dokumen tidak bisa ditebak dari ukurannya, jadi beberapa contoh benar-benar dikompres
    /// ke folder sementara pada ketiga tingkat.
    /// ponytail: paling banyak 5 contoh per format dan file di atas 300 MB dilewati; naikkan bila perkiraan meleset.
    private func runTrials() {
        stopTrials()
        guard !isRunning, mode == .compress else { return }
        let groups = Dictionary(grouping: jobs.filter {
            $0.kind != .video && $0.kind != .audio && !$0.state.isFinished && $0.size <= 300_000_000 && skipReason($0) == nil
        }) { $0.url.pathExtension.lowercased() }
        let samples = groups.values.flatMap { g in
            g.count <= 5 ? g : (0..<5).map { g[$0 * (g.count - 1) / 4] }     // tersebar dari awal sampai akhir daftar
        }
        guard samples.contains(where: { $0.trials.count < Level.allCases.count }) else { return }
        let runner = Runner()
        trialRunner = runner
        isTrying = true
        trialTask = Task {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kompresin-coba-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            for level in [self.level] + Level.allCases.filter({ $0 != self.level }) {
                for job in samples where job.trials[level] == nil {
                    let size = await trial(job, level, dir, runner)
                    if Task.isCancelled { return }
                    job.trials[level] = size
                }
            }
            isTrying = false
        }
    }

    /// Ukuran hasil percobaan; sama dengan ukuran asli bila hasilnya nanti akan dibuang.
    private func trial(_ job: Job, _ level: Level, _ dir: URL, _ runner: Runner) async -> Int64 {
        let src = job.url, route = Route.of(src)
        let (blocked, transparent) = await Task.detached {
            (Inspect.blocker(src, route), route == .image && Inspect.isTransparent(src))
        }.value
        guard blocked == nil else { return job.size }
        let tmp = dir.appendingPathComponent("\(UUID().uuidString).\(route.outputExt(for: src, transparent: transparent))")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let (exe, args) = compressCommand(job, to: tmp, level: level),
              await runner.run(exe, args, duration: 0, progress: { _ in }).ok else { return job.size }
        let size = fileSize(tmp)
        guard size > 0, size < Int64(Double(job.size) * 0.9),
              await Task.detached(operation: { Inspect.problem(src, tmp, route) }).value == nil else { return job.size }
        return size
    }

    var summary: (count: Int, before: Int64, after: Int64?) {
        let active = jobs.filter { skipReason($0) == nil }
        let before = active.reduce(Int64(0)) { $0 + $1.size }
        let ests = active.map(estimate)
        let after: Int64? = ests.contains(where: { $0 == nil }) || active.isEmpty
            ? nil : ests.reduce(Int64(0)) { $0 + ($1 ?? 0) }
        return (active.count, before, after)
    }

    var processedCount: Int { jobs.filter { $0.state.isFinished }.count }

    /// Total hasil nyata dari file yang sudah selesai (nil bila belum ada yang selesai).
    var doneTotals: (count: Int, before: Int64, after: Int64)? {
        var n = 0, before: Int64 = 0, after: Int64 = 0
        for job in jobs { if case .done(_, let size) = job.state { n += 1; before += job.size; after += size } }
        return n > 0 ? (n, before, after) : nil
    }

    // MARK: Memproses

    func cancel() {
        runner.cancel()
        stopTrials()
        isPaused = false
        if let t = currentTmp { try? FileManager.default.removeItem(at: t) }
    }

    func start() async {
        guard !isRunning else { return }
        stopTrials()
        isRunning = true
        runner.reset()
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "Kompresin sedang memproses")
        defer {
            ProcessInfo.processInfo.endActivity(activity)
            isRunning = false
            isPaused = false
            currentName = nil
        }

        for job in jobs where job.state == .skipped("Dibatalkan") { job.state = .waiting }
        savedQueue = nil
        saveQueue()
        for job in jobs where !job.state.isFinished {
            if runner.cancelled { break }
            if let reason = skipReason(job) { job.state = .skipped(reason); saveQueue(); continue }
            if job.info == nil, job.kind == .video || job.kind == .audio { job.info = await probe(job.url) }
            currentName = job.url.lastPathComponent
            await process(job)
            if !runner.cancelled { saveQueue() }   // saat dibatalkan, antrean terakhir tetap tersimpan untuk dilanjutkan
        }
        for job in jobs where job.state == .waiting { job.state = .skipped("Dibatalkan") }
        if !runner.cancelled { saveQueue() }
        NSSound(named: "Glass")?.play()
    }

    /// Nama hasil. Hasil kompres lama dari file yang sama (tanggalnya disalin dari asli) dipakai ulang namanya,
    /// sedangkan file lain yang kebetulan bernama sama tidak pernah ditimpa.
    private func outputURL(for job: Job, ext: String) -> URL {
        let folder = outputFolder ?? job.url.deletingLastPathComponent()
        let sameExt = job.url.pathExtension.lowercased() == ext
        var stem = job.url.deletingPathExtension().lastPathComponent
        if mode == .compress {
            // foto.png → "foto.png (Kompresin).jpg", supaya tidak bentrok dengan hasil dari foto.jpg
            if !sameExt, job.kind != .video { stem = job.url.lastPathComponent }
            stem += " \(Self.marker)"
        } else if mode == .enhance {
            stem += " (\(enhance.label))"
        } else if sameExt {
            stem += " \(Self.marker)"
        }
        var url = folder.appendingPathComponent("\(stem).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path), !(mode == .compress && sameDate(job.url, url)) {
            url = folder.appendingPathComponent("\(stem) \(n).\(ext)")
            n += 1
        }
        return url
    }

    private func sameDate(_ a: URL, _ b: URL) -> Bool {
        let d = [a, b].map { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date }
        guard let x = d[0], let y = d[1] else { return false }
        return abs(x.timeIntervalSince(y)) <= 2     // exFAT membulatkan ke 2 detik
    }

    private static let selfPath = Bundle.main.executablePath ?? CommandLine.arguments[0]

    private static func ffmpegInput(_ url: URL) -> [String] {
        ["-nostdin", "-v", "error", "-y", "-progress", "pipe:1", "-nostats", "-i", url.path]
    }

    /// Perintah kompres satu file; dipakai untuk hasil sungguhan maupun percobaan perkiraan.
    private func compressCommand(_ job: Job, to tmp: URL, level: Level) -> (String, [String])? {
        let src = job.url, route = Route.of(src), ff = Self.ffmpegInput(src)
        switch route {
        case .video:
            return Tools.ffmpeg.map { ($0, ff + settings.ffmpegArgs(job.info ?? MediaInfo()) + [tmp.path]) }
        case .audio:
            return Tools.ffmpeg.map { ($0, ff + ["-vn", "-map", "0:a:0", "-c:a", "aac", "-b:a", "\(level.audioKbps)k",
                                                 "-map_metadata", "0", "-movflags", "+faststart", tmp.path]) }
        case .image where tmp.pathExtension == "webp":      // ImageIO tidak bisa menulis WebP
            let m = level.photoMaxPixel
            return Tools.ffmpeg.map { ($0, ff
                + (m > 0 ? ["-vf", "scale='min(\(m),iw)':'min(\(m),ih)':force_original_aspect_ratio=decrease:flags=lanczos"] : [])
                + ["-frames:v", "1", "-c:v", "libwebp", "-quality", "\(Int(level.photoQuality * 100))", tmp.path]) }
        case .image, .office:
            return (Self.selfPath, ["--kerja", route == .image ? "foto" : "office", src.path, tmp.path, level.rawValue])
        case .pdf:
            return Tools.gs.map { (Ghostscript.sandbox, Ghostscript.args(gs: $0, src: src, out: tmp, level: level)) }
        case .zip:
            return ("/usr/bin/zip", ["-q", "-j", tmp.path, src.path])
        }
    }

    private func process(_ job: Job) async {
        let src = job.url, route = Route.of(src)
        var ext = target.rawValue
        if mode == .compress {
            job.state = .running(-1)
            let (blocked, transparent) = await Task.detached {
                (Inspect.blocker(src, route), route == .image && Inspect.isTransparent(src))
            }.value
            if runner.cancelled { job.state = .skipped("Dibatalkan"); return }
            if let blocked { job.state = .skipped(blocked); return }
            ext = route.outputExt(for: src, transparent: transparent)
        } else if mode == .enhance {
            job.state = .running(-1)
            let how = enhance
            if let b = await Task.detached(operation: { Inspect.enhanceBlocker(src, how) }).value { job.state = .skipped(b); return }
            let e = src.pathExtension.lowercased()
            ext = ["jpg", "jpeg", "png", "heic"].contains(e) ? e : "jpg"
        }
        let out = outputURL(for: job, ext: ext)
        // Video yang sudah selesai di sesi sebelumnya tidak diulang; file lain cepat, jadi dibuat baru dengan tingkat sekarang.
        if mode == .compress, route == .video, fileSize(out) > 0 { job.state = .done(out, fileSize(out)); return }
        let tmp = out.deletingPathExtension().appendingPathExtension("part.\(ext)")
        try? FileManager.default.removeItem(at: tmp)
        let duration = job.info?.duration ?? 0
        let ff = Self.ffmpegInput(src)

        var exe: String
        var args: [String]
        switch (mode, target.group) {
        case (.compress, _):
            guard let c = compressCommand(job, to: tmp, level: level) else { job.state = .failed("Alat kompres tidak ditemukan"); return }
            (exe, args) = c
        case (.enhance, _), (.pdf, _):
            exe = Self.selfPath
            args = ["--kerja", "perjelas", src.path, tmp.path, enhance.rawValue]
        case (.convert, .video):
            guard let f = Tools.ffmpeg else { job.state = .failed("ffmpeg tidak ditemukan"); return }
            exe = f
            args = ff + ["-map", "0:v:0", "-map", "0:a:0?", "-c:v", "h264_videotoolbox",
                         "-b:v", "\(videoKbps(job.info ?? MediaInfo(), cap: 12000))k",
                         "-c:a", "aac", "-b:a", "160k", "-map_metadata", "0"]
                + (target == .mp4 ? ["-movflags", "+faststart"] : []) + [tmp.path]
        case (.convert, .audio):
            guard let f = Tools.ffmpeg else { job.state = .failed("ffmpeg tidak ditemukan"); return }
            let codec: [String] = switch target {
            case .mp3: ["-c:a", "libmp3lame", "-b:a", "192k"]
            case .m4a: ["-c:a", "aac", "-b:a", "192k"]
            case .wav: ["-c:a", "pcm_s16le"]
            default: ["-c:a", "flac"]
            }
            exe = f
            args = ff + ["-vn", "-map", "0:a:0"] + codec + ["-map_metadata", "0", tmp.path]
        case (.convert, .image):
            let fmt = target == .jpg ? "jpeg" : target.rawValue
            exe = Tools.sips
            args = ["-s", "format", fmt] + (target == .jpg ? ["-s", "formatOptions", "90"] : [])
                + [job.url.path, "--out", tmp.path]
        default:
            exe = Tools.textutil
            args = ["-convert", target.rawValue, job.url.path, "-output", tmp.path]
        }

        job.state = .running(duration > 0 && exe == Tools.ffmpeg ? 0 : -1)
        currentTmp = tmp
        let result = await runner.run(exe, args, duration: duration) { p in
            Task { @MainActor in
                if case .running = job.state { job.state = .running(p) }
            }
        }
        currentTmp = nil

        guard result.ok, FileManager.default.fileExists(atPath: tmp.path) else {
            try? FileManager.default.removeItem(at: tmp)
            if runner.cancelled { job.state = .skipped("Dibatalkan"); return }
            let msg = result.error.split(separator: "\n").last.map(String.init) ?? ""
            job.state = result.ok && !msg.isEmpty ? .skipped(msg) : .failed(msg.isEmpty ? "Gagal diproses" : msg)
            return
        }

        if mode == .compress {
            // Hasil yang tidak lebih kecil atau isinya berubah tidak ada gunanya: buang, pakai file asli.
            var reason: String?
            if fileSize(tmp) >= Int64(Double(job.size) * 0.9) {
                reason = "Hasil tidak lebih kecil, file asli dipertahankan"
            } else if let p = await Task.detached(operation: { Inspect.problem(src, tmp, route) }).value {
                reason = "\(p), file asli dipertahankan"
            }
            if let reason {
                try? FileManager.default.removeItem(at: tmp)
                job.state = .skipped(reason)
                return
            }
        }

        var final = out
        do {
            if FileManager.default.fileExists(atPath: out.path) { _ = try FileManager.default.replaceItemAt(out, withItemAt: tmp) }
            else { try FileManager.default.moveItem(at: tmp, to: out) }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            job.state = .failed("Tidak bisa menyimpan hasil")
            return
        }
        copyDates(from: job.url, to: out)

        if mode == .compress, trashOriginals, await durationIntact(job, out) {
            // Asli dipindah ke Sampah (bisa dipulihkan), lalu hasil memakai nama aslinya bila tidak bentrok.
            if (try? FileManager.default.trashItem(at: job.url, resultingItemURL: nil)) != nil {
                let clean = out.deletingLastPathComponent()
                    .appendingPathComponent(job.url.deletingPathExtension().lastPathComponent + ".\(ext)")
                if !FileManager.default.fileExists(atPath: clean.path),
                   (try? FileManager.default.moveItem(at: out, to: clean)) != nil {
                    final = clean
                }
            }
        }
        job.state = .done(final, fileSize(final))
    }

    /// Khusus video dan audio; jenis lain sudah diperiksa Inspect.problem.
    private func durationIntact(_ job: Job, _ out: URL) async -> Bool {
        guard job.kind == .video || job.kind == .audio else { return true }
        guard let a = job.info?.duration, a > 0, let b = await probe(out)?.duration else { return false }
        return abs(a - b) <= max(1.0, a * 0.01)
    }

    private func copyDates(from src: URL, to dst: URL) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: src.path) else { return }
        var keep: [FileAttributeKey: Any] = [:]
        keep[.creationDate] = attrs[.creationDate]
        keep[.modificationDate] = attrs[.modificationDate]
        try? FileManager.default.setAttributes(keep, ofItemAtPath: dst.path)
    }
}
