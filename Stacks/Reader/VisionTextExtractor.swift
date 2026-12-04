import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Vision

/// On-device text extraction for image-only emails and image/PDF attachments using Apple's
/// `Vision` OCR (`VNRecognizeTextRequest`) and `PDFKit`.
///
/// Privacy rule: `extractText(fromHTML:)` only reads `data:image/...` URIs already embedded in
/// the HTML (either delivered inline by Resend or already fetched privately via `PrivateImageLoader`).
/// It never contacts remote URLs.
nonisolated enum VisionTextExtractor {
    private final class CachedText: Sendable {
        let text: String
        init(_ text: String) { self.text = text }
    }

    nonisolated(unsafe) private static let htmlCache: NSCache<NSString, CachedText> = {
        let cache = NSCache<NSString, CachedText>()
        cache.countLimit = 120
        return cache
    }()

    private static let supportedExtensions: Set<String> = [
        "pdf", "png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "tif", "tiff", "bmp",
    ]

    static func supportsOCR(filename: String?) -> Bool {
        guard let filename, !filename.isEmpty else { return false }
        let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
        return supportedExtensions.contains(ext)
    }

    /// Extracts readable text from inline `data:image/...;base64,...` images in an email's HTML.
    /// Runs off the main thread and skips tiny decorative icons or tracking graphics.
    @concurrent
    static func extractText(
        fromHTML html: String,
        cacheKey: String? = nil,
        maxImages: Int = 4
    ) async -> String {
        if let cacheKey, let cached = htmlCache.object(forKey: cacheKey as NSString) {
            return cached.text
        }
        guard html.contains("data:image/") else { return "" }

        let pattern = #/data:image\/(?:png|jpe?g|webp|gif|bmp|tiff|heic);base64,([A-Za-z0-9+\/=\r\n\s]+)/#
        var chunks: [String] = []
        var processedImages = 0
        var seenPayloads = Set<Int>()

        for match in html.matches(of: pattern) {
            guard !Task.isCancelled, processedImages < maxImages else { break }
            let rawBase64 = String(match.output.1)
            // Skip tiny base64 payloads (< 1.5 KB encoded is almost always a spacer or tiny icon)
            // and oversized payloads (> 16 MB encoded) to keep OCR snappy.
            guard rawBase64.utf8.count >= 1_500, rawBase64.utf8.count <= 16_000_000 else { continue }
            guard seenPayloads.insert(rawBase64.hashValue).inserted else { continue }

            guard let data = Data(base64Encoded: rawBase64, options: .ignoreUnknownCharacters),
                  let image = decodeSubstantiveImage(from: data) else { continue }
            processedImages += 1

            let recognized = recognizeText(in: image)
            if !recognized.isEmpty {
                chunks.append(recognized)
            }
        }

        let result = chunks.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if let cacheKey {
            htmlCache.setObject(CachedText(result), forKey: cacheKey as NSString)
        }
        return result
    }

    /// Extracts text from a local image or PDF attachment file (using `PDFKit` text first and
    /// falling back to `Vision` OCR on scanned/image-only PDF pages).
    @concurrent
    static func extractText(fromFile url: URL, maxPDFPages: Int = 10) async -> String {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" {
            return extractTextFromPDF(url: url, maxPages: maxPDFPages)
        }
        guard let data = try? Data(contentsOf: url),
              let image = decodeImage(from: data) else { return "" }
        return recognizeText(in: image)
    }

    // MARK: - Helpers

    private static func extractTextFromPDF(url: URL, maxPages: Int) -> String {
        guard let doc = PDFDocument(url: url) else { return "" }
        let pageCount = min(doc.pageCount, maxPages)
        var pages: [String] = []

        for index in 0..<pageCount {
            guard !Task.isCancelled, let page = doc.page(at: index) else { continue }
            let embedded = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if embedded.count >= 25 {
                pages.append(embedded)
            } else if let rendered = renderPDFPage(page) {
                let ocr = recognizeText(in: rendered)
                if !ocr.isEmpty {
                    pages.append(ocr)
                } else if !embedded.isEmpty {
                    pages.append(embedded)
                }
            } else if !embedded.isEmpty {
                pages.append(embedded)
            }
        }

        return pages.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func renderPDFPage(_ page: PDFPage) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 10, bounds.height > 10 else { return nil }
        let maxDimension: CGFloat = 2200
        let scale = min(2.0, min(maxDimension / bounds.width, maxDimension / bounds.height))
        let width = max(1, Int((bounds.width * scale).rounded()))
        let height = max(1, Int((bounds.height * scale).rounded()))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
        page.draw(with: .mediaBox, to: context)
        return context.makeImage()
    }

    private static func decodeSubstantiveImage(from data: Data) -> CGImage? {
        guard let image = decodeImage(from: data) else { return nil }
        // Ignore small icons, social buttons, and hairline dividers.
        guard image.width >= 72, image.height >= 28, image.width * image.height >= 4_000 else {
            return nil
        }
        return image
    }

    private static func decodeImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func recognizeText(in image: CGImage) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return ""
        }

        let lines = (request.results ?? []).compactMap { observation -> String? in
            let text = observation.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines)
            return text?.isEmpty == false ? text : nil
        }
        return lines.joined(separator: "\n")
    }
}
