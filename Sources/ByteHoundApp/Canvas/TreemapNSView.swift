import AppKit
import Quartz
import ByteHoundCore

@MainActor
protocol TreemapViewDelegate: AnyObject {
    func treemapView(_ view: TreemapNSView, didSelectNode nodeId: NodeID?)
    func treemapViewDidSelectUnknownSpace(_ view: TreemapNSView)
    func treemapView(_ view: TreemapNSView, didHoverNode nodeId: NodeID?, rect: TreemapRect?)
    func treemapView(_ view: TreemapNSView, didRequestZoomInto nodeId: NodeID)
    func treemapViewDidRequestBack(_ view: TreemapNSView)
    func treemapViewDidRequestForward(_ view: TreemapNSView)
    func treemapViewDidRequestUp(_ view: TreemapNSView)
    func treemapViewDidRequestHome(_ view: TreemapNSView)
    func treemapView(_ view: TreemapNSView, didRequestDetailDelta delta: Int)
    func treemapView(_ view: TreemapNSView, didRequestTag color: TagColor, on nodeId: NodeID)
    func treemapViewDidRequestClearTags(_ view: TreemapNSView)
    func treemapView(_ view: TreemapNSView, didRequestHideWithRedTag nodeId: NodeID)
    func treemapView(_ view: TreemapNSView, didDropPaths paths: [String])
    func treemapViewDidModifyFilesystem(_ view: TreemapNSView)
    func treemapViewIsFilterActive(_ view: TreemapNSView) -> Bool
}

