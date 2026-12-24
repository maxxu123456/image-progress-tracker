import SwiftUI
import UIKit

/// A stored photo that zooms the way the Photos app does: pinch where your
/// fingers are, drag to look around, double-tap to zoom in on a spot and back
/// out. Built on UIScrollView, so the pinch, momentum and edge bounce are the
/// system's own.
///
/// Fills its column, bars included, and keeps the photo clear of the bars
/// until it is zoomed.
struct ZoomablePhoto: View {
    let filename: String
    let accessibilityLabel: String
    /// True while zoomed in, so the screen can move its own controls out of the way.
    @Binding var isZoomed: Bool

    var body: some View {
        // The insets go in as numbers instead of shrinking the view: the title
        // slides away as a zoomed photo is dragged, and a view that changed size
        // with it would refit the photo, move the title again, and never settle.
        GeometryReader { proxy in
            PhotoScroller(
                filename: filename,
                accessibilityLabel: accessibilityLabel,
                barInsets: EdgeInsets(top: proxy.safeAreaInsets.top, leading: 0, bottom: proxy.safeAreaInsets.bottom, trailing: proxy.safeAreaInsets.trailing),
                isZoomed: $isZoomed
            )
            // Not the leading edge: beside the group list, that is the list's own space.
            // The keyboard too: it is already part of the insets, and shrinking the view
            // for it as well would count it twice.
            .ignoresSafeArea(.all, edges: [.top, .bottom, .trailing])
        }
    }
}

private struct PhotoScroller: UIViewRepresentable {
    let filename: String
    let accessibilityLabel: String
    let barInsets: EdgeInsets
    @Binding var isZoomed: Bool
    @Environment(\.layoutDirection) private var layoutDirection

    func makeUIView(context: Context) -> PhotoScrollView {
        PhotoScrollView()
    }

    func updateUIView(_ view: PhotoScrollView, context: Context) {
        view.onZoomChange = { zoomed in
            guard isZoomed != zoomed else { return }
            isZoomed = zoomed
        }
        view.accessibilityLabel = accessibilityLabel
        let isLeftToRight = layoutDirection == .leftToRight
        view.barInsets = UIEdgeInsets(
            top: barInsets.top,
            left: isLeftToRight ? barInsets.leading : barInsets.trailing,
            bottom: barInsets.bottom,
            right: isLeftToRight ? barInsets.trailing : barInsets.leading
        )
        view.show(filename: filename)
    }

    static func dismantleUIView(_ view: PhotoScrollView, coordinator: ()) {
        view.cancelLoading()
    }
}

final class PhotoScrollView: UIScrollView, UIScrollViewDelegate {
    var onZoomChange: ((Bool) -> Void)?
    /// What the bars and the note cover at each edge.
    var barInsets: UIEdgeInsets = .zero {
        didSet {
            if barInsets != oldValue { setNeedsLayout() }
        }
    }

    private let imageView = UIImageView()
    private var filename: String?
    /// The photo's displayed (EXIF-oriented) size in pixels.
    private var pixelSize: CGSize?
    private var loadTask: Task<Void, Never>?
    /// Longest side, in pixels, of the decode on screen or on its way.
    private var requestedPixels: CGFloat = 0
    /// The size and insets the photo was last fitted to. A fold or rotation
    /// changes the size; bars and the keyboard change only the insets.
    private var fittedSize: CGSize = .zero
    private var fittedInsets: UIEdgeInsets = .zero
    /// The file is gone, so there is only a placeholder and nothing to zoom into.
    private var isMissing = false
    /// Fitting passes through zoom 1 on the way back to the current zoom; that
    /// is not the user zooming out, so it is not reported.
    private var isFitting = false
    /// The point of the photo the user left in the middle, as a fraction of its
    /// size. Not read back from the scroll position when refitting: a fold passes
    /// through widths where the photo fits and sits centered, which would lose it.
    private var spot = CGPoint(x: 0.5, y: 0.5)

    /// Largest decode to ask for. A full 48 MP bitmap is ~195 MB; this is ~113 MB
    /// and still more pixels than the screen shows at the deepest zoom.
    private static let maxDecodePixels: CGFloat = 6144
    private static let doubleTapScale: CGFloat = 2.5
    private static let minimumDeepestZoom: CGFloat = 5

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = Self.minimumDeepestZoom
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        decelerationRate = .fast
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .clear

