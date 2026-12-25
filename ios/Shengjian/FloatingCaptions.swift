import AVKit
import SwiftUI

/// iOS supplies the movable window and its background lifecycle. Feed it a local caption video.
/// No capture frames, network URLs or disk-backed media are involved.
@MainActor
final class FloatingCaptions: NSObject, @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate, @preconcurrency AVPictureInPictureControllerDelegate {
    let layer = AVSampleBufferDisplayLayer()
    var onError: ((String) -> Void)?
    private var pip: AVPictureInPictureController?
    private var last: [String] = []
    private var paused = false

    var isPrepared: Bool { pip != nil }
    var supported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    func prepare() {
        guard supported, pip == nil else { return }
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer, playbackDelegate: self)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.requiresLinearPlayback = true
        controller.delegate = self
        pip = controller
    }

    func open() {
        prepare()
        if let pip, pip.isPictureInPicturePossible { pip.startPictureInPicture() }
        else { onError?(tr("floating_subtitle_off")) }
    }

    func stop() {
        pip?.stopPictureInPicture()
        pip = nil
        last.removeAll()
        paused = false
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true)
    }

    func update(source: String, translation: String) {
        guard supported else { return }
        prepare()
        let text = [String(source.suffix(180)), String(translation.suffix(180))]
        guard !paused, text != last else { return }

        let width = 960, height = 360
        var output: CVPixelBuffer?
        let properties = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, properties, &output) == kCVReturnSuccess,
              let pixels = output else { return }
        CVPixelBufferLockBaseAddress(pixels, [])
        autoreleasepool {
            guard let context = CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixels),
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                    CGImageAlphaInfo.premultipliedFirst.rawValue) else { return }
            context.setFillColor(UIColor(red: 0.04, green: 0.1, blue: 0.09, alpha: 1).cgColor)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(context)
            defer { UIGraphicsPopContext() }
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            func drawTail(_ string: String, font: UIFont, color: UIColor, y: CGFloat, maxHeight: CGFloat) {
                let attrs: [NSAttributedString.Key: Any] = [.paragraphStyle: style, .foregroundColor: color, .font: font]
                let bounds = CGRect(x: 40, y: y, width: 880, height: maxHeight)
                let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
                let size = (string as NSString).boundingRect(with: CGSize(width: 880, height: 5000), options: options, attributes: attrs, context: nil)
                context.saveGState()
                context.clip(to: bounds)
                let start = y + min((maxHeight - size.height) / 2, maxHeight - size.height)
                (string as NSString).draw(with: CGRect(x: 40, y: start, width: 880, height: ceil(size.height) + 2), options: options, attributes: attrs, context: nil)
                context.restoreGState()
            }
            let bilingual = !text[0].isEmpty && !text[1].isEmpty
            if bilingual {
                drawTail(text[0], font: .systemFont(ofSize: 39), color: .white, y: 20, maxHeight: 98)
            }
            drawTail(text[1].isEmpty ? text[0] : text[1], font: .systemFont(ofSize: 54, weight: .semibold),
                     color: UIColor(red: 0.66, green: 0.94, blue: 0.85, alpha: 1),
                     y: bilingual ? 127 : 18, maxHeight: bilingual ? 215 : 324)
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        guard let format = try? CMVideoFormatDescription(imageBuffer: pixels) else { return }
        let timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        guard let sample = try? CMSampleBuffer(imageBuffer: pixels, formatDescription: format, sampleTiming: timing) else { return }
        sample.sampleAttachments[0][.displayImmediately] = kCFBooleanTrue
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
        last = text
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
        paused = !playing
        controller.invalidatePlaybackState()
    }
    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool { paused }
    func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval interval: CMTime, completion completionHandler: @escaping () -> Void) { completionHandler() }
    func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        onError?(error.localizedDescription)
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        paused = false
    }
}

struct InlineCaptions: UIViewRepresentable {
    let captions: FloatingCaptions

    final class CaptionView: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            layer.sublayers?.first?.frame = bounds
        }
    }

    func makeUIView(context: Context) -> CaptionView {
        let view = CaptionView()
        view.layer.addSublayer(captions.layer)
        return view
    }

    func updateUIView(_ uiView: CaptionView, context: Context) {}
}
