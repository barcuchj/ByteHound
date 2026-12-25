import AppKit
import Quartz
import ByteHoundCore

@MainActor
protocol TreemapViewDelegate: AnyObject {
    func treemapView(_ view: TreemapNSView, didSelectNode nodeId: UInt64?)
    func treemapView(_ view: TreemapNSView, didHoverNode nodeId: UInt64?, rect: TreemapRect?)
    func treemapView(_ view: TreemapNSView, didRequestZoomInto nodeId: UInt64)
    func treemapViewDidRequestBack(_ view: TreemapNSView)
    func treemapViewDidRequestForward(_ view: TreemapNSView)
    func treemapViewDidRequestUp(_ view: TreemapNSView)
    func treemapViewDidRequestHome(_ view: TreemapNSView)
    func treemapView(_ view: TreemapNSView, didRequestDetailDelta delta: Int)
    func treemapView(_ view: TreemapNSView, didRequestTag color: TagColor, on nodeId: UInt64)
    func treemapViewDidRequestClearTags(_ view: TreemapNSView)
    func treemapView(_ view: TreemapNSView, didRequestHideWithRedTag nodeId: UInt64)
    func treemapView(_ view: TreemapNSView, didDropPaths paths: [String])
    func treemapViewDidModifyFilesystem(_ view: TreemapNSView)
    func treemapViewIsFilterActive(_ view: TreemapNSView) -> Bool
}

