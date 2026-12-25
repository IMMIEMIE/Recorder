import SwiftUI

struct ImageZoom: UIViewRepresentable {
    let image: UIImage
    let onSelect: (CGPoint) -> Void

    func makeUIView(context: Context) -> Canvas { Canvas() }

    func updateUIView(_ view: Canvas, context: Context) {
        view.onSelect = onSelect
        view.show(image)
    }

    final class Canvas: UIScrollView, UIScrollViewDelegate {
        private let photo = UIImageView()
        private var previousSize = CGSize.zero
        var onSelect: ((CGPoint) -> Void)?

        init() {
            super.init(frame: .zero)
            delegate = self
            contentInsetAdjustmentBehavior = .never
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false
            addSubview(photo)
            let single = UITapGestureRecognizer(target: self, action: #selector(selectBlock))
            let double = UITapGestureRecognizer(target: self, action: #selector(toggleZoom))
            double.numberOfTapsRequired = 2
            single.require(toFail: double)
            addGestureRecognizer(single)
            addGestureRecognizer(double)
        }

        required init?(coder: NSCoder) { nil }

        func show(_ image: UIImage) {
            guard image !== photo.image else { return }
            // Switching between the original and translation must preserve zoom and pan.
            if photo.image?.size != image.size {
                previousSize = .zero
                setNeedsLayout()
            }
            photo.image = image
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let size = photo.image?.size, !bounds.isEmpty, bounds.size != previousSize else { return }
            previousSize = bounds.size
            let fit = min(bounds.width / size.width, bounds.height / size.height)
            minimumZoomScale = min(1, fit)
            maximumZoomScale = max(2, fit * 8)
            zoomScale = 1
            photo.frame = CGRect(origin: .zero, size: size)
            contentSize = size
            minimumZoomScale = fit
            zoomScale = fit
            centerPhoto()
            contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }
        func scrollViewDidZoom(_ scrollView: UIScrollView) { centerPhoto() }

        private func centerPhoto() {
            let x = max(0, (bounds.width - photo.frame.width) / 2)
            let y = max(0, (bounds.height - photo.frame.height) / 2)
            contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
        }

        @objc private func selectBlock(_ tap: UITapGestureRecognizer) {
            let point = tap.location(in: photo)
            guard photo.bounds.contains(point) else { return }
            onSelect?(CGPoint(x: point.x / photo.bounds.width, y: point.y / photo.bounds.height))
        }

        @objc private func toggleZoom(_ tap: UITapGestureRecognizer) {
            if zoomScale > minimumZoomScale * 1.05 {
                setZoomScale(minimumZoomScale, animated: true)
            } else {
                let point = tap.location(in: photo)
                let size = CGSize(width: bounds.width / (minimumZoomScale * 3),
                                  height: bounds.height / (minimumZoomScale * 3))
                zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                width: size.width, height: size.height), animated: true)
            }
        }
    }
}
