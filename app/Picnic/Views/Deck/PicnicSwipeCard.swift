import UIKit
import AVFoundation
import Shuffle

/// A `UIView` whose backing layer IS an `AVPlayerLayer`, so assigning
/// `.player` is all that's needed to show video — no separate sublayer
/// bookkeeping in `layoutSubviews`.
private final class PlayerLayerContainerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

/// UIKit swipeable card view backing `DeckCard`. Subclasses Shuffle's
/// `SwipeCard` directly (not `SwipeCardStack`) — Picnic already owns which
/// asset is "current" via `DeckViewModel`/`.id(asset.localIdentifier)`, so
/// Shuffle's job here is narrowed to owning one card's drag, offset,
/// rotation, and spring-back physics, and telling us when a swipe commits.
///
/// `SwipeCard.delegate` is internal to the Shuffle module, so hooking in
/// happens the way the library documents for subclassing: override the
/// `open` hook methods (`continueSwiping`, `didSwipe`, `didCancelSwipe`,
/// `minimumSwipeDistance`) and call through to `super` first.
final class PicnicSwipeCard: SwipeCard {
    var onTranslationChange: ((CGSize) -> Void)?
    var onDelete: (() -> Void)?
    var onKeep: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onLongPress: (() -> Void)?
    var onCompare: (() -> Void)?
    /// Called when a delete-length left drag was refused because the card is delete-blocked.
    var onBlockedDelete: (() -> Void)?

    private let imageView = UIImageView()
    /// Video's card-filling layer. A sibling of `imageView` inside
    /// `dragView` (not a replacement for it) so it inherits the same drag
    /// transform/rotation as a photo does; `configure` toggles which of the
    /// two is visible. Deliberately does NOT own an `AVPlayer` — the player
    /// is created and freed at the SwiftUI/DeckView level (one shared
    /// instance for the whole deck session) and just handed in here to
    /// display; see VideoPlayback.swift.
    private let videoLayerView = PlayerLayerContainerView()

    /// Everything the drag visibly moves — photo, live-photo badge, compare
    /// pill — lives in here instead of directly on `self`.
    ///
    /// `self`'s frame is owned by SwiftUI (`ShuffleCardRepresentable` in
    /// DeckView.swift), and DeckTintBackground/SwipeVerdictLabel both
    /// republish `DeckDragState` every drag frame by design, which drives a
    /// SwiftUI relayout of this view's ancestors on every frame too. That
    /// relayout reasserts `self`'s frame — and per Apple's docs, setting
    /// `.frame` on a view whose `.transform` is non-identity is undefined
    /// and in practice snaps the view's center back to the untransformed
    /// layout position. That's why the card used to rotate in place but
    /// never travel: our translation kept getting silently canceled a
    /// frame later.
    ///
    /// Keeping `self.transform` pinned to `.identity` always and doing the
    /// real drag transform on `dragView` instead sidesteps the whole
    /// problem — nothing but `continueSwiping`/`didCancelSwipe` below ever
    /// touches `dragView`'s frame or transform.
    private let dragView = UIView()

    /// +1 pivots one way, -1 the other; set from where the thumb landed when
    /// the drag began. See beginSwiping.
    private var rotationDirectionY: CGFloat = 1

    /// True only for the duration of the spring-back animation kicked off by
    /// `didCancelSwipe`. `dragView.transform` becomes `.identity` on the
    /// MODEL layer synchronously the instant `UIView.animate` below is
    /// called — UIKit applies the model value immediately and animates only
    /// the presentation layer — so `layoutSubviews`'s
    /// `dragView.transform.isIdentity` check alone reads "settled" from the
    /// very first frame of the spring, not just at the end. A relayout that
    /// happens to run during that window (routine here: the
    /// `onTranslationChange?(.zero)` call below publishes into
    /// `DeckDragState`, which `DeckCard`/`DeckTintBackground` observe,
    /// triggering a SwiftUI relayout pass) then hits the
    /// `dragView.frame = bounds` branch mid-flight and snaps the
    /// PRESENTATION layer straight to its final position, killing the
    /// in-flight spring outright — this, not animation timing, was the
    /// actual cause of the reported "card snaps back too quickly". This
    /// flag is the missing "an animation is still actually running" signal
    /// that guard needed.
    private var isResettingDrag = false