/// High-performance SpaceSniffer-style Retina CoreGraphics canvas with offscreen bitmap caching:
/// - Renders the static treemap (thousands of tiles + text labels) once into a Retina `CGImage`
///   whenever layout/config changes, then blits it in a single GPU-accelerated draw call.
/// - Draws only lightweight dynamic overlays (hover highlight, halo borders, mouse trail,
///   blinking tiles, selection ring, tooltip) on top — cutting CPU usage ~90% during interaction.
/// - Automatically suspends all animation/tooltip timers when `isPaused` is set (occluded/locked/asleep).
final class TreemapNSView: NSView, @preconcurrency QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    weak var delegate: TreemapViewDelegate?

    private let viewableBarWidth: CGFloat = 10.0

    private var tree: DiskTree?
    private var rects: [TreemapRect] = []
    private var rectIndexByNodeId: [NodeID: Int] = [:]
    private var blinkingRectIndices: [Int] = []

    private var config: AppConfig = ConfigStore.shared.config
    private var useFileClasses: Bool = false
    private var palette: TreemapColorPalette = TreemapColorPalette(config: ConfigStore.shared.config, useFileClasses: false)
    private var viewablePercent: Double = 1.0

    // Offscreen static Retina bitmap cache
    private var cachedStaticImage: CGImage?
    private var cachedImageSize: CGSize = .zero
    private var cachedImageScale: CGFloat = 0
    private var staticCacheDirty: Bool = true

    // Pause flag synced with window occlusion & macOS lock/sleep state
    var isPaused: Bool = false {
        didSet {
            if isPaused {
                animTimer?.invalidate()
                animTimer = nil
                tooltipDelayTimer?.invalidate()
                tooltipDelayTimer = nil
                tooltipVisible = false
            } else {
                ensureAnimationTimerIfNeeded()
            }
        }
    }

    // Reusable paragraph styles (avoid allocating per label!)
    private static let leftStyle: NSParagraphStyle = {
        let s = NSMutableParagraphStyle()
        s.alignment = .left
        s.lineBreakMode = .byTruncatingMiddle
        return s
    }()
    private static let centerStyle: NSParagraphStyle = {
        let s = NSMutableParagraphStyle()
        s.alignment = .center
        s.lineBreakMode = .byTruncatingMiddle
        return s
    }()
    private static let tooltipFont = NSFont.systemFont(ofSize: 11, weight: .regular)
    private static let tooltipAttrs: [NSAttributedString.Key: Any] = [
        .font: tooltipFont,
        .foregroundColor: NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1.0)
    ]

    // Interaction state
    private(set) var selectedNodeId: NodeID?
    private(set) var hoveredRect: TreemapRect?
    private var hoveredMousePoint: NSPoint = .zero
    private var mouseInside = false
    private(set) var lastMouseActivityTime: CFAbsoluteTime = 0

    // Mouse trail (nodeId -> intensity 0..1)
    private var trailAlpha: [NodeID: CGFloat] = [:]

    // Highlighted duplicate group overlay (drawn cheaply on top of cachedStaticImage)
    private var dupKeepNodeIds: Set<NodeID> = []
    private var dupRemoveNodeIds: Set<NodeID> = []

    // DynaZoom animation
    private var zoomAnimStart: CFAbsoluteTime = 0
    private var zoomAnimDuration: TimeInterval = 0
    private var zoomSourceRect: CGRect?
    private var zoomDirectionIn: Bool = true
    nonisolated(unsafe) private var animTimer: Timer?

    // Tooltip state
    nonisolated(unsafe) private var tooltipDelayTimer: Timer?
    private var tooltipVisible = false
    private var tooltipText: String = ""

    // Quick Look target URL
    private var quickLookURL: URL?

    private var trackingArea: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        animTimer?.invalidate()
        tooltipDelayTimer?.invalidate()
    }

    // MARK: - Public Updates

    var treemapBounds: CGRect {
        CGRect(
            x: viewableBarWidth + 2,
            y: 2,
            width: max(0, bounds.width - viewableBarWidth - 4),
            height: max(0, bounds.height - 4)
        )
    }

    func update(
        tree: DiskTree,
        rects: [TreemapRect],
        config: AppConfig,
        useFileClasses: Bool,
        viewablePercent: Double,
        selectedNodeId: NodeID?
    ) {
        let paletteChanged = (self.config != config) || (self.useFileClasses != useFileClasses)
        self.tree = tree
        self.rects = rects
        self.config = config
        self.useFileClasses = useFileClasses
        self.viewablePercent = max(0, min(1, viewablePercent))
        self.selectedNodeId = selectedNodeId

        if paletteChanged {
            self.palette = TreemapColorPalette(config: config, useFileClasses: useFileClasses)
        }

        // Index node IDs and active blinking rects in one O(N) pass
        rectIndexByNodeId.removeAll(keepingCapacity: true)
        blinkingRectIndices.removeAll(keepingCapacity: true)
        let now = Date().timeIntervalSince1970
        let checkBlink = config.enableFlashing
        for i in 0..<rects.count {
            let r = rects[i]
            if let nid = r.nodeId {
                rectIndexByNodeId[nid] = i
            }
            if checkBlink && r.blinkUntil > now {
                blinkingRectIndices.append(i)
            }
        }

        staticCacheDirty = true

        // Re-resolve hovered rect if mouse is inside
        if mouseInside {
            hoveredRect = hitTestRect(at: hoveredMousePoint)
            if tooltipVisible, config.keepTooltipOpenOnChange, let hr = hoveredRect {
                tooltipText = buildTooltipText(for: hr)
            }
        }

        ensureAnimationTimerIfNeeded()
        if !isPaused {
            needsDisplay = true
        }
    }

    func triggerZoomAnimation(fromRect: CGRect?, zoomingIn: Bool, durationMs: Double) {
        guard !isPaused, config.dynaZoom, durationMs > 20, let fromRect else { return }
        zoomSourceRect = fromRect
        zoomDirectionIn = zoomingIn
        zoomAnimStart = CFAbsoluteTimeGetCurrent()
        zoomAnimDuration = durationMs / 1000.0
        ensureAnimationTimerIfNeeded()
    }

    func rectForNode(_ nodeId: NodeID) -> CGRect? {
        guard let idx = rectIndexByNodeId[nodeId], idx < rects.count else { return nil }
        return rects[idx].frame
    }

    /// Highlights a selected duplicate group directly on the treemap (emerald = kept, crimson = redundant).
    /// Drawn as a lightweight overlay on top of the cached Retina bitmap with zero static re-render cost.
    func setDuplicateHighlight(keepNodeIds: Set<NodeID>, removeNodeIds: Set<NodeID>) {
        if dupKeepNodeIds == keepNodeIds && dupRemoveNodeIds == removeNodeIds { return }
        dupKeepNodeIds = keepNodeIds
        dupRemoveNodeIds = removeNodeIds
        if !isPaused {
            needsDisplay = true
        }
    }

    /// Resolves the deepest visible `TreemapRect` index for `nodeId` (falling back to the closest visible ancestor).
    private func visibleRectIndex(for nodeId: NodeID) -> Int? {
        if let direct = rectIndexByNodeId[nodeId], direct < rects.count {
            return direct
        }
        guard let tree else { return nil }
        return tree.withReadLock {
            guard tree.isValidUnlocked(nodeId) else { return nil }
            var cur = tree.parentUnlocked(of: nodeId)
            while cur != .invalid {
                if let idx = rectIndexByNodeId[cur], idx < rects.count {
                    return idx
                }
                cur = tree.parentUnlocked(of: cur)
            }
            return nil
        }
    }

    // MARK: - Tracking Area & Animations

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    private func ensureAnimationTimerIfNeeded() {
        if isPaused {
            animTimer?.invalidate()
            animTimer = nil
            return
        }

        let now = Date().timeIntervalSince1970
        let hasBlinking = config.enableFlashing && blinkingRectIndices.contains { rects[$0].blinkUntil > now }
        let hasTrail = config.mouseTrail && !trailAlpha.isEmpty
        let hasZoom = zoomSourceRect != nil

        if hasBlinking || hasTrail || hasZoom {
            if animTimer == nil {
                // 30 FPS is plenty for smooth blink fade & trail; use 60 FPS only during active zoom animation
                let interval: TimeInterval = hasZoom ? (1.0 / 60.0) : (1.0 / 30.0)
                animTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.tickAnimations()
                    }
                }
            }
        } else {
            animTimer?.invalidate()
            animTimer = nil
        }
    }

    private func tickAnimations() {
        if isPaused {
            animTimer?.invalidate()
            animTimer = nil
            return
        }

        var keepRunning = false

        if zoomSourceRect != nil {
            let elapsed = CFAbsoluteTimeGetCurrent() - zoomAnimStart
            if elapsed >= zoomAnimDuration {
                zoomSourceRect = nil
            } else {
                keepRunning = true
            }
        }

        if !trailAlpha.isEmpty {
            var next: [NodeID: CGFloat] = [:]
            for (k, v) in trailAlpha {
                let decayed = v - 0.10
                if decayed > 0.02 {
                    next[k] = decayed
                }
            }
            trailAlpha = next
            if !trailAlpha.isEmpty { keepRunning = true }
        }

        if config.enableFlashing && !blinkingRectIndices.isEmpty {
            let now = Date().timeIntervalSince1970
            blinkingRectIndices.removeAll { rects[$0].blinkUntil <= now }
            if !blinkingRectIndices.isEmpty {
                keepRunning = true
            }
        }

        needsDisplay = true
        if !keepRunning {
            animTimer?.invalidate()
            animTimer = nil
        }
    }

    // MARK: - Offscreen Static Treemap Cache

    private func ensureStaticImage() -> CGImage? {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return nil }

        if !staticCacheDirty,
           let img = cachedStaticImage,
           cachedImageSize == size,
           cachedImageScale == scale {
            return img
        }

        let pixW = max(1, Int(ceil(size.width * scale)))
        let pixH = max(1, Int(ceil(size.height * scale)))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let cgCtx = CGContext(
            data: nil,
            width: pixW,
            height: pixH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return nil
        }

        // Transform to flipped logical view coordinates so drawing matches `TreemapNSView` 1:1
        cgCtx.translateBy(x: 0, y: CGFloat(pixH))
        cgCtx.scaleBy(x: scale, y: -scale)

        NSGraphicsContext.saveGraphicsState()
        let nsCtx = NSGraphicsContext(cgContext: cgCtx, flipped: true)
        NSGraphicsContext.current = nsCtx

        // Background
        cgCtx.setFillColor(CGColor(srgbRed: 0.16, green: 0.15, blue: 0.14, alpha: 1.0))
        cgCtx.fill(CGRect(origin: .zero, size: size))

        drawViewablePercentBar(ctx: cgCtx)

        let baseFont = NSFont.systemFont(ofSize: CGFloat(config.fontSize), weight: .regular)
        let boldFont = NSFont.systemFont(ofSize: CGFloat(config.fontSize), weight: .bold)
        let sizeFont = NSFont.systemFont(ofSize: max(9, CGFloat(config.fontSize) - 1.0), weight: .regular)

        for r in rects {
            drawStaticRect(r, ctx: cgCtx, baseFont: baseFont, boldFont: boldFont, sizeFont: sizeFont)
        }

        NSGraphicsContext.restoreGraphicsState()

        let img = cgCtx.makeImage()
        cachedStaticImage = img
        cachedImageSize = size
        cachedImageScale = scale
        staticCacheDirty = false
        return img
    }

    // MARK: - Drawing (Blit Cached Bitmap + Lightweight Dynamic Overlays)

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        guard let staticImg = ensureStaticImage() else {
            ctx.setFillColor(CGColor(srgbRed: 0.16, green: 0.15, blue: 0.14, alpha: 1.0))
            ctx.fill(bounds)
            return
        }

        // Fast path during DynaZoom: transform & blit the single cached CGImage at 60 FPS
        if let src = zoomSourceRect, zoomAnimDuration > 0 {
            ctx.setFillColor(CGColor(srgbRed: 0.16, green: 0.15, blue: 0.14, alpha: 1.0))
            ctx.fill(bounds)

            let tRaw = min(1.0, max(0.0, (CFAbsoluteTimeGetCurrent() - zoomAnimStart) / zoomAnimDuration))
            let t = 1.0 - pow(1.0 - tRaw, 3.0) // Cubic ease-out
            let target = treemapBounds
            if target.width > 0 && target.height > 0 && src.width > 1 && src.height > 1 {
                let startRect = zoomDirectionIn ? src : target
                let endRect = zoomDirectionIn ? target : src
                let curX = startRect.minX + (endRect.minX - startRect.minX) * t
                let curY = startRect.minY + (endRect.minY - startRect.minY) * t
                let curW = startRect.width + (endRect.width - startRect.width) * t
                let curH = startRect.height + (endRect.height - startRect.height) * t

                let sx = curW / target.width
                let sy = curH / target.height
                ctx.saveGState()
                ctx.translateBy(x: curX - target.minX * sx, y: curY - target.minY * sy)
                ctx.scaleBy(x: sx, y: sy)
                blitFlippedImage(staticImg, in: bounds, ctx: ctx)
                ctx.restoreGState()
            } else {
                blitFlippedImage(staticImg, in: bounds, ctx: ctx)
            }
            return
        }

        // 1. Blit pre-rendered static Retina treemap in one draw call
        blitFlippedImage(staticImg, in: bounds, ctx: ctx)

        // 2. Blinking overlays (only the tiny subset of currently blinking tiles)
        if config.enableFlashing && !blinkingRectIndices.isEmpty {
            let now = Date().timeIntervalSince1970
            for idx in blinkingRectIndices where idx < rects.count {
                let r = rects[idx]
                guard r.blinkUntil > now else { continue }
                let rem = CGFloat(min(1.0, (r.blinkUntil - now) / 0.65))
                let inset = r.frame.insetBy(dx: 0.5, dy: 0.5)
                if inset.width > 0.5 && inset.height > 0.5 {
                    ctx.setFillColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.28 * rem))
                    ctx.fill(inset)
                }
            }
        }

        // 3. Mouse trail overlays (optional)
        if config.mouseTrail && !trailAlpha.isEmpty {
            for (nid, intensity) in trailAlpha {
                guard let idx = rectIndexByNodeId[nid], idx < rects.count else { continue }
                let inset = rects[idx].frame.insetBy(dx: 0.5, dy: 0.5)
                if inset.width > 0.5 && inset.height > 0.5 {
                    ctx.setFillColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.12 * intensity))
                    ctx.fill(inset)
                }
            }
        }

        // 4. Hover halo parent borders + hovered tile highlight (1-5 rects total)
        if config.mouseHoverHighlight, let hr = hoveredRect {
            if config.highlightHaloLevels > 0 {
                let tail = hr.parentIds.suffix(config.highlightHaloLevels)
                ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.55))
                ctx.setLineWidth(1.0)
                for ancId in tail {
                    guard let idx = rectIndexByNodeId[ancId], idx < rects.count else { continue }
                    let inset = rects[idx].frame.insetBy(dx: 0.5, dy: 0.5)
                    if inset.width > 0.5 && inset.height > 0.5 {
                        ctx.stroke(inset)
                    }
                }
            }

            let hInset = hr.frame.insetBy(dx: 0.5, dy: 0.5)
            if hInset.width > 0.5 && hInset.height > 0.5 {
                ctx.setFillColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.14))
                ctx.fill(hInset)
                ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.85))
                ctx.setLineWidth(1.5)
                ctx.stroke(hInset)
            }
        }

        // 5. Elevated drop-shadow ring on selected element (1 rect)
        if let sid = selectedNodeId, let idx = rectIndexByNodeId[sid], idx < rects.count {
            let sel = rects[idx]
            ctx.saveGState()
            if config.dropShadowOnSelected {
                ctx.setShadow(
                    offset: CGSize(width: 0, height: -2),
                    blur: 9,
                    color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.75)
                )
            }
            ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 0.92, blue: 0.45, alpha: 0.95))
            ctx.setLineWidth(2.0)
            ctx.stroke(sel.frame.insetBy(dx: 0.75, dy: 0.75))
            ctx.restoreGState()
        }

        // 5b. Selected duplicate group overlay (emerald = kept original, crimson = selected to remove)
        if !dupKeepNodeIds.isEmpty || !dupRemoveNodeIds.isEmpty {
            drawDuplicateHighlightOverlay(ctx: ctx)
        }

        // 6. Rich floating tooltip clamped inside view bounds
        if tooltipVisible && !tooltipText.isEmpty {
            drawTooltip(ctx: ctx)
        }
    }

    @inline(__always)
    private func blitFlippedImage(_ img: CGImage, in rect: CGRect, ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: 0, y: rect.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(img, in: CGRect(origin: .zero, size: rect.size))
        ctx.restoreGState()
    }

    private func drawDuplicateHighlightOverlay(ctx: CGContext) {
        var drawnKeep: Set<Int> = []
        var drawnRemove: Set<Int> = []

        for nid in dupKeepNodeIds {
            if let idx = visibleRectIndex(for: nid) {
                drawnKeep.insert(idx)
            }
        }
        for nid in dupRemoveNodeIds {
            if let idx = visibleRectIndex(for: nid) {
                drawnRemove.insert(idx)
            }
        }

        ctx.saveGState()
        for idx in drawnKeep where idx < rects.count {
            let frame = rects[idx].frame.insetBy(dx: 1.0, dy: 1.0)
            guard frame.width > 1, frame.height > 1 else { continue }
            ctx.setFillColor(CGColor(srgbRed: 0.18, green: 0.80, blue: 0.44, alpha: 0.22))
            ctx.fill(frame)
            ctx.setStrokeColor(CGColor(srgbRed: 0.24, green: 0.92, blue: 0.52, alpha: 0.98))
            ctx.setLineWidth(2.2)
            ctx.stroke(frame)
        }
        for idx in drawnRemove where idx < rects.count {
            let frame = rects[idx].frame.insetBy(dx: 1.0, dy: 1.0)
            guard frame.width > 1, frame.height > 1 else { continue }
            ctx.setFillColor(CGColor(srgbRed: 0.92, green: 0.24, blue: 0.24, alpha: 0.24))
            ctx.fill(frame)
            ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 0.34, blue: 0.34, alpha: 0.98))
            ctx.setLineWidth(2.2)
            ctx.stroke(frame)
        }
        ctx.restoreGState()
    }

    private func drawViewablePercentBar(ctx: CGContext) {
        let barTrack = CGRect(x: 2, y: 2, width: viewableBarWidth - 3, height: max(0, bounds.height - 4))
        ctx.setFillColor(CGColor(srgbRed: 0.24, green: 0.23, blue: 0.21, alpha: 1.0))
        ctx.fill(barTrack)

        let filledHeight = barTrack.height * CGFloat(viewablePercent)
        let filledRect = CGRect(
            x: barTrack.minX + 1,
            y: barTrack.maxY - filledHeight,
            width: max(0, barTrack.width - 2),
            height: filledHeight
        )
        ctx.setFillColor(palette.driveCGColor)
        ctx.fill(filledRect)

        ctx.setStrokeColor(CGColor(srgbRed: 0.35, green: 0.33, blue: 0.30, alpha: 1.0))
        ctx.setLineWidth(0.5)
        ctx.stroke(barTrack)
    }

    private func drawStaticRect(
        _ r: TreemapRect,
        ctx: CGContext,
        baseFont: NSFont,
        boldFont: NSFont,
        sizeFont: NSFont
    ) {
        let insetFrame = r.frame.insetBy(dx: 0.5, dy: 0.5)
        guard insetFrame.width > 0.5, insetFrame.height > 0.5 else { return }

        let fillRGB = palette.baseFillRGB(for: r)

        // Fill body
        ctx.setFillColor(fillRGB.cgColor)
        ctx.fill(insetFrame)

        // Crisp subtle top bevel (signature SpaceSniffer tactile look)
        if insetFrame.width > 12 && insetFrame.height > 12 {
            ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.18))
            ctx.setLineWidth(0.75)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: insetFrame.minX + 0.5, y: insetFrame.maxY - 0.5))
            ctx.addLine(to: CGPoint(x: insetFrame.minX + 0.5, y: insetFrame.minY + 0.5))
            ctx.addLine(to: CGPoint(x: insetFrame.maxX - 0.5, y: insetFrame.minY + 0.5))
            ctx.strokePath()
        }

        // Border
        ctx.setStrokeColor(fillRGB.borderColor(borderContrast: config.borderContrast))
        ctx.setLineWidth(0.85)
        ctx.stroke(insetFrame)

        // 4-color Tag marker (bright corner ribbon on top-right)
        if r.tag != .none && insetFrame.width >= 10 && insetFrame.height >= 10 {
            let triSize = min(13.0, min(insetFrame.width, insetFrame.height) * 0.45)
            ctx.setFillColor(palette.tagCGColor(for: r.tag))
            ctx.beginPath()
            ctx.move(to: CGPoint(x: insetFrame.maxX - triSize, y: insetFrame.minY))
            ctx.addLine(to: CGPoint(x: insetFrame.maxX, y: insetFrame.minY))
            ctx.addLine(to: CGPoint(x: insetFrame.maxX, y: insetFrame.minY + triSize))
            ctx.closePath()
            ctx.fillPath()
        }

        // Labels (skip formatting bytes for tiny tiles that can't show text)
        let isLight = fillRGB.isLight
        let textColor = isLight ? TreemapColorPalette.darkText : TreemapColorPalette.lightText
        let subtextColor = isLight ? TreemapColorPalette.darkSubtext : TreemapColorPalette.lightSubtext
        let cloudPrefix = r.isOfflineCloud ? "☁ " : ""

        if r.isExpanded {
            if insetFrame.width >= 30 && r.headerHeight >= 11 {
                let sizeText = L10n.formatBytes(r.sizeBytes)
                let titleStr = "\(cloudPrefix)\(r.name) - \(sizeText)"
                let font = (r.isBoldTitle || r.kind == .drive || r.kind == .snapshotFrame) ? boldFont : baseFont
                let headerRect = CGRect(
                    x: insetFrame.minX + 4,
                    y: insetFrame.minY + 1.5,
                    width: max(0, insetFrame.width - 14),
                    height: r.headerHeight - 2
                )
                drawSingleLineText(titleStr, in: headerRect, font: font, color: textColor, style: Self.leftStyle)
            }
        } else {
            if insetFrame.width >= 26 && insetFrame.height >= 16 {
                let nameFont = r.isBoldTitle ? boldFont : baseFont
                let canShowTwoLines = insetFrame.height >= (CGFloat(config.fontSize) * 2.4 + 4)
                if canShowTwoLines {
                    let sizeText = L10n.formatBytes(r.sizeBytes)
                    let lineH = CGFloat(config.fontSize) + 3
                    let totalH = lineH * 2
                    let startY = insetFrame.midY - totalH / 2
                    let nameRect = CGRect(x: insetFrame.minX + 3, y: startY, width: insetFrame.width - 6, height: lineH)
                    let sizeRect = CGRect(x: insetFrame.minX + 3, y: startY + lineH, width: insetFrame.width - 6, height: lineH)
                    drawSingleLineText("\(cloudPrefix)\(r.name)", in: nameRect, font: nameFont, color: textColor, style: Self.centerStyle)
                    drawSingleLineText(sizeText, in: sizeRect, font: sizeFont, color: subtextColor, style: Self.centerStyle)
                } else {
                    let singleRect = CGRect(
                        x: insetFrame.minX + 3,
                        y: insetFrame.midY - (CGFloat(config.fontSize) + 2) / 2,
                        width: insetFrame.width - 6,
                        height: CGFloat(config.fontSize) + 3
                    )
                    drawSingleLineText("\(cloudPrefix)\(r.name)", in: singleRect, font: nameFont, color: textColor, style: Self.centerStyle)
                }
            }
        }
    }

    @inline(__always)
    private func drawSingleLineText(
        _ text: String,
        in rect: CGRect,
        font: NSFont,
        color: NSColor,
        style: NSParagraphStyle
    ) {
        guard rect.width > 6, rect.height > 6 else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style
        ]
        (text as NSString).draw(in: rect, withAttributes: attrs)
    }

    private func drawTooltip(ctx: CGContext) {
        let maxSize = CGSize(width: 440, height: 260)
        let bounding = (tooltipText as NSString).boundingRect(
            with: maxSize,
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: Self.tooltipAttrs
        )
        let padX: CGFloat = 10
        let padY: CGFloat = 7
        let boxW = ceil(bounding.width) + padX * 2
        let boxH = ceil(bounding.height) + padY * 2

        var x = hoveredMousePoint.x + 14
        var y = hoveredMousePoint.y + 18
        if x + boxW > bounds.maxX - 6 {
            x = max(6, hoveredMousePoint.x - boxW - 10)
        }
        if y + boxH > bounds.maxY - 6 {
            y = max(6, hoveredMousePoint.y - boxH - 10)
        }

        let box = CGRect(x: x, y: y, width: boxW, height: boxH)
        let path = CGPath(roundedRect: box, cornerWidth: 6, cornerHeight: 6, transform: nil)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 8, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.55))
        ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.12, blue: 0.13, alpha: 0.94))
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.22))
        ctx.setLineWidth(1.0)
        ctx.addPath(path)
        ctx.strokePath()

        let textRect = CGRect(x: box.minX + padX, y: box.minY + padY, width: boxW - padX * 2, height: boxH - padY * 2)
        (tooltipText as NSString).draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: Self.tooltipAttrs)
    }

    // MARK: - Hit Testing

    /// Returns the deepest (topmost painted) `TreemapRect` under `point`.
    private func hitTestRect(at point: NSPoint) -> TreemapRect? {
        for r in rects.reversed() {
            if r.frame.contains(point) {
                return r
            }
        }
        return nil
    }

    // MARK: - Mouse Events

    override func mouseEntered(with event: NSEvent) {
        mouseInside = true
        lastMouseActivityTime = CFAbsoluteTimeGetCurrent()
    }

    override func mouseExited(with event: NSEvent) {
        mouseInside = false
        hoveredRect = nil
        tooltipVisible = false
        tooltipDelayTimer?.invalidate()
        delegate?.treemapView(self, didHoverNode: nil, rect: nil)
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        hoveredMousePoint = pt
        mouseInside = true
        lastMouseActivityTime = CFAbsoluteTimeGetCurrent()

        let hit = hitTestRect(at: pt)
        let changed = hit?.nodeId != hoveredRect?.nodeId || hit?.kind != hoveredRect?.kind

        if changed {
            if config.mouseTrail, let oldId = hoveredRect?.nodeId {
                trailAlpha[oldId] = 1.0
                ensureAnimationTimerIfNeeded()
            }
            hoveredRect = hit
            delegate?.treemapView(self, didHoverNode: hit?.nodeId, rect: hit)

            if tooltipVisible {
                if config.keepTooltipOpenOnChange, let hit {
                    tooltipText = buildTooltipText(for: hit)
                } else {
                    tooltipVisible = false
                    scheduleTooltip()
                }
            } else {
                scheduleTooltip()
            }
            needsDisplay = true
        } else if tooltipVisible {
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        hoveredMousePoint = pt
        tooltipVisible = false
        tooltipDelayTimer?.invalidate()

        guard let hit = hitTestRect(at: pt) else {
            selectedNodeId = nil
            delegate?.treemapView(self, didSelectNode: nil)
            needsDisplay = true
            return
        }

        if hit.kind == .unknownSpace {
            selectedNodeId = nil
            delegate?.treemapViewDidSelectUnknownSpace(self)
            needsDisplay = true
            return
        }

        guard let nodeId = hit.nodeId else {
            selectedNodeId = nil
            delegate?.treemapView(self, didSelectNode: nil)
            needsDisplay = true
            return
        }

        selectedNodeId = nodeId
        delegate?.treemapView(self, didSelectNode: nodeId)

        if event.clickCount == 2 {
            if hit.kind == .folder || hit.kind == .drive {
                delegate?.treemapView(self, didRequestZoomInto: nodeId)
            } else if hit.kind == .file {
                openQuickLook(for: nodeId)
            }
        }
        needsDisplay = true
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        hoveredMousePoint = pt
        tooltipVisible = false
        tooltipDelayTimer?.invalidate()

        guard let hit = hitTestRect(at: pt) else { return }

        // Special context menu for synthetic Unknown Space tile (local Time Machine APFS snapshots)
        if hit.kind == .unknownSpace {
            let menu = buildCleanupOnlyMenu(for: KnownPathAdvisor.adviceForUnknownSpace())
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }

        guard let nodeId = hit.nodeId else { return }
        selectedNodeId = nodeId
        delegate?.treemapView(self, didSelectNode: nodeId)
        needsDisplay = true

        guard let menu = buildContextMenu(for: nodeId, kind: hit.kind) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    // MARK: - Keyboard Shortcuts (SpaceSniffer Authentic)

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if event.keyCode == 51 {
            if flags.contains(.shift) {
                delegate?.treemapViewDidRequestForward(self)
            } else {
                delegate?.treemapViewDidRequestBack(self)
            }
            return
        }

        if event.keyCode == 49 {
            if let targetId = selectedNodeId ?? hoveredRect?.nodeId {
                openQuickLook(for: targetId)
            }
            return
        }

        if flags.contains(.command) && event.keyCode == 126 {
            if flags.contains(.shift) {
                delegate?.treemapViewDidRequestHome(self)
            } else {
                delegate?.treemapViewDidRequestUp(self)
            }
            return
        }

        if let chars = event.charactersIgnoringModifiers, let first = chars.first {
            let noCmdOrAlt = !flags.contains(.command) && !flags.contains(.option)
            if noCmdOrAlt {
                let targetId = hoveredRect?.nodeId ?? selectedNodeId
                switch first {
                case "1":
                    if let targetId { delegate?.treemapView(self, didRequestTag: .red, on: targetId) }
                    return
                case "2":
                    if let targetId { delegate?.treemapView(self, didRequestTag: .yellow, on: targetId) }
                    return
                case "3":
                    if let targetId { delegate?.treemapView(self, didRequestTag: .green, on: targetId) }
                    return
                case "4":
                    if let targetId { delegate?.treemapView(self, didRequestTag: .blue, on: targetId) }
                    return
                case "0":
                    delegate?.treemapViewDidRequestClearTags(self)
                    return
                default:
                    break
                }
            }
        }

        super.keyDown(with: event)
    }

    // MARK: - Tooltip Builder

    private func scheduleTooltip() {
        tooltipDelayTimer?.invalidate()
        guard !isPaused, let hit = hoveredRect else { return }
        tooltipDelayTimer = Timer.scheduledTimer(withTimeInterval: 0.42, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isPaused, self.mouseInside, let cur = self.hoveredRect, cur.nodeId == hit.nodeId else { return }
                self.tooltipText = self.buildTooltipText(for: cur)
                self.tooltipVisible = true
                self.needsDisplay = true
            }
        }
    }

    private func buildTooltipText(for rect: TreemapRect) -> String {
        guard let tree, let nodeId = rect.nodeId else {
            if rect.kind == .unknownSpace {
                let advice = KnownPathAdvisor.adviceForUnknownSpace()
                return "\(rect.name)\n\(L10n.formatBytes(rect.sizeBytes))\n🟡 \(advice.summary)"
            }
            return "\(rect.name)\n\(L10n.formatBytes(rect.sizeBytes))"
        }

        return tree.withReadLock {
            guard tree.isValidUnlocked(nodeId) else {
                return "\(rect.name)\n\(L10n.formatBytes(rect.sizeBytes))"
            }
            let name = tree.nameUnlocked(of: nodeId)
            let fullPath = tree.fullPathUnlocked(of: nodeId)
            let diskSize = tree.diskSizeUnlocked(of: nodeId)
            let logicalSize = tree.logicalSizeUnlocked(of: nodeId)
            let isDir = tree.isDirectoryUnlocked(nodeId)
            let attrs = tree.attributesUnlocked(of: nodeId)

            var lines: [String] = []
            lines.append(name)
            lines.append(fullPath)
            lines.append(L10n.tr("tooltip.disk_size", L10n.formatBytes(diskSize)))
            if logicalSize != diskSize {
                lines.append(L10n.tr("tooltip.logical_size", L10n.formatBytes(logicalSize)))
            }
            if isDir {
                let directFolders = tree.directFolderCountUnlocked(of: nodeId)
                let directFiles = tree.directFileCountUnlocked(of: nodeId)
                lines.append(L10n.tr("tooltip.items", directFolders + directFiles, directFolders, directFiles))
            } else {
                let mod = tree.modifiedAtUnlocked(of: nodeId)
                let cr = tree.createdAtUnlocked(of: nodeId)
                let acc = tree.accessedAtUnlocked(of: nodeId)
                if config.showFileDateAndTime {
                    if mod > 0 { lines.append(L10n.tr("tooltip.modified", L10n.formatDate(mod))) }
                    if cr > 0 { lines.append(L10n.tr("tooltip.created", L10n.formatDate(cr))) }
                    if acc > 0 { lines.append(L10n.tr("tooltip.accessed", L10n.formatDate(acc))) }
                }
                if config.showFileAge && mod > 0 {
                    lines.append("\(L10n.tr("tooltip.modified", L10n.formatAge(from: mod)))")
                }
            }
            if attrs.contains(.offline) {
                lines.append("☁ \(L10n.tr("tooltip.icloud"))")
            }
            if attrs.contains(.hasXattr) {
                lines.append(L10n.tr("tooltip.xattr"))
            }
            let effTag = tree.effectiveTagUnlocked(of: nodeId)
            if effTag != .none {
                lines.append(L10n.tr("tooltip.tag", effTag.localizedName))
            }
            if let advice = KnownPathAdvisor.advice(forPath: fullPath) {
                let badge: String
                switch advice.safety {
                case .safeToClean: badge = "🟢"
                case .reviewFirst: badge = "🟡"
                case .systemProtected: badge = "🔴"
                }
                lines.append("\(badge) \(advice.summary)")
            }
            return lines.joined(separator: "\n")
        }
    }

    // MARK: - Context Menu

    private func buildContextMenu(for nodeId: NodeID, kind: TreemapItemKind) -> NSMenu? {
        guard let tree else { return nil }
        let isSnapshot = tree.isSnapshot
        let isDir = (kind == .folder || kind == .drive)

        let menu = NSMenu()

        if isDir {
            let zoomItem = NSMenuItem(title: L10n.tr("ctx.zoom_in"), action: #selector(ctxZoomIn(_:)), keyEquivalent: "")
            zoomItem.representedObject = nodeId
            zoomItem.target = self
            menu.addItem(zoomItem)
            menu.addItem(.separator())
        }

        if !isSnapshot {
            let revealItem = NSMenuItem(title: L10n.tr("ctx.reveal_finder"), action: #selector(ctxRevealInFinder(_:)), keyEquivalent: "")
            revealItem.representedObject = nodeId
            revealItem.target = self
            menu.addItem(revealItem)

            let openItem = NSMenuItem(title: L10n.tr("ctx.open"), action: #selector(ctxOpen(_:)), keyEquivalent: "")
            openItem.representedObject = nodeId
            openItem.target = self
            menu.addItem(openItem)

            let qlItem = NSMenuItem(title: L10n.tr("ctx.quick_look"), action: #selector(ctxQuickLook(_:)), keyEquivalent: "")
            qlItem.representedObject = nodeId
            qlItem.target = self
            menu.addItem(qlItem)

            if isDir {
                let termItem = NSMenuItem(title: L10n.tr("ctx.open_terminal"), action: #selector(ctxOpenInTerminal(_:)), keyEquivalent: "")
                termItem.representedObject = nodeId
                termItem.target = self
                menu.addItem(termItem)
            }
        }

        let copyItem = NSMenuItem(title: L10n.tr("ctx.copy_path"), action: #selector(ctxCopyPath(_:)), keyEquivalent: "")
        copyItem.representedObject = nodeId
        copyItem.target = self
        menu.addItem(copyItem)

        let googleItem = NSMenuItem(title: L10n.tr("ctx.search_google"), action: #selector(ctxSearchGoogle(_:)), keyEquivalent: "")
        googleItem.representedObject = nodeId
        googleItem.target = self
        menu.addItem(googleItem)

        // Curated official Terminal cleanup commands / System Settings shortcuts when path is recognized
        if !isSnapshot, let info = nodePath(for: nodeId), let advice = KnownPathAdvisor.advice(forPath: info.path),
           (!advice.cleanupCommands.isEmpty || advice.systemSettingsURL != nil) {
            let cleanupRoot = NSMenuItem(title: L10n.tr("ctx.cleanup_menu"), action: nil, keyEquivalent: "")
            cleanupRoot.submenu = buildCleanupOnlyMenu(for: advice)
            menu.addItem(cleanupRoot)
        }

        menu.addItem(.separator())

        let tagRoot = NSMenuItem(title: L10n.tr("ctx.tag"), action: nil, keyEquivalent: "")
        let tagSub = NSMenu()
        let tagDefs: [(String, TagColor)] = [
            ("ctx.tag.red", .red),
            ("ctx.tag.yellow", .yellow),
            ("ctx.tag.green", .green),
            ("ctx.tag.blue", .blue),
            ("ctx.tag.none", .none)
        ]
        for (key, col) in tagDefs {
            let item = NSMenuItem(title: L10n.tr(key), action: #selector(ctxApplyTag(_:)), keyEquivalent: "")
            item.representedObject = (nodeId, col)
            item.target = self
            tagSub.addItem(item)
        }
        tagRoot.submenu = tagSub
        menu.addItem(tagRoot)

        let hideRed = NSMenuItem(title: L10n.tr("ctx.hide_with_red"), action: #selector(ctxHideWithRed(_:)), keyEquivalent: "")
        hideRed.representedObject = nodeId
        hideRed.target = self
        menu.addItem(hideRed)

        if !isSnapshot && kind != .drive {
            menu.addItem(.separator())
            let trashItem = NSMenuItem(title: L10n.tr("ctx.move_to_trash"), action: #selector(ctxMoveToTrash(_:)), keyEquivalent: "")
            trashItem.representedObject = nodeId
            trashItem.target = self
            menu.addItem(trashItem)

            let delItem = NSMenuItem(title: L10n.tr("ctx.delete_permanently"), action: #selector(ctxDeletePermanently(_:)), keyEquivalent: "")
            delItem.representedObject = nodeId
            delItem.target = self
            menu.addItem(delItem)
        }

        return menu
    }

    private func nodePath(for nodeId: NodeID) -> (path: String, name: String, isDir: Bool)? {
        guard let tree else { return nil }
        return tree.withReadLock {
            guard tree.isValidUnlocked(nodeId) else { return nil }
            return (tree.fullPathUnlocked(of: nodeId), tree.nameUnlocked(of: nodeId), tree.isDirectoryUnlocked(nodeId))
        }
    }

    @objc private func ctxZoomIn(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? NodeID else { return }
        delegate?.treemapView(self, didRequestZoomInto: nodeId)
    }

    @objc private func ctxRevealInFinder(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? NodeID, let info = nodePath(for: nodeId) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: info.path)])
    }

    @objc private func ctxOpen(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? NodeID, let info = nodePath(for: nodeId) else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: info.path))
    }

    @objc private func ctxQuickLook(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? NodeID else { return }
        openQuickLook(for: nodeId)
    }

    @objc private func ctxOpenInTerminal(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? NodeID, let info = nodePath(for: nodeId) else { return }
        let url = URL(fileURLWithPath: info.path)
        if let termURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            NSWorkspace.shared.open([url], withApplicationAt: termURL, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    @objc private func ctxCopyPath(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? NodeID, let info = nodePath(for: nodeId) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(info.path, forType: .string)
    }

    private func buildCleanupOnlyMenu(for advice: PathAdvice) -> NSMenu {
        let sub = NSMenu()
        for (idx, cmd) in advice.cleanupCommands.enumerated() {
            if idx > 0 { sub.addItem(.separator()) }
            let runItem = NSMenuItem(
                title: L10n.tr("ctx.cleanup.run_terminal", cmd.title),
                action: #selector(ctxRunCleanupCommand(_:)),
                keyEquivalent: ""
            )
            runItem.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)
            runItem.representedObject = cmd
            runItem.target = self
            sub.addItem(runItem)

            let copyCmdItem = NSMenuItem(
                title: L10n.tr("ctx.cleanup.copy_command", cmd.command),
                action: #selector(ctxCopyCleanupCommand(_:)),
                keyEquivalent: ""
            )
            copyCmdItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            copyCmdItem.representedObject = cmd.command
            copyCmdItem.target = self
            sub.addItem(copyCmdItem)
        }

        if let settingsURL = advice.systemSettingsURL {
            if !advice.cleanupCommands.isEmpty { sub.addItem(.separator()) }
            let settingsItem = NSMenuItem(
                title: L10n.tr("ctx.cleanup.open_storage_settings"),
                action: #selector(ctxOpenSystemSettings(_:)),
                keyEquivalent: ""
            )
            settingsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
            settingsItem.representedObject = settingsURL
            settingsItem.target = self
            sub.addItem(settingsItem)
        }
        return sub
    }

    @objc private func ctxRunCleanupCommand(_ sender: NSMenuItem) {
        guard let cmd = sender.representedObject as? PathCleanupCommand else { return }
        TerminalLauncher.openInTerminal(cmd)
    }

    @objc private func ctxCopyCleanupCommand(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? String else { return }
        TerminalLauncher.copyCommand(command)
    }

    @objc private func ctxOpenSystemSettings(_ sender: NSMenuItem) {
        guard let urlStr = sender.representedObject as? String else { return }
        TerminalLauncher.openSystemSettings(urlStr)
    }

    @objc private func ctxSearchGoogle(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? NodeID, let info = nodePath(for: nodeId) else { return }
        if let url = KnownPathAdvisor.googleSearchURL(forPath: info.path, name: info.name) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func ctxApplyTag(_ sender: NSMenuItem) {
        guard let tuple = sender.representedObject as? (NodeID, TagColor) else { return }
        delegate?.treemapView(self, didRequestTag: tuple.1, on: tuple.0)
    }

    @objc private func ctxHideWithRed(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? NodeID else { return }
        delegate?.treemapView(self, didRequestHideWithRedTag: nodeId)
    }

    @objc private func ctxMoveToTrash(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? NodeID, let info = nodePath(for: nodeId) else { return }
        if info.isDir && (delegate?.treemapViewIsFilterActive(self) ?? false) {
            if !confirmFilteredFolderDelete(name: info.name) { return }
        }
        let url = URL(fileURLWithPath: info.path)
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            removeNodeImmediately(nodeId)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc private func ctxDeletePermanently(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? NodeID, let info = nodePath(for: nodeId) else { return }
        if info.isDir && (delegate?.treemapViewIsFilterActive(self) ?? false) {
            if !confirmFilteredFolderDelete(name: info.name) { return }
        }
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = L10n.tr("ctx.delete_confirm.title")
        alert.informativeText = L10n.tr("ctx.delete_confirm.message", info.path)
        alert.addButton(withTitle: L10n.tr("ctx.delete_confirm.delete"))
        alert.addButton(withTitle: L10n.tr("start.cancel_button"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        do {
            try FileManager.default.removeItem(atPath: info.path)
            removeNodeImmediately(nodeId)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private func confirmFilteredFolderDelete(name: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.tr("ctx.filtered_delete_warning.title")
        alert.informativeText = L10n.tr("ctx.filtered_delete_warning.message", name)
        alert.addButton(withTitle: L10n.tr("ctx.delete_confirm.delete"))
        alert.addButton(withTitle: L10n.tr("start.cancel_button"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func removeNodeImmediately(_ nodeId: NodeID) {
        guard let tree else { return }
        let blink: TimeInterval = config.enableFlashing ? 0.65 : 0
        tree.withWriteLock {
            if tree.isValidUnlocked(nodeId), nodeId != DiskTree.rootId {
                tree.removeNodeUnlocked(nodeId, blinkDuration: blink)
            }
        }
        if selectedNodeId == nodeId {
            selectedNodeId = nil
        }
        delegate?.treemapViewDidModifyFilesystem(self)
    }

    // MARK: - Quick Look

    private func openQuickLook(for nodeId: NodeID) {
        guard let tree, !tree.isSnapshot, let info = nodePath(for: nodeId) else { return }
        openQuickLook(atPath: info.path)
    }

    func openQuickLook(atPath path: String) {
        quickLookURL = URL(fileURLWithPath: path)
        if let panel = QLPreviewPanel.shared() {
            if panel.isVisible {
                panel.orderOut(nil)
            } else {
                panel.dataSource = self
                panel.delegate = self
                panel.reloadData()
                panel.makeKeyAndOrderFront(nil)
            }
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = self
            panel.delegate = self
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil
            panel.delegate = nil
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        quickLookURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        quickLookURL as NSURL?
    }

    // MARK: - Drag & Drop (Folders & Snapshots)

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else {
            return false
        }
        delegate?.treemapView(self, didDropPaths: urls.map(\.path))
        return true
    }
}
