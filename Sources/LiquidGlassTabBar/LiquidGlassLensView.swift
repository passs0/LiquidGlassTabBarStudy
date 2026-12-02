import AppKit
import Metal
import MetalKit

/// Captures an `NSView` (e.g., the blue `lensedRow`) into a Retina `MTLTexture`
/// with exact top-left coordinate mapping into `LiquidGlassLensSurfaceView`.
@MainActor
public struct LiquidGlassLensTexture {
    public let texture: MTLTexture
    public let contentFrameInSurface: CGRect

    public static func capture(
        view: NSView,
        frameInSurface: CGRect,
        device: MTLDevice,
        scale: CGFloat
    ) -> LiquidGlassLensTexture? {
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
        return LiquidGlassLensTexture(texture: texture, contentFrameInSurface: frameInSurface)
    }
}

/// Metal lens surface reproducing Telegram macOS's optical rim refraction and RGB chromatic dispersion:
/// - Flat crystal-clear interior (icons stay 1:1 stationary & razor-sharp)
/// - Steep curved rim (`pow(rimT, 4.0)`) that bends & chromatically splits both the blue lensed icons
///   and the outer bar's top/bottom edges, just like Telegram macOS's `LiquidGlassLensView`.
@MainActor
public final class LiquidGlassLensSurfaceView: MTKView, MTKViewDelegate {
    private struct SurfaceUniforms {
        var viewSize: SIMD2<Float>
        var lensRect: SIMD4<Float>       // top-left coords in surfaceView
        var contentRect: SIMD4<Float>    // top-left coords of lensedRow in surfaceView
        var barRect: SIMD4<Float>        // top-left coords of outer bar in surfaceView
        var interactionProgress: Float
        var cornerRadius: Float
        var barCornerRadius: Float
        var _pad: Float = 0
    }

    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var lensedTexture: LiquidGlassLensTexture?
    private var uniforms = SurfaceUniforms(
        viewSize: .zero,
        lensRect: .zero,
        contentRect: .zero,
        barRect: .zero,
        interactionProgress: 0,
        cornerRadius: 20,
        barCornerRadius: 25
    )

