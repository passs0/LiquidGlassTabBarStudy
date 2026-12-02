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
    private let outerGlassView: NSView
    private let restingBackdrop = NSView()
    private let backdropView: NSView?
    private let unlensedRow = NSStackView()
    private let lensedRow = NSStackView()
    private let unlensedMaskLayer = CAShapeLayer()
    private var surfaceView: LiquidGlassLensSurfaceView?

    private var currentLensCenterX: CGFloat = 0
    private var targetLensCenterX: CGFloat = 0
    private var interactionProgress: CGFloat = 0
    private var targetInteractionProgress: CGFloat = 0
    private var animationTimer: Timer?
    private var isDragging = false

    public init(
        items: [LiquidGlassTabItem],
        initialSelection: Int = 0,
        onSelect: ((Int, LiquidGlassTabItem) -> Void)? = nil
    ) {
        self.items = items
        self.selectedIndex = max(0, min(initialSelection, items.count - 1))
        self.onSelect = onSelect

        if #available(macOS 26.0, *) {
            let container = NSGlassEffectContainerView()
            container.spacing = 8
            self.glassHostView = container

            let outer = NSGlassEffectView()
            outer.style = .regular
            outer.cornerRadius = 25
            self.outerGlassView = outer

            let clear = NSGlassEffectView()
            clear.style = .clear
            clear.alphaValue = 0
            self.backdropView = clear
        } else {
            self.glassHostView = NSView()

            let visual = NSVisualEffectView()
            visual.material = .hudWindow
            visual.blendingMode = .behindWindow
            visual.state = .active
            visual.wantsLayer = true
            visual.layer?.cornerRadius = 25
            visual.layer?.masksToBounds = true
            self.outerGlassView = visual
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

        // 1. Outer bar (`NSGlassEffectView.regular`) with `restingBackdrop` + `unlensedRow` inside its `contentView`
        outerGlassView.translatesAutoresizingMaskIntoConstraints = false
        hostContent.addSubview(outerGlassView)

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
        if #available(macOS 26.0, *), let clearGlass = backdropView as? NSGlassEffectView {
            clearGlass.wantsLayer = true
            let clearContent = NSView()
            clearContent.wantsLayer = true
            clearContent.layer?.masksToBounds = true
            configureIconStack(lensedRow, tintColor: .systemBlue, useAutoLayout: false)
            clearContent.addSubview(lensedRow)
            clearGlass.contentView = clearContent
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
            glassHostView.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassHostView.trailingAnchor.constraint(equalTo: trailingAnchor),
            glassHostView.topAnchor.constraint(equalTo: topAnchor),
            glassHostView.bottomAnchor.constraint(equalTo: bottomAnchor),

            outerGlassView.leadingAnchor.constraint(equalTo: hostContent.leadingAnchor),
            outerGlassView.trailingAnchor.constraint(equalTo: hostContent.trailingAnchor),
            outerGlassView.topAnchor.constraint(equalTo: hostContent.topAnchor),
            outerGlassView.bottomAnchor.constraint(equalTo: hostContent.bottomAnchor),

            unlensedRow.leadingAnchor.constraint(equalTo: outerContent.leadingAnchor, constant: 6),
            unlensedRow.trailingAnchor.constraint(equalTo: outerContent.trailingAnchor, constant: -6),
            unlensedRow.topAnchor.constraint(equalTo: outerContent.topAnchor),
            unlensedRow.bottomAnchor.constraint(equalTo: outerContent.bottomAnchor)
        ])
    }

    private func configureIconStack(_ stack: NSStackView, tintColor: NSColor, useAutoLayout: Bool = true) {
        stack.orientation = .horizontal
        stack.distribution = .fillEqually
        stack.spacing = 0
        stack.wantsLayer = true
        stack.translatesAutoresizingMaskIntoConstraints = !useAutoLayout

        for item in items {
            let imageView = NSImageView()
            imageView.image = NSImage(systemSymbolName: item.symbolName, accessibilityDescription: item.title)
            imageView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
            imageView.contentTintColor = tintColor
            imageView.imageAlignment = .alignCenter
            stack.addArrangedSubview(imageView)
        }
    }

    public override func layout() {
        super.layout()
        if #available(macOS 26.0, *), let glass = outerGlassView as? NSGlassEffectView {
            glass.cornerRadius = bounds.height * 0.5
        }
        let slotWidth = tabSlotWidth
        let center = 6 + (CGFloat(selectedIndex) + 0.5) * slotWidth
        if currentLensCenterX == 0 {
            currentLensCenterX = center
            targetLensCenterX = center
        }
        renderLens()
    }

    private var tabSlotWidth: CGFloat {
        max(1, (bounds.width - 12) / CGFloat(max(1, items.count)))
    }

    private func renderLens() {
        let slotWidth = tabSlotWidth
        let restingSize = CGSize(width: slotWidth - 6, height: max(20, bounds.height - 8))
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

        // 2. Active clear glass lens + lensed icons inside its contentView
        if #available(macOS 26.0, *), let clearGlass = backdropView as? NSGlassEffectView {
            clearGlass.frame = lensRect
            clearGlass.cornerRadius = lensCorner
            clearGlass.alphaValue = interactionProgress

            // Position lensedRow inside clearGlass's contentView so its icons align 1:1 with unlensedRow
            let iconsRectInBar = CGRect(x: 6, y: 0, width: bounds.width - 12, height: bounds.height)
            let iconsRectInClear = CGRect(
                x: iconsRectInBar.origin.x - lensRect.origin.x,
                y: iconsRectInBar.origin.y - lensRect.origin.y,
                width: iconsRectInBar.width,
                height: iconsRectInBar.height
            )
            lensedRow.frame = iconsRectInClear
            lensedRow.layoutSubtreeIfNeeded()
            let mag = 1.0 + 0.16 * interactionProgress
            let px = currentLensCenterX - iconsRectInBar.origin.x
            let py = iconsRectInBar.height * 0.5
            var transform = CATransform3DIdentity
            transform = CATransform3DTranslate(transform, px, py, 0)
            transform = CATransform3DScale(transform, mag, mag, 1)
            transform = CATransform3DTranslate(transform, -px, -py, 0)
            lensedRow.layer?.transform = transform
        }

        // 3. Inverse-mask unlensedRow outside lensRect during drag; at rest keep unlensedRow unmasked & tint selected icon blue
        for (i, subview) in unlensedRow.arrangedSubviews.enumerated() {
            if let iv = subview as? NSImageView {
                iv.contentTintColor = (interactionProgress <= 0.01 && i == selectedIndex)
                    ? .systemBlue
                    : NSColor.labelColor.withAlphaComponent(0.85)
            }
        }

        if interactionProgress > 0.01 && unlensedRow.bounds.width > 0 && unlensedRow.bounds.height > 0 {
            let holeInUnlensed = convert(lensRect, to: unlensedRow)
            let unlensedPath = CGMutablePath()
            unlensedPath.addRect(unlensedRow.bounds)
            unlensedPath.addRoundedRect(in: holeInUnlensed, cornerWidth: lensCorner, cornerHeight: lensCorner)
            unlensedMaskLayer.path = unlensedPath
            unlensedMaskLayer.fillRule = .evenOdd
            unlensedRow.layer?.mask = unlensedMaskLayer
        } else {
            unlensedRow.layer?.mask = nil
        }

        // 4. Metal specular Fresnel rim highlight
        if let surfaceView {
            let lensInSurface = convert(lensRect, to: surfaceView)
            let topLeftRect = CGRect(
                x: lensInSurface.origin.x,
                y: surfaceView.bounds.height - lensInSurface.maxY,
                width: lensInSurface.width,
                height: lensInSurface.height
            )
            surfaceView.update(lensFrameTopLeft: topLeftRect, interactionProgress: interactionProgress)
        }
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
        let raw = Int(floor((localX - 6) / tabSlotWidth))
        let clamped = max(0, min(raw, items.count - 1))
        select(index: clamped)
        startAnimationLoop()
    }

    private func updateDrag(with event: NSEvent) {
        let localX = convert(event.locationInWindow, from: nil).x
        let minX = 6 + tabSlotWidth * 0.5
        let maxX = bounds.width - 6 - tabSlotWidth * 0.5
        targetLensCenterX = max(minX, min(localX, maxX))
    }

    private func select(index: Int) {
        selectedIndex = index
        targetLensCenterX = 6 + (CGFloat(index) + 0.5) * tabSlotWidth
        onSelect?(index, items[index])
    }

    private func startAnimationLoop() {
        guard animationTimer == nil else { return }
        animationTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stepAnimation()
            }
        }
    }

    private func stepAnimation() {
        let xAlpha: CGFloat = isDragging ? 0.45 : 0.22
        let pAlpha: CGFloat = 0.22
        currentLensCenterX += (targetLensCenterX - currentLensCenterX) * xAlpha
        interactionProgress += (targetInteractionProgress - interactionProgress) * pAlpha

        renderLens()

        if !isDragging &&
            abs(targetLensCenterX - currentLensCenterX) < 0.25 &&
            abs(targetInteractionProgress - interactionProgress) < 0.01 {
            currentLensCenterX = targetLensCenterX
            interactionProgress = targetInteractionProgress
            renderLens()
            animationTimer?.invalidate()
            animationTimer = nil
        }
    }
}
