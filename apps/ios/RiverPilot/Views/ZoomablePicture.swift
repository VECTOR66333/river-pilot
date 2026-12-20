import SwiftUI
import UIKit

struct ZoomablePicture: View {
    let image: ChatPicture
    let label: String
    var onSingleTap: (() -> Void)?

    var body: some View {
        PictureSurface(picture: image, maxPixelSize: 2048) { frame in
            ZoomableFrame(image: frame, label: label, onSingleTap: onSingleTap)
        }
    }
}

/// Scroll the actual fitted image, not a full-screen rectangle with letterboxing.
private struct ZoomableFrame: UIViewRepresentable {
    let image: UIImage
    let label: String
    var onSingleTap: (() -> Void)?

    func makeUIView(context: Context) -> PictureScrollView { PictureScrollView() }

    func updateUIView(_ view: PictureScrollView, context: Context) {
        view.onSingleTap = onSingleTap
        view.picture.accessibilityLabel = label
        view.display(image)
    }
}

final class PictureScrollView: UIScrollView, UIScrollViewDelegate {
    let picture = UIImageView()
    var onSingleTap: (() -> Void)?
    private var viewport = CGSize.zero

    init() {
        super.init(frame: .zero)
        delegate = self
        maximumZoomScale = 6
        contentInsetAdjustmentBehavior = .never
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        picture.isAccessibilityElement = true
        picture.accessibilityIdentifier = "picture-whole"
        picture.contentMode = .scaleAspectFit
        addSubview(picture)
        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: self, action: #selector(tapped))
        single.require(toFail: double)
        addGestureRecognizer(double)
        addGestureRecognizer(single)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func display(_ image: UIImage) {
        guard picture.image !== image else { return }
        let previousSize = picture.image?.size
        picture.image = image
        // Playback swaps pixels, not the zoomed and panned viewport.
        guard previousSize != image.size else { return }
        // A full-size image can replace its thumbnail during a pinch.
        viewport = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size != viewport, size.width > 0, size.height > 0,
              let image = picture.image?.size, image.width > 0, image.height > 0 else { return }
        viewport = size
        let scale = min(size.width / image.width, size.height / image.height)
        let fitted = CGSize(width: image.width * scale, height: image.height * scale)
        guard picture.bounds.size != fitted else { centerPicture(); return }
        let old = picture.frame
        let x = old.width > 0 ? (bounds.midX - old.minX) / old.width : 0.5
        let y = old.height > 0 ? (bounds.midY - old.minY) / old.height : 0.5
        picture.bounds.size = fitted
        let zoomed = CGSize(width: fitted.width * zoomScale, height: fitted.height * zoomScale)
        picture.center = CGPoint(x: zoomed.width / 2, y: zoomed.height / 2)
        contentSize = zoomed
        centerPicture()
        contentOffset = CGPoint(
            x: min(max(x * zoomed.width - size.width / 2, -contentInset.left), zoomed.width - size.width + contentInset.right),
            y: min(max(y * zoomed.height - size.height / 2, -contentInset.top), zoomed.height - size.height + contentInset.bottom))
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerPicture() }

    private func centerPicture() {
        let x = max(0, (bounds.width - contentSize.width) / 2)
        let y = max(0, (bounds.height - contentSize.height) / 2)
        let inset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
        if contentInset != inset { contentInset = inset }
    }

    @objc private func tapped() {
        if zoomScale <= minimumZoomScale { onSingleTap?() }
    }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        toggleZoom(at: tap.location(in: picture), animated: true)
    }

    func toggleZoom(at point: CGPoint, animated: Bool) {
        if zoomScale > minimumZoomScale {
            setZoomScale(minimumZoomScale, animated: animated)
        } else {
            let size = CGSize(width: bounds.width / 3, height: bounds.height / 3)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                            width: size.width, height: size.height), animated: animated)
        }
    }
}
