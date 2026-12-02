# Liquid Glass Bottom Tab Bar Study (macOS)

A technical study and reusable Swift/AppKit/Metal prototype comparing:
1. **Web approximations** (`glisse.kelvinzhang.com`)
2. **Public macOS SwiftUI `.glassEffect` / AppKit `NSGlassEffectView`**
3. **Telegram macOS (`TGUIKit`)** — inspected directly from `/Applications/Telegram.app` + macOS `NSGlassEffectView.h`

---

## 1. Why Public SwiftUI `.glassEffect` & Web Ports Fall Short

### Web (`glisse.kelvinzhang.com`)
- Uses CSS `backdrop-filter`, SVG displacement maps, or WebGL passes over DOM elements.
- Cannot sample native macOS window/desktop compositing layers and has approximate rim physics.

### SwiftUI `.glassEffect(_:in:)` & AppKit `NSGlassEffectView` on macOS 26
From `AppKit/NSGlassEffectView.h` in the macOS SDK:
- `NSGlassEffectView` only guarantees that its own `contentView` is placed inside the glass effect; **it samples the desktop/window backdrop behind the view**, not sibling views in the same window.
- `NSGlassEffectContainerView` explicitly *elevates the z-order of descendants of `contentView`* and merges nearby glass shapes — it does **not** feed sibling icon layers into a refractive lens pass like iOS 26 `UITabBar` does.
- Result: putting `.glassEffect(.clear)` **over** tab icons blurs/replaces them with the desktop behind the app; putting icons **above** `.glassEffect` keeps them sharp but unrefracted.

---

## 2. How Telegram macOS (`TGUIKit`) Solves It

Symbol inspection of `/Applications/Telegram.app/Contents/Frameworks/SharedCore.framework/SharedCore` reveals Telegram's exact hybrid architecture:

1. **Outer Bar (`LiquidGlassView` / `AdaptiveGlassEffectView`):**
   - Uses AppKit's `NSGlassEffectView` (`style = .regular`, `cornerRadius = height / 2`) inside `FlippedGlassEffectContainerView` (`NSGlassEffectContainerView` subclass) for authentic macOS 26 backdrop glass.
2. **Moving Lens (`LiquidGlassLensView`):**
   - A custom AppKit/Metal lens view driven by:
     ```swift
     LiquidGlassLensView.update(
         lensFrame: CGRect,
         interactionProgress: CGFloat, // 0.0 (resting) -> 1.0 (active lens)
         appearance: NSAppearance,
         backingScale: CGFloat,
         animation: LiquidGlassLensAnimation,
         restingBlurRadius: CGFloat,
         restingTintColor: NSColor?,
         restingVisibility: CGFloat,
         contentSources: [LiquidGlassLensContentSource]?
     )
     ```
   - **The key insight (`contentSources`):** Because macOS `NSGlassEffectView` won't refract sibling AppKit/SwiftUI views, Telegram captures the tab icons/badges into `LiquidGlassLensContentSource` textures and feeds them into a **Metal fragment shader** (`default.metallib`).
   - **Dual-state transition (`interactionProgress`):**
     - `0.0` (idle): renders a clean resting tinted capsule behind the active icon.
     - `1.0` (drag/press): expands `lensFrame` slightly beyond the bar height, refracts `contentSources` with capsule SDF + radial dome distortion + RGB chromatic dispersion + Fresnel rim highlight.

---

## 3. Codebase Structure

- [`Sources/LiquidGlassTabBar/LiquidGlassLensView.swift`](Sources/LiquidGlassTabBar/LiquidGlassLensView.swift): `LiquidGlassLensContentSource` texture capture + runtime-compiled Metal (`MTLDevice.makeLibrary(source:)`) SDF refraction & chromatic aberration shader.
- [`Sources/LiquidGlassTabBar/LiquidGlassTabBarView.swift`](Sources/LiquidGlassTabBar/LiquidGlassTabBarView.swift): Reusable `NSView` combining `NSGlassEffectView` (macOS 26+) / `NSVisualEffectView` (macOS 14–25) with `LiquidGlassLensView` and 120Hz spring interpolation.
- [`Sources/LiquidGlassDemo/main.swift`](Sources/LiquidGlassDemo/main.swift): Runnable macOS demo app (`swift run LiquidGlassDemo`).
