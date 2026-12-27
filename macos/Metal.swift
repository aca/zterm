import Metal
import QuartzCore

// The main thread writes the snapshot only when no GPU work is in flight.
// Own the bytes because a resize or close can free Zig's buffers at any time.
final class Update {
    let width: Int
    let height: Int
    let metrics: Metrics
    private(set) var tiles: [ZTermTile] = []
    private(set) var marks: [UInt32] = []
    private(set) var clear = false
    private(set) var background: UInt32 = 0

    init(width: Int, height: Int, metrics: Metrics) {
        self.width = width
        self.height = height
        self.metrics = metrics
    }

    func load(_ frame: ZTermFrame) {
        tiles.removeAll(keepingCapacity: true)
        marks.removeAll(keepingCapacity: true)
        tiles.append(contentsOf: UnsafeBufferPointer(start: frame.tiles, count: Int(frame.count)))
        marks.append(contentsOf: UnsafeBufferPointer(start: frame.marks, count: Int(frame.markCount)))
        clear = frame.clear
        background = frame.background
    }
}

private let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct Tile { uint4 placement, colors; };
    float4 rgb(uint c) {
        return float4(float3((c >> 16) & 255, (c >> 8) & 255, c & 255) / 255.0, 1.0);
    }
    uint2 unpackXY(uint p) { return uint2(p & 65535, p >> 16); }
    kernel void paint(device const Tile *tiles [[buffer(0)]],
                      constant uint2 &size [[buffer(1)]],
                      texture2d<float, access::read> masks [[texture(0)]],
                      texture2d<float, access::write> canvas [[texture(1)]],
                      uint2 id [[threadgroup_position_in_grid]],
                      uint2 pos [[thread_position_in_threadgroup]]) {
        Tile tile = tiles[id.x];
        uint w = tile.placement.z, h = size.x, t = size.y, flags = tile.placement.w;
        uint2 origin = unpackXY(tile.placement.x);
        for (uint y = pos.y; y < h; y += 8) {
            for (uint x = pos.x; x < w; x += 8) {
                uint2 p = uint2(x,y);
                if (any(origin + p >= uint2(canvas.get_width(), canvas.get_height()))) continue;
                float coverage = tile.placement.y == 0xffffffffu ? 0.0 :
                    masks.read(unpackXY(tile.placement.y) + p).r;
                float4 color = mix(rgb(tile.colors.y), rgb(tile.colors.x), coverage);
                if ((flags & 1) && y >= h-2*t && y < h-t) color = rgb(tile.colors.z);
                if (((flags & 2) && y >= h/2 && y < h/2+t) || ((flags & 4) && y < t))
                    color = rgb(tile.colors.x);
                if (((flags & 8) && x < t) || ((flags & 16) && y >= h-t) ||
                    ((flags & 32) && (x < t || x >= w-t || y < t || y >= h-t)))
                    color = rgb(tile.colors.w);
                canvas.write(color, origin + p);
            }
        }
    }
    """

// Called on a serial worker. The app permits one frame in flight, so the
// cache, instance buffer, and retained texture can all be reused safely.
final class MetalRenderer {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private var glyphs: Glyphs?
    private var scale: CGFloat = 0
    private var buffer: MTLBuffer?
    private(set) var canvas: MTLTexture?
    #if ZTERM_TEST
        var onPresent: (([ZTermTile], Double) -> Void)?
    #endif

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue()
        else { throw NSError(domain: "ZTerm requires Metal", code: 1) }
        self.device = device
        self.queue = queue
        let library = try device.makeLibrary(source: source, options: nil)
        pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "paint")!)
    }

    func submit(_ frame: Update, layer: CAMetalLayer?, done: @escaping (Bool) -> Void) {
        let m = frame.metrics
        if scale != m.scale {
            glyphs = Glyphs(device: device, metrics: m)
            scale = m.scale
        }
        let resized = canvas?.width != frame.width || canvas?.height != frame.height
        if resized {
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: frame.width, height: frame.height, mipmapped: false)
            d.usage = [.shaderWrite, .renderTarget]
            d.storageMode = .private
            canvas = device.makeTexture(descriptor: d)
        }
        guard let canvas, let command = queue.makeCommandBuffer() else {
            done(false)
            return
        }
        if resized || frame.clear {
            let bg = frame.background
            let pass = MTLRenderPassDescriptor()
            let target = pass.colorAttachments[0]!
            target.texture = canvas
            target.loadAction = .clear
            target.storeAction = .store
            target.clearColor = MTLClearColor(
                red: Double(bg >> 16) / 255,
                green: Double((bg >> 8) & 255) / 255, blue: Double(bg & 255) / 255, alpha: 1)
            command.makeRenderCommandEncoder(descriptor: pass)!.endEncoding()
        }
        let stride = 2 * MemoryLayout<SIMD4<UInt32>>.stride
        let bytes = frame.tiles.count * stride
        if (buffer?.length ?? 0) < bytes {
            buffer = device.makeBuffer(length: max(4096, bytes), options: .storageModeShared)
        }
        var first = 0
        while first < frame.tiles.count {
            let data = buffer!.contents().assumingMemoryBound(to: SIMD4<UInt32>.self)
            var end = first
            while end < frame.tiles.count {
                let tile = frame.tiles[end]
                guard let mask = glyphs!.lookup(tile, marks: frame.marks) else { break }
                let pos = UInt32(tile.x) | (UInt32(tile.y) << 16)
                data[end * 2] = SIMD4(pos, mask, UInt32(m.cw) * UInt32(tile.width), UInt32(tile.decorations))
                data[end * 2 + 1] = SIMD4(tile.fg, tile.bg, tile.line, tile.cursor)
                end += 1
            }
            if end > first {
                let encoder = command.makeComputeCommandEncoder()!
                encoder.setComputePipelineState(pipeline)
                encoder.setBuffer(buffer, offset: first * stride, index: 0)
                var size = SIMD2(UInt32(m.ch), UInt32(m.scale))
                encoder.setBytes(&size, length: 8, index: 1)
                encoder.setTexture(glyphs!.texture, index: 0)
                encoder.setTexture(canvas, index: 1)
                encoder.dispatchThreadgroups(
                    MTLSize(width: end - first, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
                encoder.endEncoding()
            }
            if end < frame.tiles.count { glyphs = Glyphs(device: device, metrics: m) }
            first = end
        }
        if let layer {
            guard let drawable = layer.nextDrawable(), drawable.texture.width == frame.width,
                drawable.texture.height == frame.height
            else {
                done(false)
                return
            }
            let blit = command.makeBlitCommandEncoder()!
            blit.copy(from: canvas, to: drawable.texture)
            blit.endEncoding()
            #if ZTERM_TEST
                if let callback = onPresent {
                    // Presentation can arrive after the snapshot has been reused.
                    let tiles = frame.tiles
                    drawable.addPresentedHandler { result in
                        let time = result.presentedTime
                        DispatchQueue.main.async { callback(tiles, time) }
                    }
                }
            #endif
            command.present(drawable)
        }
        command.addCompletedHandler { done($0.status == .completed) }
        command.commit()
    }
}
