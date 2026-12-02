import AppKit
import QuartzCore

public struct LiquidGlassTabItem: Identifiable, Equatable {
    public let id: String
    public let title: String
    public let symbolName: String

    public init(id: String, title: String, symbolName: String) {
        self.id = id
        self.title = title
        self.symbolName = symbolName
    }
}

/// AppKit floating Liquid Glass tab bar using `NSGlassEffectContainerView` + `NSGlassEffectView`
/// (`contentView`-hosted icon layers) paired with `LiquidGlassLensSurfaceView` (Metal Fresnel rim).
@MainActor
public final class LiquidGlassTabBarView: NSView {
    private let items: [LiquidGlassTabItem]
    private var selectedIndex: Int = 0
    private var onSelect: ((Int, LiquidGlassTabItem) -> Void)?

    private let glassHostView: NSView
    private let outerMaskContainer = NSView()
    private let outerGlassView: NSView
    private let restingBackdrop = NSView()
    private let backdropView: NSView?
    private let unlensedRow = NSStackView()
    private let lensedRow = NSStackView()
    private let unlensedMaskLayer = CAShapeLayer()
    private let outerBarMaskLayer = CAShapeLayer()
    private let outerRimGradientLayer = CAGradientLayer()
    private let outerRimMaskLayer = CAShapeLayer()
    private var surfaceView: LiquidGlassLensSurfaceView?
    private var cachedLensedTexture: LiquidGlassLensTexture?

    private var currentLensCenterX: CGFloat = 0
    private var targetLensCenterX: CGFloat = 0
    private var interactionProgress: CGFloat = 0
    private var targetInteractionProgress: CGFloat = 0
    private var animationTimer: Timer?
    private var lastRestSelectedIndex: Int?
    private var lastRestIsIdle: Bool?
    private var isDragging = false
    private var lastFrameTime: CFTimeInterval = 0
    private var lensMotion = LiquidLensMotion()
    private var flexAnimator = LiquidLensFlexAnimator()

    public init(
        items: [LiquidGlassTabItem],
        initialSelection: Int = 0,
        onSelect: ((Int, LiquidGlassTabItem) -> Void)? = nil
    ) {
        self.items = items
        self.selectedIndex = max(0, min(initialSelection, items.count - 1))
        self.onSelect = onSelect

        self.glassHostView = NSView()

        let visual = NSVisualEffectView()
        visual.material = .popover
        visual.blendingMode = .withinWindow
        visual.state = .active
        visual.wantsLayer = true
        self.outerGlassView = visual
        if #available(macOS 26.0, *) {
            let clear = NSGlassEffectView()
            clear.style = .clear
            self.backdropView = clear
        } else {
            self.backdropView = nil
        }

        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        setupSubviews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupSubviews() {
        glassHostView.translatesAutoresizingMaskIntoConstraints = false
        glassHostView.wantsLayer = true
        glassHostView.layer?.shadowColor = NSColor.black.cgColor
        glassHostView.layer?.shadowOpacity = 0.14
        glassHostView.layer?.shadowRadius = 10
        glassHostView.layer?.shadowOffset = CGSize(width: 0, height: -3)
        addSubview(glassHostView)

        let hostContent = NSView()
        hostContent.wantsLayer = true
        hostContent.layer?.masksToBounds = false
        if #available(macOS 26.0, *), let container = glassHostView as? NSGlassEffectContainerView {
            container.contentView = hostContent
        } else {
            hostContent.translatesAutoresizingMaskIntoConstraints = false
            glassHostView.addSubview(hostContent)
            NSLayoutConstraint.activate([
                hostContent.leadingAnchor.constraint(equalTo: glassHostView.leadingAnchor),
                hostContent.trailingAnchor.constraint(equalTo: glassHostView.trailingAnchor),
                hostContent.topAnchor.constraint(equalTo: glassHostView.topAnchor),
                hostContent.bottomAnchor.constraint(equalTo: glassHostView.bottomAnchor)
            ])
        }