/// Authentic SpaceSniffer-style Retina CoreGraphics canvas supporting:
/// - Nested bordered folders with top header bars & centered labels on leaves
/// - Single-click digging + drop shadow on selected block
/// - Double-click animated DynaZoom
/// - Hover halo across parent borders + optional mouse trail
/// - Blinking animation on scanned & FSEvents-modified elements
/// - Left Viewable Percent Bar
/// - Edge-clamped rich tooltip + Quick Look + native macOS context menu + Drag & Drop
final class TreemapNSView: NSView, @preconcurrency QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    weak var delegate: TreemapViewDelegate?

    private let viewableBarWidth: CGFloat = 10.0

    private var tree: DiskTree?
    private var rects: [TreemapRect] = []
    private var config: AppConfig = ConfigStore.shared.config
    private var useFileClasses: Bool = false
    private var viewablePercent: Double = 1.0

    // Interaction state
    private(set) var selectedNodeId: UInt64?
    private(set) var hoveredRect: TreemapRect?
    private var hoveredMousePoint: NSPoint = .zero
    private var mouseInside = false
    private(set) var lastMouseActivityTime: CFAbsoluteTime = 0

    // Mouse trail (nodeId -> intensity 0..1)
    private var trailAlpha: [UInt64: CGFloat] = [:]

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
        selectedNodeId: UInt64?
    ) {
        self.tree = tree
        self.rects = rects
        self.config = config
        self.useFileClasses = useFileClasses
        self.viewablePercent = max(0, min(1, viewablePercent))
        self.selectedNodeId = selectedNodeId

        // Re-resolve hovered rect if mouse is inside
        if mouseInside {
            hoveredRect = hitTestRect(at: hoveredMousePoint)
            if tooltipVisible, config.keepTooltipOpenOnChange, let hr = hoveredRect {
                tooltipText = buildTooltipText(for: hr)
            }
        }

        ensureAnimationTimerIfNeeded()
        needsDisplay = true
    }

    func triggerZoomAnimation(fromRect: CGRect?, zoomingIn: Bool, durationMs: Double) {
        guard config.dynaZoom, durationMs > 20, let fromRect else { return }
        zoomSourceRect = fromRect
        zoomDirectionIn = zoomingIn
        zoomAnimStart = CFAbsoluteTimeGetCurrent()
        zoomAnimDuration = durationMs / 1000.0
        ensureAnimationTimerIfNeeded()
    }

    func rectForNode(_ nodeId: UInt64) -> CGRect? {
        rects.first { $0.nodeId == nodeId }?.frame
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
        let now = Date().timeIntervalSince1970
        let hasBlinking = config.enableFlashing && rects.contains { $0.blinkUntil > now }
        let hasTrail = config.mouseTrail && !trailAlpha.isEmpty
        let hasZoom = zoomSourceRect != nil

        if hasBlinking || hasTrail || hasZoom {
            if animTimer == nil {
                animTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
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
            var next: [UInt64: CGFloat] = [:]
            for (k, v) in trailAlpha {
                let decayed = v - 0.06
                if decayed > 0.02 {
                    next[k] = decayed
                }
            }
            trailAlpha = next
            if !trailAlpha.isEmpty { keepRunning = true }
        }

        if config.enableFlashing {
            let now = Date().timeIntervalSince1970
            if rects.contains(where: { $0.blinkUntil > now }) {
                keepRunning = true
            }
        }

        needsDisplay = true
        if !keepRunning {
            animTimer?.invalidate()
            animTimer = nil
        }
    }

    // MARK: - Drawing (Classic SpaceSniffer Look)

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // Background
        ctx.setFillColor(NSColor(srgbRed: 0.16, green: 0.15, blue: 0.14, alpha: 1.0).cgColor)
        ctx.fill(bounds)

        drawViewablePercentBar(ctx: ctx)

        ctx.saveGState()

        // Apply DynaZoom transform if active
        if let src = zoomSourceRect, zoomAnimDuration > 0 {
            let tRaw = min(1.0, max(0.0, (CFAbsoluteTimeGetCurrent() - zoomAnimStart) / zoomAnimDuration))
            // Cubic ease-out
            let t = 1.0 - pow(1.0 - tRaw, 3.0)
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
                ctx.translateBy(x: curX - target.minX * sx, y: curY - target.minY * sy)
                ctx.scaleBy(x: sx, y: sy)
            }
        }

        let now = Date().timeIntervalSince1970
        let hoverId = hoveredRect?.nodeId
        let haloAncestors: Set<UInt64>
        if config.mouseHoverHighlight, config.highlightHaloLevels > 0, let hr = hoveredRect {
            let tail = hr.parentIds.suffix(config.highlightHaloLevels)
            haloAncestors = Set(tail)
        } else {
            haloAncestors = []
        }

        let baseFont = NSFont.systemFont(ofSize: CGFloat(config.fontSize), weight: .regular)
        let boldFont = NSFont.systemFont(ofSize: CGFloat(config.fontSize), weight: .bold)
        let sizeFont = NSFont.systemFont(ofSize: max(9, CGFloat(config.fontSize) - 1.0), weight: .regular)

        var selectedRectToElevate: TreemapRect?

        for r in rects {
            if !r.frame.intersects(dirtyRect) && zoomSourceRect == nil { continue }
            if let sid = selectedNodeId, r.nodeId == sid, config.dropShadowOnSelected {
                selectedRectToElevate = r
            }
            drawSingleRect(
                r,
                ctx: ctx,
                now: now,
                isHovered: (hoverId != nil && r.nodeId == hoverId),
                isHaloParent: r.nodeId.map { haloAncestors.contains($0) } ?? false,
                isSelected: (selectedNodeId != nil && r.nodeId == selectedNodeId),
                trailIntensity: r.nodeId.flatMap { trailAlpha[$0] } ?? 0,
                baseFont: baseFont,
                boldFont: boldFont,
                sizeFont: sizeFont
            )
        }

        // Elevated drop-shadow ring on selected element so it stays unmistakably tracked during scans
        if let sel = selectedRectToElevate {
            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -2),
                blur: 9,
                color: NSColor.black.withAlphaComponent(0.75).cgColor
            )
            ctx.setStrokeColor(NSColor(srgbRed: 1.0, green: 0.92, blue: 0.45, alpha: 0.95).cgColor)
            ctx.setLineWidth(2.0)
            ctx.stroke(sel.frame.insetBy(dx: 0.75, dy: 0.75))
            ctx.restoreGState()
        }

        ctx.restoreGState()

        // Rich floating tooltip clamped inside view bounds
        if tooltipVisible && !tooltipText.isEmpty {
            drawTooltip(ctx: ctx)
        }
    }

    private func drawViewablePercentBar(ctx: CGContext) {
        let barTrack = CGRect(x: 2, y: 2, width: viewableBarWidth - 3, height: max(0, bounds.height - 4))
        ctx.setFillColor(NSColor(srgbRed: 0.24, green: 0.23, blue: 0.21, alpha: 1.0).cgColor)
        ctx.fill(barTrack)

        let filledHeight = barTrack.height * CGFloat(viewablePercent)
        let filledRect = CGRect(
            x: barTrack.minX + 1,
            y: barTrack.maxY - filledHeight,
            width: max(0, barTrack.width - 2),
            height: filledHeight
        )
        ctx.setFillColor(ColorUtils.color(hex: config.driveColorHex).cgColor)
        ctx.fill(filledRect)

        ctx.setStrokeColor(NSColor(srgbRed: 0.35, green: 0.33, blue: 0.30, alpha: 1.0).cgColor)
        ctx.setLineWidth(0.5)
        ctx.stroke(barTrack)
    }

    private func drawSingleRect(
        _ r: TreemapRect,
        ctx: CGContext,
        now: TimeInterval,
        isHovered: Bool,
        isHaloParent: Bool,
        isSelected: Bool,
        trailIntensity: CGFloat,
        baseFont: NSFont,
        boldFont: NSFont,
        sizeFont: NSFont
    ) {
        var fill = ColorUtils.fillColor(for: r, config: config, useFileClasses: useFileClasses)

        // Hover & Mouse Trail lift
        if config.mouseHoverHighlight && isHovered {
            fill = ColorUtils.hoverLift(fill, amount: 0.14)
        } else if isHaloParent {
            fill = ColorUtils.hoverLift(fill, amount: 0.06)
        } else if config.mouseTrail && trailIntensity > 0 {
            fill = ColorUtils.hoverLift(fill, amount: 0.10 * trailIntensity)
        }

        // Blinking highlight on newly scanned / FSEvents-modified elements
        if config.enableFlashing && r.blinkUntil > now {
            let rem = CGFloat(min(1.0, (r.blinkUntil - now) / 0.65))
            fill = ColorUtils.hoverLift(fill, amount: 0.28 * rem)
        }

        let insetFrame = r.frame.insetBy(dx: 0.5, dy: 0.5)
        guard insetFrame.width > 0.5, insetFrame.height > 0.5 else { return }

        // Fill body
        ctx.setFillColor(fill.cgColor)
        ctx.fill(insetFrame)

        // Crisp subtle top bevel (signature SpaceSniffer tactile look)
        if insetFrame.width > 12 && insetFrame.height > 12 {
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
            ctx.setLineWidth(0.75)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: insetFrame.minX + 0.5, y: insetFrame.maxY - 0.5))
            ctx.addLine(to: CGPoint(x: insetFrame.minX + 0.5, y: insetFrame.minY + 0.5))
            ctx.addLine(to: CGPoint(x: insetFrame.maxX - 0.5, y: insetFrame.minY + 0.5))
            ctx.strokePath()
        }

        // Border
        let border = isHovered
            ? NSColor.white.withAlphaComponent(0.85)
            : (isHaloParent
                ? NSColor.white.withAlphaComponent(0.55)
                : ColorUtils.borderColor(for: fill, borderContrast: config.borderContrast))
        ctx.setStrokeColor(border.cgColor)
        ctx.setLineWidth(isHovered ? 1.5 : (isSelected ? 1.5 : 0.85))
        ctx.stroke(insetFrame)

        // 4-color Tag marker (bright corner ribbon on top-right)
        if r.tag != .none && insetFrame.width >= 10 && insetFrame.height >= 10 {
            let tagCol = ColorUtils.color(hex: r.tag.hexColor)
            let triSize = min(13.0, min(insetFrame.width, insetFrame.height) * 0.45)
            ctx.saveGState()
            ctx.setFillColor(tagCol.cgColor)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: insetFrame.maxX - triSize, y: insetFrame.minY))
            ctx.addLine(to: CGPoint(x: insetFrame.maxX, y: insetFrame.minY))
            ctx.addLine(to: CGPoint(x: insetFrame.maxX, y: insetFrame.minY + triSize))
            ctx.closePath()
            ctx.fillPath()
            ctx.restoreGState()
        }

        // Labels
        let textColor = ColorUtils.contrastingTextColor(for: fill)
        let sizeText = L10n.formatBytes(r.sizeBytes)
        let cloudPrefix = r.isOfflineCloud ? "☁ " : ""

        if r.isExpanded {
            // Top header bar: "FolderName - 4.2 GB"
            if insetFrame.width >= 30 && r.headerHeight >= 11 {
                let titleStr = "\(cloudPrefix)\(r.name) - \(sizeText)"
                let font = (r.isBoldTitle || r.kind == .drive || r.kind == .snapshotFrame) ? boldFont : baseFont
                let headerRect = CGRect(
                    x: insetFrame.minX + 4,
                    y: insetFrame.minY + 1.5,
                    width: max(0, insetFrame.width - 14),
                    height: r.headerHeight - 2
                )
                drawSingleLineText(titleStr, in: headerRect, font: font, color: textColor, alignment: .left)
            }
        } else {
            // Centered two-line label for non-drilled folders, files, Free Space, Unknown Space
            if insetFrame.width >= 26 && insetFrame.height >= 16 {
                let nameFont = r.isBoldTitle ? boldFont : baseFont
                let canShowTwoLines = insetFrame.height >= (CGFloat(config.fontSize) * 2.4 + 4)
                if canShowTwoLines {
                    let lineH = CGFloat(config.fontSize) + 3
                    let totalH = lineH * 2
                    let startY = insetFrame.midY - totalH / 2
                    let nameRect = CGRect(x: insetFrame.minX + 3, y: startY, width: insetFrame.width - 6, height: lineH)
                    let sizeRect = CGRect(x: insetFrame.minX + 3, y: startY + lineH, width: insetFrame.width - 6, height: lineH)
                    drawSingleLineText("\(cloudPrefix)\(r.name)", in: nameRect, font: nameFont, color: textColor, alignment: .center)
                    drawSingleLineText(sizeText, in: sizeRect, font: sizeFont, color: textColor.withAlphaComponent(0.88), alignment: .center)
                } else {
                    let singleRect = CGRect(
                        x: insetFrame.minX + 3,
                        y: insetFrame.midY - (CGFloat(config.fontSize) + 2) / 2,
                        width: insetFrame.width - 6,
                        height: CGFloat(config.fontSize) + 3
                    )
                    drawSingleLineText("\(cloudPrefix)\(r.name)", in: singleRect, font: nameFont, color: textColor, alignment: .center)
                }
            }
        }
    }

    private func drawSingleLineText(
        _ text: String,
        in rect: CGRect,
        font: NSFont,
        color: NSColor,
        alignment: NSTextAlignment
    ) {
        guard rect.width > 6, rect.height > 6 else { return }
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingMiddle
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style
        ]
        (text as NSString).draw(in: rect, withAttributes: attrs)
    }

    private func drawTooltip(ctx: CGContext) {
        let font = NSFont.systemFont(ofSize: 11, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1.0)
        ]
        let maxSize = CGSize(width: 440, height: 260)
        let bounding = (tooltipText as NSString).boundingRect(
            with: maxSize,
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs
        )
        let padX: CGFloat = 10
        let padY: CGFloat = 7
        let boxW = ceil(bounding.width) + padX * 2
        let boxH = ceil(bounding.height) + padY * 2

        // Clamp strictly within view bounds (fixes bottom/right edge cropping on Retina screens!)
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
        ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 8, color: NSColor.black.withAlphaComponent(0.55).cgColor)
        ctx.setFillColor(NSColor(srgbRed: 0.12, green: 0.12, blue: 0.13, alpha: 0.94).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.22).cgColor)
        ctx.setLineWidth(1.0)
        ctx.addPath(path)
        ctx.strokePath()

        let textRect = CGRect(x: box.minX + padX, y: box.minY + padY, width: boxW - padX * 2, height: boxH - padY * 2)
        (tooltipText as NSString).draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs)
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

        guard let hit = hitTestRect(at: pt), let nodeId = hit.nodeId else {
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

        guard let hit = hitTestRect(at: pt), let nodeId = hit.nodeId else { return }
        selectedNodeId = nodeId
        delegate?.treemapView(self, didSelectNode: nodeId)
        needsDisplay = true

        guard let menu = buildContextMenu(for: nodeId, kind: hit.kind) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    // MARK: - Keyboard Shortcuts (SpaceSniffer Authentic)

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // Backspace / Shift+Backspace -> Back / Forward (SpaceSniffer Manual §5.2)
        if event.keyCode == 51 {
            if flags.contains(.shift) {
                delegate?.treemapViewDidRequestForward(self)
            } else {
                delegate?.treemapViewDidRequestBack(self)
            }
            return
        }

        // Spacebar -> native macOS Quick Look
        if event.keyCode == 49 {
            if let targetId = selectedNodeId ?? hoveredRect?.nodeId {
                openQuickLook(for: targetId)
            }
            return
        }

        // Cmd+Up / Cmd+Shift+Up -> Up / Home
        if flags.contains(.command) && event.keyCode == 126 {
            if flags.contains(.shift) {
                delegate?.treemapViewDidRequestHome(self)
            } else {
                delegate?.treemapViewDidRequestUp(self)
            }
            return
        }

        // Tag shortcuts: 1..4 / 0 (or Ctrl+1..4 / Ctrl+0)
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
        guard let hit = hoveredRect else { return }
        tooltipDelayTimer = Timer.scheduledTimer(withTimeInterval: 0.42, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.mouseInside, let cur = self.hoveredRect, cur.nodeId == hit.nodeId else { return }
                self.tooltipText = self.buildTooltipText(for: cur)
                self.tooltipVisible = true
                self.needsDisplay = true
            }
        }
    }

    private func buildTooltipText(for rect: TreemapRect) -> String {
        guard let tree, let nodeId = rect.nodeId else {
            return "\(rect.name)\n\(L10n.formatBytes(rect.sizeBytes))"
        }

        return tree.withReadLock {
            guard let node = tree.node(for: nodeId) else {
                return "\(rect.name)\n\(L10n.formatBytes(rect.sizeBytes))"
            }
            var lines: [String] = []
            lines.append(node.name)
            lines.append(node.fullPath)
            lines.append(L10n.tr("tooltip.disk_size", L10n.formatBytes(node.diskSize)))
            if node.logicalSize != node.diskSize {
                lines.append(L10n.tr("tooltip.logical_size", L10n.formatBytes(node.logicalSize)))
            }
            if node.isDirectory {
                let directTotal = node.directFolderCount + node.directFileCount
                lines.append(L10n.tr("tooltip.items", directTotal, node.directFolderCount, node.directFileCount))
            } else {
                if config.showFileDateAndTime {
                    if node.modifiedAt > 0 { lines.append(L10n.tr("tooltip.modified", L10n.formatDate(node.modifiedAt))) }
                    if node.createdAt > 0 { lines.append(L10n.tr("tooltip.created", L10n.formatDate(node.createdAt))) }
                    if node.accessedAt > 0 { lines.append(L10n.tr("tooltip.accessed", L10n.formatDate(node.accessedAt))) }
                }
                if config.showFileAge && node.modifiedAt > 0 {
                    lines.append("\(L10n.tr("tooltip.modified", L10n.formatAge(from: node.modifiedAt)))")
                }
            }
            if node.attributes.contains(.offline) {
                lines.append("☁ \(L10n.tr("tooltip.icloud"))")
            }
            if node.attributes.contains(.hasXattr) {
                lines.append(L10n.tr("tooltip.xattr"))
            }
            let effTag = node.effectiveTag
            if effTag != .none {
                lines.append(L10n.tr("tooltip.tag", effTag.localizedName))
            }
            if let advice = KnownPathAdvisor.advice(forPath: node.fullPath) {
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

    private func buildContextMenu(for nodeId: UInt64, kind: TreemapItemKind) -> NSMenu? {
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

        menu.addItem(.separator())

        // Tagging submenu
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

        // One-click "Hide Temporarily" from SpaceSniffer Tips & Tricks!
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

    private func nodePath(for nodeId: UInt64) -> (path: String, name: String, isDir: Bool)? {
        guard let tree else { return nil }
        return tree.withReadLock {
            guard let n = tree.node(for: nodeId) else { return nil }
            return (n.fullPath, n.name, n.isDirectory)
        }
    }

    @objc private func ctxZoomIn(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? UInt64 else { return }
        delegate?.treemapView(self, didRequestZoomInto: nodeId)
    }

    @objc private func ctxRevealInFinder(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? UInt64, let info = nodePath(for: nodeId) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: info.path)])
    }

    @objc private func ctxOpen(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? UInt64, let info = nodePath(for: nodeId) else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: info.path))
    }

    @objc private func ctxQuickLook(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? UInt64 else { return }
        openQuickLook(for: nodeId)
    }

    @objc private func ctxOpenInTerminal(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? UInt64, let info = nodePath(for: nodeId) else { return }
        let url = URL(fileURLWithPath: info.path)
        if let termURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            NSWorkspace.shared.open([url], withApplicationAt: termURL, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    @objc private func ctxCopyPath(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? UInt64, let info = nodePath(for: nodeId) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(info.path, forType: .string)
    }

    @objc private func ctxSearchGoogle(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? UInt64, let info = nodePath(for: nodeId) else { return }
        if let url = KnownPathAdvisor.googleSearchURL(forPath: info.path, name: info.name) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func ctxApplyTag(_ sender: NSMenuItem) {
        guard let tuple = sender.representedObject as? (UInt64, TagColor) else { return }
        delegate?.treemapView(self, didRequestTag: tuple.1, on: tuple.0)
    }

    @objc private func ctxHideWithRed(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? UInt64 else { return }
        delegate?.treemapView(self, didRequestHideWithRedTag: nodeId)
    }

    @objc private func ctxMoveToTrash(_ sender: NSMenuItem) {
        guard let nodeId = sender.representedObject as? UInt64, let info = nodePath(for: nodeId) else { return }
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
        guard let nodeId = sender.representedObject as? UInt64, let info = nodePath(for: nodeId) else { return }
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

    private func removeNodeImmediately(_ nodeId: UInt64) {
        guard let tree else { return }
        let blink: TimeInterval = config.enableFlashing ? 0.7 : 0
        tree.withWriteLock {
            if let n = tree.node(for: nodeId), !n.isRoot {
                tree.removeNodeUnlocked(n, blinkDuration: blink)
            }
        }
        if selectedNodeId == nodeId {
            selectedNodeId = nil
        }
        delegate?.treemapViewDidModifyFilesystem(self)
    }

    // MARK: - Quick Look

    private func openQuickLook(for nodeId: UInt64) {
        guard let tree, !tree.isSnapshot, let info = nodePath(for: nodeId) else { return }
        quickLookURL = URL(fileURLWithPath: info.path)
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
