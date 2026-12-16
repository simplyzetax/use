import AppKit
import Metal
import MetalKit
import SwiftUI

public enum OrbState: Equatable, Sendable {
    case idle
    case listening
    case thinking
    case acting
    case paused
    case error
}

/// Real Metal-rendered animated liquid orb inspired by Skydive's BlossomSurface.metal.
/// Reacts dynamically to voice RMS level, model thinking shimmer, active execution, and paused state.
public struct LiquidOrbView: NSViewRepresentable {
    public var state: OrbState
    public var audioLevel: Float

    public init(state: OrbState, audioLevel: Float = 0) {
        self.state = state
        self.audioLevel = audioLevel
    }

    public func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = MTLCreateSystemDefaultDevice()
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.layer?.isOpaque = false
        view.framebufferOnly = false
        view.preferredFramesPerSecond = 60
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        context.coordinator.attach(to: view)
        return view
    }

    public func updateNSView(_ nsView: MTKView, context: Context) {
        context.coordinator.state = state
        context.coordinator.audioLevel = audioLevel
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    @MainActor
    public final class Coordinator: NSObject, MTKViewDelegate {
        var state: OrbState = .idle
        var audioLevel: Float = 0

        private var device: MTLDevice?
        private var commandQueue: MTLCommandQueue?
        private var pipelineState: MTLRenderPipelineState?
        private var startTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
        private var smoothedAudio: Float = 0

        struct Uniforms {
            var time: Float
            var audioLevel: Float
            var speed: Float
            var stateMode: Float
            var colorA: SIMD4<Float>
            var colorB: SIMD4<Float>
        }

        private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct Uniforms {
            float time;
            float audioLevel;
            float speed;
            float stateMode;
            float4 colorA;
            float4 colorB;
        };

        struct VertexOut {
            float4 position [[position]];
            float2 uv;
        };

        vertex VertexOut orbVertex(uint vid [[vertex_id]]) {
            float2 pos[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
            float2 uv[4]  = { float2(0, 1),   float2(1, 1),  float2(0, 0),  float2(1, 0) };
            VertexOut out;
            out.position = float4(pos[vid], 0.0, 1.0);
            out.uv = uv[vid];
            return out;
        }

        fragment float4 orbFragment(VertexOut in [[stage_in]], constant Uniforms& u [[buffer(0)]]) {
            float2 p = (in.uv - 0.5) * 2.0;
            float angle = atan2(p.y, p.x);
            float t = u.time * u.speed;

            // Organic 5-petal blossom contour modulated by voice & activity
            float amp = 0.045 + u.audioLevel * 0.14 + (u.stateMode > 1.5 ? 0.035 : 0.0);
            float ripple = sin(angle * 5.0 + t * 1.9) * amp
                         + cos(angle * 3.0 - t * 2.7) * (amp * 0.65);
            float baseRadius = 0.72 + u.audioLevel * 0.09;
            float r = length(p);
            float dist = r - (baseRadius + ripple);

            float alpha = smoothstep(0.08, -0.04, dist);
            if (alpha <= 0.001) return float4(0.0);

            // Swirling liquid-glass internal gradient + Fresnel rim glint
            float swirl = 0.5 + 0.5 * sin(p.x * 3.4 - p.y * 2.8 + t * 2.1 + sin(r * 5.0 - t));
            float3 col = mix(u.colorA.rgb, u.colorB.rgb, swirl);

            float rim = smoothstep(0.45, 0.82, r) * 0.65;
            float spec = pow(max(0.0, 1.0 - length(p - float2(-0.26, -0.28)) * 1.45), 3.0) * 0.75;
            col += rim * float3(0.75, 0.88, 1.0) + spec;

            return float4(col * alpha, alpha);
        }
        """

        func attach(to view: MTKView) {
            guard let dev = view.device else { return }
            self.device = dev
            self.commandQueue = dev.makeCommandQueue()
            view.delegate = self

            do {
                let library = try dev.makeLibrary(source: Self.shaderSource, options: nil)
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = library.makeFunction(name: "orbVertex")
                desc.fragmentFunction = library.makeFunction(name: "orbFragment")
                desc.colorAttachments[0].pixelFormat = view.colorPixelFormat
                desc.colorAttachments[0].isBlendingEnabled = true
                desc.colorAttachments[0].sourceRGBBlendFactor = .one
                desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
                self.pipelineState = try dev.makeRenderPipelineState(descriptor: desc)
            } catch {
                self.pipelineState = nil
            }
        }

        public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        public func draw(in view: MTKView) {
            guard let pipelineState,
                  let commandQueue,
                  let descriptor = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let cmdBuffer = commandQueue.makeCommandBuffer(),
                  let encoder = cmdBuffer.makeRenderCommandEncoder(descriptor: descriptor)
            else { return }

            smoothedAudio = smoothedAudio * 0.75 + audioLevel * 0.25
            let elapsed = Float(CFAbsoluteTimeGetCurrent() - startTime)
            let (cA, cB, speed, mode) = palette(for: state)
            var uniforms = Uniforms(
                time: elapsed,
                audioLevel: smoothedAudio,
                speed: speed,
                stateMode: mode,
                colorA: cA,
                colorB: cB
            )

            encoder.setRenderPipelineState(pipelineState)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()

            cmdBuffer.present(drawable)
            cmdBuffer.commit()
        }

        private func palette(for state: OrbState) -> (SIMD4<Float>, SIMD4<Float>, Float, Float) {
            switch state {
            case .idle:
                return (SIMD4(0.24, 0.56, 0.98, 1), SIMD4(0.55, 0.36, 0.98, 1), 0.7, 0)
            case .listening:
                return (SIMD4(0.10, 0.82, 0.98, 1), SIMD4(0.25, 0.45, 1.00, 1), 1.6, 1)
            case .thinking:
                return (SIMD4(0.52, 0.34, 0.99, 1), SIMD4(0.95, 0.36, 0.78, 1), 2.1, 2)
            case .acting:
                return (SIMD4(0.08, 0.88, 0.62, 1), SIMD4(0.16, 0.64, 0.99, 1), 2.5, 3)
            case .paused:
                return (SIMD4(0.98, 0.68, 0.14, 1), SIMD4(0.96, 0.42, 0.16, 1), 0.9, 1)
            case .error:
                return (SIMD4(0.96, 0.22, 0.25, 1), SIMD4(0.85, 0.16, 0.48, 1), 1.0, 1)
            }
        }
    }
}
