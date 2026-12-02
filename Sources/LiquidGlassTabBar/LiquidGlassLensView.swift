import AppKit
import Metal
import MetalKit

/// Captures an `NSView` (e.g. the tab icons stack) into a Retina `MTLTexture`
/// with exact coordinate mapping into the lens view.
@MainActor
public struct LiquidGlassLensContentSource {
    public let texture: MTLTexture
    public let contentFrameInLens: CGRect

    public init(texture: MTLTexture, contentFrameInLens: CGRect) {
        self.texture = texture
        self.contentFrameInLens = contentFrameInLens
    }

    public static func capture(
        view: NSView,
        frameInLens: CGRect,
        device: MTLDevice,
        scale: CGFloat
    ) -> LiquidGlassLensContentSource? {
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let widthPx = max(1, Int(ceil(bounds.width * scale)))
        let heightPx = max(1, Int(ceil(bounds.height * scale)))

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: widthPx,
                height: heightPx,
                bitsPerComponent: 8,
                bytesPerRow: widthPx * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        ctx.scaleBy(x: scale, y: scale)
        view.layoutSubtreeIfNeeded()
        if let rep = view.bitmapImageRepForCachingDisplay(in: bounds) {
            view.cacheDisplay(in: bounds, to: rep)
            if let cg = rep.cgImage {
                ctx.draw(cg, in: bounds)
            }
        }

        guard let data = ctx.data else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: widthPx,
            height: heightPx,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(
            region: MTLRegionMake2D(0, 0, widthPx, heightPx),
            mipmapLevel: 0,
            withBytes: data,
            bytesPerRow: widthPx * 4
        )
        return LiquidGlassLensContentSource(texture: texture, contentFrameInLens: frameInLens)
    }
}

/// Runtime-compiled Metal lens renderer modeled after Telegram macOS's `LiquidGlassLensView`.
/// - At rest (`interactionProgress == 0`): renders only the clean tinted selection pill.
/// - Active (`interactionProgress > 0`): refracts the captured `contentSource` icons with
///   capsule SDF dome distortion, RGB chromatic dispersion, and a Fresnel rim highlight.
@MainActor
public final class LiquidGlassLensView: MTKView, MTKViewDelegate {
    private struct LensUniforms {
        var viewSize: SIMD2<Float>
        var lensRect: SIMD4<Float>       // x, y, width, height in top-left points
        var contentRect: SIMD4<Float>    // iconsRow rect in top-left points
        var interactionProgress: Float   // 0 = resting pill, 1 = active refractive lens
        var cornerRadius: Float
        var chromaticStrength: Float
        var _pad: Float = 0
        var restingTint: SIMD4<Float>
    }

    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var contentSource: LiquidGlassLensContentSource?
    private var uniforms = LensUniforms(
        viewSize: .zero,
        lensRect: .zero,
        contentRect: .zero,
        interactionProgress: 0,
        cornerRadius: 19,
        chromaticStrength: 0.014,
        restingTint: SIMD4<Float>(1, 1, 1, 0.14)
    )

