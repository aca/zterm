import CoreGraphics
import CoreVideo
import IOSurface
import Metal

// The main thread writes the snapshot only when no GPU work is in flight.
// Own the bytes because a resize or close can free Zig's buffers at any time.
final class Update {
    let width: Int
    let height: Int
    let metrics: Metrics
    private(set) var tiles: [ZTermTile] = []
    private(set) var marks: [UInt32] = []
    struct Placement {
        let id: UInt32
        let generation: UInt64
        let pixels: MTLBuffer
        let layer: UInt32
        var dst, src, scale: SIMD4<UInt32>
        var format: SIMD2<UInt32>
    }
    private(set) var images: [Placement] = []
    private(set) var clear = false
    private(set) var background: UInt32 = 0

    init(width: Int, height: Int, metrics: Metrics) {
        self.width = width
        self.height = height
        self.metrics = metrics
    }

    func load(_ frame: ZTermFrame, device: MTLDevice) {
        tiles.removeAll(keepingCapacity: true)
        marks.removeAll(keepingCapacity: true)
        tiles.append(contentsOf: UnsafeBufferPointer(start: frame.tiles, count: Int(frame.count)))
        marks.append(contentsOf: UnsafeBufferPointer(start: frame.marks, count: Int(frame.markCount)))
        if !images.isEmpty || frame.imageCount > 0 {
            var cache: [UInt32: Placement] = [:]
            for image in images { cache[image.id] = image }
            images.removeAll(keepingCapacity: true)
            for p in UnsafeBufferPointer(start: frame.images, count: frame.imageCount) {
                let pixels: MTLBuffer
                if let old = cache[p.id], old.generation == p.generation {
                    pixels = old.pixels
                } else {
                    let length = Int(p.width * p.height * p.channels)
                    guard let buffer = device.makeBuffer(bytes: p.pixels, length: length, options: .storageModeShared)
                    else { continue }
                    pixels = buffer
                }
                let placement = Placement(id: p.id, generation: p.generation, pixels: pixels, layer: p.layer,
                    dst: SIMD4(p.x, p.y, p.w, p.h), src: SIMD4(p.srcX, p.srcY, p.srcW, p.srcH),
                    scale: SIMD4(p.skipX, p.skipY, p.drawW, p.drawH), format: SIMD2(p.width, p.channels))
                cache[p.id] = placement
                images.append(placement)
            }
        }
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
    kernel void image(device const uchar *bytes [[buffer(0)]],
                      constant uint4 &dst [[buffer(1)]], constant uint4 &src [[buffer(2)]],
                      constant uint4 &scale [[buffer(3)]], constant uint2 &fmt [[buffer(4)]],
                      texture2d<float, access::read_write> canvas [[texture(0)]],
                      uint2 pos [[thread_position_in_grid]]) {
        uint2 at = dst.xy + pos;
        if (any(pos >= dst.zw) || any(at >= uint2(canvas.get_width(), canvas.get_height()))) return;
        uint2 uv = src.xy + min(src.zw - 1, uint2(float2(pos + scale.xy) * float2(src.zw) / float2(scale.zw)));
        device const uchar *p = bytes + (uv.y * fmt.x + uv.x) * fmt.y;
        float3 color = (fmt.y < 3 ? float3(p[0]) : float3(p[0],p[1],p[2])) / 255.0;
        if (!(fmt.y & 1)) color = mix(canvas.read(at).rgb, color, float(p[fmt.y-1]) / 255.0);
        canvas.write(float4(color, 1.0), at);
    }
    kernel void paint(device const Tile *tiles [[buffer(0)]],
                      constant uint4 &size [[buffer(1)]],
                      texture2d<float, access::read> masks [[texture(0)]],
                      texture2d<float, access::read_write> canvas [[texture(1)]],
                      uint2 id [[threadgroup_position_in_grid]],
                      uint2 pos [[thread_position_in_threadgroup]]) {
        Tile tile = tiles[id.x];
        uint w = tile.placement.z, h = size.x, t = size.y, flags = tile.placement.w;
        uint2 origin = unpackXY(tile.placement.x);
        for (uint y = pos.y; y < h; y += 8) {
            for (uint x = pos.x; x < w; x += 8) {
                uint2 p = uint2(x,y);
                if (any(origin + p >= uint2(canvas.get_width(), canvas.get_height()))) continue;
                // Split the normal single pass only for images behind text.
                if (size.z == 1) { canvas.write(rgb(size.w), origin + p); continue; }
                if (size.z == 2) {
                    if (tile.colors.y != size.w) canvas.write(rgb(tile.colors.y), origin + p);
                    continue;
                }
                float coverage = tile.placement.y == 0xffffffffu ? 0.0 :
                    masks.read(unpackXY(tile.placement.y) + p).r;
                float4 color = mix(size.z == 3 ? canvas.read(origin + p) : rgb(tile.colors.y), rgb(tile.colors.x), coverage);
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

// One displayable image. The window server reads it directly, so an image is
// only drawn again once a newer one has replaced it on screen.
final class Frame {
    let surface: IOSurface
    let texture: MTLTexture
    // Pixel columns in each grid row that differ from the newest image. The
    // last entry is the margin below the grid.
    fileprivate var stale: [Range<Int>]

    fileprivate init?(device: MTLDevice, width: Int, height: Int, rows: Int) {
        let bytes = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * 4)
        let d = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        #if arch(x86_64)
            d.storageMode = .managed
        #else
            d.storageMode = .shared
        #endif
        guard
            let surface = IOSurface(properties: [
                .width: width, .height: height, .bytesPerElement: 4, .bytesPerRow: bytes,
                .pixelFormat: kCVPixelFormatType_32BGRA,
            ]), let texture = device.makeTexture(descriptor: d, iosurface: surface, plane: 0)
        else { return nil }
        // Untagged surfaces skip color matching and look oversaturated on P3 displays.
        if let colors = CGColorSpace(name: CGColorSpace.sRGB)?.copyPropertyList() {
            IOSurfaceSetValue(surface, kIOSurfaceColorSpace, colors)
        }
        self.surface = surface
        self.texture = texture
        stale = Array(repeating: 0..<width, count: rows + 1)
    }
}

// Called on a serial worker. The app permits one frame in flight, so the
// cache, instance buffer, and images can all be reused safely.
final class MetalRenderer {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let imagePipeline: MTLComputePipelineState
    private var glyphs: Glyphs?
    private var buffer: MTLBuffer?
    private var frames: [Frame] = []
    private var front: Frame?
    private var painted: [Range<Int>] = []
    private var batches: [Batch] = []
    private static let tileStride = 2 * MemoryLayout<SIMD4<UInt32>>.stride
    #if ZTERM_TEST
        var canvas: MTLTexture? { front?.texture }
        var image: IOSurface? { front?.surface }
    #endif

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue()
        else { throw NSError(domain: "ZTerm requires Metal", code: 1) }
        self.device = device
        self.queue = queue
        let library = try device.makeLibrary(source: source, options: nil)
        imagePipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "image")!)
        pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "paint")!)
    }

    // Whether a frame of this size can start without drawing on an image that
    // the window server may still be reading. Call only between frames.
    func ready(width: Int, height: Int) -> Bool {
        frames.count < 3 || frames[0].texture.width != width || frames[0].texture.height != height
            || frames.contains { $0 !== front && !$0.surface.isInUse }
    }

    func reset() {
        frames = []
        front = nil
    }

    private func nextFrame(width: Int, height: Int, rows: Int) -> Frame? {
        if let old = frames.first,
            old.texture.width != width || old.texture.height != height || old.stale.count != rows + 1
        {
            reset()
        }
        if let free = frames.first(where: { $0 !== front && !$0.surface.isInUse }) { return free }
        guard frames.count < 3,
            let frame = Frame(device: device, width: width, height: height, rows: rows)
        else { return nil }
        frames.append(frame)
        return frame
    }

    // Bring an older image up to date with the front one. Skip columns that
    // this frame repaints anyway: drawing cells is cheaper than copying them.
    private func catchUp(_ back: Frame, from front: Frame, _ frame: Update, _ command: MTLCommandBuffer) {
        let ch = frame.metrics.ch
        var encoder: MTLBlitCommandEncoder?
        func copy(_ x: Range<Int>, _ y: Range<Int>) {
            guard !x.isEmpty, !y.isEmpty else { return }
            if encoder == nil { encoder = command.makeBlitCommandEncoder() }
            encoder?.copy(
                from: front.texture, sourceSlice: 0, sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: x.lowerBound, y: y.lowerBound, z: 0),
                sourceSize: MTLSize(width: x.count, height: y.count, depth: 1),
                to: back.texture, destinationSlice: 0, destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: x.lowerBound, y: y.lowerBound, z: 0))
        }
        // Rows with equal columns share one copy.
        var columns = 0..<0
        var first = 0
        for row in 0...back.stale.count {
            var next = 0..<0
            if row < back.stale.count {
                next = back.stale[row]
                let paint = painted[row]
                if next.lowerBound >= paint.lowerBound && next.upperBound <= paint.upperBound { next = 0..<0 }
            }
            if next == columns { continue }
            copy(columns, first * ch..<min(row * ch, frame.height))
            columns = next
            first = row
        }
        encoder?.endEncoding()
    }

    private struct Batch {
        let texture: MTLTexture
        let tiles: Range<Int>
    }

    // Pack the GPU buffer and record each row's damage in the same pass.
    // A frame larger than the atlas can use multiple textures, even mid-row.
    private func prepare(_ frame: Update, rows: Int, back: Frame) {
        let m = frame.metrics
        if frame.clear {
            for other in frames where other !== back {
                for row in other.stale.indices { other.stale[row] = 0..<frame.width }
            }
        } else {
            painted.removeAll(keepingCapacity: true)
            painted.append(contentsOf: repeatElement(0..<0, count: rows + 1))
        }
        guard !frame.tiles.isEmpty else { return }
        let bytes = frame.tiles.count * Self.tileStride
        if (buffer?.length ?? 0) < bytes {
            buffer = device.makeBuffer(length: max(4096, bytes), options: .storageModeShared)
        }
        let data = buffer!.contents().assumingMemoryBound(to: SIMD4<UInt32>.self)
        var first = 0
        var end = 0
        var reclaimed = false
        while end < frame.tiles.count {
            let start = frame.tiles[end]
            var cells = 0
            repeat {
                let tile = frame.tiles[end]
                guard let mask = glyphs!.lookup(tile, marks: frame.marks) else {
                    if !reclaimed {
                        // Only pay for tracking live masks when the atlas fills.
                        // Bound this scan to one attempt per texture per frame.
                        var used = Set<UInt32>()
                        for i in first..<end { used.insert(data[i * 2].y) }
                        reclaimed = glyphs!.reclaim(protecting: used)
                        if reclaimed { continue }
                    }
                    if first < end {
                        batches.append(Batch(texture: glyphs!.texture, tiles: first..<end))
                    }
                    glyphs = Glyphs(device: device, metrics: m)
                    first = end
                    reclaimed = false
                    continue
                }
                let pos = UInt32(tile.x) | (UInt32(tile.y) << 16)
                data[end * 2] = SIMD4(pos, mask, UInt32(m.cw) * UInt32(tile.width), UInt32(tile.decorations))
                data[end * 2 + 1] = SIMD4(tile.fg, tile.bg, tile.line, tile.cursor)
                cells += Int(tile.width)
                end += 1
            } while end < frame.tiles.count && frame.tiles[end].y == start.y
            if frame.clear { continue }
            let last = frame.tiles[end - 1]
            let row = Int(start.y) / m.ch
            let span = Int(start.x)..<(Int(last.x) + Int(last.width) * m.cw)
            for other in frames where other !== back { other.stale[row].formUnion(span) }
            if cells * m.cw == span.count { painted[row] = span }
        }
        batches.append(Batch(texture: glyphs!.texture, tiles: first..<end))
    }

    func submit(_ frame: Update, done: @escaping (IOSurface?) -> Void) {
        let m = frame.metrics
        if glyphs?.metrics !== m {
            glyphs = Glyphs(device: device, metrics: m)
        }
        let rows = max(1, frame.height / m.ch)
        guard let back = nextFrame(width: frame.width, height: frame.height, rows: rows),
            frame.clear || front != nil, let command = queue.makeCommandBuffer()
        else {
            done(nil)
            return
        }
        prepare(frame, rows: rows, back: back)
        if frame.clear {
            let bg = frame.background
            let pass = MTLRenderPassDescriptor()
            let target = pass.colorAttachments[0]!
            target.texture = back.texture
            target.loadAction = .clear
            target.storeAction = .store
            target.clearColor = MTLClearColor(
                red: Double(bg >> 16) / 255,
                green: Double((bg >> 8) & 255) / 255, blue: Double(bg & 255) / 255, alpha: 1)
            command.makeRenderCommandEncoder(descriptor: pass)!.endEncoding()
        } else {
            catchUp(back, from: front!, frame, command)
        }
        for row in back.stale.indices { back.stale[row] = 0..<0 }
        front = back
        func drawImages(_ layer: UInt32) {
            for placement in frame.images where placement.layer == layer {
                var image = placement
                let encoder = command.makeComputeCommandEncoder()!
                encoder.setComputePipelineState(imagePipeline)
                encoder.setBuffer(image.pixels, offset: 0, index: 0)
                encoder.setBytes(&image.dst, length: 16, index: 1)
                encoder.setBytes(&image.src, length: 16, index: 2)
                encoder.setBytes(&image.scale, length: 16, index: 3)
                encoder.setBytes(&image.format, length: 8, index: 4)
                encoder.setTexture(back.texture, index: 0)
                encoder.dispatchThreadgroups(
                    MTLSize(width: (Int(image.dst.z)+7)/8, height: (Int(image.dst.w)+7)/8, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
                encoder.endEncoding()
            }
        }
        func drawTiles(_ pass: UInt32) {
            for batch in batches {
                let encoder = command.makeComputeCommandEncoder()!
                encoder.setComputePipelineState(pipeline)
                encoder.setBuffer(buffer, offset: batch.tiles.lowerBound * Self.tileStride, index: 0)
                var size = SIMD4(UInt32(m.ch), UInt32(m.scale), pass, frame.background)
                encoder.setBytes(&size, length: 16, index: 1)
                encoder.setTexture(batch.texture, index: 0)
                encoder.setTexture(back.texture, index: 1)
                encoder.dispatchThreadgroups(
                    MTLSize(width: batch.tiles.count, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
                encoder.endEncoding()
            }
        }
        if let first = frame.images.first, first.layer < 2 {
            drawTiles(1)
            drawImages(0)
            drawTiles(2)
            drawImages(1)
            drawTiles(3)
        } else {
            drawTiles(0)
        }
        drawImages(2)
        batches.removeAll(keepingCapacity: true)
        command.addCompletedHandler { done($0.status == .completed ? back.surface : nil) }
        command.commit()
    }
}

extension Range where Bound == Int {
    fileprivate mutating func formUnion(_ other: Range<Int>) {
        if other.isEmpty { return }
        self = isEmpty ? other : Swift.min(lowerBound, other.lowerBound)..<Swift.max(upperBound, other.upperBound)
    }
}
