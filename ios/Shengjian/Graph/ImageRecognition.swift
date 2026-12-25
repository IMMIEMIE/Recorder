import ImageIO
import UIKit
import Vision

struct ImageBlock: Identifiable, Sendable {
    let id = UUID()
    let text: String
    /// Unit coordinates, origin at the top left of the upright image.
    let rect: CGRect

    func frame(in size: CGSize) -> CGRect {
        rect.applying(CGAffineTransform(scaleX: size.width, y: size.height))
    }
}

struct ScanPage: Sendable {
    let image: UIImage
    let blocks: [ImageBlock]

    func blockIndex(at point: CGPoint) -> Int? {
        // Prefer the smaller region where the boxes of angled paragraphs overlap.
        blocks.indices.filter { blocks[$0].rect.contains(point) }.min { lhs, rhs in
            let a = blocks[lhs].rect, b = blocks[rhs].rect
            return a.width * a.height < b.width * b.height
        }
    }
}

enum ImageRecognition {
    enum Failure: Error { case invalidImage, noText }

    static func thumbnail(_ data: Data, maxSide: Int = 3072) throws -> CGImage {
        // Apply EXIF rotation and mirroring before Vision. The preview and export use these
        // same pixels, so no orientation or Retina-scale correction is needed later.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw Failure.invalidImage }
        return image
    }

    static func read(_ data: Data) async throws -> ScanPage {
        let pixels = try thumbnail(data)
        try Task.checkCancellation()
        var document = RecognizeDocumentsRequest()
        document.textRecognitionOptions.automaticallyDetectLanguage = true
        document.barcodeDetectionOptions.enabled = false
        let pages = try? await document.perform(on: pixels)
        var blocks = pages?.flatMap { extract($0.document) } ?? []
        try Task.checkCancellation()
        if blocks.isEmpty {
            // A scene or a sign may have text, but no recognizable document layout.
            var text = RecognizeTextRequest()
            text.recognitionLevel = .accurate
            text.automaticallyDetectsLanguage = true
            let observations = try await text.perform(on: pixels)
            blocks = observations.compactMap { block($0.transcript, lines: [$0]) }
        }
        try Task.checkCancellation()
        guard !blocks.isEmpty else { throw Failure.noText }
        return ScanPage(image: UIImage(cgImage: pixels), blocks: blocks)
    }

    private static func extract(_ document: DocumentObservation.Container) -> [ImageBlock] {
        let all = document.text.lines
        // Preserve Vision's reading order. Group related lines for translation only when
        // all lines belong to paragraphs. Tables and lists need individual overlays.
        if document.tables.isEmpty, document.lists.isEmpty,
           document.paragraphs.flatMap(\.lines).map(\.uuid) == all.map(\.uuid) {
            let paragraphs = document.paragraphs.compactMap { block($0.transcript, lines: $0.lines) }
            if !paragraphs.isEmpty { return paragraphs }
        }
        return all.compactMap { block($0.transcript, lines: [$0]) }
    }

    private static func block(_ string: String, lines: [RecognizedTextObservation]) -> ImageBlock? {
        let box = lines.reduce(CGRect.null) { $0.union($1.boundingBox.verticallyFlipped().cgRect) }
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        let text = string.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !box.isEmpty else { return nil }
        return ImageBlock(text: text, rect: box)
    }
}
