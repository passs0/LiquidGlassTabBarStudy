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

/// AppKit floating Liquid Glass tab bar modeled on Telegram macOS's architecture:
/// - Outer bar: `NSGlassEffectView` (`style = .regular`)
/// - Active drag/tap lens: `NSGlassEffectView` (`style = .clear`) for backdrop refraction
///   paired with `LiquidGlassLensView` (Metal SDF refraction + chromatic dispersion over `iconsRow` texture)
@MainActor
public final class LiquidGlassTabBarView: NSView {
    public override var isFlipped: Bool { true }

    private let items: [LiquidGlassTabItem]
    private var selectedIndex: Int = 0
    private var onSelect: ((Int, LiquidGlassTabItem) -> Void)?

    private let outerGlassContainer: NSView
    private let clearLensBackdrop: NSView?
    private let iconsRow = NSStackView()
    private var iconImageViews: [NSImageView] = []
    private var lensView: LiquidGlassLensView?
    private var cachedSource: LiquidGlassLensContentSource?
    private let iconsMaskLayer = CAShapeLayer()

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
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = 25
            self.outerGlassContainer = glass

            let clearGlass = NSGlassEffectView()
            clearGlass.style = .clear
            clearGlass.alphaValue = 0
            self.clearLensBackdrop = clearGlass
        } else {
            let visual = NSVisualEffectView()
            visual.material = .hudWindow
            visual.blendingMode = .behindWindow
            visual.state = .active
            visual.wantsLayer = true
            visual.layer?.cornerRadius = 25
            visual.layer?.masksToBounds = true
            self.outerGlassContainer = visual
            self.clearLensBackdrop = nil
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
        outerGlassContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(outerGlassContainer)

        if let clearLensBackdrop {
            clearLensBackdrop.wantsLayer = true
            addSubview(clearLensBackdrop)
        }

        iconsRow.orientation = .horizontal
        iconsRow.distribution = .fillEqually
        iconsRow.spacing = 0
        iconsRow.wantsLayer = true
        iconsRow.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconsRow)

        for (index, item) in items.enumerated() {
            let imageView = NSImageView()
            imageView.image = NSImage(systemSymbolName: item.symbolName, accessibilityDescription: item.title)
            imageView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
            imageView.contentTintColor = index == selectedIndex ? .systemBlue : .labelColor.withAlphaComponent(0.85)
            imageView.imageAlignment = .alignCenter
            iconImageViews.append(imageView)
            iconsRow.addArrangedSubview(imageView)
        }

        if let lens = LiquidGlassLensView.make(frame: .zero) {
            lens.translatesAutoresizingMaskIntoConstraints = false
            // Place lens behind iconsRow at rest? We keep it above iconsRow and mask iconsRow inside lensRect when active,
            // while at rest (interactionProgress == 0) lensView only draws the resting pill and we order iconsRow above it.
            addSubview(lens)
            self.lensView = lens

            NSLayoutConstraint.activate([
                lens.leadingAnchor.constraint(equalTo: leadingAnchor),
                lens.trailingAnchor.constraint(equalTo: trailingAnchor),
                lens.topAnchor.constraint(equalTo: topAnchor, constant: -8),
                lens.bottomAnchor.constraint(equalTo: bottomAnchor, constant: 8)
            ])
        }

        NSLayoutConstraint.activate([
            outerGlassContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            outerGlassContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            outerGlassContainer.topAnchor.constraint(equalTo: topAnchor),
            outerGlassContainer.bottomAnchor.constraint(equalTo: bottomAnchor),

            iconsRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            iconsRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            iconsRow.topAnchor.constraint(equalTo: topAnchor),
            iconsRow.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    public override func layout() {
        super.layout()
        if #available(macOS 26.0, *), let glass = outerGlassContainer as? NSGlassEffectView {
            glass.cornerRadius = bounds.height * 0.5
        }
        let slotWidth = tabSlotWidth
        let center = 6 + (CGFloat(selectedIndex) + 0.5) * slotWidth
        if currentLensCenterX == 0 {
            currentLensCenterX = center
            targetLensCenterX = center
        }
        refreshContentSource()
        renderLens()
    }

    private var tabSlotWidth: CGFloat {
        max(1, (bounds.width - 12) / CGFloat(max(1, items.count)))
    }

    private func refreshContentSource() {
        guard let lensView, let device = lensView.device, bounds.width > 0, bounds.height > 0 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        // Reset mask before capturing clean icons
        iconsRow.layer?.mask = nil
        let frameInLens = convert(iconsRow.frame, to: lensView)
        cachedSource = LiquidGlassLensContentSource.capture(
            view: iconsRow,
            frameInLens: frameInLens,
            device: device,
            scale: scale
        )
    }

    private func renderLens() {
        guard let lensView else { return }
        let slotWidth = tabSlotWidth
        let restingSize = CGSize(width: slotWidth - 6, height: max(20, bounds.height - 8))
        let activeSize = CGSize(width: slotWidth + 14, height: bounds.height + 10)

        let w = restingSize.width + (activeSize.width - restingSize.width) * interactionProgress
        let h = restingSize.height + (activeSize.height - restingSize.height) * interactionProgress
        let centerY = lensView.bounds.height * 0.5
        let lensRectInLens = CGRect(x: currentLensCenterX - w * 0.5, y: centerY - h * 0.5, width: w, height: h)
        let lensRectInBar = convert(lensRectInLens, from: lensView)

        if #available(macOS 26.0, *), let clearBackdrop = clearLensBackdrop as? NSGlassEffectView {
            clearBackdrop.frame = lensRectInBar
            clearBackdrop.cornerRadius = min(w, h) * 0.5
            clearBackdrop.alphaValue = interactionProgress
        }

        // At rest: keep iconsRow cleanly above the resting pill with zero masking.
        // Active: mask out iconsRow inside lensRect so the Metal shader refracts them cleanly without doubling.
        if interactionProgress > 0.01 {
            if let lensSuperview = lensView.superview {
                lensSuperview.addSubview(lensView, positioned: .above, relativeTo: iconsRow)
            }
            let maskBounds = iconsRow.bounds
            let holeInIcons = convert(lensRectInBar, to: iconsRow)
            let path = CGMutablePath()
            path.addRect(maskBounds)
            path.addRoundedRect(in: holeInIcons, cornerWidth: min(w, h) * 0.5, cornerHeight: min(w, h) * 0.5)
            iconsMaskLayer.path = path
            iconsMaskLayer.fillRule = .evenOdd
            iconsRow.layer?.mask = iconsMaskLayer
        } else {
            if let lensSuperview = lensView.superview {
                lensSuperview.addSubview(lensView, positioned: .below, relativeTo: iconsRow)
            }
            iconsRow.layer?.mask = nil
        }

        lensView.update(
            lensFrameTopLeft: lensRectInLens,
            interactionProgress: interactionProgress,
            restingTintColor: NSColor.labelColor.withAlphaComponent(0.14),
            contentSource: cachedSource
        )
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
        for (i, iv) in iconImageViews.enumerated() {
            iv.contentTintColor = i == index ? .systemBlue : .labelColor.withAlphaComponent(0.85)
        }
        refreshContentSource()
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
