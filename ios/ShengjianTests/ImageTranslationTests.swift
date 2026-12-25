import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import Shengjian

final class ImageTranslationTests: XCTestCase {
    private func fixture() -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let size = CGSize(width: 1200, height: 600)
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let style: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 74, weight: .semibold),
                .foregroundColor: UIColor.black
            ]
            ("MORNING LIGHT" as NSString).draw(at: CGPoint(x: 60, y: 50), withAttributes: style)
            ("GARDEN FLOWERS" as NSString).draw(at: CGPoint(x: 60, y: 430), withAttributes: style)
        }
    }

    func testDownsampleAndApplyEXIFBeforeRecognition() throws {
        let data = NSMutableData()
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let orientation = [kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue] as CFDictionary
        CGImageDestinationAddImage(encoder, try XCTUnwrap(fixture().cgImage), orientation)
        XCTAssertTrue(CGImageDestinationFinalize(encoder))
        let image = try ImageRecognition.thumbnail(data as Data, maxSide: 400)
        XCTAssertEqual(image.width, 200)
        XCTAssertEqual(image.height, 400)
        XCTAssertThrowsError(try ImageRecognition.thumbnail(Data([1, 2, 3])))
    }

    func testReadPrintedTextAndLocateUprightLines() async throws {
        let input = try XCTUnwrap(fixture().pngData())
        let scan = try await ImageRecognition.read(input)
        let words = scan.blocks.map { $0.text.uppercased() }.joined(separator: " ")
        let morning = try XCTUnwrap(words.range(of: "MORNING"))
        let garden = try XCTUnwrap(words.range(of: "GARDEN"))
        XCTAssertLessThan(morning.lowerBound, garden.lowerBound)
        XCTAssertLessThan(try XCTUnwrap(scan.blocks.first).rect.minY, 0.3)
        XCTAssertGreaterThan(try XCTUnwrap(scan.blocks.last).rect.maxY, 0.7)
        XCTAssertTrue(scan.blocks.allSatisfy {
            CGRect(x: 0, y: 0, width: 1, height: 1).contains($0.rect)
        })
    }

    func testZoomHitTestingAndExportAlignment() async throws {
        let original = fixture()
        let top = ImageBlock(text: "MORNING LIGHT", rect: CGRect(x: 0.05, y: 0.08, width: 0.6, height: 0.16))
        let nested = ImageBlock(text: "LIGHT", rect: CGRect(x: 0.4, y: 0.1, width: 0.2, height: 0.1))
        let page = ScanPage(image: original, blocks: [top, nested])
        XCTAssertEqual(top.frame(in: original.size), CGRect(x: 60, y: 48, width: 720, height: 96))
        XCTAssertEqual(page.blockIndex(at: CGPoint(x: 0.5, y: 0.15)), 1)
        XCTAssertEqual(page.blockIndex(at: CGPoint(x: 0.1, y: 0.15)), 0)
        XCTAssertNil(page.blockIndex(at: CGPoint(x: 0.5, y: 0.95)))
        let unmatched = await ImageOverlay.render(page: page, translations: ["晨光"])
        XCTAssertNil(unmatched)
        let overlay = await ImageOverlay.render(page: page, translations: ["晨光", "光"])
        let image = try XCTUnwrap(overlay)
        XCTAssertEqual(image.size, original.size)
        XCTAssertEqual(image.scale, 1)
        func crop(_ input: UIImage, y: CGFloat) throws -> [UInt8] {
            let cropped = try XCTUnwrap(input.cgImage?.cropping(to: CGRect(x: 0, y: y, width: 1200, height: 200)))
            let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try XCTUnwrap(CGContext(data: nil, width: 1200, height: 200, bitsPerComponent: 8,
                                                   bytesPerRow: 4800, space: colorSpace,
                                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1200, height: 200))
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            return withExtendedLifetime(context) {
                Array(UnsafeBufferPointer(start: pixels, count: 4800 * 200))
            }
        }
        func meanPixelDifference(y: CGFloat) throws -> Double {
            let a = try crop(image, y: y)
            let b = try crop(original, y: y)
            let total = a.indices.reduce(0) { $0 + abs(Int(a[$1]) - Int(b[$1])) }
            return Double(total) / Double(a.count)
        }
        // PNG encoders may choose different compression and color profiles for equal pixels.
        XCTAssertGreaterThan(try meanPixelDifference(y: 0), 3)
        XCTAssertLessThan(try meanPixelDifference(y: 400), 1)
    }
}
