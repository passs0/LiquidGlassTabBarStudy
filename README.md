<h1 align="center">LiquidGlassTabBarStudy</h1>

<p align="center">
  A technical study and reusable AppKit + Metal prototype replicating iOS/Telegram macOS Liquid Glass bottom tab bar refraction.
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14.0%2B%20%7C%20Apple%20Silicon-black?logo=apple" alt="macOS 14.0+" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT License" /></a>
</p>

---

## What it does

- **Architecture breakdown ([STUDY.md](STUDY.md)):** Explains why web ports (`glisse`) and macOS SwiftUI `.glassEffect` / `NSGlassEffectView` don't refract sibling icon layers, and how Telegram macOS (`TGUIKit`) pairs `NSGlassEffectView` with an offscreen-captured Metal lens pass (`contentSources`).
- **Hybrid AppKit + Metal tab bar:** Combines `NSGlassEffectView` (macOS 26+, with `NSVisualEffectView` fallback) for the outer bar with a runtime-compiled Metal shader (`LiquidGlassLensView`) for capsule SDF dome refraction, RGB chromatic dispersion, and Fresnel rim highlights.
- **Zero Xcode toolchain required:** Compiles the Metal fragment shader at runtime via `MTLDevice.makeLibrary(source:options:)`.

## Run the demo

```zsh
git clone https://github.com/passs0/LiquidGlassTabBarStudy.git && cd LiquidGlassTabBarStudy
swift run LiquidGlassDemo
```

## Credits

Built with [Google Antigravity](https://antigravity.google) — 100% AI-written code and docs, steered and tested by hand.

## License

[MIT](LICENSE)
