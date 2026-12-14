import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

/// Cara memperbaiki foto.
enum Enhance: String, CaseIterable, Identifiable {
    case clear, x2, x4
    var id: String { rawValue }

    var label: String {
        switch self {
        case .clear: "Perjelas"
        case .x2: "Perbesar 2x"
        case .x4: "Perbesar 4x"
        }
    }
    var detail: String {
        switch self {
        case .clear: "untuk foto buram, ukuran tetap"
        case .x2: "untuk dicetak lebih besar"
        case .x4: "untuk foto kecil atau potongan"
        }
    }
    /// Model Apple selalu memperbesar 4x. Untuk Perjelas, foto diperkecil dulu sebelum masuk model:
    /// langkah itu membuang piksel buramnya, lalu model menggambar ulang tepinya.
    var inputScale: Double { self == .clear ? 0.5 : 1 }
    var outputScale: Double { self == .clear ? 1 : self == .x2 ? 2 : 4 }

    static let maxOutputPixels = 120_000_000.0      // sekitar 480 MB memori saat disusun

    func tooBig(width: Int, height: Int) -> Bool {
        Double(width * height) * outputScale * outputScale > Self.maxOutputPixels
    }
}

/// Model super resolution milik Apple (macOS 26+, chip Apple). Diunduh sekali oleh macOS, lalu jalan tanpa internet.
enum Upscaler {
    static let tile = 512, overlap = 32       // 512 px paling cepat di M2 (0,34 dtk per petak); 768 px butuh 3 dtk

    enum Status { case unsupported, needsDownload, downloading, ready }

    @available(macOS 26.0, *)
    private static func config() -> VTSuperResolutionScalerConfiguration? {
        guard VTSuperResolutionScalerConfiguration.isSupported,
              VTSuperResolutionScalerConfiguration.supportedScaleFactors.contains(4) else { return nil }
        return VTSuperResolutionScalerConfiguration(
            frameWidth: tile, frameHeight: tile, scaleFactor: 4, inputType: .image, usePrecomputedFlow: false,
            qualityPrioritization: .normal, revision: VTSuperResolutionScalerConfiguration.defaultRevision)
    }

    static var status: Status {
        guard #available(macOS 26.0, *), let c = config() else { return .unsupported }
        return switch c.configurationModelStatus {
        case .ready: .ready
        case .downloading: .downloading
        default: .needsDownload
        }
    }

