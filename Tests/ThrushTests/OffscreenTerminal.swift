import ImageIO
import Metal
import Testing
@testable import ThrushCore
import ThrushFixtures
@testable import Thrush

// Backing-pixel edges at 2× from the default type advance and padding. Keep these
// independent of GridMetrics so translating the whole grid cannot pass this test.
enum Probe {
    #if os(macOS)
    static let edges = [24, 40, 56, 72, 88, 104, 120, 137, 153]
    static let top = 20
    static let height = 33
    #else
    static let edges = [20, 36, 52, 68, 84, 100, 116, 133, 149]
    static let top = 16
    static let height = 36
    #endif
    /// The first pixel row of an underline, from SF Mono's underline position below a 26-pixel baseline.
    static let underline = 28
    static let canvasWidth = 256
    static let canvasHeight = 160
}

/// A frame the GPU is drawing, whose pixels wait for it to finish.
final class Pixels {
    let width: Int
    let rowsPrepared: Int
    let uploads: Int
    private let commands: any MTLCommandBuffer
    private let memory: any MTLBuffer
    lazy var bytes: [UInt8] = {
        commands.waitUntilCompleted()
        #expect(commands.status == .completed)
        return Array(UnsafeRawBufferPointer(start: memory.contents(), count: memory.length))
    }()

    init(width: Int, rowsPrepared: Int, uploads: Int, commands: any MTLCommandBuffer, memory: any MTLBuffer) {
        (self.width, self.rowsPrepared, self.uploads) = (width, rowsPrepared, uploads)
        (self.commands, self.memory) = (commands, memory)
    }

    subscript(x: Int, y: Int) -> UInt32 {
        // The drawable's .bgra8Unorm layout.
        let i = (y * width + x) * 4
        return UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i])
    }

    func colors(in columns: Range<Int>, row: Int = 0) -> Set<UInt32> {
        let y = Probe.top + row * Probe.height
        return Set((y..<(y + Probe.height)).flatMap { y in
            (Probe.edges[columns.lowerBound]..<Probe.edges[columns.upperBound]).map { x in self[x, y] }
        })
    }
}

/// A viewport of the terminal on the canvas its grid needs.
func viewport(_ terminal: Terminal, metrics: GridMetrics = .init(scale: 2)) -> Viewport {
    var viewport = Viewport()
    viewport.layout(height: metrics.canvas(for: terminal.size).height, metrics: metrics, inset: 0)
    viewport.display(terminal.snapshot())
    return viewport
}

/// A view drawing offscreen, with the rows its viewport keeps. A viewport starts its rows over when it shows another
/// terminal, so each terminal draws with a host of its own.
final class OffscreenTerminal {
    let device: any MTLDevice
    let renderer: MetalRenderer
    let view: TerminalMetalView
    /// What the view's viewport keeps for its renderer.
    var rows = RowBuilder()

    init() async throws {
        device = try #require(MTLCreateSystemDefaultDevice())
        renderer = MetalRenderer(try await MetalContext.make())
        view = TerminalMetalView(frame: .zero)
    }

    func draw(_ terminal: Terminal?, theme: TerminalTheme, metrics: GridMetrics = .init(scale: 2),
              width: Int = Probe.canvasWidth, height: Int = Probe.canvasHeight, part: Int = 0, selection: Selection? = nil,
              links: [RowLinks] = [], matches: [Selection] = [], currentMatch: Selection? = nil,
              showsCursor: Bool = true, focused: Bool = true, at time: Double = 0, cursorBlinks: Bool = false,
              reducesMotion: Bool = false, background: Terminal.RGB? = nil, fontFamily: String? = nil,
              drawable: (width: Int, height: Int)? = nil) throws -> Pixels {
        view.theme = theme
        let target = drawable ?? (width, height)
        return try encode(metrics: metrics, fontFamily: fontFamily, width: target.width, height: target.height,
                          background: background) { startsOver in
            if startsOver { rows.reset() }
            // Like the viewport, a frame with nothing to show stops the blinks.
            if terminal == nil { rows.stopBlinking() }
            let frame = terminal.map {
                rows.frame($0.rows, of: $0, cursorRow: $0.cursorRow, width: width, height: height, metrics: metrics, theme: view.resolvedTheme, part: part,
                          selection: selection, links: links, matches: matches, currentMatch: currentMatch,
                          showsCursor: showsCursor, focused: focused, at: time,
                          cursorBlinks: cursorBlinks, reducesMotion: reducesMotion)
            }
            return (frame, rows.key)
        }
    }