    public static func make(frame: CGRect) -> LiquidGlassLensSurfaceView? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        return LiquidGlassLensSurfaceView(frame: frame, metalDevice: device)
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
            descriptor.vertexFunction = library.makeFunction(name: "surfaceVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "surfaceFragment")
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
            NSLog("LiquidGlassLensSurfaceView Metal compile error: \(error)")
        }
    }

    public func update(
        lensFrameTopLeft: CGRect,
        barFrameTopLeft: CGRect,
        interactionProgress: CGFloat,
        lensedTexture: LiquidGlassLensTexture?
    ) {
        self.lensedTexture = lensedTexture
        uniforms.viewSize = SIMD2<Float>(Float(bounds.width), Float(bounds.height))
        uniforms.lensRect = SIMD4<Float>(
            Float(lensFrameTopLeft.origin.x),
            Float(lensFrameTopLeft.origin.y),
            Float(lensFrameTopLeft.width),
            Float(lensFrameTopLeft.height)
        )
        let cf = lensedTexture?.contentFrameInSurface ?? barFrameTopLeft
        uniforms.contentRect = SIMD4<Float>(
            Float(cf.origin.x),
            Float(cf.origin.y),
            Float(cf.width),
            Float(cf.height)
        )
        uniforms.barRect = SIMD4<Float>(
            Float(barFrameTopLeft.origin.x),
            Float(barFrameTopLeft.origin.y),
            Float(barFrameTopLeft.width),
            Float(barFrameTopLeft.height)
        )
        uniforms.interactionProgress = Float(max(0, min(1, interactionProgress)))
        uniforms.cornerRadius = Float(min(lensFrameTopLeft.width, lensFrameTopLeft.height) * 0.5)
        uniforms.barCornerRadius = Float(min(barFrameTopLeft.width, barFrameTopLeft.height) * 0.5)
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
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SurfaceUniforms>.stride, index: 0)
        if let texture = lensedTexture?.texture {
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

    struct SurfaceUniforms {
        float2 viewSize;
        float4 lensRect;
        float4 contentRect;
        float4 barRect;
        float interactionProgress;
        float cornerRadius;
        float barCornerRadius;
        float _pad;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut surfaceVertex(uint vid [[vertex_id]]) {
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

    float sampleBarRim(float2 pixelPos, float4 barRect, float barCorner) {
        float2 barCenter = barRect.xy + barRect.zw * 0.5;
        float2 barHalf = barRect.zw * 0.5;
        float d = sdRoundedBox(pixelPos - barCenter, barHalf, barCorner);
        // Crisp 1.4pt outer bar highlight line
        return exp(-abs(d) * 1.25) * 0.55;
    }

    fragment float4 surfaceFragment(
        VertexOut in [[stage_in]],
        constant SurfaceUniforms &u [[buffer(0)]],
        texture2d<float> contentTex [[texture(0)]]
    ) {
        if (u.interactionProgress <= 0.005) {
            return float4(0.0);
        }

        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);

        float2 pixelPos = in.uv * u.viewSize;
        float2 lensCenter = u.lensRect.xy + u.lensRect.zw * 0.5;
        float2 halfSize = u.lensRect.zw * 0.5;
        float2 rel = pixelPos - lensCenter;

        float sdf = sdRoundedBox(rel, halfSize, u.cornerRadius);
        float inside = 1.0 - smoothstep(-0.75, 0.75, sdf);
        if (inside <= 0.001) {
            return float4(0.0);
        }

        // Normalized radial distance from center (0) to lens edge (1)
        float minHalf = max(min(halfSize.x, halfSize.y), 1.0);
        float rimT = clamp(1.0 - (-sdf / minHalf), 0.0, 1.0);
        float active = u.interactionProgress;

        // Steep optical rim curve: flat 1:1 in center, radial bend & RGB dispersion at rim
        float rimBend = pow(rimT, 3.6) * active;
        float2 dir = length(rel) > 0.001 ? normalize(rel) : float2(0.0);
        float2 refractPx = -dir * (rimBend * 7.5);
        float2 caPx = dir * (pow(rimT, 3.2) * 1.8 * active);

        // Refract + RGB-split the blue lensed icons without washing out systemBlue
        float4 rIcon = sampleContent(contentTex, s, pixelPos + refractPx + caPx, u.contentRect);
        float4 gIcon = sampleContent(contentTex, s, pixelPos + refractPx, u.contentRect);
        float4 bIcon = sampleContent(contentTex, s, pixelPos + refractPx - caPx, u.contentRect);
        float iconA = max(gIcon.a, max(rIcon.a, bIcon.a) * 0.65);
        float3 baseBlue = gIcon.a > 0.05 ? (gIcon.rgb / gIcon.a) : float3(0.04, 0.52, 1.0);
        float3 dispersed = float3(
            rIcon.a * baseBlue.r,
            gIcon.a * baseBlue.g,
            bIcon.a * baseBlue.b
        );
        float3 iconRGB = mix(gIcon.rgb, dispersed, 0.70);

        // Refract + RGB-split the outer bar's top/bottom edges inward (pinch/shrink look)
        float2 barRefractPx = dir * (rimBend * 11.0);
        float rBar = sampleBarRim(pixelPos + barRefractPx + caPx, u.barRect, u.barCornerRadius);
        float gBar = sampleBarRim(pixelPos + barRefractPx, u.barRect, u.barCornerRadius);
        float bBar = sampleBarRim(pixelPos + barRefractPx - caPx, u.barRect, u.barCornerRadius);
        float3 barRimRGB = float3(rBar, gBar, bBar);

        // Clear interior + crisp bright specular Fresnel rim & subtle chromatic glass edge
        float edgeGlow = exp(-abs(sdf) * 1.30) * (0.44 + 0.56 * abs(dir.y)) * active;
        float sharpBorder = exp(-abs(sdf + 0.35) * 2.8) * 0.62 * active;
        float innerGlass = 0.04 * active * (1.0 - rimT * 0.6);

        float3 rimTint = float3(
            edgeGlow * (1.0 + 0.15 * dir.x),
            edgeGlow,
            edgeGlow * (1.0 - 0.15 * dir.x)
        ) + float3(sharpBorder);

        float3 outRGB = iconRGB + barRimRGB * 0.75 + rimTint;
        float outA = max(iconA, max(max(rBar, bBar) * 0.75, max(edgeGlow + sharpBorder * 0.7, innerGlass))) * inside;
        return float4(clamp(outRGB, 0.0, 1.0), clamp(outA, 0.0, 1.0));
    }
    """
}