        // 1. Outer bar (`NSVisualEffectView` with `maskImage` pinch) wrapped in `outerMaskContainer`
        outerMaskContainer.wantsLayer = true
        outerMaskContainer.translatesAutoresizingMaskIntoConstraints = false
        hostContent.addSubview(outerMaskContainer)

        outerGlassView.translatesAutoresizingMaskIntoConstraints = false
        outerMaskContainer.addSubview(outerGlassView)

        outerRimGradientLayer.startPoint = CGPoint(x: 0.15, y: 0.0)
        outerRimGradientLayer.endPoint = CGPoint(x: 0.85, y: 1.0)
        outerRimGradientLayer.locations = [0.0, 0.45, 1.0]
        outerRimMaskLayer.fillColor = nil
        outerRimMaskLayer.strokeColor = NSColor.white.cgColor
        outerRimMaskLayer.lineWidth = 1.5
        outerRimGradientLayer.mask = outerRimMaskLayer
        outerRimGradientLayer.zPosition = 20
        outerMaskContainer.layer?.addSublayer(outerRimGradientLayer)
        updateOuterRimAppearance()

        let outerContent = NSView()
        outerContent.wantsLayer = true
        restingBackdrop.wantsLayer = true
        restingBackdrop.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.13).cgColor
        outerContent.addSubview(restingBackdrop)

        configureIconStack(unlensedRow, tintColor: NSColor.labelColor.withAlphaComponent(0.85))
        outerContent.addSubview(unlensedRow)

        if #available(macOS 26.0, *), let glass = outerGlassView as? NSGlassEffectView {
            glass.contentView = outerContent
        } else {
            outerContent.translatesAutoresizingMaskIntoConstraints = false
            outerGlassView.addSubview(outerContent)
            NSLayoutConstraint.activate([
                outerContent.leadingAnchor.constraint(equalTo: outerGlassView.leadingAnchor),
                outerContent.trailingAnchor.constraint(equalTo: outerGlassView.trailingAnchor),
                outerContent.topAnchor.constraint(equalTo: outerGlassView.topAnchor),
                outerContent.bottomAnchor.constraint(equalTo: outerGlassView.bottomAnchor)
            ])
        }

        // 2. Active lens (`NSGlassEffectView.clear`) with `lensedRow` inside its `contentView`
        configureIconStack(lensedRow, tintColor: .systemBlue, filled: true, useAutoLayout: false)
        if #available(macOS 26.0, *), let clearGlass = backdropView as? NSGlassEffectView {
            clearGlass.wantsLayer = true
            hostContent.addSubview(clearGlass)
        }

        // 3. Metal specular Fresnel rim highlight
        if let surface = LiquidGlassLensSurfaceView.make(frame: .zero) {
            surface.translatesAutoresizingMaskIntoConstraints = false
            addSubview(surface)
            self.surfaceView = surface
            NSLayoutConstraint.activate([
                surface.leadingAnchor.constraint(equalTo: leadingAnchor, constant: -10),
                surface.trailingAnchor.constraint(equalTo: trailingAnchor, constant: 10),
                surface.topAnchor.constraint(equalTo: topAnchor, constant: -10),
                surface.bottomAnchor.constraint(equalTo: bottomAnchor, constant: 10)
            ])
        }

        NSLayoutConstraint.activate([
            glassHostView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: -10),
            glassHostView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: 10),
            glassHostView.topAnchor.constraint(equalTo: topAnchor, constant: -10),
            glassHostView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: 10),

            outerMaskContainer.leadingAnchor.constraint(equalTo: hostContent.leadingAnchor, constant: 10),
            outerMaskContainer.trailingAnchor.constraint(equalTo: hostContent.trailingAnchor, constant: -10),
            outerMaskContainer.topAnchor.constraint(equalTo: hostContent.topAnchor, constant: 10),
            outerMaskContainer.bottomAnchor.constraint(equalTo: hostContent.bottomAnchor, constant: -10),

            outerGlassView.leadingAnchor.constraint(equalTo: outerMaskContainer.leadingAnchor),
            outerGlassView.trailingAnchor.constraint(equalTo: outerMaskContainer.trailingAnchor),
            outerGlassView.topAnchor.constraint(equalTo: outerMaskContainer.topAnchor),
            outerGlassView.bottomAnchor.constraint(equalTo: outerMaskContainer.bottomAnchor),

            unlensedRow.leadingAnchor.constraint(equalTo: outerContent.leadingAnchor, constant: 4),
            unlensedRow.trailingAnchor.constraint(equalTo: outerContent.trailingAnchor, constant: -4),
            unlensedRow.topAnchor.constraint(equalTo: outerContent.topAnchor),
            unlensedRow.bottomAnchor.constraint(equalTo: outerContent.bottomAnchor)
        ])
    }

    private func configureIconStack(
        _ stack: NSStackView,
        tintColor: NSColor,
        filled: Bool = false,
        useAutoLayout: Bool = true
    ) {
        stack.orientation = .horizontal
        stack.distribution = .fillEqually
        stack.spacing = 0
        stack.wantsLayer = true
        stack.translatesAutoresizingMaskIntoConstraints = !useAutoLayout

        for item in items {
            let imageView = NSImageView()
            imageView.image = symbolImage(for: item, filled: filled)
            imageView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
            imageView.contentTintColor = tintColor
            imageView.imageAlignment = .alignCenter
            stack.addArrangedSubview(imageView)
        }
    }

    private func symbolImage(for item: LiquidGlassTabItem, filled: Bool) -> NSImage? {
        if filled, let filledImg = NSImage(systemSymbolName: "\(item.symbolName).fill", accessibilityDescription: item.title) {
            return filledImg
        }
        return NSImage(systemSymbolName: item.symbolName, accessibilityDescription: item.title)
    }

    private func updateOuterRimAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if isDark {
            outerRimGradientLayer.colors = [
                NSColor.white.withAlphaComponent(0.42).cgColor,
                NSColor.white.withAlphaComponent(0.06).cgColor,
                NSColor.white.withAlphaComponent(0.28).cgColor
            ]
        } else {
            outerRimGradientLayer.colors = [
                NSColor.white.withAlphaComponent(0.95).cgColor,
                NSColor.white.withAlphaComponent(0.35).cgColor,
                NSColor.white.withAlphaComponent(0.85).cgColor
            ]
        }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            restingBackdrop.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.11).cgColor
        }
        updateOuterRimAppearance()
        lastRestSelectedIndex = nil
        lastRestIsIdle = nil
        cachedLensedTexture = nil
        refreshLensedTexture()
        renderLens()
    }

    public override func layout() {
        super.layout()
        if #available(macOS 26.0, *), let glass = outerGlassView as? NSGlassEffectView {
            glass.cornerRadius = bounds.height * 0.5
        }
        let slotWidth = tabSlotWidth
        let center = 4 + (CGFloat(selectedIndex) + 0.5) * slotWidth
        if currentLensCenterX == 0 {
            currentLensCenterX = center
            targetLensCenterX = center
        }
        refreshLensedTexture()
        renderLens()
    }

    private func refreshLensedTexture() {
        guard let surfaceView, let device = surfaceView.device, bounds.width > 8, bounds.height > 0 else { return }
        let iconsFrameInBar = CGRect(x: 4, y: 0, width: bounds.width - 8, height: bounds.height)
        lensedRow.frame = iconsFrameInBar
        lensedRow.layoutSubtreeIfNeeded()

        let iconsInSurface = convert(iconsFrameInBar, to: surfaceView)
        let topLeftIconsRect = CGRect(
            x: iconsInSurface.origin.x,
            y: surfaceView.bounds.height - iconsInSurface.maxY,
            width: iconsInSurface.width,
            height: iconsInSurface.height
        )
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        cachedLensedTexture = LiquidGlassLensTexture.capture(
            view: lensedRow,
            frameInSurface: topLeftIconsRect,
            device: device,
            scale: scale
        )
    }

    private var tabSlotWidth: CGFloat {
        max(1, (bounds.width - 8) / CGFloat(max(1, items.count)))
    }

    private func renderLens() {
        let slotWidth = tabSlotWidth
        let restingSize = CGSize(width: slotWidth - 4, height: max(20, bounds.height - 8))
        let activeSize = CGSize(width: slotWidth + 14, height: bounds.height + 10)

        let w = restingSize.width + (activeSize.width - restingSize.width) * interactionProgress
        let h = restingSize.height + (activeSize.height - restingSize.height) * interactionProgress
        let centerY = bounds.height * 0.5
        let lensRect = CGRect(x: currentLensCenterX - w * 0.5, y: centerY - h * 0.5, width: w, height: h)
        let lensCorner = min(w, h) * 0.5

        // 1. Resting tinted pill (visible at rest, fades out during drag)
        restingBackdrop.frame = lensRect
        restingBackdrop.layer?.cornerRadius = lensCorner
        restingBackdrop.alphaValue = max(0, 1 - interactionProgress * 1.1)

        // 2. Active clear glass lens + lensed icons inside its contentView + UIKit flex squash/stretch
        let flex = flexAnimator.flex
        let flexedWidth = lensRect.width * flex.scaleX
        let flexedHeight = lensRect.height * flex.scaleY
        let flexedLensRect = CGRect(
            x: currentLensCenterX - flexedWidth * 0.5 + flex.driftX,
            y: centerY - flexedHeight * 0.5 + flex.driftY,
            width: flexedWidth,
            height: flexedHeight
        )
        let flexedCorner = min(flexedLensRect.width, flexedLensRect.height) * 0.5

        if #available(macOS 26.0, *), let clearGlass = backdropView as? NSGlassEffectView, let hostContent = clearGlass.superview {
            clearGlass.isHidden = interactionProgress <= 0.01
            clearGlass.frame = convert(flexedLensRect, to: hostContent)
            clearGlass.cornerRadius = flexedCorner
            clearGlass.alphaValue = 0.45 * interactionProgress
        }

        // 3. Inverse-mask unlensedRow outside flexedLensRect during drag; at rest keep unlensedRow unmasked & tint selected icon blue (filled)
        let isIdle = interactionProgress <= 0.01
        if lastRestIsIdle != isIdle || lastRestSelectedIndex != selectedIndex {
            lastRestIsIdle = isIdle
            lastRestSelectedIndex = selectedIndex
            for (i, subview) in unlensedRow.arrangedSubviews.enumerated() {
                if let iv = subview as? NSImageView, i < items.count {
                    let isSelectedAtRest = isIdle && i == selectedIndex
                    iv.image = symbolImage(for: items[i], filled: isSelectedAtRest)
                    iv.contentTintColor = isSelectedAtRest
                        ? .systemBlue
                        : NSColor.labelColor.withAlphaComponent(0.9)
                    iv.needsDisplay = true
                }
            }
            unlensedRow.layoutSubtreeIfNeeded()
        }

        let outerBounds = bounds
        let activePinch = interactionProgress > 0.01 ? 4.5 * interactionProgress : 0.0
        let lensCenterInOuter = currentLensCenterX
        if outerBounds.width > 0 && outerBounds.height > 0 {
            let pinchPath = pinchedOuterBarPath(
                bounds: outerBounds,
                lensCenterX: lensCenterInOuter,
                lensHalfWidth: flexedLensRect.width * 0.45,
                pinchAmount: activePinch
            )
            if let visual = outerGlassView as? NSVisualEffectView {
                visual.maskImage = maskImage(from: pinchPath, size: outerBounds.size)
            }
            outerBarMaskLayer.path = pinchPath
            outerBarMaskLayer.fillRule = .nonZero
            outerMaskContainer.layer?.mask = outerBarMaskLayer
            outerRimGradientLayer.frame = outerBounds
            outerRimMaskLayer.frame = outerBounds
            outerRimMaskLayer.path = pinchPath
        } else {
            outerMaskContainer.layer?.mask = nil
            outerRimMaskLayer.path = nil
        }

        if interactionProgress > 0.01 && unlensedRow.bounds.width > 0 && unlensedRow.bounds.height > 0 {
            let holeInUnlensed = convert(flexedLensRect, to: unlensedRow)
            let unlensedPath = CGMutablePath()
            unlensedPath.addRect(unlensedRow.bounds)
            unlensedPath.addRoundedRect(in: holeInUnlensed, cornerWidth: flexedCorner, cornerHeight: flexedCorner)
            unlensedMaskLayer.path = unlensedPath
            unlensedMaskLayer.fillRule = .evenOdd
            unlensedRow.layer?.mask = unlensedMaskLayer
        } else {
            unlensedRow.layer?.mask = nil
        }

        // 4. Metal optical refraction + RGB chromatic dispersion over lensed icons & outer bar edges
        if let surfaceView {
            if cachedLensedTexture == nil {
                refreshLensedTexture()
            }
            let lensInSurface = convert(flexedLensRect, to: surfaceView)
            let lensTopLeft = CGRect(
                x: lensInSurface.origin.x,
                y: surfaceView.bounds.height - lensInSurface.maxY,
                width: lensInSurface.width,
                height: lensInSurface.height
            )
            let barInSurface = convert(bounds, to: surfaceView)
            let barTopLeft = CGRect(
                x: barInSurface.origin.x,
                y: surfaceView.bounds.height - barInSurface.maxY,
                width: barInSurface.width,
                height: barInSurface.height
            )
            surfaceView.update(
                lensFrameTopLeft: lensTopLeft,
                barFrameTopLeft: barTopLeft,
                interactionProgress: interactionProgress,
                lensedTexture: cachedLensedTexture
            )
        }
    }

    private func pinchedOuterBarPath(
        bounds: CGRect,
        lensCenterX: CGFloat,
        lensHalfWidth: CGFloat,
        pinchAmount: CGFloat
    ) -> CGPath {
        let r = bounds.height * 0.5
        let path = CGMutablePath()
        let steps = 48
        let minX = r
        let maxX = max(r, bounds.width - r)

        // Top edge (left to right) with smooth cosine pinch under the lens
        path.move(to: CGPoint(x: 0, y: r))
        path.addArc(center: CGPoint(x: r, y: r), radius: r, startAngle: .pi, endAngle: .pi * 0.5, clockwise: true)
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let x = minX + (maxX - minX) * t
            let d = abs(x - lensCenterX) / max(lensHalfWidth, 1)
            let taper = min(1, (x - minX) / 14) * min(1, (maxX - x) / 14)
            let dip = d < 1 ? (0.5 * (1 + cos(d * .pi)) * pinchAmount * taper) : 0
            path.addLine(to: CGPoint(x: x, y: bounds.height - dip))
        }
        path.addArc(center: CGPoint(x: bounds.width - r, y: r), radius: r, startAngle: .pi * 0.5, endAngle: -.pi * 0.5, clockwise: true)
        // Bottom edge (right to left) with matching inward pinch
        for i in (0...steps).reversed() {
            let t = CGFloat(i) / CGFloat(steps)
            let x = minX + (maxX - minX) * t
            let d = abs(x - lensCenterX) / max(lensHalfWidth, 1)
            let taper = min(1, (x - minX) / 14) * min(1, (maxX - x) / 14)
            let dip = d < 1 ? (0.5 * (1 + cos(d * .pi)) * pinchAmount * taper) : 0
            path.addLine(to: CGPoint(x: x, y: dip))
        }
        path.addArc(center: CGPoint(x: r, y: r), radius: r, startAngle: -.pi * 0.5, endAngle: -.pi, clockwise: true)
        path.closeSubpath()
        return path
    }

    private func maskImage(from path: CGPath, size: CGSize) -> NSImage {
        let image = NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            return true
        }
        image.isTemplate = false
        return image
    }

    // MARK: - Debug / Preview Helper

    public func setPreviewState(lensCenterX: CGFloat, interactionProgress: CGFloat) {
        self.currentLensCenterX = lensCenterX
        self.targetLensCenterX = lensCenterX
        self.interactionProgress = interactionProgress
        self.targetInteractionProgress = interactionProgress
        renderLens()
    }

    // MARK: - Mouse Drag & Click

    public override func mouseDown(with event: NSEvent) {
        isDragging = true
        targetInteractionProgress = 1.0
        updateDrag(with: event)
        startAnimationLoop()
    }

    public override func mouseDragged(with event: NSEvent) {
        updateDrag(with: event)
    }

    public override func mouseUp(with event: NSEvent) {
        isDragging = false
        targetInteractionProgress = 0.0
        let localX = convert(event.locationInWindow, from: nil).x
        let raw = Int(floor((localX - 4) / tabSlotWidth))
        let clamped = max(0, min(raw, items.count - 1))
        select(index: clamped)
        startAnimationLoop()
    }

    private func updateDrag(with event: NSEvent) {
        let localX = convert(event.locationInWindow, from: nil).x
        let minX = 4 + tabSlotWidth * 0.5
        let maxX = bounds.width - 4 - tabSlotWidth * 0.5
        targetLensCenterX = max(minX, min(localX, maxX))
    }

    private func select(index: Int) {
        selectedIndex = index
        targetLensCenterX = 4 + (CGFloat(index) + 0.5) * tabSlotWidth
        onSelect?(index, items[index])
    }

    private func startAnimationLoop() {
        guard animationTimer == nil else { return }
        lastFrameTime = CACurrentMediaTime()
        animationTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stepAnimation()
            }
        }
    }

    private func stepAnimation() {
        let now = CACurrentMediaTime()
        let dt = max(1.0 / 240.0, min(now - lastFrameTime, 0.05))
        lastFrameTime = now

        let xAlpha: CGFloat = isDragging ? 0.45 : 0.22
        let pAlpha: CGFloat = 0.22
        currentLensCenterX += (targetLensCenterX - currentLensCenterX) * xAlpha
        interactionProgress += (targetInteractionProgress - interactionProgress) * pAlpha

        let slotWidth = tabSlotWidth
        let lensSize = CGSize(width: slotWidth + 14, height: bounds.height + 10)
        lensMotion.add(position: CGPoint(x: currentLensCenterX, y: bounds.height * 0.5), timestamp: now)
        let flexTarget = (isDragging || interactionProgress > 0.05)
            ? LiquidLensFlex.target(size: lensSize, velocity: lensMotion.velocity, acceleration: lensMotion.acceleration)
            : .identity
        flexAnimator.step(toward: flexTarget, size: lensSize, isTracking: isDragging, deltaTime: dt)

        renderLens()

        if !isDragging &&
            abs(targetLensCenterX - currentLensCenterX) < 0.25 &&
            abs(targetInteractionProgress - interactionProgress) < 0.01 &&
            flexAnimator.isSettled {
            currentLensCenterX = targetLensCenterX
            interactionProgress = targetInteractionProgress
            flexAnimator.reset()
            lensMotion.reset()
            renderLens()
            animationTimer?.invalidate()
            animationTimer = nil
        }
    }
}