    // Live-photo badge and Compare pill are real subviews of this card (not
    // SwiftUI overlays synced by hand) so they inherit Shuffle's transform
    // for free — no separate offset/rotation math to keep in sync with the
    // photo underneath.
    private let liveBadge: UIView = {
        let container = UIView()
        container.backgroundColor = UIColor.black.withAlphaComponent(0.4)
        container.layer.cornerRadius = 16
        container.isHidden = true
        let icon = UIImageView(image: UIImage(systemName: "livephoto"))
        icon.tintColor = .white
        icon.contentMode = .center
        icon.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])
        return container
    }()

    /// Shown while only the cached low-res image is on screen and the full one
    /// lives in iCloud. Not interactive.
    private let iCloudBadge: UIButton = {
        var config = UIButton.Configuration.filled()
        config.baseBackgroundColor = UIColor.black.withAlphaComponent(0.55)
        config.baseForegroundColor = .white
        config.image = UIImage(systemName: "icloud")
        config.title = "In iCloud"
        config.imagePadding = 4
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
            var attrs = attrs
            attrs.font = UIFont.preferredFont(forTextStyle: .caption1)
            return attrs
        }
        let button = UIButton(configuration: config)
        button.isUserInteractionEnabled = false
        button.isHidden = true
        button.accessibilityIdentifier = "deck.iCloudBadge"
        return button
    }()

    /// Shown while a low-res stand-in is on screen and the full image is still
    /// downloading from iCloud, so a blurry card reads as "loading", not as a
    /// bad photo. Revealed only after `downloadingBadgeDelay`: a local photo's
    /// full image follows its stand-in within a few frames, and showing this
    /// at once would flash it on nearly every swipe.
    private let downloadingBadge: UIButton = {
        var config = UIButton.Configuration.filled()
        config.baseBackgroundColor = UIColor.black.withAlphaComponent(0.55)
        config.baseForegroundColor = .white
        config.showsActivityIndicator = true
        config.title = "Downloading"
        config.imagePadding = 6
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
            var attrs = attrs
            attrs.font = UIFont.preferredFont(forTextStyle: .caption1)
            return attrs
        }
        let button = UIButton(configuration: config)
        button.isUserInteractionEnabled = false
        button.isHidden = true
        button.accessibilityIdentifier = "deck.downloadingBadge"
        return button
    }()
    /// Guessed, not measured: longer than a local full-image decode, short
    /// enough that a real iCloud wait is flagged almost at once.
    static let downloadingBadgeDelay: TimeInterval = 0.4
    private var pendingDownloadingReveal: DispatchWorkItem?

    /// Accent frame for the remote-album deck (see RemoteDeckStyle). A real
    /// subview of `dragView`, not a SwiftUI overlay, so it rides Shuffle's drag
    /// transform with the photo. Hidden for local cards, which therefore look
    /// exactly as before.
    private let remoteBorderView: UIView = {
        let view = UIView()
        view.backgroundColor = .clear
        view.layer.cornerRadius = RemoteDeckStyle.cardCornerRadius
        view.layer.borderWidth = RemoteDeckStyle.cardBorderWidth
        view.layer.borderColor = RemoteDeckStyle.accentUIColor.cgColor
        // Must not eat touches: the long-press / pan live on the card.
        view.isUserInteractionEnabled = false
        view.isHidden = true
        return view
    }()

    /// While true a left drag cannot commit a delete; it springs back (see didCancelSwipe).
    private var deleteBlocked = false
    private var lastTranslation: CGSize = .zero

    /// Pinch-to-zoom: hold-to-peek, not a persistent zoom. The photo scales
    /// around the pinch point and follows the fingers while they're down,
    /// then springs back on release. A zoom that stuck after release would
    /// need its own one-finger pan, which collides with the swipe pan that
    /// sorts the photo; peek zoom keeps every one-finger gesture meaning
    /// exactly what it did before.
    private lazy var pinchRecognizer = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch))
    private var longPressRecognizer: UILongPressGestureRecognizer?
    /// Pinch centroid in `dragView` coordinates when the pinch began: the
    /// photo point that stays under the fingers.
    private var pinchAnchor: CGPoint = .zero
    /// Guessed, not measured: 5x is enough to check focus and faces on a
    /// 12MP photo without showing mush from the screen-sized decode.
    static let maxZoom: CGFloat = 5
    static let holdsZoomForTests = ProcessInfo.processInfo.arguments.contains("--hold-pinch-zoom")

    private let comparePill: UIButton = {
        var config = UIButton.Configuration.filled()
        config.baseBackgroundColor = UIColor.black.withAlphaComponent(0.55)
        config.baseForegroundColor = .white
        config.image = UIImage(systemName: "chevron.right")
        config.imagePlacement = .trailing
        config.imagePadding = 6
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14)
        let button = UIButton(configuration: config)
        button.isHidden = true
        return button
    }()

    /// Proxy AX element representing the card as a whole (identifier
    /// "deck.card"), used instead of `isAccessibilityElement = true` on
    /// `self` so that `comparePill` can remain individually reachable — see
    /// the comment in `setUp`.
    private lazy var cardAccessibilityElement = UIAccessibilityElement(accessibilityContainer: self)

    override var accessibilityElements: [Any]? {
        get {
            cardAccessibilityElement.accessibilityFrameInContainerSpace = bounds
            var elements: [Any] = [cardAccessibilityElement]
            if !comparePill.isHidden {
                elements.append(comparePill)
            }
            if !iCloudBadge.isHidden {
                elements.append(iCloudBadge)
            }
            if !downloadingBadge.isHidden {
                elements.append(downloadingBadge)
            }
            return elements
        }
        set {}
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setUp()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    private func setUp() {
        layer.cornerRadius = 24

        // .fit, not .fill: every card presents the whole photo at one fixed
        // portrait ratio (DeckView.cardAspectRatio), so a landscape/square
        // source letterboxes instead of cropping. Deliberately no opaque
        // fill behind the letterbox/pillarbox space — the peek card is
        // already rendered directly behind this one (DeckView's ZStack), so
        // a solid color here just hid it; clear lets it show through.
        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .clear
        imageView.clipsToBounds = true
        imageView.layer.cornerRadius = 24

        videoLayerView.playerLayer.videoGravity = .resizeAspect
        videoLayerView.backgroundColor = .clear
        videoLayerView.layer.cornerRadius = 24
        videoLayerView.clipsToBounds = true
        videoLayerView.isHidden = true

        // Deliberately NOT using Shuffle's `content` property: it adds the
        // view directly as a subview of `self` and repins its frame to
        // `bounds` in Shuffle's own layoutSubviews every pass, which would
        // keep the photo glued to `self` instead of riding along with
        // `dragView`.
        addSubview(dragView)
        dragView.addSubview(imageView)
        dragView.addSubview(videoLayerView)
        dragView.addSubview(liveBadge)
        dragView.addSubview(comparePill)
        dragView.addSubview(iCloudBadge)
        dragView.addSubview(downloadingBadge)
        dragView.addSubview(remoteBorderView)
        comparePill.accessibilityIdentifier = "deck.comparePill"
        comparePill.addTarget(self, action: #selector(handleCompareTap), for: .touchUpInside)

        // Clip to the card's rounded box so a zoomed photo stays inside the
        // card instead of spilling over the header and filmstrip. Safe for
        // everything else in dragView: badges, pill and remote border all
        // sit inside its bounds, and the border uses the same 24pt radius.
        dragView.clipsToBounds = true
        dragView.layer.cornerRadius = 24

        // NOT `isAccessibilityElement = true` on self: that makes the whole
        // card one opaque AX element and UIKit stops descending into its
        // subviews entirely, so `comparePill` (a UIButton subview) becomes
        // unreachable to XCUITest even though it renders fine on screen —
        // the same class of bug fixed for the filmstrip in 9588375, just the
        // mirror-image cause (a container swallowing children instead of a
        // synthesized element landing on the wrong child). Instead, act as
        // an accessibility container (`accessibilityElements` below) that
        // hands out a whole-card proxy element carrying "deck.card" — so
        // swipe/drag tests still get a real element with a real frame — plus
        // the pill itself when it's visible.
        cardAccessibilityElement.accessibilityIdentifier = "deck.card"
        // No .up: the deck only recognizes archive (left), keep (right), and
        // the quiet drag-down dismiss, same three outcomes as before.
        swipeDirections = [.left, .right, .down]

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress))
        longPress.minimumPressDuration = 0.35
        addGestureRecognizer(longPress)
        longPressRecognizer = longPress

        // One-finger only for the swipe pan: without this, a pinch's two
        // fingers also drive Shuffle's pan and the card drags (and can
        // commit a keep/delete) while zooming.
        panGestureRecognizer.maximumNumberOfTouches = 1
        addGestureRecognizer(pinchRecognizer)

        // Secondary tuning on top of the `isResettingDrag` fix above (which
        // was the actual cause of the reported snap): Shuffle's defaults
        // (damping 0.5, duration 0.6s) are springy enough to overshoot and
        // bounce back, which reads as harsher than the reference app's
        // settle even once the animation is allowed to play out uninterrupted.
        // Raising damping to 0.82 removes almost all overshoot, and
        // stretching the duration to 0.7s gives the motion room to actually
        // ease rather than complete a fast bounce.
        animationOptions.resetSpringDamping = 0.82
        animationOptions.totalResetDuration = 0.7
    }

    override func layoutSubviews() {
        super.layoutSubviews()

        // While `dragView` is mid-drag (or mid spring-back) its transform is
        // non-identity. `self`'s frame gets reasserted by SwiftUI on every
        // drag frame regardless (see `dragView` doc comment); skip reflowing
        // `dragView`'s own frame during that window so that reassertion
        // can't stomp the in-flight position the same way it used to on
        // `self`. `self`'s size never changes mid-drag, so nothing is lost
        // by skipping.
        if dragView.transform.isIdentity && !isResettingDrag {
            dragView.frame = bounds
        }
        // bounds + center, not .frame: these two carry the pinch-zoom
        // transform, and setting .frame on a transformed view is undefined
        // (a relayout mid-pinch would snap the zoom away).
        let fill = CGRect(origin: .zero, size: dragView.bounds.size)
        let mid = CGPoint(x: dragView.bounds.midX, y: dragView.bounds.midY)
        imageView.bounds = fill
        imageView.center = mid
        videoLayerView.bounds = fill
        videoLayerView.center = mid
        remoteBorderView.frame = dragView.bounds
        // Corner badges anchor to the photo as drawn, not to the card box: the
        // image is aspect-fit, so a 3:4 photo in the 4:5 card leaves black side
        // bars that blend into the background, and box-anchored badges ended
        // up sitting on the photo's edge instead of 12pt inside it.
        let photo = imageView.image.map { AVMakeRect(aspectRatio: $0.size, insideRect: dragView.bounds) }
            ?? dragView.bounds
        liveBadge.frame = CGRect(x: photo.minX + 12, y: photo.minY + 12, width: 32, height: 32)
        let pillSize = comparePill.sizeThatFits(CGSize(width: dragView.bounds.width, height: 44))
        comparePill.frame = CGRect(
            x: (dragView.bounds.width - pillSize.width) / 2,
            y: dragView.bounds.height - pillSize.height - 16,
            width: pillSize.width,
            height: pillSize.height
        )
        let badgeSize = iCloudBadge.sizeThatFits(CGSize(width: dragView.bounds.width, height: 32))
        iCloudBadge.frame = CGRect(
            x: photo.maxX - badgeSize.width - 12, y: photo.minY + 12,
            width: badgeSize.width, height: badgeSize.height
        )
        dragView.bringSubviewToFront(liveBadge)
        dragView.bringSubviewToFront(comparePill)
        dragView.bringSubviewToFront(iCloudBadge)
        let downloadingSize = downloadingBadge.sizeThatFits(CGSize(width: dragView.bounds.width, height: 32))
        downloadingBadge.frame = CGRect(
            x: photo.maxX - downloadingSize.width - 12, y: photo.minY + 12,
            width: downloadingSize.width, height: downloadingSize.height
        )
        dragView.bringSubviewToFront(downloadingBadge)
        // Frame goes on top of everything so badges never cover it.
        dragView.bringSubviewToFront(remoteBorderView)
    }

    /// Whether the poster is shown (test hook; see configure).
    var isPosterVisible: Bool { !imageView.isHidden }

    /// Shuffle only commits a swipe in a listed direction, so a blocked card
    /// simply does not list `.left`.
    static func swipeDirections(deleteBlocked: Bool) -> [SwipeDirection] {
        deleteBlocked ? [.right, .down] : [.left, .right, .down]
    }

    static func allowsDeleteSwipe(deleteBlocked: Bool) -> Bool {
        swipeDirections(deleteBlocked: deleteBlocked).contains(.left)
    }

    /// Test hooks: what the configured card currently lets and shows.
    var allowsDeleteSwipe: Bool { swipeDirections.contains(.left) }
    var isICloudBadgeVisible: Bool { !iCloudBadge.isHidden }
    var isDownloadingBadgeVisible: Bool { !downloadingBadge.isHidden }

    /// Hides at once; shows only if still downloading after the delay.
    /// configure runs on every SwiftUI update, so an already scheduled or
    /// visible badge is left alone rather than restarting the timer.
    private func setDownloading(_ downloading: Bool) {
        guard downloading else {
            pendingDownloadingReveal?.cancel()
            pendingDownloadingReveal = nil
            downloadingBadge.isHidden = true
            return
        }
        guard downloadingBadge.isHidden, pendingDownloadingReveal == nil else { return }
        let reveal = DispatchWorkItem { [weak self] in
            self?.downloadingBadge.isHidden = false
            self?.pendingDownloadingReveal = nil
        }
        pendingDownloadingReveal = reveal
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.downloadingBadgeDelay, execute: reveal)
    }

    func configure(
        image: UIImage?, isLivePhoto: Bool, compareCount: Int?, videoPlayer: AVPlayer?,
        showsICloudBadge: Bool = false, showsDownloading: Bool = false, deleteBlocked: Bool = false,
        isRemote: Bool = false
    ) {
        // A new photo can have a different aspect, which moves the corner badges.
        if imageView.image?.size != image?.size { setNeedsLayout() }
        imageView.image = image
        remoteBorderView.isHidden = !isRemote
        iCloudBadge.isHidden = !showsICloudBadge
        setDownloading(showsDownloading)
        self.deleteBlocked = deleteBlocked
        // Shuffle only commits a swipe in a listed direction; leaving .left out
        // makes a left drag a cancelled swipe (spring back) while keep stays live.
        swipeDirections = Self.swipeDirections(deleteBlocked: deleteBlocked)
        // The poster (imageView) is NEVER hidden: the transparent video layer sits
        // above it and covers it only once it has a frame. Hiding it while a
        // player is attached left the card fully black until the video loaded
        // (and forever if it never did).
        imageView.isHidden = false
        if let videoPlayer {
            videoLayerView.playerLayer.player = videoPlayer
            videoLayerView.isHidden = false
        } else {
            videoLayerView.playerLayer.player = nil
            videoLayerView.isHidden = true
        }
        liveBadge.isHidden = !isLivePhoto
        if let compareCount {
            comparePill.configuration?.attributedTitle = Self.comparePillTitle(count: compareCount)
            comparePill.isHidden = false
        } else {
            comparePill.isHidden = true
        }
    }

    /// The pre-port SwiftUI pill (see `git show b7737e2^:app/Picnic/Views/Deck/DeckView.swift`,
    /// the commit right before the Shuffle/UIKit port) used
    /// `.font(.subheadline.bold())` — a Dynamic Type text style, not a fixed
    /// point size. `UIButton.Configuration.filled()` supplies its own
    /// default title font instead, which is the actual font mismatch that
    /// was reported. Recompute per call (not a cached `static let`) so it
    /// keeps tracking Dynamic Type/trait changes the same way the SwiftUI
    /// version did.
    private static func comparePillTitle(count: Int) -> AttributedString {
        let base = UIFont.preferredFont(forTextStyle: .subheadline)
        let boldDescriptor = base.fontDescriptor.withSymbolicTraits(.traitBold) ?? base.fontDescriptor
        let font = UIFont(descriptor: boldDescriptor, size: base.pointSize)
        var attributes = AttributeContainer()
        attributes.font = font
        return AttributedString("Compare \(count)", attributes: attributes)
    }

    @objc private func handleCompareTap() { onCompare?() }

    /// Transform (about the view's center, as UIKit applies it) that scales
    /// by `scale` and keeps the content point that was at `anchor` under
    /// `location` — so the photo zooms where the fingers are and follows a
    /// two-finger drag. Clamped to 1...maxZoom so it never shrinks the photo.
    static func zoomTransform(scale: CGFloat, anchor: CGPoint, location: CGPoint, center: CGPoint) -> CGAffineTransform {
        let s = min(max(scale, 1), maxZoom)
        let tx = location.x - center.x - s * (anchor.x - center.x)
        let ty = location.y - center.y - s * (anchor.y - center.y)
        return CGAffineTransform(translationX: tx, y: ty).scaledBy(x: s, y: s)
    }

    @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        let center = CGPoint(x: dragView.bounds.midX, y: dragView.bounds.midY)
        switch recognizer.state {
        case .began:
            pinchAnchor = recognizer.location(in: dragView)
            // Cancel a long press that might fire while the fingers rest
            // (it opens the live-photo player). Toggling isEnabled is the
            // UIKit way to cancel an in-flight recognizer.
            longPressRecognizer?.isEnabled = false
            longPressRecognizer?.isEnabled = true
            setZoom(.identity)
        case .changed:
            // With a single finger lifted mid-pinch, location is that one
            // finger's point; the photo then jumps to follow it, which reads
            // fine and is what Photos.app does too.
            setZoom(Self.zoomTransform(scale: recognizer.scale, anchor: pinchAnchor,
                                       location: recognizer.location(in: dragView), center: center))
        default:
            // UI-test hook: XCUITest's pinch always lifts its fingers, so a
            // screenshot could never catch the zoom without holding it.
            if Self.holdsZoomForTests { return }
            UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.85,
                           initialSpringVelocity: 0, options: [.allowUserInteraction]) {
                self.setZoom(.identity)
            }
        }
    }

    /// Photo and video layer zoom together; badges stay put.
    private func setZoom(_ transform: CGAffineTransform) {
        imageView.transform = transform
        videoLayerView.transform = transform
    }

    /// Test hooks: the pinch wiring and whether the photo is zoomed.
    var hasPinchZoom: Bool { gestureRecognizers?.contains(pinchRecognizer) == true }
    var swipePanMaxTouches: Int { panGestureRecognizer.maximumNumberOfTouches }
    var isZoomed: Bool { !imageView.transform.isIdentity }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        if recognizer.state == .began { onLongPress?() }
    }

    // Matches the old explicit thresholds (110pt horizontal, 140pt for the
    // drag-down dismiss) rather than Shuffle's default quarter-screen
    // distance, so the commit point doesn't silently change.
    override func minimumSwipeDistance(on direction: SwipeDirection) -> CGFloat {
        switch direction {
        case .left, .right: return DeckSwipeMetrics.threshold
        case .down: return DeckSwipeMetrics.dismissThreshold
        case .up: return super.minimumSwipeDistance(on: direction)
        }
    }

    override func beginSwiping(_ recognizer: UIPanGestureRecognizer) {
        super.beginSwiping(recognizer)
        // Which half of the card the thumb grabbed decides which way the card
        // pivots — grab the top and it leans one way, the bottom the other.
        // Shuffle derives this from an internal `touchLocation`, so we capture
        // our own copy at the start of the gesture.
        let touch = recognizer.location(in: self)
        rotationDirectionY = touch.y < bounds.height / 2 ? 1 : -1
    }

    override func continueSwiping(_ recognizer: UIPanGestureRecognizer) {
        super.continueSwiping(recognizer)

        // Shuffle's own swipeTransform() (called by super, above) measures
        // the drag with `translation(in: self)` — the card's OWN coordinate
        // space, which it is simultaneously transforming — AND sets it on
        // `self`. Undo that: `self` must stay at `.identity` always (see
        // `dragView` doc comment for why), so any transform super just set
        // gets discarded here.
        transform = .identity

        // Recompute the transform from the superview's frame of reference,
        // which does not move, and apply it to `dragView` instead. Same
        // rotation formula as the library's — only which view gets
        // transformed, and which coordinate space the translation is
        // measured in, changes.
        let t = recognizer.translation(in: superview)
        lastTranslation = CGSize(width: t.x, height: t.y)
        let rotationStrength = min(t.x / UIScreen.main.bounds.width, 1)
        let angle = rotationDirectionY * rotationStrength * animationOptions.maximumRotationAngle
        dragView.transform = CGAffineTransform(translationX: t.x, y: t.y)
            .concatenating(CGAffineTransform(rotationAngle: angle))

        onTranslationChange?(CGSize(width: t.x, height: t.y))
    }

    /// Last `resetNonce` the SwiftUI side asked us to honour (see
    /// `snapBackAfterUncommittedSwipe`).
    var lastResetNonce = 0

    /// A swipe committed (Shuffle flew the card off) but the deck stayed on
    /// this card, e.g. offline with only videos ahead. Without this the card
    /// stays flung over the filmstrip until its identity changes.
    func snapBackAfterUncommittedSwipe() {
        layer.removeAllAnimations()
        dragView.layer.removeAllAnimations()
        transform = .identity
        dragView.transform = .identity
        isKeySwiped = false
        onTranslationChange?(.zero)
    }

    /// Last `keepNonce` the SwiftUI side asked us to honour (see `forceKeep`).
    /// Seeded from the current nonce in makeUIView, so a freshly mounted card
    /// (the next photo, after the advance) never re-fires the keep.
    var lastKeepNonce = 0

    /// Programmatic right swipe (the hanger button logs the photo, then keeps it).
    func forceKeep() { commitSwipe(.right) }

    /// Shuffle's public `swipe(direction:)` plays the same fly-off as a finger
    /// swipe but only reports to its internal delegate, never to the `didSwipe`
    /// hook below, so the callback has to be called here, same order as `didSwipe`.
    private func commitSwipe(_ direction: SwipeDirection) {
        swipe(direction: direction)
        report(direction)
    }

    private func report(_ direction: SwipeDirection) {
        switch direction {
        case .left: onDelete?()
        case .right: onKeep?()
        case .down: onDismiss?()
        case .up: break
        }
    }

    // MARK: Arrow keys

    /// True once a key has thrown this card. Key repeat can deliver a second
    /// press before the next card mounts, which would sort a photo never seen.
    private var isKeySwiped = false

    override var canBecomeFirstResponder: Bool { true }

    /// Same three directions as the swipe.
    override var keyCommands: [UIKeyCommand]? {
        ArrowKeys.commands(
            [UIKeyCommand.inputLeftArrow, UIKeyCommand.inputRightArrow, UIKeyCommand.inputDownArrow],
            action: #selector(handleArrow)
        )
    }

    /// Every photo mounts a new card, and closing Compare puts the deck back in
    /// the window, so this one hook hands the keyboard to the visible card in
    /// both cases.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { becomeFirstResponder() }
    }

    @objc private func handleArrow(_ command: UIKeyCommand) {
        switch command.input {
        case UIKeyCommand.inputLeftArrow: keySwipe(.left)
        case UIKeyCommand.inputRightArrow: keySwipe(.right)
        // No fly-off: leaving the deck can stop at the delete prompt, and a
        // declined prompt must find the card still in place.
        case UIKeyCommand.inputDownArrow: onDismiss?()
        default: break
        }
    }

    func keySwipe(_ direction: SwipeDirection) {
        guard !isKeySwiped else { return }
        // Mirrors a refused left drag: the card stays and the toast says why.
        guard swipeDirections.contains(direction) else {
            onBlockedDelete?()
            return
        }
        isKeySwiped = true
        commitSwipe(direction)
    }

    override func didSwipe(_ recognizer: UIPanGestureRecognizer, with direction: SwipeDirection) {
        super.didSwipe(recognizer, with: direction)
        onTranslationChange?(.zero)
        report(direction)
    }

    /// A cancelled drag on a delete-blocked card that was reaching for delete (any
    /// leftward drag or flick, not just one past the commit threshold): say why.
    func handleCancelledDrag(velocity: CGPoint) {
        if deleteBlocked, DeckSwipeMetrics.isDeleteAttempt(translation: lastTranslation, velocity: velocity) {
            onBlockedDelete?()
        }
        lastTranslation = .zero
    }

    /// Test hook: feed a drag translation as `continueSwiping` would.
    func recordDragForTest(_ translation: CGSize) { lastTranslation = translation }

    override func didCancelSwipe(_ recognizer: UIPanGestureRecognizer) {
        super.didCancelSwipe(recognizer)
        handleCancelledDrag(velocity: recognizer.velocity(in: superview))
        // super's reset animation (CardAnimator.animateReset) springs
        // `self.transform` back to `.identity` — a no-op now that `self`
        // never leaves `.identity` in the first place. The real spring-back
        // has to happen on `dragView`, which is what actually holds the
        // drag's position and rotation.
        isResettingDrag = true
        UIView.animate(
            withDuration: animationOptions.totalResetDuration,
            delay: 0,
            usingSpringWithDamping: animationOptions.resetSpringDamping,
            initialSpringVelocity: 0,
            options: [.curveLinear, .allowUserInteraction],
            animations: { self.dragView.transform = .identity },
            completion: { [weak self] _ in self?.isResettingDrag = false }
        )
        onTranslationChange?(.zero)
    }
}