    /// Draws what `viewport` shows on a canvas `width` × `height` pixels, with what plays over its rows.
    func draw(_ viewport: inout Viewport, theme: TerminalTheme, accent: Terminal.RGB? = nil,
              width: Int = Probe.canvasWidth, height: Int = Probe.canvasHeight, at time: Double = 0) throws -> Pixels {
        view.theme = theme
        return try encode(metrics: viewport.metrics!, width: width, height: height) { startsOver in
            if startsOver { viewport.rows.reset() }
            return (viewport.frame(width: width, height: height, theme: view.resolvedTheme, accent: accent, at: time),
                    viewport.rows.key)
        }
    }

    /// Draws `frame`, whose glyphs the atlas holds.
    func render(_ frame: Viewport.Frame?, background: Terminal.RGB? = nil) throws -> Pixels {
        try encode(metrics: .init(scale: 2), width: Probe.canvasWidth, height: Probe.canvasHeight,
                   background: background) { _ in (frame, rows.key) }
    }

    /// Draws the frame `next` makes on a drawable `width` × `height` pixels cleared to `background`, or to the view's own
    /// color.
    private func encode(metrics: GridMetrics, fontFamily: String? = nil, width: Int, height: Int,
                        background: Terminal.RGB? = nil,
                        _ next: (Bool) -> (frame: Viewport.Frame?, keys: (UInt32) -> GlyphKey)) throws -> Pixels {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                                 height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = .renderTarget
        let target = try #require(device.makeTexture(descriptor: descriptor))
        let pass = MTLRenderPassDescriptor()
        let attachment = try #require(pass.colorAttachments[0])
        attachment.texture = target
        attachment.loadAction = .clear
        attachment.storeAction = .store
        attachment.clearColor = background.map {
            MTLClearColor(red: Double($0.red) / 255, green: Double($0.green) / 255, blue: Double($0.blue) / 255, alpha: 1)
        } ?? view.clearColor
        var rowsBuilt = 0
        let (buffer, uploads) = try renderer.encode(metrics: metrics, fontFamily: fontFamily, pass: pass) {
            let made = next($0)
            rowsBuilt = made.frame?.rowsBuilt ?? 0
            return made
        }

        let size = width * height * 4
        let memory = try #require(device.makeBuffer(length: size, options: .storageModeShared))
        let blit = try #require(buffer.makeBlitCommandEncoder())
        blit.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: memory, destinationOffset: 0, destinationBytesPerRow: width * 4,
                  destinationBytesPerImage: size)
        blit.endEncoding()
        buffer.commit()
        return Pixels(width: width, rowsPrepared: rowsBuilt, uploads: uploads, commands: buffer, memory: memory)
    }

    /// Waits until the texture of an image the renderer is decoding is ready.
    func imageReady() async {
        await withCheckedContinuation { ready in
            renderer.imageReady = { [renderer] in
                renderer.imageReady = nil
                ready.resume()
            }
        }
    }
}

func pack(_ color: Terminal.RGB) -> UInt32 {
    UInt32(color.red) << 16 | UInt32(color.green) << 8 | UInt32(color.blue)
}

/// A shell's session at 20 × 4 where `ls` prints a line, `false` fails and a prompt waits, with the cursor hidden.
/// Unless `marked`, the shell doesn't mark its commands.
func commandSession(marked: Bool = true) -> Terminal {
    let a = marked ? "\(esc)]133;A\u{7}" : "", c = marked ? "\(esc)]133;C\u{7}" : ""
    func d(_ status: Int) -> String { marked ? "\(esc)]133;D;\(status)\u{7}" : "" }
    let terminal = Terminal(columns: 20, rows: 4,
                            "\(esc)[?25l\(a)$ ls\r\n\(c)x\r\n\(d(0))\(a)$ false\r\n\(c)\(d(1))\(a)$ ")
    return terminal
}

/// Each texel of a picture its own opaque color.
func texel(_ x: Int, _ y: Int) -> Terminal.RGB {
    Terminal.RGB(red: UInt8(40 + x * 3), green: UInt8(40 + y * 3), blue: 200)
}

/// A PNG of `width` × `height` texels in sRGB, each the color and opacity `pixel` gives it.
func picture(width: Int, height: Int,
             pixel: (Int, Int) -> (color: Terminal.RGB, alpha: UInt8) = { (texel($0, $1), 255) }) throws -> [UInt8] {
    let bytes = (0..<height).flatMap { y in
        (0..<width).flatMap { x -> [UInt8] in
            let (color, alpha) = pixel(x, y)
            return [color.red, color.green, color.blue].map { UInt8(Int($0) * Int(alpha) / 255) } + [alpha]
        }
    }
    let image = try #require(CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let data = NSMutableData()
    let png = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(png, image, nil)
    #expect(CGImageDestinationFinalize(png))
    return [UInt8](data as Data)
}
