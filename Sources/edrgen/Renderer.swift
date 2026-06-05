import AppKit
import Metal
import QuartzCore
import simd

/// EDR-aware patch renderer. Holds the current pattern (background + patch)
/// and redraws it into a CAMetalLayer configured for extendedLinearDisplayP3 / RGBA16Float.
@MainActor
final class Renderer: NSObject {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let layer: CAMetalLayer
    private let pipeline: MTLRenderPipelineState
    private var timer: Timer?

    private var bgLinear: SIMD3<Float> = .zero
    private var patchLinear: SIMD3<Float> = .one
    /// Patch rect in DisplayCAL coords: x, y from top-left, cx/cy = width/height, all 0..1.
    private var patchRect: SIMD4<Float> = SIMD4(0, 0, 1, 1)
    private(set) var isHDR: Bool = false
    /// Peak content luminance for HDR static metadata (nits). nil = no metadata sent.
    private var maxCLL: Float?
    /// Min display mastering luminance (nits). Defaults to 0.
    private var minLuminance: Float = 0.0

    init(view: MetalHostView) {
        guard let device = MTLCreateSystemDefaultDevice() else {
            fatalError("Metal is required")
        }
        self.device = device
        self.queue = device.makeCommandQueue()!
        self.layer = view.metalLayer

        layer.device = device
        layer.pixelFormat = .rgba16Float
        layer.framebufferOnly = true
        layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        layer.wantsExtendedDynamicRangeContent = true

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        } catch {
            fatalError("Shader compile failed: \(error)")
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "vmain")
        desc.fragmentFunction = library.makeFunction(name: "fmain")
        desc.colorAttachments[0].pixelFormat = .rgba16Float
        do {
            self.pipeline = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            fatalError("Pipeline build failed: \(error)")
        }

