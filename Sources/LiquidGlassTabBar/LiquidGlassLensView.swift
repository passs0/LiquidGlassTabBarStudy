import AppKit
import Metal
import MetalKit

/// Describes a view layer inside the tab bar that participates in the dual-pass lens effect
/// (matching `TGUIKit.LiquidGlassLensContentSource` in Telegram macOS).
@MainActor
public struct LiquidGlassLensContentSource {
    public let view: NSView
    public let lensedTintColor: NSColor?
    public let unlensedTintColor: NSColor?
    public let lensedScale: CGFloat

    public init(
        view: NSView,
        lensedTintColor: NSColor?,
        unlensedTintColor: NSColor?,
        lensedScale: CGFloat = 1.18
    ) {
        self.view = view
        self.lensedTintColor = lensedTintColor
        self.unlensedTintColor = unlensedTintColor
        self.lensedScale = lensedScale
    }
}

/// Lightweight Metal specular rim + subtle chromatic edge surface for the active Liquid Glass lens
/// (matching the `surfaceView` role in `TGUIKit.LiquidGlassLensView`).
@MainActor
public final class LiquidGlassLensSurfaceView: MTKView, MTKViewDelegate {
    private struct SurfaceUniforms {
        var viewSize: SIMD2<Float>
        var lensRect: SIMD4<Float>
        var interactionProgress: Float
        var cornerRadius: Float
    }

    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var uniforms = SurfaceUniforms(
        viewSize: .zero,
        lensRect: .zero,
        interactionProgress: 0,
        cornerRadius: 20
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

    public func update(lensFrameTopLeft: CGRect, interactionProgress: CGFloat) {
        uniforms.viewSize = SIMD2<Float>(Float(bounds.width), Float(bounds.height))
        uniforms.lensRect = SIMD4<Float>(
            Float(lensFrameTopLeft.origin.x),
            Float(lensFrameTopLeft.origin.y),
            Float(lensFrameTopLeft.width),
            Float(lensFrameTopLeft.height)
        )
        uniforms.interactionProgress = Float(max(0, min(1, interactionProgress)))
        uniforms.cornerRadius = Float(min(lensFrameTopLeft.width, lensFrameTopLeft.height) * 0.5)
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
        float interactionProgress;
        float cornerRadius;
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

    fragment float4 surfaceFragment(
        VertexOut in [[stage_in]],
        constant SurfaceUniforms &u [[buffer(0)]]
    ) {
        if (u.interactionProgress <= 0.005) {
            return float4(0.0);
        }

        float2 pixelPos = in.uv * u.viewSize;
        float2 lensCenter = u.lensRect.xy + u.lensRect.zw * 0.5;
        float2 halfSize = u.lensRect.zw * 0.5;
        float2 rel = pixelPos - lensCenter;

        float sdf = sdRoundedBox(rel, halfSize, u.cornerRadius);
        float inside = 1.0 - smoothstep(-0.75, 0.75, sdf);
        if (inside <= 0.001) {
            return float4(0.0);
        }

        // Crisp 1.5pt specular Fresnel rim highlight (no milky haze across the center)
        float rimDist = abs(sdf);
        float rimBand = exp(-rimDist * 2.4);
        float verticalBias = 0.45 + 0.55 * abs(normalize(rel + float2(0.0, 0.0001)).y);
        float alpha = rimBand * verticalBias * 0.28 * u.interactionProgress * inside;

        return float4(1.0, 1.0, 1.0, alpha);
    }
    """
}