        imageView.contentMode = .scaleToFill
        imageView.backgroundColor = .secondarySystemFill
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)

        isAccessibilityElement = true
        accessibilityTraits = [.image, .supportsZoom]
        accessibilityIdentifier = "zoomablePhoto"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(filename: String) {
        guard filename != self.filename else { return }
        cancelLoading()
        self.filename = filename
        pixelSize = nil
        requestedPixels = 0
        fittedSize = .zero
        isMissing = false
        imageView.image = nil
        loadTask = Task { [weak self] in
            let size = await ImageStore.pixelSize(filename: filename)
            guard let self, !Task.isCancelled else { return }
            // A missing file still gets a frame, so its placeholder has somewhere to go.
            pixelSize = size ?? CGSize(width: 4, height: 3)
            fittedSize = .zero
            setNeedsLayout()
            layoutIfNeeded()
        }
    }

    func cancelLoading() {
        loadTask?.cancel()
        loadTask = nil
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        // Bars moving under a zoomed photo leave it alone; it is fitted to them
        // again once it is back at rest.
        if bounds.size != fittedSize || (barInsets != fittedInsets && isAtRest) {
            fitPhoto()
        }
        centerPhoto()
    }

    private var isAtRest: Bool {
        zoomScale <= minimumZoomScale + 0.01 && !isTracking && !isDecelerating && !isZooming && !isZoomBouncing
    }

    /// The part of the view the bars leave free.
    private var openArea: CGRect {
        let area = bounds.inset(by: fittedInsets)
        return area.width > 0 && area.height > 0 ? area : bounds
    }

    /// Sizes the photo to fit the view at zoom 1. When the view changes size, the
    /// zoom level and the spot being looked at both stay put.
    private func fitPhoto() {
        guard let pixelSize, bounds.width > 0, bounds.height > 0 else { return }
        let isFirstFit = fittedSize == .zero
        let previousScale = zoomScale
        if isFirstFit { spot = CGPoint(x: 0.5, y: 0.5) }
        fittedSize = bounds.size
        fittedInsets = barInsets
        let area = openArea.size
        isFitting = true
        defer { isFitting = false }

        zoomScale = 1
        let fit = min(area.width / pixelSize.width, area.height / pixelSize.height)
        let size = CGSize(width: pixelSize.width * fit, height: pixelSize.height * fit)
        imageView.frame = CGRect(origin: .zero, size: size)
        contentSize = size

        // Deep enough to fill the view, and to show the photo's own pixels at 1:1.
        let fill = max(area.width / size.width, area.height / size.height)
        let actualPixels = pixelSize.width / (size.width * screenScale)
        maximumZoomScale = isMissing ? 1 : max(Self.minimumDeepestZoom, fill * 2, min(actualPixels, 12))

        zoomScale = isFirstFit ? 1 : min(previousScale, maximumZoomScale)
        centerPhoto()
        scroll(to: spot)
        loadSharperImageIfNeeded()
    }

    /// Keeps the photo in the middle of the open area whenever it is smaller, and
    /// lets every edge of a bigger one be dragged clear of the bars.
    private func centerPhoto() {
        let area = openArea.size
        let x = max(0, (area.width - contentSize.width) / 2)
        let y = max(0, (area.height - contentSize.height) / 2)
        let inset = UIEdgeInsets(top: fittedInsets.top + y, left: fittedInsets.left + x,
                                 bottom: fittedInsets.bottom + y, right: fittedInsets.right + x)
        if contentInset != inset {
            contentInset = inset
        }
    }

    /// The photo's point at the middle of the open area it was last fitted to, as
    /// a fraction of its size.
    private func visibleCenter() -> CGPoint {
        guard contentSize.width > 0, contentSize.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        let open = CGRect(origin: contentOffset, size: fittedSize).inset(by: fittedInsets)
        let x = open.midX / contentSize.width
        let y = open.midY / contentSize.height
        return CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    }

    private func scroll(to spot: CGPoint) {
        let minX = -contentInset.left
        let minY = -contentInset.top
        let maxX = max(minX, contentSize.width + contentInset.right - bounds.width)
        let maxY = max(minY, contentSize.height + contentInset.bottom - bounds.height)
        let area = openArea.size
        contentOffset = CGPoint(
            x: min(max(spot.x * contentSize.width - area.width / 2 - fittedInsets.left, minX), maxX),
            y: min(max(spot.y * contentSize.height - area.height / 2 - fittedInsets.top, minY), maxY)
        )
    }

    private var screenScale: CGFloat {
        max(traitCollection.displayScale, 1)
    }

    // MARK: Sharpness

    /// Decodes as many pixels as the current zoom shows. The photo on screen
    /// stays until the sharper one is ready, so there is no flash.
    private func loadSharperImageIfNeeded() {
        guard let filename, let pixelSize, imageView.bounds.width > 0 else { return }
        let scale = zoomScale * screenScale
        let longest = max(imageView.bounds.width, imageView.bounds.height) * scale
        let wanted = min(longest, Self.maxDecodePixels, max(pixelSize.width, pixelSize.height))
        guard wanted > requestedPixels else { return }
        requestedPixels = wanted

        let shrink = wanted / longest
        let box = CGSize(width: imageView.bounds.width * scale * shrink, height: imageView.bounds.height * scale * shrink)
        cancelLoading()
        loadTask = Task { [weak self] in
            let image = await ImageStore.loadThumbnail(filename: filename, box: box, contentMode: .fit)
            guard let self, !Task.isCancelled, self.filename == filename else { return }
            if image === ImageStore.placeholder {
                showMissingPhoto()
            } else {
                imageView.contentMode = .scaleToFill
                imageView.backgroundColor = .clear
                imageView.image = image
            }
        }
    }

    private func showMissingPhoto() {
        imageView.contentMode = .center
        imageView.tintColor = .secondaryLabel
        imageView.image = UIImage(systemName: "photo", withConfiguration: UIImage.SymbolConfiguration(textStyle: .largeTitle))
        isMissing = true
        maximumZoomScale = 1
    }

    // MARK: Zooming

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        guard !isFitting else { return }
        centerPhoto()
        onZoomChange?(zoomScale > minimumZoomScale + 0.01)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Only the user's own scrolling and zooming, not a refit in progress.
        guard !isFitting, bounds.size == fittedSize else { return }
        spot = visibleCenter()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        loadSharperImageIfNeeded()
        setNeedsLayout()
    }

    // Bars that moved during the drag are caught up with once it ends.
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        setNeedsLayout()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        setNeedsLayout()
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        toggleZoom(at: recognizer.location(in: imageView))
    }

    /// Zooms in with `point` (in the photo's own coordinates) in the middle, or back out.
    private func toggleZoom(at point: CGPoint) {
        guard zoomScale <= minimumZoomScale + 0.01 else {
            setZoomScale(minimumZoomScale, animated: true)
            return
        }
        let size = imageView.bounds.size
        guard size.width > 0, size.height > 0, maximumZoomScale > minimumZoomScale else { return }
        // At least fill the view, so a wide photo loses its empty bands.
        let area = openArea.size
        let fill = max(area.width / size.width, area.height / size.height)
        let scale = min(max(Self.doubleTapScale, fill), maximumZoomScale)
        let target = CGPoint(x: min(max(point.x, 0), size.width), y: min(max(point.y, 0), size.height))
        let visible = CGSize(width: bounds.width / scale, height: bounds.height / scale)
        zoom(to: CGRect(x: target.x - visible.width / 2, y: target.y - visible.height / 2,
                        width: visible.width, height: visible.height), animated: true)
    }

    // MARK: VoiceOver

    override func accessibilityZoomIn(at point: CGPoint) -> Bool {
        guard zoomScale < maximumZoomScale else { return false }
        setZoomScale(min(zoomScale * 1.5, maximumZoomScale), animated: true)
        return true
    }

    override func accessibilityZoomOut(at point: CGPoint) -> Bool {
        guard zoomScale > minimumZoomScale else { return false }
        setZoomScale(max(zoomScale / 1.5, minimumZoomScale), animated: true)
        return true
    }
}