        super.init()
        view.onResize = { [weak self] in self?.redraw() }
    }

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.redraw() }
        }
    }

    func setMode(isHDR: Bool) {
        self.isHDR = isHDR
        layer.wantsExtendedDynamicRangeContent = isHDR
        applyEDRMetadata()
    }

    /// Set HDR static metadata (MaxCLL). Pass nil to clear.
    /// Only applied when `isHDR == true`. Affects how external HDR displays
    /// tone-map the signal — set this to your test signal's peak luminance
    /// to disable display-side tone-mapping.
    func setHDRMetadata(maxCLL: Float?, minLuminance: Float = 0.0) {
        self.maxCLL = maxCLL
        self.minLuminance = minLuminance
        applyEDRMetadata()
    }

    private func applyEDRMetadata() {
        if isHDR, let max = maxCLL, max > 0 {
            layer.edrMetadata = CAEDRMetadata.hdr10(
                minLuminance: minLuminance,
                maxLuminance: max,
                opticalOutputScale: 100.0  // EDR linear 1.0 == 100 nits SDR ref white
            )
        } else {
            layer.edrMetadata = nil
        }
    }

    /// Update pattern from a parsed Resolve message.
    /// Code values are integers in [0, 2^bits - 1].
    func setPattern(
        patch: (r: Int, g: Int, b: Int, bits: Int),
        background: (r: Int, g: Int, b: Int, bits: Int)?,
        rect: (x: Float, y: Float, cx: Float, cy: Float)
    ) {
        self.patchLinear = encode(r: patch.r, g: patch.g, b: patch.b, bits: patch.bits)
        if let bg = background {
            self.bgLinear = encode(r: bg.r, g: bg.g, b: bg.b, bits: bg.bits)
        } else {
            self.bgLinear = .zero
        }
        self.patchRect = SIMD4(rect.x, rect.y, rect.cx, rect.cy)
    }

    func clearPattern() {
        self.bgLinear = .zero
        self.patchLinear = .zero
        self.patchRect = SIMD4(0, 0, 1, 1)
    }

    private func encode(r: Int, g: Int, b: Int, bits: Int) -> SIMD3<Float> {
        let maxv = Float((1 << bits) - 1)
        let n = SIMD3<Float>(Float(r) / maxv, Float(g) / maxv, Float(b) / maxv)
        if isHDR {
            // PQ EOTF returns nits; divide by 100 to map SDR-white (100 nits) to EDR 1.0.
            let lin = SIMD3<Float>(pqToLinear(n.x), pqToLinear(n.y), pqToLinear(n.z))
            return lin / 100.0
        } else {
            return SIMD3<Float>(srgbToLinear(n.x), srgbToLinear(n.y), srgbToLinear(n.z))
        }
    }

    private func redraw() {
        guard layer.drawableSize.width > 0, layer.drawableSize.height > 0 else { return }
        guard let drawable = layer.nextDrawable() else { return }

        let r = patchRect
        let isFullField = r.x == 0 && r.y == 0 && r.z == 1 && r.w == 1
        let clearC: SIMD3<Float> = isFullField ? patchLinear : bgLinear

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(clearC.x), green: Double(clearC.y), blue: Double(clearC.z),
            alpha: 1.0
        )

        let cmd = queue.makeCommandBuffer()!
        let enc = cmd.makeRenderCommandEncoder(descriptor: pass)!

        if !isFullField {
            // DisplayCAL coords (top-left origin, 0..1) -> Metal NDC (-1..1, bottom-left origin)
            let x1 = -1.0 + 2.0 * r.x
            let y1 = 1.0 - 2.0 * r.y
            let x2 = x1 + 2.0 * r.z
            let y2 = y1 - 2.0 * r.w

            var u = QuadUniforms(
                x1: x1, y1: y1, x2: x2, y2: y2,
                color: SIMD4<Float>(patchLinear.x, patchLinear.y, patchLinear.z, 1.0)
            )
            enc.setRenderPipelineState(pipeline)
            enc.setVertexBytes(&u, length: MemoryLayout<QuadUniforms>.stride, index: 0)
            enc.setFragmentBytes(&u, length: MemoryLayout<QuadUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }

    private struct QuadUniforms {
        var x1: Float; var y1: Float; var x2: Float; var y2: Float
        var color: SIMD4<Float>
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct QuadUniforms {
        float x1; float y1; float x2; float y2;
        float4 color;
    };

    struct VOut { float4 pos [[position]]; };

    vertex VOut vmain(uint vid [[vertex_id]],
                      constant QuadUniforms& u [[buffer(0)]]) {
        float2 p;
        switch (vid) {
            case 0: p = float2(u.x1, u.y2); break;
            case 1: p = float2(u.x2, u.y2); break;
            case 2: p = float2(u.x1, u.y1); break;
            default: p = float2(u.x2, u.y1); break;
        }
        VOut o;
        o.pos = float4(p, 0.0, 1.0);
        return o;
    }

    fragment float4 fmain(constant QuadUniforms& u [[buffer(0)]]) {
        return u.color;
    }
    """
}

/// PQ ST.2084 EOTF: code value [0..1] -> luminance in cd/m² (nits).
func pqToLinear(_ V: Float) -> Float {
    let m1: Float = 2610.0 / 16384.0
    let m2: Float = (2523.0 / 4096.0) * 128.0
    let c1: Float = 3424.0 / 4096.0
    let c2: Float = (2413.0 / 4096.0) * 32.0
    let c3: Float = (2392.0 / 4096.0) * 32.0
    let Vp = pow(max(V, 0), 1.0 / m2)
    let num = max(Vp - c1, 0)
    let den = c2 - c3 * Vp
    return 10000.0 * pow(num / den, 1.0 / m1)
}

/// sRGB EOTF: code value [0..1] -> linear [0..1].
func srgbToLinear(_ V: Float) -> Float {
    if V <= 0.04045 { return V / 12.92 }
    return pow((V + 0.055) / 1.055, 2.4)
}

/// NSView backing a CAMetalLayer; updates drawable size on bounds/scale changes.
final class MetalHostView: NSView {
    let metalLayer = CAMetalLayer()
    var onResize: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = metalLayer
        layerContentsRedrawPolicy = .duringViewResize
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateDrawableSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? 1.0
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        if size.width > 0 && size.height > 0 {
            metalLayer.drawableSize = size
            onResize?()
        }
    }
}
