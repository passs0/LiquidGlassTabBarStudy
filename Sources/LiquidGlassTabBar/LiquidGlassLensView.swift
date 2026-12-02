import AppKit
import Metal
import MetalKit

/// Represents a captured offscreen layer (e.g., tab icons + badges) that the
/// Metal lens shader refracts and disperses when sliding over it.
@MainActor
public struct LiquidGlassLensContentSource {
    public let texture: MTLTexture
    public let frameInBar: CGRect

    public init(texture: MTLTexture, frameInBar: CGRect) {
        self.texture = texture
        self.frameInBar = frameInBar
    }

    /// Captures an `NSView` (such as the tab icons stack) into a Retina `MTLTexture`.
    public static func capture(view: NSView, inBarBounds bounds: CGRect, device: MTLDevice, scale: CGFloat) -> LiquidGlassLensContentSource? {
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
        if let layer = view.layer {
            layer.render(in: ctx)
        } else if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            if let cg = rep.cgImage {
                ctx.draw(cg, in: view.bounds)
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
        return LiquidGlassLensContentSource(texture: texture, frameInBar: bounds)
    }
}

/// Runtime-compiled Metal lens renderer modeled after Telegram macOS's `LiquidGlassLensView`.
/// Uses `MTLDevice.makeLibrary(source:options:)` so it compiles without Xcode's `metal` CLI.
@MainActor
public final class LiquidGlassLensView: MTKView, MTKViewDelegate {
    private struct LensUniforms {
        var viewSize: SIMD2<Float>
        var lensRect: SIMD4<Float>       // x, y, width, height in points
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
        interactionProgress: 0,
        cornerRadius: 20,
        chromaticStrength: 0.018,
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
        lensFrame: CGRect,
        interactionProgress: CGFloat,
        restingTintColor: NSColor,
        contentSource: LiquidGlassLensContentSource?
    ) {
        self.contentSource = contentSource
        let tint = restingTintColor.usingColorSpace(.sRGB) ?? restingTintColor
        uniforms.viewSize = SIMD2<Float>(Float(bounds.width), Float(bounds.height))
        uniforms.lensRect = SIMD4<Float>(
            Float(lensFrame.origin.x),
            Float(lensFrame.origin.y),
            Float(lensFrame.width),
            Float(lensFrame.height)
        )
        uniforms.interactionProgress = Float(max(0, min(1, interactionProgress)))
        uniforms.cornerRadius = Float(min(lensFrame.width, lensFrame.height) * 0.5)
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
        float aa = 1.0 - smoothstep(-1.0, 1.0, sdf);
        if (aa <= 0.001) {
            return float4(0.0);
        }

        // Normalized radial dome normal for optical refraction near the lens rim
        float rimT = clamp(1.0 - (-sdf / max(min(halfSize.x, halfSize.y), 1.0)), 0.0, 1.0);
        float dome = pow(rimT, 2.2);
        float2 dir = length(rel) > 0.001 ? normalize(rel) : float2(0.0);

        float active = u.interactionProgress;
        float2 refractOffset = -dir * dome * (0.045 * active);
        float2 caOffset = dir * dome * (u.chromaticStrength * active);

        // Magnification inward toward lens center when active
        float2 uvCenter = lensCenter / u.viewSize;
        float2 baseUV = mix(in.uv, uvCenter + (in.uv - uvCenter) * (1.0 - 0.14 * active), active);

        float r = contentTex.sample(s, baseUV + refractOffset + caOffset).r;
        float g = contentTex.sample(s, baseUV + refractOffset).g;
        float b = contentTex.sample(s, baseUV + refractOffset - caOffset).b;
        float a = contentTex.sample(s, baseUV + refractOffset).a;
        float4 refractedIcon = float4(r, g, b, a);

        // Specular Fresnel rim highlight
        float rimGlow = smoothstep(0.68, 0.98, rimT) * active;
        float4 rimColor = float4(1.0, 1.0, 1.0, rimGlow * 0.28);

        // Blend resting tinted capsule (idle) -> clear refractive lens (active)
        float4 resting = u.restingTint * (1.0 - active * 0.75);
        float4 combined = mix(resting, refractedIcon, refractedIcon.a);
        combined.rgb += rimColor.rgb * rimColor.a;
        combined.a = max(combined.a, max(resting.a, rimColor.a)) * aa;
        return combined;
    }
    """
}