    static func download(progress: @escaping (Double) -> Void) async throws {
        guard #available(macOS 26.0, *), let c = config() else { throw WorkError("Mac ini belum mendukung") }
        let poll = Task {
            while !Task.isCancelled {
                progress(Double(c.configurationModelPercentageAvailable))
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        defer { poll.cancel() }
        try await c.downloadConfigurationModel()
    }

    static func run(_ src: URL, to out: URL, mode: Enhance) async throws {
        guard #available(macOS 26.0, *), let cfg = config() else {
            throw WorkError("Perjelas foto butuh macOS 26 dan chip Apple")
        }
        guard cfg.configurationModelStatus == .ready else { throw WorkError("Model perjelas foto belum diunduh") }
        guard let source = CGImageSourceCreateWithURL(src as CFURL, nil),
              let raw = CIImage(contentsOf: src, options: [.applyOrientationProperty: true]) else {
            throw WorkError("Gambar tidak bisa dibaca")
        }
        let full = raw.transformed(by: .init(translationX: -raw.extent.minX, y: -raw.extent.minY))
        if mode.tooBig(width: Int(full.extent.width), height: Int(full.extent.height)) {
            throw WorkError("Foto ini sudah terlalu besar untuk \(mode.label)")
        }
        let space = full.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CIContext(options: [.cacheIntermediates: false])

        let small = lanczos(full, mode.inputScale)
        let w = Int(small.extent.width), h = Int(small.extent.height)
        let fw = Int(full.extent.width * mode.outputScale), fh = Int(full.extent.height * mode.outputScale)
        guard w > 0, h > 0, let canvas = CGContext(
            data: nil, width: fw, height: fh, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw WorkError("Memori tidak cukup untuk foto ini") }
        canvas.interpolationQuality = .high

        let session = VTFrameProcessor()
        try session.startSession(configuration: cfg)
        defer { session.endSession() }
        // Tepi foto diulang keluar supaya petak di pinggir selalu penuh.
        let padded = small.clampedToExtent()
        let step = tile - overlap * 2
        let input = try buffer(tile, cfg.sourcePixelBufferAttributes)
        let output = try buffer(tile * 4, cfg.destinationPixelBufferAttributes)
        // Ukuran hasil per piksel masukan; dibulatkan terpisah supaya petak pas menutupi kanvas.
        let sx = Double(fw) / Double(w), sy = Double(fh) / Double(h)
        for y in stride(from: 0, to: h, by: step) {
            for x in stride(from: 0, to: w, by: step) {
                let rect = CGRect(x: x - overlap, y: y - overlap, width: tile, height: tile)
                ctx.render(padded.cropped(to: rect).transformed(by: .init(translationX: -rect.minX, y: -rect.minY)),
                           to: input, bounds: CGRect(x: 0, y: 0, width: tile, height: tile), colorSpace: space)
                guard let a = VTFrameProcessorFrame(buffer: input, presentationTimeStamp: .zero),
                      let b = VTFrameProcessorFrame(buffer: output, presentationTimeStamp: .zero),
                      let p = VTSuperResolutionScalerParameters(
                        sourceFrame: a, previousFrame: nil, previousOutputFrame: nil, opticalFlow: nil,
                        submissionMode: .random, destinationFrame: b) else { throw WorkError("Foto tidak bisa diproses") }
                try await session.process(parameters: p)
                // Hanya bagian tengah petak yang dipakai, jadi sambungan antarpetak tidak terlihat.
                let cw = min(step, w - x), ch = min(step, h - y)
                let core = CGRect(x: overlap * 4, y: overlap * 4, width: cw * 4, height: ch * 4)
                guard let img = ctx.createCGImage(CIImage(cvPixelBuffer: output, options: [.colorSpace: space]), from: core,
                                                  format: .RGBA8, colorSpace: space) else { throw WorkError("Foto tidak bisa diproses") }
                let x0 = (Double(x) * sx).rounded(), x1 = (Double(x + cw) * sx).rounded()
                let y0 = (Double(y) * sy).rounded(), y1 = (Double(y + ch) * sy).rounded()
                canvas.draw(img, in: CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
            }
        }

        guard let result = canvas.makeImage(),
              let type = UTType(filenameExtension: out.pathExtension),
              let dest = CGImageDestinationCreateWithURL(out as CFURL, type.identifier as CFString, 1, nil)
        else { throw WorkError("Hasil tidak bisa disimpan") }
        // EXIF ikut disalin; orientasi sudah diterapkan ke pikselnya.
        var props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        props[kCGImagePropertyOrientation] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            props[kCGImagePropertyTIFFDictionary] = tiff
        }
        props[kCGImageDestinationLossyCompressionQuality] = 0.92
        CGImageDestinationAddImage(dest, result, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw WorkError("Hasil tidak bisa disimpan") }
    }

    private static func lanczos(_ i: CIImage, _ s: Double) -> CIImage {
        guard s != 1 else { return i }
        let f = CIFilter.lanczosScaleTransform()
        f.inputImage = i.clampedToExtent(); f.scale = Float(s); f.aspectRatio = 1
        let size = CGRect(x: 0, y: 0, width: (i.extent.width * s).rounded(), height: (i.extent.height * s).rounded())
        return (f.outputImage ?? i).cropped(to: size)
    }

    private static func buffer(_ side: Int, _ attrs: [String: any Sendable]) throws -> CVPixelBuffer {
        var b: CVPixelBuffer?
        CVPixelBufferCreate(nil, side, side, kCVPixelFormatType_64RGBAHalf, attrs as CFDictionary, &b)
        guard let b else { throw WorkError("Memori tidak cukup untuk foto ini") }
        return b
    }
}
