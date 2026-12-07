import AppKit
import ImageIO
import QuickLookThumbnailing

/// Free media helpers for the paste pipeline: file staging, thumbnails, and document previews.
enum MediaProcessing {
    static let maxThumbEdge: CGFloat = 680

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tiff", "tif"]
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "avi", "mkv", "webm"]
    static let documentExtensions: Set<String> = [
        "csv", "tsv", "ppt", "pptx", "key", "pdf",
        "doc", "docx", "pages", "xls", "xlsx", "numbers",
        "md", "markdown", "txt", "rtf", "json", "yaml", "yml", "xml",
        "svg", "psd", "ai", "sketch", "fig", "epub", "mp3", "m4a", "wav", "zip"
    ]
    static let textIndexExtensions: Set<String> = ["csv", "tsv", "md", "markdown", "txt", "json", "yaml", "yml", "xml"]

    /// Generates a real cover preview (Slide 1 / Page 1) via macOS QuickLookThumbnailing for PPT, PDF, DOCX, XLSX, Keynote, SVG, PSD, etc.
    static func quickLookThumbnailPNG(for url: URL, maxEdge: CGFloat = maxThumbEdge) async -> Data? {
        await quickLookThumbnail(for: url, maxEdge: maxEdge)?.data
    }

    static func quickLookThumbnail(for url: URL, maxEdge: CGFloat = maxThumbEdge) async -> (data: Data, ext: String)? {
        let ext = url.pathExtension.lowercased()
        // For CSV/TSV/JSON/TXT/MD, we render structured mini-table or editorial cards instead of blurry text page icons
        if ["csv", "tsv", "json", "yaml", "yml", "xml", "txt", "md", "markdown", "zip", "mp3", "m4a", "wav"].contains(ext) {
            return nil
        }
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: maxEdge, height: maxEdge),
            scale: 2.0,
            representationTypes: .thumbnail
        )
        guard let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) else {
            return nil
        }
        return encodeThumbnail(rep.cgImage)
    }

    /// Reads UTF-8 or GB18030 (Chinese Excel CSV) text up to `maxBytes` cleanly.
    static func readTextPreview(from url: URL, maxBytes: Int = 131_072) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes), !data.isEmpty else { return nil }

        var text: String?
        if let utf8 = String(data: data, encoding: .utf8) {
            text = utf8
        } else {
            let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            ))
            text = String(data: data, encoding: gb18030) ?? String(data: data, encoding: .utf16) ?? String(data: data, encoding: .isoLatin1)
        }
        guard var cleaned = text else { return nil }
        if cleaned.hasPrefix("\u{FEFF}") { cleaned.removeFirst() }
        return cleaned
    }

    /// Streaming RFC 4180 CSV / TSV parser iterating `String.Index` directly (ZERO full-string Array copy, instant early-exit at `maxRows`!).
    static func parseDelimitedTable(_ text: String, delimiter: Character = ",", maxRows: Int = 400) -> [[String]] {
        guard maxRows > 0, !text.isEmpty else { return [] }
        var rows: [[String]] = []
        rows.reserveCapacity(min(maxRows, 64))
        var row: [String] = []
        var field = ""
        var inQuotes = false

        var idx = text.startIndex
        let end = text.endIndex
        while idx < end {
            let ch = text[idx]
            let nextIdx = text.index(after: idx)
            if inQuotes {
                if ch == "\"" {
                    if nextIdx < end && text[nextIdx] == "\"" {
                        field.append("\"")
                        idx = text.index(after: nextIdx)
                        continue
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(ch)
                }
            } else {
                if ch == "\"" && field.isEmpty {
                    inQuotes = true
                } else if ch == delimiter {
                    row.append(field.trimmingCharacters(in: .whitespaces))
                    field.removeAll(keepingCapacity: true)
                } else if ch == "\r" || ch == "\n" || ch == "\r\n" {
                    row.append(field.trimmingCharacters(in: .whitespaces))
                    field.removeAll(keepingCapacity: true)
                    if !(row.count == 1 && row[0].isEmpty) {
                        rows.append(row)
                        if rows.count >= maxRows { return rows }
                    }
                    row.removeAll(keepingCapacity: true)
                } else {
                    field.append(ch)
                }
            }
            idx = nextIdx
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field.trimmingCharacters(in: .whitespaces))
            if !(row.count == 1 && row[0].isEmpty) {
                rows.append(row)
            }
        }
        return rows
    }

    static func documentTypeLabel(for ext: String) -> String {
        switch ext.lowercased() {
        case "csv": "CSV 表格"
        case "tsv": "TSV 表格"
        case "ppt", "pptx": "PPT 演示文稿"
        case "key": "Keynote 演示文稿"
        case "pdf": "PDF 文档"
        case "doc", "docx": "Word 文档"
        case "pages": "Pages 文稿"
        case "xls", "xlsx": "Excel 表格"
        case "numbers": "Numbers 表格"
        case "md", "markdown": "Markdown 文档"
        case "txt", "rtf": "文本文档"
        case "json", "yaml", "yml", "xml": "\(ext.uppercased()) 数据"
        case "svg", "psd", "ai", "sketch", "fig": "\(ext.uppercased()) 设计稿"
        case "mp3", "m4a", "wav": "音频文件"
        case "zip": "压缩包"
        default: ext.isEmpty ? "文件" : "\(ext.uppercased()) 文件"
        }
    }

    static func formattedFileSize(at url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let bytes = values.fileSize else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    static func documentSummary(for url: URL, textPreview: String?) -> String {
        let ext = url.pathExtension.lowercased()
        let sizeStr = formattedFileSize(at: url)
        if (ext == "csv" || ext == "tsv"), let textPreview {
            let delimiter: Character = ext == "tsv" ? "\t" : ","
            let rows = parseDelimitedTable(textPreview, delimiter: delimiter, maxRows: 500)
            let cols = rows.first?.count ?? 0
            let dataRows = max(0, rows.count - 1)
            let suffix = sizeStr.map { " · \($0)" } ?? ""
            return "\(dataRows) 行 · \(cols) 列\(suffix)"
        }
        let label = documentTypeLabel(for: ext)
        return sizeStr.map { "\(label) · \($0)" } ?? label
    }

    /// Encodes a CGImage thumbnail as compact JPEG (0.85, 5-10x smaller & faster to decode than PNG),
    /// automatically keeping PNG for images that carry alpha transparency.
    static func encodeThumbnail(_ cgImage: CGImage, jpegQuality: CGFloat = 0.85) -> (data: Data, ext: String)? {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let alpha = cgImage.alphaInfo
        let hasAlpha = (alpha == .first || alpha == .last || alpha == .premultipliedFirst || alpha == .premultipliedLast)
        if !hasAlpha, let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: jpegQuality]) {
            return (jpg, "jpg")
        }
        if let png = rep.representation(using: .png, properties: [:]) {
            return (png, "png")
        }
        return nil
    }

    /// Downsamples in-memory image bytes via CGImageSource without decoding full-res pixels (preserves original pixel dimensions in `NSImage.size`).
    static func downsampledImage(from data: Data, maxPixelSize: CGFloat, preserveOriginalSize: Bool = false) -> NSImage? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return NSImage(data: data)
        }
        var displaySize: NSSize?
        if preserveOriginalSize,
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let w = props[kCGImagePropertyPixelWidth] as? CGFloat,
           let h = props[kCGImagePropertyPixelHeight] as? CGFloat,
           w > 0, h > 0 {
            let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
            let rotated = orientation >= 5 && orientation <= 8
            displaySize = rotated ? NSSize(width: h, height: w) : NSSize(width: w, height: h)
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return NSImage(data: data)
        }
        return NSImage(cgImage: cg, size: displaySize ?? NSSize(width: cg.width, height: cg.height))
    }

    /// Downsamples an on-disk image file via CGImageSource and optionally returns original pixel dimensions from header.
    static func downsampledImage(at url: URL, maxPixelSize: CGFloat) -> (image: NSImage, originalPixels: CGSize?)? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOpts as CFDictionary) else {
            guard let fallback = NSImage(contentsOf: url) else { return nil }
            return (fallback, nil)
        }
        var original: CGSize?
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let w = props[kCGImagePropertyPixelWidth] as? CGFloat,
           let h = props[kCGImagePropertyPixelHeight] as? CGFloat,
           w > 0, h > 0 {
            let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
            let rotated = orientation >= 5 && orientation <= 8
            original = rotated ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            guard let fallback = NSImage(contentsOf: url) else { return nil }
            return (fallback, original)
        }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        return (img, original)
    }

    /// Scales a file-backed image with exact pixel geometry & EXIF orientation via CGImageSource (thread-safe, DPI-immune).
    static func thumbnail(forFileURL url: URL, maxEdge: CGFloat = maxThumbEdge) -> (data: Data, ext: String)? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOpts as CFDictionary) else {
            return NSImage(contentsOf: url).flatMap { thumbnail(for: $0, maxEdge: maxEdge) }
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        guard let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return NSImage(contentsOf: url).flatMap { thumbnail(for: $0, maxEdge: maxEdge) }
        }
        return encodeThumbnail(cgThumb)
    }

    static func thumbnailPNG(forFileURL url: URL, maxEdge: CGFloat = maxThumbEdge) -> Data? {
        thumbnail(forFileURL: url, maxEdge: maxEdge)?.data
    }

    /// Scales an in-memory NSImage using pure CoreGraphics pixel coordinates (immune to Retina 2x/3x DPI point-vs-pixel bugs).
    static func thumbnail(for image: NSImage, maxEdge: CGFloat = maxThumbEdge) -> (data: Data, ext: String)? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        guard width > 0, height > 0 else { return nil }
        let scale = min(1, maxEdge / max(width, height))
        let targetW = max(1, Int((width * scale).rounded()))
        let targetH = max(1, Int((height * scale).rounded()))
        let alpha = cgImage.alphaInfo
        let hasAlpha = (alpha == .first || alpha == .last || alpha == .premultipliedFirst || alpha == .premultipliedLast)
        let bitmapInfo = hasAlpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        let rgb = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: rgb,
            bitmapInfo: bitmapInfo
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        guard let scaled = ctx.makeImage() else { return nil }
        return encodeThumbnail(scaled)
    }

    static func thumbnailPNG(for image: NSImage, maxEdge: CGFloat = maxThumbEdge) -> Data? {
        thumbnail(for: image, maxEdge: maxEdge)?.data
    }

    static func writePNG(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }

    /// Copies a file into the app container under a UUID name, keeping the extension.
    static func stageFile(from source: URL, into dir: URL, id: String) throws -> URL {
        let ext = source.pathExtension
        let dest = dir.appending(path: ext.isEmpty ? id : "\(id).\(ext)")
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.copyItem(at: source, to: dest)
        return dest
    }
}
