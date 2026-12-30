import Foundation
import ImageIO
import Metal
import ThrushCore

enum RendererFailure: Error {
    case allocation, invalidDimensions
}

/// Draws a terminal's view. The core lays out every row as quads, and this uploads them as they come, keeps a row's
/// buffer while the core keeps the row, and draws each row at its top.
@MainActor
final class MetalRenderer {
    /// A row's quads on the GPU.
    private struct Row {
        enum Quads {
            case buffer(any MTLBuffer)
            /// Quads that travel with their draw call.
            case bytes([Quad])
        }
        let quads: Quads
        let count: Int
        /// The images its quads show, which draw on their own, each with its texture.
        let images: Set<UInt32>
    }

    let context: MetalContext
    private var colorTable: (any MTLBuffer)?
    private var atlas: GlyphAtlas?
    /// The atlas's generation the tiles and rows belong to, or nil unless the renderer kept the last frame whole.
    private var generation: Int?
    /// The tile for each glyph number the core has given, and the buffer the shader finds them in.
    private var tiles: [GlyphTile] = []
    private var tileTable: (any MTLBuffer)?
    /// Each row the last frame listed, by its id.
    private var rows: [UInt32: Row] = [:]
    /// The texture for each image the last frame listed, which a start over or a new font keeps, since a frame lists
    /// an image's PNG again only to a renderer that may have dropped it.
    private var images: [UInt32: ImageTexture] = [:]
    /// Called once an image's texture is ready, so the view draws it.
    var imageReady: (() -> Void)?

    init(_ context: MetalContext) { self.context = context }

    func discardResources() {
        atlas = nil
        rows.removeAll()
        images.removeAll()
    }

