import Foundation
import Security

/// Pengaturan AI (alamat API, model, kunci). SAMA PERSIS dengan Sortirin (sortirin/ai.py) supaya cukup diisi sekali:
///  - alamat + model (bukan rahasia): ~/Library/Application Support/Hengga AI/pengaturan.json
///  - kunci (rahasia): Keychain, layanan "Hengga AI", akun "kunci". Kalau Keychain gagal, kunci TIDAK disimpan.
/// Kunci tidak pernah ditampilkan utuh (hanya 4 huruf terakhir) dan tidak ditulis ke log.
/// Permintaan keluar tidak mengikuti pengalihan (redirect) supaya header Authorization tidak bocor ke alamat lain.
/// Catatan: app lain yang membuat item Keychain itu (mis. Sortirin) akan memicu satu kali pertanyaan macOS di app ini;
/// pilih "Always Allow". Setelah app dibangun ulang, pertanyaannya bisa muncul lagi karena tanda tangannya berganti.
enum AIConfig {
    struct Settings: Equatable {
        var baseURL = ""
        var model = ""
        var hasKey = false
        var keyTail = ""
        var ready: Bool { hasKey && !baseURL.isEmpty && !model.isEmpty }
    }

    struct TestResult {
        var ok: Bool
        var message: String
        var models: [String] = []
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ m: String) { errorDescription = m }
    }

    static let account = "kunci"
    /// Hanya untuk pengujian: mengganti nama layanan supaya tidak menyentuh pengaturan asli.
    static var service: String { ProcessInfo.processInfo.environment["HENGGA_AI_LAYANAN"] ?? "Hengga AI" }

    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(service, isDirectory: true)
    }
    static var file: URL { folder.appendingPathComponent("pengaturan.json") }

    // MARK: Keychain

    private static func keyQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    static func storedKey() -> String? {
        var q = keyQuery()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
              let s = String(data: d, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }

    private static func saveKey(_ key: String) throws {
        let data = Data(key.utf8)
        let status = SecItemUpdate(keyQuery() as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = keyQuery()
            q[kSecValueData as String] = data
            let add = SecItemAdd(q as CFDictionary, nil)
            if add != errSecSuccess { throw Failure("Kunci tidak bisa disimpan di Keychain (kode \(add)).") }
        } else if status != errSecSuccess {
            throw Failure("Kunci tidak bisa disimpan di Keychain (kode \(status)).")
        }
    }

    static func deleteKey() {
        SecItemDelete(keyQuery() as CFDictionary)
    }

    // MARK: Validasi (sama dengan ai.py)

    static func cleanURL(_ raw: String) throws -> String {
        var u = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while u.hasSuffix("/") { u.removeLast() }
        for tail in ["/chat/completions", "/models", "/messages"] where u.hasSuffix(tail) {
            u = String(u.dropLast(tail.count))
            while u.hasSuffix("/") { u.removeLast() }
        }
        guard !u.isEmpty, u.count <= 300, u.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let c = URLComponents(string: u), let host = c.host, !host.isEmpty, let scheme = c.scheme?.lowercased()
        else { throw Failure("Alamat API harus lengkap, misalnya https://contoh.com/v1") }
        if c.user != nil || c.password != nil {
            throw Failure("Alamat tidak boleh memuat nama pengguna atau kata sandi. Kunci diisi di kolom Kunci API.")
        }
        if c.query != nil || c.fragment != nil { throw Failure("Alamat tidak boleh memakai tanda ? atau #.") }
        let local = ["localhost", "127.0.0.1", "::1"].contains(host)
        guard scheme == "https" || (scheme == "http" && local) else {
            throw Failure("Alamat API harus diawali https:// (http:// hanya boleh untuk komputer ini sendiri).")
        }
        return u
    }

    static func cleanModel(_ raw: String) throws -> String {
        let m = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_.:/@+-"))
        if !m.isEmpty, m.count > 100 || m.unicodeScalars.contains(where: { !ok.contains($0) }) {
            throw Failure("Nama model hanya boleh huruf, angka, dan . _ - : / @ +, maksimal 100 karakter.")
        }
        return m
    }

    static func cleanKey(_ raw: String) throws -> String? {
        let k = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if k.isEmpty { return nil }
        if k.rangeOfCharacter(from: .whitespacesAndNewlines) != nil || k.count > 500 || k.unicodeScalars.contains(where: { $0.value < 32 }) {
            throw Failure("Kunci API tidak valid: tidak boleh ada spasi atau karakter aneh.")
        }
        return k
    }

    // MARK: Muat & simpan

    static func load() -> Settings {
        var s = Settings()
        if let data = try? Data(contentsOf: file),
           let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            s.baseURL = d["base_url"] as? String ?? ""
            s.model = d["model"] as? String ?? ""
        }
        if let k = storedKey() {
            s.hasKey = true
            s.keyTail = k.count >= 8 ? "••••" + k.suffix(4) : "••••"
        }
        return s
    }

    /// `key` kosong = pertahankan kunci yang sudah ada.
    @discardableResult
    static func save(baseURL: String, model: String, key: String) throws -> Settings {
        let url = try cleanURL(baseURL), model = try cleanModel(model), key = try cleanKey(key)
        if let key { try saveKey(key) }     // kunci dulu: kalau gagal, pengaturan lama tidak berubah
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let data = try JSONSerialization.data(withJSONObject: ["base_url": url, "model": model],
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return load()
    }

    // MARK: Tes koneksi

    /// Pertama minta daftar model (tidak memakai kuota); kalau alamat itu tidak punya daftar model,
    /// kirim satu pesan sangat pendek (memakai sedikit kuota).
    static func test(baseURL: String, model: String, key: String) async throws -> TestResult {
        let url = try cleanURL(baseURL), model = try cleanModel(model)
        guard let key = try cleanKey(key) ?? storedKey() else { throw Failure("Isi kunci API dulu.") }
        let start = Date()
        let ms = { Int(Date().timeIntervalSince(start) * 1000) }

        var (status, json) = try await request(url + "/models", key: key)
        if status == 401 || status == 403 { return .init(ok: false, message: "Kunci ditolak (\(status)). Periksa kunci API-nya.") }
        if (300..<400).contains(status) { return .init(ok: false, message: "Alamat itu mengalihkan ke tempat lain. Pakai alamat tujuan akhirnya.") }
        if status >= 500 { return .init(ok: false, message: "Server API bermasalah (\(status)). Coba lagi nanti.") }
        if status == 200, let list = (json as? [String: Any])?["data"] as? [[String: Any]] {
            let ids = Array(list.compactMap { $0["id"] as? String }.prefix(200))
            var msg = "Terhubung (\(ms()) md). \(ids.count) model ditemukan."
            if !model.isEmpty, !ids.contains(model) { msg += " Model \"\(model)\" tidak ada di daftar itu." }
            return .init(ok: true, message: msg, models: ids)
        }
        guard !model.isEmpty else {
            return .init(ok: false, message: "Alamat terjangkau, tapi tidak punya daftar model. Isi nama model, lalu tes lagi.")
        }
        (status, json) = try await request(url + "/chat/completions", key: key, body: [
            "model": model, "max_tokens": 5, "messages": [["role": "user", "content": "Balas satu kata: ok"]]])
        if status == 401 || status == 403 { return .init(ok: false, message: "Kunci ditolak (\(status)). Periksa kunci API-nya.") }
        if status == 200, let c = (json as? [String: Any])?["choices"] as? [Any], !c.isEmpty {
            return .init(ok: true, message: "Terhubung (\(ms()) md) lewat satu pesan pendek, memakai sedikit kuota.")
        }
        return .init(ok: false, message: "Alamat tidak menjawab seperti API yang dikenal (kode \(status)). Periksa alamat dan nama model.")
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse,
                        newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func request(_ url: String, key: String, body: [String: Any]? = nil) async throws -> (Int, Any?) {
        guard let u = URL(string: url) else { throw Failure("Alamat API tidak valid.") }
        var r = URLRequest(url: u, timeoutInterval: 20)
        r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("Kompresin/1.0", forHTTPHeaderField: "User-Agent")
        if let body {
            r.httpMethod = "POST"
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, resp) = try await session.data(for: r)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return (status, try? JSONSerialization.jsonObject(with: data.prefix(2_000_000)))
        } catch let e as URLError where e.code == .timedOut {
            throw Failure("Tidak ada balasan dalam 20 detik.")
        } catch let e as URLError {
            throw Failure("Tidak bisa terhubung ke alamat itu: \(e.localizedDescription)")
        }
    }
}