    public static func make(frame: CGRect) -> LiquidGlassLensView? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        return LiquidGlassLensView(frame: frame, metalDevice: device)
    }

    public init(frame: CGRect, metalDevice: MTLDevice) {
        super.init(frame: frame, device: metalDevice)
        configure(device: metalDevice)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configure(device: MTLDevice) {
        wantsLayer = true
        layer?.isOpaque = false
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        colorPixelFormat = .bgra8Unorm
        isPaused = true
        enableSetNeedsDisplay = true
        delegate = self

        commandQueue = device.makeCommandQueue()

        do {
            let library = try device.makeLibrary(source: Self.metalSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "lensVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "lensFragment")
            descriptor.colorAttachments[0].pixelFormat = colorPixelFormat
            descriptor.colorAttachments[0].isBlendingEnabled = true
            descriptor.colorAttachments[0].rgbBlendOperation = .add
            descriptor.colorAttachments[0].alphaBlendOperation = .add
            descriptor.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            descriptor.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            descriptor.colorAttachments[0].sourceAlphaBlendFactor = .one
            descriptor.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            NSLog("LiquidGlassLensView Metal compile error: \(error)")
        }
    }

    public func update(
        lensFrameTopLeft: CGRect,
        interactionProgress: CGFloat,
        restingTintColor: NSColor,
        contentSource: LiquidGlassLensContentSource?
    ) {
        self.contentSource = contentSource
        let tint = restingTintColor.usingColorSpace(.sRGB) ?? restingTintColor
        uniforms.viewSize = SIMD2<Float>(Float(bounds.width), Float(bounds.height))
        uniforms.lensRect = SIMD4<Float>(
            Float(lensFrameTopLeft.origin.x),
            Float(lensFrameTopLeft.origin.y),
            Float(lensFrameTopLeft.width),
            Float(lensFrameTopLeft.height)
        )
        let cf = contentSource?.contentFrameInLens ?? CGRect(origin: .zero, size: bounds.size)
        uniforms.contentRect = SIMD4<Float>(
            Float(cf.origin.x),
            Float(cf.origin.y),
            Float(cf.width),
            Float(cf.height)
        )
        uniforms.interactionProgress = Float(max(0, min(1, interactionProgress)))
        uniforms.cornerRadius = Float(min(lensFrameTopLeft.width, lensFrameTopLeft.height) * 0.5)
        uniforms.restingTint = SIMD4<Float>(
            Float(tint.redComponent),
            Float(tint.greenComponent),
            Float(tint.blueComponent),
            Float(tint.alphaComponent)
        )
        needsDisplay = true
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    public func draw(in view: MTKView) {
        guard let pipelineState,
              let commandBuffer = commandQueue?.makeCommandBuffer(),
              let renderPass = currentRenderPassDescriptor,
              let drawable = currentDrawable,
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass) else {
            return
        }

        encoder.setRenderPipelineState(pipelineState)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<LensUniforms>.stride, index: 0)
        if let texture = contentSource?.texture {
            encoder.setFragmentTexture(texture, index: 0)
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct LensUniforms {
        float2 viewSize;
        float4 lensRect;
        float4 contentRect;
        float interactionProgress;
        float cornerRadius;
        float chromaticStrength;
        float _pad;
        float4 restingTint;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut lensVertex(uint vid [[vertex_id]]) {
        float2 positions[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        float2 uvs[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };
        VertexOut out;
        out.position = float4(positions[vid], 0.0, 1.0);
        out.uv = uvs[vid];
        return out;
    }

    float sdRoundedBox(float2 p, float2 halfSize, float radius) {
        float2 q = abs(p) - halfSize + radius;
        return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
    }

    float4 sampleContent(texture2d<float> tex, sampler s, float2 pixelPos, float4 contentRect) {
        float2 uv = (pixelPos - contentRect.xy) / max(contentRect.zw, float2(1.0));
        if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
            return float4(0.0);
        }
        return tex.sample(s, uv);
    }

    fragment float4 lensFragment(
        VertexOut in [[stage_in]],
        constant LensUniforms &u [[buffer(0)]],
        texture2d<float> contentTex [[texture(0)]]
    ) {
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);

        float2 pixelPos = in.uv * u.viewSize;
        float2 lensCenter = u.lensRect.xy + u.lensRect.zw * 0.5;
        float2 halfSize = u.lensRect.zw * 0.5;
        float2 rel = pixelPos - lensCenter;

        float sdf = sdRoundedBox(rel, halfSize, u.cornerRadius);
        float aa = 1.0 - smoothstep(-0.75, 0.75, sdf);
        if (aa <= 0.001) {
            return float4(0.0);
        }

        float active = u.interactionProgress;

        // At rest (active ~ 0): only draw the clean resting selection capsule behind icons
        if (active <= 0.01) {
            return float4(u.restingTint.rgb, u.restingTint.a * aa);
        }

        // Optical dome refraction + radial magnification toward lens center
        float rimT = clamp(1.0 - (-sdf / max(min(halfSize.x, halfSize.y), 1.0)), 0.0, 1.0);
        float dome = pow(rimT, 2.4);
        float2 dir = length(rel) > 0.001 ? normalize(rel) : float2(0.0);

        float2 magPos = lensCenter + rel * (1.0 - 0.16 * active);
        float2 refractPx = -dir * dome * (8.0 * active);
        float2 caPx = dir * dome * (u.chromaticStrength * u.lensRect.w * active);

        float4 rSample = sampleContent(contentTex, s, magPos + refractPx + caPx, u.contentRect);
        float4 gSample = sampleContent(contentTex, s, magPos + refractPx, u.contentRect);
        float4 bSample = sampleContent(contentTex, s, magPos + refractPx - caPx, u.contentRect);
        float4 refractedIcon = float4(rSample.r, gSample.g, bSample.b, gSample.a);

        // Specular Fresnel rim highlight
        float rimGlow = smoothstep(0.65, 0.98, rimT) * active;
        float3 rimRGB = float3(1.0) * (rimGlow * 0.32);

        float4 resting = u.restingTint * (1.0 - active * 0.85);
        float3 outRGB = mix(resting.rgb, refractedIcon.rgb, refractedIcon.a) + rimRGB;
        float outA = max(resting.a, max(refractedIcon.a, rimGlow * 0.35)) * aa;
        return float4(outRGB, outA);
    }
    """
}