    /// Encodes the frame `next` makes for `pass`'s target or its top-left corner, drawn in `fontFamily`, which `metrics`
    /// measured, and returns its command buffer and how many glyphs it uploads.
    ///
    /// A frame lists rows and glyph numbers by what the last one left with the renderer, so `next` hears whether to start
    /// over instead, as in another font, after a failure or once any view starts the atlas over. It's asked again when
    /// the atlas can't hold a frame's new glyphs and starts over itself. `keys` names each glyph number, and with no
    /// frame the pass only clears. Blinking ink takes the frame's opacity and the cursor is an overlay, so neither blink
    /// builds a row again.
    func encode(metrics: GridMetrics, fontFamily: String?, pass: MTLRenderPassDescriptor,
                _ next: (_ startsOver: Bool) -> (frame: Viewport.Frame?, keys: (UInt32) -> GlyphKey)) throws
        -> (buffer: any MTLCommandBuffer, glyphUploads: Int) {
        if atlas?.metrics != metrics || atlas?.fontFamily != fontFamily {
            atlas = try GlyphAtlas.shared(on: context.device, for: metrics, fontFamily: fontFamily)
            generation = nil
        }
        let atlas = atlas!, initialUploads = atlas.uploadCount
        var (frame, keys) = next(generation != atlas.generation)
        generation = nil
        while try !place(frame?.glyphs ?? 0..<0, keys, on: atlas) { (frame, keys) = next(true) }
        guard let buffer = context.queue.makeCommandBuffer() else { throw RendererFailure.allocation }
        try atlas.encodeUploads(into: buffer)
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else {
            // Other views can draw the glyphs this buffer uploads, so it commits without the frame.
            buffer.commit()
            throw RendererFailure.allocation
        }
        defer { encoder.endEncoding() }
        guard let frame else {
            rows.removeAll()
            images.removeAll()
            return (buffer, 0)
        }

        if let colors = frame.colors { colorTable = try self.buffer(of: colors.map(\.vector)) }
        var visible: [(row: Row, top: Float)] = [], listed: [UInt32: Row] = [:]
        for row in frame.rows {
            guard let kept = try row.quads.map({ try upload($0) }) ?? listed[row.id] ?? rows[row.id] else { continue }
            listed[row.id] = kept
            visible.append((kept, row.top))
        }
        rows = listed
        let overlays = try (frame.overlays + [frame.cursor].compactMap(\.self))
            .map { (row: try upload($0.quads, forOneFrame: true), overlay: $0) }
        showImages(frame.images)
        let target = pass.colorAttachments[0].texture!
        encoder.setRenderPipelineState(context.pipeline)
        func clip(to rows: Range<Int>) {
            guard !rows.isEmpty else { return }
            encoder.setScissorRect(MTLScissorRect(x: 0, y: rows.lowerBound, width: target.width, height: rows.count))
        }
        encoder.setVertexBuffer(colorTable, offset: 0, index: 2)
        atlas.smoothing.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 3) }
        // Metal wants every buffer the shader names bound, so a frame before the first glyph binds an empty table.
        tileTable = try tileTable ?? self.buffer(of: tiles)
        encoder.setVertexBuffer(tileTable, offset: 0, index: 5)
        let decorations = metrics.decorations
        let line = SIMD4(decorations.thickness, decorations.curl, Float(metrics.advancePixels), metrics.x(0))
        encoder.setVertexValue(line, index: 6)
        encoder.setFragmentValue(line, index: 0)
        encoder.setFragmentValue(SIMD4<Int32>(), index: 1)
        encoder.setFragmentTexture(atlas.page, index: 0)
        func draw(_ row: Row, top: Float) {
            guard row.count > 0 else { return }
            func draw(image: UInt32) {
                encoder.setVertexValue(image, index: 7)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: row.count)
            }
            switch row.quads {
            case .buffer(let quads): encoder.setVertexBuffer(quads, offset: 0, index: 0)
            case .bytes(let quads):
                quads.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 0) }
            }
            encoder.setVertexValue(SIMD4(Float(target.width), Float(target.height), top, frame.blinkOpacity), index: 1)
            draw(image: 0)
            // Then each image's quads draw with its texture, once it's ready.
            for id in row.images {
                guard let image = images[id], let texture = image.texture else { continue }
                encoder.setFragmentValue(image.rect, index: 1)
                encoder.setFragmentTexture(texture, index: 0)
                draw(image: id)
                encoder.setFragmentTexture(atlas.page, index: 0)
            }
        }
        // Rows draw as they are, and each overlay at its own scale and opacity.
        encoder.setVertexValue(SIMD4<Float>(1, 0, 0, 1), index: 4)
        clip(to: frame.clip)
        for (row, top) in visible { draw(row, top: top) }
        for (row, overlay) in overlays {
            encoder.setVertexValue(SIMD4(overlay.scale, overlay.center.x, overlay.center.y, overlay.opacity), index: 4)
            clip(to: overlay.clip)
            draw(row, top: overlay.top)
        }
        // The renderer keeps everything this frame listed, so the next one can list only what changes.
        generation = atlas.generation
        return (buffer, atlas.uploadCount - initialUploads)
    }

    /// Finds the tiles for a frame's new glyph numbers. When the page can't hold them the atlas starts over, on a larger
    /// one only if this one was empty, and it returns false.
    private func place(_ glyphs: Range<UInt32>, _ keys: (UInt32) -> GlyphKey, on atlas: GlyphAtlas) throws -> Bool {
        guard !glyphs.isEmpty else { return true }
        let growing = atlas.isEmpty
        guard let new = try atlas.tiles(for: glyphs.map(keys)) else {
            try atlas.startOver(growing: growing)
            return false
        }
        tiles.replaceSubrange(Int(glyphs.lowerBound)..., with: new)
        tileTable = try buffer(of: tiles)
        return true
    }

    /// Quads for one frame, as the cursor's and an animation's are, go with their draw call when they fit the 4 KB
    /// `setVertexBytes` takes, so a frame that only moves the cursor allocates nothing.
    private func upload(_ quads: [Quad], forOneFrame: Bool = false) throws -> Row {
        let travels = forOneFrame && quads.count * MemoryLayout<Quad>.stride <= 4096
        return Row(quads: travels ? .bytes(quads) : .buffer(try buffer(of: quads)), count: quads.count,
                   images: Set(quads.lazy.filter { $0.material == Material.image }.map(\.glyph)))
    }

    /// A buffer of its own for `values`, so a frame still drawing keeps the last one's. An empty one has room for one
    /// value, since Metal checks that a bound buffer fits the type the shader reads.
    private func buffer<Value>(of values: [Value]) throws -> any MTLBuffer {
        try values.withUnsafeBytes { bytes in
            guard let buffer = bytes.isEmpty ? context.device.makeBuffer(length: MemoryLayout<Value>.stride)
                : context.device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count)
            else { throw RendererFailure.allocation }
            return buffer
        }
    }

    /// An image's texture and where it draws in its box. Until a new version or size decodes, it's the texture
    /// that one replaced, if any, when both are the same buffer's.
    private struct ImageTexture {
        let version: UInt64
        /// The size its texture decodes at.
        let size: SIMD2<Int32>
        let alternate: Bool
        var rect: SIMD4<Int32>
        var texture: (any MTLTexture)?
    }

    /// Keeps the texture of each image the frame lists at the same version and texture size, and decodes the rest
    /// from the PNGs the frame carries, off the main actor. The frame lists every image the terminal keeps, so a
    /// texture stays while its picture scrolls away or the other buffer shows. A frame never waits for a decode.
    private func showImages(_ listed: [Viewport.Frame.Image]) {
        var shown: [UInt32: ImageTexture] = [:]
        for image in listed {
            let size = SIMD2(Int32(image.textureWidth), Int32(image.textureHeight))
            let rect = SIMD4(Int32(image.x), Int32(image.y), Int32(image.width), Int32(image.height))
            if var kept = images[image.id], kept.version == image.version, kept.size == size {
                kept.rect = rect
                shown[image.id] = kept
            } else if let png = image.png {
                let replaced = images[image.id].flatMap { $0.alternate == image.alternate ? $0.texture : nil }
                shown[image.id] = ImageTexture(version: image.version, size: size, alternate: image.alternate,
                                               rect: rect, texture: replaced)
                let (device, id, version) = (context.device, image.id, image.version)
                Task.detached(priority: .userInitiated) { [weak self] in
                    let texture = Self.texture(from: png, width: Int(size.x), height: Int(size.y), on: device)
                    await self?.show(texture, id: id, version: version, size: size)
                }
            }
        }
        images = shown
    }

    /// Takes a decoded texture, or none for a PNG that doesn't decode, unless its image changed or went while it
    /// decoded, and draws it.
    private func show(_ texture: (any MTLTexture)?, id: UInt32, version: UInt64, size: SIMD2<Int32>) {
        guard let image = images[id], image.version == version, image.size == size else { return }
        images[id]?.texture = texture
        imageReady?()
    }

    /// A PNG drawn at `width` × `height` into a texture of premultiplied sRGB, top row first, as the atlas keeps its
    /// color glyphs, or nil when it doesn't decode.
    private nonisolated static func texture(from png: [UInt8], width: Int, height: Int,
                                            on device: any MTLDevice) -> (any MTLTexture)? {
        guard width > 0, height > 0, let source = CGImageSourceCreateWithData(Data(png) as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width,
                                                                 height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes in
            let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: format) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn, let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.label = "Thrush image"
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels,
                        bytesPerRow: width * 4)
        return texture
    }
}

extension MTLRenderCommandEncoder {
    /// Sets a small value the vertex shader reads from the buffer at `index`.
    fileprivate func setVertexValue(_ value: some Any, index: Int) {
        withUnsafeBytes(of: value) { setVertexBytes($0.baseAddress!, length: $0.count, index: index) }
    }

    /// Sets a small value the fragment shader reads from the buffer at `index`.
    fileprivate func setFragmentValue(_ value: some Any, index: Int) {
        withUnsafeBytes(of: value) { setFragmentBytes($0.baseAddress!, length: $0.count, index: index) }
    }
}
