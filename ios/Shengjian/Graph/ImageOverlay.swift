import UIKit

/// Render once at the upright image's pixel size for preview, sharing and saving.
enum ImageOverlay {
    static func render(page: ScanPage, translations: [String]) async -> UIImage? {
        guard !page.blocks.isEmpty, translations.count == page.blocks.count,
              translations.contains(where: { !$0.isEmpty }) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let size = page.image.size
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { context in
            page.image.draw(at: .zero)
            for (block, text) in zip(page.blocks, translations) {
                if Task.isCancelled { return }
                let rect = block.frame(in: size)
                guard !text.isEmpty, rect.width > 1, rect.height > 1 else { continue }
                let pad = min(6, rect.height * 0.065, rect.width * 0.045)
                let area = rect.insetBy(dx: -pad, dy: -pad)
                let shape = UIBezierPath(roundedRect: area, cornerRadius: pad * 1.3)
                context.cgContext.saveGState()
                shape.addClip()
                UIColor(red: 0.97, green: 1, blue: 0.985, alpha: 0.99).setFill()
                shape.fill()
                draw(text, in: rect)
                context.cgContext.restoreGState()
            }
        }
        return Task.isCancelled ? nil : rendered
    }

    private static func draw(_ text: String, in rect: CGRect) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        let ink = UIColor(red: 0.045, green: 0.20, blue: 0.17, alpha: 1)
        let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let limit = CGSize(width: rect.width, height: .greatestFiniteMagnitude)
        var low: CGFloat = 1
        var high = max(low, min(256, rect.height))
        func label(_ size: CGFloat) -> NSAttributedString {
            NSAttributedString(string: text, attributes: [
                .foregroundColor: ink,
                .font: UIFont.systemFont(ofSize: size, weight: .medium),
                .paragraphStyle: paragraph
            ])
        }
        // Fit translated paragraphs, which can be much longer than the source.
        for _ in 0..<10 {
            let size = (low + high) / 2
            let bounds = label(size).boundingRect(with: limit, options: options, context: nil)
            if bounds.height <= rect.height && bounds.width <= rect.width { low = size }
            else { high = size }
        }
        let line = label(low)
        let height = line.boundingRect(with: limit, options: options, context: nil).height
        var frame = rect
        frame.origin.y += max(0, (frame.height - height) / 2)
        line.draw(with: frame, options: options, context: nil)
    }
}
