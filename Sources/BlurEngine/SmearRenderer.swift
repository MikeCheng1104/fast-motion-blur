import CoreVideo
import Metal

/// Renders motion blur by averaging in-between pictures built from a frame and its neighbours.
///
/// Not thread-safe: use one renderer from one task at a time.
public final class SmearRenderer {
    private struct Params {
        var blurAmount: Float
        var minPerSide: Int32
        var hasNext: Int32
        var hasPrev: Int32
        var maxPerSide: Int32
        var usePinned: Int32 = 1
        var nextScale: SIMD2<Float>
        var prevScale: SIMD2<Float>
    }

    /// Per-pixel "pinned" detection (see the `pinned` shader pass). On by default; tests switch it off to compare.
    public var usesPinnedDetection = true

    private let width: Int
    private let height: Int
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let velocityPipeline: MTLComputePipelineState
    private let speedMinPipeline: MTLComputePipelineState
    private let pinnedPipeline: MTLComputePipelineState
    private var pinnedTexture: MTLTexture?
    private var velocityTextures: (next: MTLTexture, prev: MTLTexture)?
    private var speedTextures: (next: MTLTexture, prev: MTLTexture)?
    private var textureCache: CVMetalTextureCache?
    private let dummyFlow: MTLTexture

    public init(width: Int, height: Int) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw BlurEngineError.processorUnavailable
        }
        self.width = width
        self.height = height
        self.device = device
        self.queue = queue
        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            guard let function = library.makeFunction(name: "smear") else {
                throw BlurEngineError.processingFailed("smear function missing")
            }
            pipeline = try device.makeComputePipelineState(function: function)
            guard let velocityFunction = library.makeFunction(name: "velocity") else {
                throw BlurEngineError.processingFailed("velocity function missing")
            }
            velocityPipeline = try device.makeComputePipelineState(function: velocityFunction)
            guard let speedMinFunction = library.makeFunction(name: "speedMin") else {
                throw BlurEngineError.processingFailed("speedMin function missing")
            }
            speedMinPipeline = try device.makeComputePipelineState(function: speedMinFunction)
            guard let pinnedFunction = library.makeFunction(name: "pinned") else {
                throw BlurEngineError.processingFailed("pinned function missing")
            }
            pinnedPipeline = try device.makeComputePipelineState(function: pinnedFunction)
        } catch let error as BlurEngineError {
            throw error
        } catch {
            throw BlurEngineError.processingFailed("shader compilation: \(error)")
        }
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache) == kCVReturnSuccess else {
            throw BlurEngineError.processingFailed("texture cache creation failed")
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false)
        guard let dummy = device.makeTexture(descriptor: d) else {
            throw BlurEngineError.processingFailed("placeholder texture creation failed")
        }
        dummyFlow = dummy
    }

    /// True while a call that timed out has not completed on the GPU yet. The renderer's own textures
    /// are then still in use, so it must not be used again until this is false.
    var inFlight: Bool { inFlightState.value }
    private let inFlightState = InFlightState()

    /// `flowToNext` is `flow(from: current, to: next)`; `flowToPrevious` is `flow(from: current, to: previous)`.
    public func render(previous: CVPixelBuffer?, current: CVPixelBuffer, next: CVPixelBuffer?,
                       flowToPrevious: FlowPair?, flowToNext: FlowPair?,
                       blurAmount: Double, samples: Int) throws -> CVPixelBuffer {
        try render(previous: previous, current: current, next: next,
                   flowToPrevious: flowToPrevious, flowToNext: flowToNext,
                   blurAmount: blurAmount, samples: samples, deadline: nil, output: nil)
    }

    /// Same as `render(...)`, but waits at most `timeout` seconds for the GPU. On timeout it throws
    /// `processingFailed("timeout")`; the command buffer's completion handler keeps every buffer and
    /// texture of the call alive until it has run, and `inFlight` stays true until then.
    func render(previous: CVPixelBuffer?, current: CVPixelBuffer, next: CVPixelBuffer?,
                flowToPrevious: FlowPair?, flowToNext: FlowPair?,
                blurAmount: Double, samples: Int, timeout: TimeInterval) throws -> CVPixelBuffer {
        try render(previous: previous, current: current, next: next,
                   flowToPrevious: flowToPrevious, flowToNext: flowToNext,
                   blurAmount: blurAmount, samples: samples, deadline: Deadline(seconds: timeout), output: nil)
    }

    /// The timed render. `output` nil: the picture goes into a new buffer. Otherwise it is written into
    /// `output` (the caller checked that it is width x height 64RGBAHalf) and that same object is returned.
    func render(previous: CVPixelBuffer?, current: CVPixelBuffer, next: CVPixelBuffer?,
                flowToPrevious: FlowPair?, flowToNext: FlowPair?,
                blurAmount: Double, samples: Int, deadline: Deadline?,
                output givenOutput: CVPixelBuffer?) throws -> CVPixelBuffer {
        guard !inFlightState.value else { throw BlurEngineError.processingFailed("renderer busy (timed-out call still running)") }
        for frame in [current, previous, next].compactMap({ $0 }) {
            guard CVPixelBufferGetWidth(frame) == width, CVPixelBufferGetHeight(frame) == height else {
                throw BlurEngineError.unsupportedSize(width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame))
            }
        }
        guard samples >= 1 else { throw BlurEngineError.processingFailed("samples must be at least 1") }
        let amount = min(blurAmount, 2)
        let output = try givenOutput ?? PixelBuffers.make(width: width, height: height)
        if amount <= 0 {
            try copy(current, to: output)
            return output
        }

        // The CVMetalTexture wrappers must outlive the GPU work: they are kept here until after it finishes.
        var retained: [CVMetalTexture] = []
        defer { withExtendedLifetime(retained) {}; CVMetalTextureCacheFlush(textureCache!, 0) }
        let cur = try frameTexture(current, &retained)
        let out = try frameTexture(output, &retained)
        let useNext = next != nil && flowToNext != nil
        let usePrev = previous != nil && flowToPrevious != nil
        let nextTex = useNext ? try frameTexture(next!, &retained) : cur
        let prevTex = usePrev ? try frameTexture(previous!, &retained) : cur
        let nextFwd = useNext ? try flowTexture(flowToNext!.forward, &retained) : dummyFlow
        let nextBwd = useNext ? try flowTexture(flowToNext!.backward, &retained) : dummyFlow
        let prevFwd = usePrev ? try flowTexture(flowToPrevious!.forward, &retained) : dummyFlow
        let prevBwd = usePrev ? try flowTexture(flowToPrevious!.backward, &retained) : dummyFlow

        // Per-side velocity textures at flow-grid resolution (xy = chosen motion in pixels, z = confidence).
        var nextVel = dummyFlow, prevVel = dummyFlow, nextMin = dummyFlow, prevMin = dummyFlow
        if useNext || usePrev {
            let ref = useNext ? nextFwd : prevFwd
            let vel = try velocityTextures(width: ref.width, height: ref.height)
            nextVel = vel.next; prevVel = vel.prev
            let spd = try speedTextures(width: ref.width, height: ref.height)
            nextMin = spd.next; prevMin = spd.prev
        }

        var params = Params(
            blurAmount: Float(amount), minPerSide: Int32(max(1, samples / 2)),
            hasNext: useNext ? 1 : 0, hasPrev: usePrev ? 1 : 0, maxPerSide: Int32(max(64, samples / 2)),
            nextScale: SIMD2(flowToNext?.scaleX ?? 1, flowToNext?.scaleY ?? 1),
            prevScale: SIMD2(flowToPrevious?.scaleX ?? 1, flowToPrevious?.scaleY ?? 1))
        params.usePinned = usesPinnedDetection ? 1 : 0
        var pinTex = dummyFlow
        if (useNext || usePrev) && usesPinnedDetection { pinTex = try pinnedTextureForFrame() }

        guard let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else {
            throw BlurEngineError.processingFailed("command buffer creation failed")
        }
        // Pass 0: per pixel, how firmly it is pinned (same colour in the previous, current and next frame,
        // and sitting on or next to an edge).
        if pinTex !== dummyFlow {
            encoder.setComputePipelineState(pinnedPipeline)
            var flags = SIMD2<Int32>(useNext ? 1 : 0, usePrev ? 1 : 0)
            encoder.setTexture(cur, index: 0)
            encoder.setTexture(prevTex, index: 1)
            encoder.setTexture(nextTex, index: 2)
            encoder.setTexture(pinTex, index: 3)
            encoder.setBytes(&flags, length: MemoryLayout<SIMD2<Int32>>.stride, index: 0)
            let pw = pinnedPipeline.threadExecutionWidth
            let ph = max(1, pinnedPipeline.maxTotalThreadsPerThreadgroup / pw)
            encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: pw, height: ph, depth: 1))
        }

        // Pass 1: choose the motion per flow cell, with a forward-backward consistency check.
        encoder.setComputePipelineState(velocityPipeline)
        var frameSize = SIMD2<Float>(Float(width), Float(height))
        for (use, fwd, bwd, vel, scale) in [
            (useNext, nextFwd, nextBwd, nextVel, params.nextScale),
            (usePrev, prevFwd, prevBwd, prevVel, params.prevScale),
        ] where use {
            var sc = scale
            encoder.setTexture(fwd, index: 0)
            encoder.setTexture(bwd, index: 1)
            encoder.setTexture(vel, index: 2)
            encoder.setBytes(&sc, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
            encoder.setBytes(&frameSize, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
            let vw = velocityPipeline.threadExecutionWidth
            let vh = max(1, velocityPipeline.maxTotalThreadsPerThreadgroup / vw)
            encoder.dispatchThreads(MTLSize(width: vel.width, height: vel.height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: vw, height: vh, depth: 1))
        }

        // Pass 1b: per flow cell, the smallest speed among the 2x2 cells a bilinear lookup would blend.
        encoder.setComputePipelineState(speedMinPipeline)
        for (use, vel, minTex) in [(useNext, nextVel, nextMin), (usePrev, prevVel, prevMin)] where use {
            encoder.setTexture(vel, index: 0)
            encoder.setTexture(minTex, index: 1)
            let sw = speedMinPipeline.threadExecutionWidth
            let sh = max(1, speedMinPipeline.maxTotalThreadsPerThreadgroup / sw)
            encoder.dispatchThreads(MTLSize(width: vel.width, height: vel.height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: sw, height: sh, depth: 1))
        }

        // Pass 2: gather.
        encoder.setComputePipelineState(pipeline)
        let textures: [MTLTexture] = [cur, prevTex, nextTex, prevVel, nextVel, out, prevMin, nextMin, pinTex]
        for (i, t) in textures.enumerated() { encoder.setTexture(t, index: i) }
        encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
        let tw = pipeline.threadExecutionWidth
        let th = max(1, pipeline.maxTotalThreadsPerThreadgroup / tw)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        encoder.endEncoding()
        // Everything the GPU reads or writes stays alive until the completion handler has run, even if
        // this call gives up waiting and returns.
        var keepItems: [Any] = retained
        keepItems.append(output); keepItems.append(current)
        if let previous { keepItems.append(previous) }
        if let next { keepItems.append(next) }
        for pair in [flowToNext, flowToPrevious].compactMap({ $0 }) {
            keepItems.append(pair.forward); keepItems.append(pair.backward)
        }
        let keep = Retained(items: keepItems)
        let wait = SyncWait()
        let state = inFlightState
        state.set(true)
        commands.addCompletedHandler { buffer in
            wait.finish(error: buffer.error)
            state.set(false)
            withExtendedLifetime(keep) {}
            wait.semaphore.signal()
        }
        commands.commit()
        if let deadline {
            guard wait.semaphore.wait(timeout: deadline.dispatchTime) == .success else {
                throw BlurEngineError.processingFailed("timeout")
            }
        } else {
            wait.semaphore.wait()
        }
        if let error = wait.error { throw BlurEngineError.processingFailed("smear pass: \(error)") }
        return output
    }

    // MARK: - Textures
    private func velocityTextures(width: Int, height: Int) throws -> (next: MTLTexture, prev: MTLTexture) {
        if let t = velocityTextures, t.next.width == width, t.next.height == height { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let n = device.makeTexture(descriptor: d), let p = device.makeTexture(descriptor: d) else {
            throw BlurEngineError.processingFailed("velocity texture creation failed")
        }
        velocityTextures = (n, p)
        return (n, p)
    }

    private func speedTextures(width: Int, height: Int) throws -> (next: MTLTexture, prev: MTLTexture) {
        if let t = speedTextures, t.next.width == width, t.next.height == height { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let n = device.makeTexture(descriptor: d), let p = device.makeTexture(descriptor: d) else {
            throw BlurEngineError.processingFailed("speed texture creation failed")
        }
        speedTextures = (n, p)
        return (n, p)
    }

    private func pinnedTextureForFrame() throws -> MTLTexture {
        if let t = pinnedTexture, t.width == width, t.height == height { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        guard let t = device.makeTexture(descriptor: d) else {
            throw BlurEngineError.processingFailed("pinned texture creation failed")
        }
        pinnedTexture = t
        return t
    }

    private func makeTexture(_ buffer: CVPixelBuffer, format: MTLPixelFormat,
                             _ retained: inout [CVMetalTexture]) throws -> MTLTexture {
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache!, buffer, nil, format,
            CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &cvTexture)
        guard status == kCVReturnSuccess, let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else {
            throw BlurEngineError.processingFailed("texture creation failed (\(status))")
        }
        retained.append(cvTexture)
        return texture
    }

    private func frameTexture(_ buffer: CVPixelBuffer, _ retained: inout [CVMetalTexture]) throws -> MTLTexture {
        try makeTexture(buffer, format: .rgba16Float, &retained)
    }

    private func flowTexture(_ buffer: CVPixelBuffer, _ retained: inout [CVMetalTexture]) throws -> MTLTexture {
        try makeTexture(buffer, format: .rg16Float, &retained)
    }

    private func copy(_ src: CVPixelBuffer, to dst: CVPixelBuffer) throws {
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        guard let s = CVPixelBufferGetBaseAddress(src), let d = CVPixelBufferGetBaseAddress(dst) else {
            throw BlurEngineError.processingFailed("pixel buffer is not mapped")
        }
        let sStride = CVPixelBufferGetBytesPerRow(src), dStride = CVPixelBufferGetBytesPerRow(dst)
        for y in 0..<height { memcpy(d + y * dStride, s + y * sStride, width * 8) }
    }

    // MARK: - Shader

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Params {
        float blurAmount;
        int minPerSide;
        int hasNext;
        int hasPrev;
        int maxPerSide;
        int usePinned;
        float2 nextScale;
        float2 prevScale;
    };

    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);

    // Forward and backward reliability (0..1) of the flow at uv, from the forward-backward check, and
    // the forward vector and the backward-derived vector there.
    struct FlowCheck { float2 f; float2 nb; float relF; float relB; };

    static FlowCheck flowCheck(texture2d<float> fwd, texture2d<float> bwd, float2 uv, float2 scale, float2 frameSize) {
        float2 f = fwd.sample(linearSampler, uv).xy * scale;
        float2 nb = -bwd.sample(linearSampler, uv).xy * scale;
        float2 bAtF = bwd.sample(linearSampler, uv + f / frameSize).xy * scale;
        float2 fAtB = fwd.sample(linearSampler, uv - nb / frameSize).xy * scale;
        float cf = length(f + bAtF);
        float cb = length(fAtB - nb);
        float tolF = 1.5 + 0.08 * length(f);
        float tolB = 1.5 + 0.08 * length(nb);
        FlowCheck r;
        r.f = f;
        r.nb = nb;
        r.relF = 1.0 - smoothstep(tolF, 2.0 * tolF, cf);
        r.relB = 1.0 - smoothstep(tolB, 2.0 * tolB, cb);
        return r;
    }

    // How much the backward-derived vector replaces the forward one at a cell: 1 where the forward
    // vector is unreliable and the backward one is reliable, else 0.
    static float fallbackWeight(FlowCheck c) {
        return (1.0 - smoothstep(0.1, 0.3, c.relF)) * smoothstep(0.85, 1.0, c.relB);
    }

    // Pass 0. How firmly each pixel is pinned to the screen, 0..1. A pixel is pinned when its colour is
    // the same in the previous, current and next frame (whichever exist) AND it sits on or next to an
    // edge (the 9x9 neighbourhood has contrast, so the middle of a stroke up to 8 px thick counts). HUD glyphs are like that; flat areas are not pinned,
    // because a flat area must still take the smear of things that move across it (and blurring a
    // flat area changes nothing anyway).
    kernel void pinned(texture2d<float> cur [[texture(0)]],
                       texture2d<float> prev [[texture(1)]],
                       texture2d<float> next [[texture(2)]],
                       texture2d<float, access::write> pin [[texture(3)]],
                       constant int2 &has [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
        int w = int(cur.get_width()), h = int(cur.get_height());
        if (int(gid.x) >= w || int(gid.y) >= h) { return; }
        float3 c = cur.read(gid).rgb;
        float diff = 0.0;
        if (has.x != 0) { float3 d = abs(next.read(gid).rgb - c); diff = max(diff, max(d.x, max(d.y, d.z))); }
        if (has.y != 0) { float3 d = abs(prev.read(gid).rgb - c); diff = max(diff, max(d.x, max(d.y, d.z))); }
        float same = (has.x != 0 || has.y != 0) ? 1.0 - smoothstep(0.02, 0.06, diff) : 0.0;
        // The edge must be there in every frame that exists, not only in the current one: the black
        // pixels right beside a thin fast object are unchanged in all three frames, and the object is
        // in their neighbourhood in the current frame only. Their contrast in the other frames is nil.
        float edge = 0.0;
        if (same > 0.0) {
            edge = 1.0;
            for (int f = 0; f < 3; f++) {
                if ((f == 0 && has.y == 0) || (f == 2 && has.x == 0)) { continue; }
                float3 c0 = f == 0 ? prev.read(gid).rgb : (f == 1 ? c : next.read(gid).rgb);
                float3 lo = c0, hi = c0;
                for (int dy = -4; dy <= 4; dy++) {
                    for (int dx = -4; dx <= 4; dx++) {
                        uint2 pos = uint2(clamp(int(gid.x) + dx, 0, w - 1), clamp(int(gid.y) + dy, 0, h - 1));
                        float3 n = f == 0 ? prev.read(pos).rgb : (f == 1 ? cur.read(pos).rgb : next.read(pos).rgb);
                        lo = min(lo, n); hi = max(hi, n);
                    }
                }
                float3 r = hi - lo;
                edge = min(edge, smoothstep(0.06, 0.18, max(r.x, max(r.y, r.z))));
            }
        }
        pin.write(float4(same * edge, 0.0, 0.0, 0.0), gid);
    }

    // Pass 1. Per flow cell, the motion of the content at this cell in the current frame.
    // forward(p) is the primary vector. It is trusted when it agrees with the backward flow at the
    // place it points to (f(p) + b(p + f(p)) is about 0). Where it does not (occlusion, bad flow),
    // -backward(p) is used if that one is self-consistent: this is the pixel just ahead of a moving
    // object. Otherwise the vector is kept but its confidence is 0, and the smear samples only the
    // current frame there, so no ghost of the neighbour frame appears.
    // The switch between the two is a weight, and weight and backward vector are averaged over a 5x5 block of cells:
    // a hard per-cell switch paints cell-sized blotches with stair-stepped edges wherever the flow
    // is noisy (large soft gradients, e.g. the area under the top chrome at frame 79).
    kernel void velocity(texture2d<float> fwd [[texture(0)]],
                         texture2d<float> bwd [[texture(1)]],
                         texture2d<float, access::write> vel [[texture(2)]],
                         constant float2 &scale [[buffer(0)]],
                         constant float2 &frameSize [[buffer(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= vel.get_width() || gid.y >= vel.get_height()) { return; }
        float2 cell = float2(1.0 / float(vel.get_width()), 1.0 / float(vel.get_height()));
        float2 uv = (float2(gid) + 0.5) * cell;
        FlowCheck c = flowCheck(fwd, bwd, uv, scale, frameSize);
        float wSum = 0.0;
        float2 nbSum = float2(0.0);
        float relBSum = 0.0;
        for (int dy = -2; dy <= 2; dy++) {
            for (int dx = -2; dx <= 2; dx++) {
                FlowCheck n = (dx == 0 && dy == 0) ? c : flowCheck(fwd, bwd, uv + float2(dx, dy) * cell, scale, frameSize);
                float w = fallbackWeight(n);
                wSum += w;
                nbSum += w * n.nb;
                relBSum += w * n.relB;
            }
        }
        float wB = wSum / 25.0;
        float2 nbAvg = wSum > 0.0 ? nbSum / wSum : c.nb;
        float relBAvg = wSum > 0.0 ? relBSum / wSum : c.relB;
        // A cell that is itself still (f and nb both about 0, e.g. a HUD glyph) never takes a vector from
        // its neighbours; it only fades its own fallback.
        if (max(length(c.f), length(c.nb)) < 1.0) {
            wB *= fallbackWeight(c);
            nbAvg = c.nb;
            relBAvg = c.relB;
        }
        vel.write(float4(mix(c.f, nbAvg, wB), mix(c.relF, relBAvg, wB), 0.0), gid);
    }

    // One side (towards `other`): the mean of in-between pictures at times t in (0, blurAmount/2].
    // The count adapts so that neighbouring copies are about 1.25 px apart (never fewer than
    // minPerSide, never more than maxPerSide); the positions are offset per pixel with interleaved
    // gradient noise (fixed in time), so any leftover banding becomes fine grain.
    // Pass 1b. Dilates "static" by half a flow cell: the smallest speed among the 2x2 cells that a
    // bilinear lookup at a point would blend. Without it the outer ~2 px of a static glyph, where the
    // interpolated velocity is already partly the background's, would count as moving.
    kernel void speedMin(texture2d<float> vel [[texture(0)]],
                         texture2d<float, access::write> minSpeed [[texture(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
        uint w = vel.get_width(), h = vel.get_height();
        if (gid.x >= w || gid.y >= h) { return; }
        float m = 1e9;
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                uint2 c = uint2(clamp(int(gid.x) + dx, 0, int(w) - 1), clamp(int(gid.y) + dy, 0, int(h) - 1));
                m = min(m, length(vel.read(c).xy));
            }
        }
        minSpeed.write(float4(m, 0.0, 0.0, 0.0), gid);
    }

    // A sample is kept only to the extent that the pixel it is taken from MOVES, judged against this
    // pixel's own motion (so it degrades gradually across the 1/4-resolution flow grid), in at
    // least one of the two velocity fields. The rest is replaced by the sharp centre value.
    //  - A static HUD glyph is static in both fields, whether or not its flow is confident (a glyph
    //    whose backward flow bled in from the background has confidence 0 and a zero or wrong vector,
    //    and must still be protected), so it is rejected and is not dragged into the background.
    //    Confidence is deliberately not part of the test: low confidence is no evidence of motion.
    //  - Static background next to a moving object is covered or uncovered on one side: that field
    //    holds a confident non-zero vector there (the -backward fallback), so it is kept and the
    //    object's edges blur.
    // The same test guards the neighbour-frame sample b: a static glyph sits at the same place in the
    // neighbour frame, and the moving background just beside it would otherwise pick it up there.
    // A missing neighbour contributes nothing.
    static float movingness(texture2d<float> minSpeed, float2 uv, int has, float speed) {
        if (has == 0) { return 0.0; }
        return smoothstep(0.2, 0.5, minSpeed.sample(linearSampler, uv).x / speed);
    }

    static float4 gatherSide(texture2d<float> cur, texture2d<float> other, texture2d<float> vel,
                             texture2d<float> prevMin, texture2d<float> nextMin, texture2d<float> pinned,
                             int usePinned, int hasPrev, int hasNext,
                             float2 pos, float2 size, float blurAmount, int minN, int maxN,
                             float jitter, float4 centre) {
        float4 sv = vel.sample(linearSampler, pos / size);
        float2 v = sv.xy;
        float conf = sv.z;
        float vv = dot(v, v);
        float tMax = 0.5 * blurAmount;
        int n = clamp(int(ceil(tMax * sqrt(vv) / 1.25)), minN, maxN);
        float4 sum = float4(0.0);
        for (int j = 0; j < n; j++) {
            float t = tMax * (float(j) + jitter) / float(n);
            float2 q = pos - t * v;
            float4 a = cur.sample(linearSampler, q / size);
            float4 b = other.sample(linearSampler, (pos + (1.0 - t) * v) / size);
            float w = 1.0, wb = 1.0;
            if (vv > 0.25) {
                float speed = sqrt(vv);
                float2 qb = (pos + (1.0 - t) * v) / size;
                w = max(movingness(nextMin, q / size, hasNext, speed), movingness(prevMin, q / size, hasPrev, speed));
                wb = max(movingness(nextMin, qb, hasNext, speed), movingness(prevMin, qb, hasPrev, speed));
                if (usePinned != 0) {
                    // A sample taken from a pinned pixel (in the current frame, or the same place in the
                    // neighbour frame) is a HUD pixel, not moving content: reject it like a static one.
                    w *= 1.0 - pinned.sample(linearSampler, q / size).x;
                    wb *= 1.0 - pinned.sample(linearSampler, qb).x;
                }
            }
            float4 s = mix(a, (1.0 - t) * a + t * mix(a, b, wb), conf);
            sum += w * s + (1.0 - w) * centre;
        }
        return sum / float(n);
    }

    kernel void smear(texture2d<float> cur [[texture(0)]],
                      texture2d<float> prev [[texture(1)]],
                      texture2d<float> next [[texture(2)]],
                      texture2d<float> prevVel [[texture(3)]],
                      texture2d<float> nextVel [[texture(4)]],
                      texture2d<float, access::write> out [[texture(5)]],
                      texture2d<float> prevMin [[texture(6)]],
                      texture2d<float> nextMin [[texture(7)]],
                      texture2d<float> pinned [[texture(8)]],
                      constant Params &params [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
        float2 size = float2(cur.get_width(), cur.get_height());
        if (gid.x >= uint(size.x) || gid.y >= uint(size.y)) { return; }
        float2 pos = float2(gid) + 0.5;
        float4 centre = cur.sample(linearSampler, pos / size);
        float jitter = fract(52.9829189 * fract(0.06711056 * float(gid.x) + 0.00583715 * float(gid.y)));

        float4 forward = centre, backward = centre;
        if (params.hasNext != 0) {
            forward = gatherSide(cur, next, nextVel, prevMin, nextMin, pinned, params.usePinned, params.hasPrev, params.hasNext, pos, size, params.blurAmount,
                                 params.minPerSide, params.maxPerSide, jitter, centre);
        }
        if (params.hasPrev != 0) {
            backward = gatherSide(cur, prev, prevVel, prevMin, nextMin, pinned, params.usePinned, params.hasPrev, params.hasNext, pos, size, params.blurAmount,
                                  params.minPerSide, params.maxPerSide, jitter, centre);
        }
        float4 result = 0.5 * (forward + backward);
        // A pinned pixel's own output goes back to its sharp value.
        if (params.usePinned != 0) { result = mix(result, centre, pinned.read(gid).x); }
        result.a = centre.a;
        out.write(result, gid);
    }
    """
}
