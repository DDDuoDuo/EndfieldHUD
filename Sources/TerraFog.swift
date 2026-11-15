import Accelerate
import Compression
import CoreGraphics
import Foundation
import zlib

/// A rectangle of fog grid pixels (row 0 at the top, as the images are stored).
struct TerraFogRect: Equatable {
    var x: Int, y: Int, width: Int, height: Int
    var maxX: Int { x + width }
    var maxY: Int { y + height }
    var area: Int { width * height }
    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    func union(_ other: TerraFogRect) -> TerraFogRect {
        let minX = min(x, other.x), minY = min(y, other.y)
        return TerraFogRect(x: minX, y: minY, width: max(maxX, other.maxX) - minX, height: max(maxY, other.maxY) - minY)
    }

    func intersects(_ other: TerraFogRect) -> Bool {
        x < other.maxX && other.x < maxX && y < other.maxY && other.y < maxY
    }
}

/// The prepared cloud noise (`Resources/WorldMap/TerraFog.bin`): six byte
/// planes on the fog grid, the world with a margin on every side, as the
/// generator (`scripts/generate-terra-map.py`, which documents the layout)
/// resampled the demo's two noise textures. Immutable, so the loader, the
/// main thread and the paint worker share it without copies. Loaded with
/// the map by `TerraSurfaceData.load()` and released with it.
struct TerraFogNoise {
    static let resourcePath = "WorldMap/TerraFog.bin"
    static let magic = Data("EHUDTFG1".utf8)
    static let maximumBytes = 4 * 1024 * 1024
    private static let maximumSide = 4096
    private static let planeCount = 6

    /// Raised by the generator whenever the planes change.
    let fogRevision: UInt32
    let width: Int, height: Int
    /// The grid's top-left corner and its pixel size, in world units.
    let origin: CGPoint
    let step: CGFloat
    /// Coarse billow noise, north-west light and the dissolve's delay (shares of 255).
    let noise: [UInt8], light: [UInt8], delay: [UInt8]
    /// Where each grid pixel reads the blurred field from, in grid px.
    let warpX: [Int8], warpY: [Int8]
    /// Fine billow noise (shares of 255).
    let fine: [UInt8]

    var pixelCount: Int { width * height }
    var byteCount: Int { pixelCount * Self.planeCount }
    /// The world the grid covers.
    var worldRect: CGRect { CGRect(x: origin.x, y: origin.y, width: CGFloat(width) * step, height: CGFloat(height) * step) }

    /// A grid rect in the world.
    func worldRect(of rect: TerraFogRect) -> CGRect {
        CGRect(x: origin.x + CGFloat(rect.x) * step, y: origin.y + CGFloat(rect.y) * step,
               width: CGFloat(rect.width) * step, height: CGFloat(rect.height) * step)
    }

    /// Reads and checks the bundled file against the map it was built beside. Call off the main thread.
    static func load(map: TerraMap) throws -> TerraFogNoise {
        try TerraFogNoise(data: WorldMapBinaryReader.bundledData(resourcePath, bytes: magic.count...maximumBytes), map: map)
    }

    init(data: Data, map: TerraMap) throws {
        let invalid = WorldMapResourceError.invalidData
        guard (Self.magic.count...Self.maximumBytes).contains(data.count), data.prefix(Self.magic.count) == Self.magic else { throw invalid }
        var reader = WorldMapBinaryReader(data: data, offset: Self.magic.count, failure: invalid)
        fogRevision = try reader.uint32()
        let terraRevision = try reader.uint32()
        width = Int(try reader.uint16()); height = Int(try reader.uint16())
        origin = CGPoint(x: CGFloat(try reader.float32()), y: CGFloat(try reader.float32()))
        step = CGFloat(try reader.float32())
        let packedLength = Int(try reader.uint32())
        guard fogRevision > 0, terraRevision == map.dataRevision, (1...Self.maximumSide).contains(width), (1...Self.maximumSide).contains(height),
              origin.x.isFinite, origin.y.isFinite, step.isFinite, step > 0, packedLength > 0, packedLength == data.count - reader.offset else { throw invalid }
        // The grid covers the whole world.
        let covered = CGRect(x: origin.x, y: origin.y, width: CGFloat(width) * step, height: CGFloat(height) * step)
        guard covered.contains(CGRect(origin: .zero, size: map.worldSize)) else { throw invalid }
        let count = width * height, start = data.startIndex + reader.offset
        guard let planes = Self.inflate(data[start..<(start + packedLength)], count: count * Self.planeCount) else { throw invalid }
        func plane(_ index: Int) -> [UInt8] { Array(planes[(index * count)..<((index + 1) * count)]) }
        func signed(_ index: Int) -> [Int8] {
            planes.withUnsafeBufferPointer { all in
                UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(all)[(index * count)..<((index + 1) * count)])
                    .withMemoryRebound(to: Int8.self) { Array($0) }
            }
        }
        noise = plane(0); light = plane(1); delay = plane(2)
        warpX = signed(3); warpY = signed(4)
        fine = plane(5)
    }

    /// Raw DEFLATE (`NSData`'s `.zlib`) straight into a buffer of the known
    /// size `count` (one byte more, so a longer stream shows as a wrong
    /// length): nil unless it inflates to exactly `count` bytes. A damaged
    /// stream never grows past the buffer.
    static func inflate(_ packed: Data, count: Int) -> [UInt8]? {
        guard count > 0, !packed.isEmpty else { return nil }
        var out = [UInt8](repeating: 0, count: count + 1)
        let decoded = packed.withUnsafeBytes { input in
            out.withUnsafeMutableBufferPointer { buffer in
                compression_decode_buffer(buffer.baseAddress!, buffer.count, input.bindMemory(to: UInt8.self).baseAddress!, input.count, nil,
                                          COMPRESSION_ZLIB)
            }
        }
        guard decoded == count else { return nil }
        out.removeLast()
        return out
    }
}

/// The clouds as pure functions on the fog grid (DESIGN §5; the demo's
/// `cloudField`, `field` and `renderFog`), safe on any queue: the density
/// field for a held set, its picture, the rectangles a change touches and the
/// dissolve's mask frames.
enum TerraFogField {
    typealias F = MapOperationMetric.Fog
    typealias C = MapOperationPalette.Cloud

    /// One density byte per grid pixel (255 is full cloud): a field at
    /// `fieldReduction` of the grid's resolution starts at `baseDensity`;
    /// every cell the held set has not cleared stamps a square of full
    /// cloud, then held sector cells and cleared wild ground clear wider
    /// squares (at this scale a cell is about two pixels across, so a square
    /// blurs like a hexagon); a Gaussian blur, then each grid pixel reads the
    /// field bilinearly at its warped spot, so the edges wander.
    static func density(held: UInt32, map: TerraMap, noise: TerraFogNoise) -> [UInt8] {
        let k = F.fieldReduction
        let width = (noise.width + k - 1) / k, height = (noise.height + k - 1) / k
        var field = [Float](repeating: F.baseDensity, count: width * height)
        let pixel = noise.step * CGFloat(k), origin = noise.origin
        field.withUnsafeMutableBufferPointer { buffer in
            // A square of half-size `half` (world units) at `centre`, at `value`,
            // with each pixel covered by the share of it the square overlaps.
            func stamp(_ centre: CGPoint, half: CGFloat, value: Float) {
                let x0 = Float((centre.x - half - origin.x) / pixel), x1 = Float((centre.x + half - origin.x) / pixel)
                let y0 = Float((centre.y - half - origin.y) / pixel), y1 = Float((centre.y + half - origin.y) / pixel)
                let columns = max(0, Int(x0.rounded(.down)))..<min(width, Int(x1.rounded(.up)))
                let rows = max(0, Int(y0.rounded(.down)))..<min(height, Int(y1.rounded(.up)))
                guard !columns.isEmpty, !rows.isEmpty else { return }
                for row in rows {
                    let cy = min(Float(row + 1), y1) - max(Float(row), y0)
                    for column in columns {
                        let cover = cy * (min(Float(column + 1), x1) - max(Float(column), x0))
                        let index = row * width + column
                        buffer[index] += (value - buffer[index]) * cover
                    }
                }
            }
            let r = map.cellRadius
            var cleared = [Bool](repeating: false, count: map.cells.count)
            for index in map.cells.indices {
                cleared[index] = map.isCleared(cell: index, held: held)
                if !cleared[index] { stamp(map.cells[index].position, half: r * F.lockedSquare, value: 1) }
            }
            for index in map.cells.indices where cleared[index] {
                let half = map.cells[index].kind.sectorIndex == nil ? F.wildSquare : F.heldSquare
                stamp(map.cells[index].position, half: r * half, value: 0)
            }
        }
        blur(&field, width: width, height: height, sigma: F.cloudBlur / Float(k))
        var density = [UInt8](repeating: 0, count: noise.pixelCount)
        density.withUnsafeMutableBufferPointer { out in
            sampleWarped(field, width: width, height: height, origin: (0, 0), over: TerraFogRect(x: 0, y: 0, width: noise.width, height: noise.height),
                         noise: noise) { i, _, value in
                out[i] = UInt8(min(255, max(0, value * 255)).rounded())
            }
        }
        return density
    }

    /// Each grid pixel of `region` reads a reduced field (`fieldReduction` of
    /// the grid's resolution, `width` x `height` px whose first pixel is the
    /// reduced grid's `origin`) bilinearly at its warped spot, so the edges
    /// wander; the read stays `warpEdgeGuard` inside the field's last pixel.
    /// `body` gets the grid index, the index within `region` and the value.
    @inline(__always) static func sampleWarped(_ field: [Float], width: Int, height: Int, origin: (x: Int, y: Int), over region: TerraFogRect,
                             noise: TerraFogNoise, _ body: (Int, Int, Float) -> Void) {
        let gridWidth = noise.width, gridHeight = noise.height, reduction = Float(F.fieldReduction)
        let limitX = Float(width) - F.warpEdgeGuard, limitY = Float(height) - F.warpEdgeGuard
        field.withUnsafeBufferPointer { half in
            noise.warpX.withUnsafeBufferPointer { warpX in
                noise.warpY.withUnsafeBufferPointer { warpY in
                    for y in region.y..<region.maxY {
                        for x in region.x..<region.maxX {
                            let i = y * gridWidth + x
                            let sx = min(gridWidth - 1, max(0, x + Int(warpX[i]))), sy = min(gridHeight - 1, max(0, y + Int(warpY[i])))
                            let fx = min(max(0, Float(sx) / reduction - Float(origin.x)), limitX)
                            let fy = min(max(0, Float(sy) / reduction - Float(origin.y)), limitY)
                            let x0 = Int(fx), y0 = Int(fy), u = fx - Float(x0), v = fy - Float(y0), j = y0 * width + x0
                            let top = half[j] * (1 - u) + half[j + 1] * u
                            let bottom = half[j + width] * (1 - u) + half[j + width + 1] * u
                            body(i, (y - region.y) * region.width + x - region.x, top * (1 - v) + bottom * v)
                        }
                    }
                }
            }
        }
    }

    /// A separable Gaussian (two one-dimensional passes), edges extended.
    static func blur(_ field: inout [Float], width: Int, height: Int, sigma: Float) {
        let reach = Int((sigma * F.blurReach).rounded(.up))
        var kernel = (-reach...reach).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let total = kernel.reduce(0, +)
        kernel = kernel.map { $0 / total }
        var scratch = [Float](repeating: 0, count: field.count)
        let rowBytes = width * MemoryLayout<Float>.stride, taps = UInt32(kernel.count)
        field.withUnsafeMutableBytes { fieldBytes in
            scratch.withUnsafeMutableBytes { scratchBytes in
                var source = vImage_Buffer(data: fieldBytes.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
                var middle = vImage_Buffer(data: scratchBytes.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
                kernel.withUnsafeBufferPointer { weights in
                    _ = vImageConvolve_PlanarF(&source, &middle, nil, 0, 0, weights.baseAddress!, 1, taps, 0, vImage_Flags(kvImageEdgeExtend))
                    _ = vImageConvolve_PlanarF(&middle, &source, nil, 0, 0, weights.baseAddress!, taps, 1, 0, vImage_Flags(kvImageEdgeExtend))
                }
            }
        }
    }

    /// The cloud's alpha at density `c` with a pixel's coarse and fine noise
    /// (centred shares): a wide, feathered threshold, roughened most at the edge.
    @inline(__always) static func alpha(_ c: Float, noise n: Float, fine f: Float) -> Float {
        let edge = 1 - abs(c - F.noiseCentre) * F.edgeGain
        return smooth(F.threshold, c + (n * F.noiseWeight + f * F.fineWeight) * (F.edgeBase + F.edgeWeight * edge))
    }

    @inline(__always) static func smooth(_ range: ClosedRange<Float>, _ x: Float) -> Float {
        let t = min(1, max(0, (x - range.lowerBound) / (range.upperBound - range.lowerBound)))
        return t * t * (3 - 2 * t)
    }

    @inline(__always) static func share(_ byte: UInt8) -> Float { Float(byte) / 255 - F.noiseCentre }

    /// The clouds' picture at grid size (premultiplied sRGB): lumpy, lit
    /// from the north-west, darker where they thin; clear under `alphaFloor`.
    static func render(density: [UInt8], noise: TerraFogNoise) -> CGImage? {
        let width = noise.width, height = noise.height
        guard density.count == noise.pixelCount,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: TerraOutlinePainter.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let raw = context.data else { return nil }
        let rowBytes = context.bytesPerRow, pixels = raw.assumingMemoryBound(to: UInt8.self)
        density.withUnsafeBufferPointer { density in
            noise.noise.withUnsafeBufferPointer { coarse in
                noise.fine.withUnsafeBufferPointer { fine in
                    noise.light.withUnsafeBufferPointer { light in
                        for y in 0..<height {
                            let row = pixels + y * rowBytes
                            for x in 0..<width {
                                let i = y * width + x, out = row + x * 4
                                let n = share(coarse[i]), f = share(fine[i])
                                let a = alpha(Float(density[i]) / 255, noise: n, fine: f)
                                guard a >= F.alphaFloor else { out[0] = 0; out[1] = 0; out[2] = 0; out[3] = 0; continue }
                                let tone = C.base + share(light[i]) * C.light + n * C.noise + f * C.fine - (1 - a) * C.edgeDarken
                                let v = min(C.range.upperBound, max(C.range.lowerBound, tone))
                                out[0] = UInt8((v * a).rounded()); out[1] = UInt8(((v + C.greenLift) * a).rounded())
                                out[2] = UInt8(((v + C.blueLift) * a).rounded()); out[3] = UInt8((a * 255).rounded())
                            }
                        }
                    }
                }
            }
        }
        return context.makeImage()
    }

    /// The rectangles a change of the field touches: pixels whose density
    /// moved by more than `changeThreshold` are gathered on `dissolveTile`
    /// tiles, each group of touching tiles gives the box of its changed
    /// pixels widened by `dissolveMargin`; overlapping boxes, and boxes whose
    /// union is at most `mergeSlack` times their areas, are joined, and the
    /// two whose union grows least are joined while more than
    /// `maximumDissolveRects` remain. Two sectors far apart give two boxes.
    static func changedRects(old: [UInt8], new: [UInt8], width: Int, height: Int) -> [TerraFogRect] {
        guard old.count == width * height, new.count == old.count else { return [] }
        let tile = F.dissolveTile, columns = (width + tile - 1) / tile, rows = (height + tile - 1) / tile
        var boxes = [TerraFogRect?](repeating: nil, count: columns * rows)
        old.withUnsafeBufferPointer { old in
            new.withUnsafeBufferPointer { new in
                for y in 0..<height {
                    for x in 0..<width where abs(Int(new[y * width + x]) - Int(old[y * width + x])) > F.changeThreshold {
                        let index = (y / tile) * columns + x / tile, spot = TerraFogRect(x: x, y: y, width: 1, height: 1)
                        boxes[index] = boxes[index].map { $0.union(spot) } ?? spot
                    }
                }
            }
        }
        var rects: [TerraFogRect] = [], seen = [Bool](repeating: false, count: boxes.count)
        for start in boxes.indices where boxes[start] != nil && !seen[start] {
            var group = boxes[start]!, stack = [start]
            seen[start] = true
            while let index = stack.popLast() {
                let column = index % columns, row = index / columns
                for dy in -1...1 {
                    for dx in -1...1 {
                        let c = column + dx, r = row + dy
                        guard c >= 0, r >= 0, c < columns, r < rows else { continue }
                        let next = r * columns + c
                        guard !seen[next], let box = boxes[next] else { continue }
                        seen[next] = true; group = group.union(box); stack.append(next)
                    }
                }
            }
            let m = F.dissolveMargin
            let minX = max(0, group.x - m), minY = max(0, group.y - m)
            rects.append(TerraFogRect(x: minX, y: minY, width: min(width, group.maxX + m) - minX, height: min(height, group.maxY + m) - minY))
        }
        func merges(_ a: TerraFogRect, _ b: TerraFogRect) -> Bool {
            a.intersects(b) || CGFloat(a.union(b).area) <= F.mergeSlack * CGFloat(a.area + b.area)
        }
        var joined = true
        while joined {
            joined = false
            search: for i in rects.indices {
                for j in rects.indices where j > i && merges(rects[i], rects[j]) {
                    rects[i] = rects[i].union(rects[j]); rects.remove(at: j); joined = true
                    break search
                }
            }
        }
        while rects.count > F.maximumDissolveRects {
            var best: (i: Int, j: Int, growth: Int)?
            for i in rects.indices {
                for j in rects.indices where j > i {
                    let growth = rects[i].union(rects[j]).area - rects[i].area - rects[j].area
                    if growth < best?.growth ?? .max { best = (i, j, growth) }
                }
            }
            guard let best else { break }
            rects[best.i] = rects[best.i].union(rects[best.j]); rects.remove(at: best.j)
        }
        return rects
    }

    /// A copy of `rect` of a field's picture, so a dissolve's patch holds
    /// only its own pixels, not the whole picture a crop would keep alive.
    static func crop(_ image: CGImage, to rect: TerraFogRect) -> CGImage? {
        guard rect.width > 0, rect.height > 0, let part = image.cropping(to: rect.cgRect),
              let context = CGContext(data: nil, width: rect.width, height: rect.height, bitsPerComponent: 8, bytesPerRow: rect.width * 4,
                                      space: TerraOutlinePainter.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(part, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
        return context.makeImage()
    }

    /// The dissolve's `dissolveFrames + 1` alpha masks over `rect`, from its
    /// start to its end. The demo eases each pixel's density from the old
    /// field to the new one on its own delay and thresholds it with the noise
    /// again, so cloud edges erode in lumps. Each frame holds the share of the
    /// moving picture that gives that alpha over the picture below it:
    /// clearing (`growing` false), the old picture's crop over the new field;
    /// growing back, the new crop over the old field. A pixel whose change has
    /// not begun or has ended (or whose density stays) takes its first or
    /// last value, so only the pixels changing in a frame are thresholded again.
    static func dissolveMasks(rect: TerraFogRect, old: [UInt8], new: [UInt8], noise: TerraFogNoise, growing: Bool,
                              isCancelled: () -> Bool = { false }) -> [CGImage] {
        let width = noise.width, count = rect.area
        guard rect.width > 0, rect.height > 0, old.count == noise.pixelCount, new.count == old.count else { return [] }
        var first = [UInt8](repeating: 0, count: count), last = first
        var below = [Float](repeating: 0, count: count), room = below
        @inline(__always) func mask(_ shown: Float, below: Float, room: Float) -> UInt8 {
            room > 0 ? UInt8((min(1, max(0, (shown - below) / room)) * 255).rounded()) : 0
        }
        for y in 0..<rect.height {
            for x in 0..<rect.width {
                let i = (rect.y + y) * width + rect.x + x, j = y * rect.width + x
                let n = share(noise.noise[i]), f = share(noise.fine[i])
                let oldAlpha = alpha(Float(old[i]) / 255, noise: n, fine: f), newAlpha = alpha(Float(new[i]) / 255, noise: n, fine: f)
                below[j] = growing ? oldAlpha : newAlpha
                room[j] = (growing ? newAlpha : oldAlpha) * (1 - below[j])
                first[j] = mask(oldAlpha, below: below[j], room: room[j]); last[j] = mask(newAlpha, below: below[j], room: room[j])
            }
        }
        var frames: [CGImage] = []
        for frame in 0...F.dissolveFrames {
            guard !isCancelled(),
                  let context = CGContext(data: nil, width: rect.width, height: rect.height, bitsPerComponent: 8, bytesPerRow: rect.width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue),
                  let raw = context.data else { return [] }
            let rowBytes = context.bytesPerRow, pixels = raw.assumingMemoryBound(to: UInt8.self)
            let progress = Float(frame) / Float(F.dissolveFrames)
            for y in 0..<rect.height {
                for x in 0..<rect.width {
                    let i = (rect.y + y) * width + rect.x + x, j = y * rect.width + x
                    let t = progress * F.dissolveSpeed - Float(noise.delay[i]) / 255 * F.delayWeight
                    let value: UInt8
                    if t <= 0 || old[i] == new[i] {
                        value = first[j]
                    } else if t >= 1 || room[j] <= 0 {
                        value = last[j]
                    } else {
                        let start = Float(old[i]) / 255, end = Float(new[i]) / 255
                        let shown = alpha(start + (end - start) * smooth(0...1, t), noise: share(noise.noise[i]), fine: share(noise.fine[i]))
                        value = mask(shown, below: below[j], room: room[j])
                    }
                    pixels[y * rowBytes + x] = value
                }
            }
            guard let image = context.makeImage() else { return [] }
            frames.append(image)
        }
        return frames
    }
}

/// The white mist around the open country (DESIGN §5; the demo's
/// `mistPlain`, `drawMist` and `mistPx`), on the fog grid with the clouds'
/// noise and warp, safe on any queue: one grid-size picture per country,
/// full mist everywhere but the clearing's box, where each enlarged cell
/// (Aegir its oval) clears a hexagon in a white field, blurred and warped as
/// the clouds are. One picture, as the demo's one mist canvas, so no layer
/// edge crosses the mist; it thickens to full over the relief's edge
/// (`edgeCover`), and the country camera keeps the grid's own edge off the disc.
enum TerraMist {
    typealias M = MapOperationMetric.Mist
    typealias P = MapOperationPalette.Mist

    /// One mist pixel at field value `m` (1 is full mist), premultiplied,
    /// thickened by `cover` (`edgeCover`) toward full over the relief's edge.
    @inline(__always) private static func pixel(_ m: Float, at i: Int, cover: Float, noise: TerraFogNoise, into out: UnsafeMutablePointer<UInt8>) {
        let n = TerraFogField.share(noise.noise[i]), f = TerraFogField.share(noise.fine[i]), l = TerraFogField.share(noise.light[i])
        let thin = TerraFogField.smooth(M.threshold, m + n * M.noiseWeight + f * M.fineWeight) * M.maximumAlpha
        let a = thin + (1 - thin) * cover
        let v = min(P.range.upperBound, max(P.range.lowerBound, P.base + l * P.light + n * P.noise + f * P.fine))
        out[0] = UInt8((v * a).rounded()); out[1] = UInt8(((v + P.greenLift) * a).rounded())
        out[2] = UInt8(((v + P.blueLift) * a).rounded()); out[3] = UInt8((a * 255).rounded())
    }

    /// A premultiplied sRGB bitmap of `rect`'s size whose pixels `fill` sets
    /// from each grid index and pixel pointer.
    private static func image(of rect: TerraFogRect, _ fill: (UnsafeMutablePointer<UInt8>, Int) -> Void) -> CGImage? {
        guard rect.width > 0, rect.height > 0,
              let context = CGContext(data: nil, width: rect.width, height: rect.height, bitsPerComponent: 8, bytesPerRow: rect.width * 4,
                                      space: TerraOutlinePainter.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let raw = context.data else { return nil }
        let pixels = raw.assumingMemoryBound(to: UInt8.self)
        fill(pixels, context.bytesPerRow)
        return context.makeImage()
    }

    /// Each grid column's and row's share of the full cover over the
    /// relief's edge (`Mist.reliefEdgeBand`): 0 inside the band, rising
    /// smoothly to 1 at the edge, 1 beyond. A pixel's cover is the larger of its column's and row's.
    static func edgeCover(map: TerraMap, noise: TerraFogNoise) -> (columns: [Float], rows: [Float]) {
        let band = M.reliefEdgeBand
        func shares(count: Int, origin: CGFloat, extent: CGFloat) -> [Float] {
            (0..<count).map { index in
                let world = origin + (CGFloat(index) + 0.5) * noise.step
                let into = max(band - world, world - (extent - band)) / band
                return TerraFogField.smooth(0...1, Float(into))
            }
        }
        return (shares(count: noise.width, origin: noise.origin.x, extent: map.worldSize.width),
                shares(count: noise.height, origin: noise.origin.y, extent: map.worldSize.height))
    }

    /// The grid rect a country's mist differs from full mist in: the
    /// enlarged sector's box with `mistBoxMargin` and its enlarged clearing
    /// radius around it (the demo's `drawMist` box).
    static func box(sector: TerraSector, map: TerraMap, noise: TerraFogNoise) -> TerraFogRect {
        typealias V = MapOperationMetric.CountryView
        let f = MapOperationMetric.enlargement(of: sector), b = TerraProjection.enlarged(sector.bounds, in: sector)
        let m = V.mistBoxMargin + map.cellRadius * V.mistClearing * f
        let x0 = max(0, Int(((b.minX - m - noise.origin.x) / noise.step).rounded(.down)))
        let y0 = max(0, Int(((b.minY - m - noise.origin.y) / noise.step).rounded(.down)))
        let x1 = min(noise.width - 1, Int(((b.maxX + m - noise.origin.x) / noise.step).rounded(.up)))
        let y1 = min(noise.height - 1, Int(((b.maxY + m - noise.origin.y) / noise.step).rounded(.up)))
        return TerraFogRect(x: x0, y: y0, width: max(0, x1 - x0 + 1), height: max(0, y1 - y0 + 1))
    }

    /// The country's mist over the whole grid: full mist outside `box`, and
    /// over it the clearing stamped in a white field at `fieldReduction` of
    /// the grid's resolution, over the box and the blur's and the warp's
    /// reach, then blurred and warped. Nil when cancelled or out of memory.
    static func image(sector index: Int, map: TerraMap, noise: TerraFogNoise, isCancelled: () -> Bool = { false }) -> CGImage? {
        typealias F = MapOperationMetric.Fog
        typealias V = MapOperationMetric.CountryView
        let sector = map.sectors[index], rect = box(sector: sector, map: map, noise: noise)
        let k = F.fieldReduction, sigma = M.blur / Float(k)
        // The warp moves a read by at most this many grid px (the planes are signed bytes).
        let warpReach = Int(Int8.max) + 1
        let blurReach = Int((sigma * F.blurReach).rounded(.up)) + 1
        let x0 = max(0, (rect.x - warpReach) / k - blurReach), y0 = max(0, (rect.y - warpReach) / k - blurReach)
        let x1 = min((noise.width + k - 1) / k, (rect.maxX + warpReach) / k + blurReach + 1)
        let y1 = min((noise.height + k - 1) / k, (rect.maxY + warpReach) / k + blurReach + 1)
        let width = x1 - x0, height = y1 - y0
        guard rect.area > 0, width > 1, height > 1, !isCancelled(),
              let stamp = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let raw = stamp.data else { return nil }
        // World units, y down, onto the reduced field's px.
        let pixel = noise.step * CGFloat(k)
        stamp.setFillColor(gray: 1, alpha: 1)
        stamp.fill(CGRect(x: 0, y: 0, width: width, height: height))
        stamp.translateBy(x: 0, y: CGFloat(height)); stamp.scaleBy(x: 1 / pixel, y: -1 / pixel)
        stamp.translateBy(x: -noise.origin.x - CGFloat(x0) * pixel, y: -noise.origin.y - CGFloat(y0) * pixel)
        let clearing = CGMutablePath()
        if let oval = sector.oval {
            clearing.addPath(TerraSectorGeometry.ovalPath(oval, scale: V.seaMistScale / MapOperationMetric.Sector.ovalScale))
        } else {
            let radius = map.cellRadius * V.mistClearing * MapOperationMetric.enlargement(of: sector)
            for cell in sector.cells {
                TerraSectorGeometry.addHexagon(to: clearing, centre: TerraProjection.enlarged(map.cells[cell].position, in: sector), radius: radius)
            }
        }
        stamp.setFillColor(gray: 0, alpha: 1)
        stamp.addPath(clearing); stamp.fillPath()
        let bytes = raw.assumingMemoryBound(to: UInt8.self), rowBytes = stamp.bytesPerRow
        var field = [Float](repeating: 0, count: width * height)
        for y in 0..<height { for x in 0..<width { field[y * width + x] = Float(bytes[y * rowBytes + x]) / 255 } }
        guard !isCancelled() else { return nil }
        TerraFogField.blur(&field, width: width, height: height, sigma: sigma)
        guard !isCancelled() else { return nil }
        let cover = edgeCover(map: map, noise: noise)
        let made = image(of: TerraFogRect(x: 0, y: 0, width: noise.width, height: noise.height)) { pixels, rowBytes in
            for y in 0..<noise.height {
                let inBox = y >= rect.y && y < rect.maxY, row = cover.rows[y]
                for x in 0..<noise.width where !(inBox && x >= rect.x && x < rect.maxX) {
                    Self.pixel(1, at: y * noise.width + x, cover: max(row, cover.columns[x]), noise: noise, into: pixels + y * rowBytes + x * 4)
                }
            }
            TerraFogField.sampleWarped(field, width: width, height: height, origin: (x0, y0), over: rect, noise: noise) { i, j, value in
                let y = j / rect.width + rect.y, x = j % rect.width + rect.x
                Self.pixel(value, at: i, cover: max(cover.rows[y], cover.columns[x]), noise: noise, into: pixels + y * rowBytes + x * 4)
            }
        }
        return isCancelled() ? nil : made
    }
}

/// The built field on disk (`terra-fog.cache`, one file), so a later open
/// with the same held sectors skips the build. The folder is its owner's:
/// the app's `WorldMap/` folder beside `operations.json`, which the
/// operations store makes when it opens (a write into a missing folder is
/// skipped); tests and previews pass their own. Written only on the paint
/// worker, replaced atomically, so a read elsewhere sees a whole file. The
/// field is inflated into a buffer of its known size and checked against
/// its stored CRC-32, so a damaged file is never installed.
struct TerraFogCache {
    static let fileName = "terra-fog.cache"
    static let magic = Data("EHUDFGC1".utf8)
    /// Raised when the file's layout or the field's code changes (the
    /// constants it reads are in `recipe`).
    static let formatVersion: UInt32 = 3

    /// What a field was built for: the file's format, both resources'
    /// revisions, the field's constants (`recipe`), the held sectors and the grid.
    struct Key: Equatable {
        let dataRevision: UInt32, fogRevision: UInt32, recipe: UInt32, held: UInt32
        let width: UInt16, height: UInt16
    }

    /// The `MapOperationMetric.Fog` constants the density reads
    /// (`TerraFogField.density`), hashed once as text with the stable
    /// `SeededRandom.hash`: a build that tunes any of them never reads a field built with the old ones.
    static let recipe: UInt32 = {
        typealias F = MapOperationMetric.Fog
        let constants: [CustomStringConvertible] = [F.baseDensity, F.lockedSquare, F.heldSquare, F.wildSquare, F.fieldReduction,
                                                    F.cloudBlur, F.blurReach, F.warpEdgeGuard]
        return SeededRandom.hash(constants.map(\.description).joined(separator: "/"))
    }()

    let url: URL

    init(folder: URL) {
        url = folder.appendingPathComponent(Self.fileName)
    }

    /// The field for `key`, or nil when the file is missing, over the cap,
    /// damaged or written for another key.
    func read(_ key: Key) -> [UInt8]? {
        guard let data = try? WorldMapBinaryReader.data(at: url, bytes: Self.magic.count...MapOperationMetric.Fog.cacheMaximumBytes),
              data.prefix(Self.magic.count) == Self.magic else { return nil }
        var reader = WorldMapBinaryReader(data: data, offset: Self.magic.count, failure: WorldMapResourceError.invalidData)
        guard let version = try? reader.uint32(), version == Self.formatVersion,
              let stored = try? Key(reader: &reader), stored == key,
              let checksum = try? reader.uint32(),
              let length = try? reader.uint32(), length > 0, Int(length) == data.count - reader.offset,
              let field = TerraFogNoise.inflate(data.suffix(Int(length)), count: Int(key.width) * Int(key.height)),
              Self.checksum(field) == checksum else { return nil }
        return field
    }

    /// Replaces the file with `density` for `key`; skipped over the cap.
    func write(_ density: [UInt8], key: Key) {
        guard density.count == Int(key.width) * Int(key.height),
              let packed = try? (Data(density) as NSData).compressed(using: .zlib) as Data else { return }
        var file = Self.magic
        func append(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { file.append(contentsOf: $0) } }
        func append(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { file.append(contentsOf: $0) } }
        append(Self.formatVersion)
        append(key.dataRevision); append(key.fogRevision); append(key.recipe); append(key.held); append(key.width); append(key.height)
        append(Self.checksum(density)); append(UInt32(packed.count))
        file.append(packed)
        guard file.count <= MapOperationMetric.Fog.cacheMaximumBytes else { return }
        try? file.write(to: url, options: .atomic)
    }

    /// The field's CRC-32 (zlib's, as the reader's EPUB entries are checked).
    static func checksum(_ field: [UInt8]) -> UInt32 {
        field.withUnsafeBufferPointer { UInt32(crc32(0, $0.baseAddress, uInt($0.count))) }
    }
}

extension TerraFogCache.Key {
    init(map: TerraMap, noise: TerraFogNoise, held: UInt32) {
        self.init(dataRevision: map.dataRevision, fogRevision: noise.fogRevision, recipe: TerraFogCache.recipe, held: held,
                  width: UInt16(noise.width), height: UInt16(noise.height))
    }

    fileprivate init(reader: inout WorldMapBinaryReader) throws {
        dataRevision = try reader.uint32(); fogRevision = try reader.uint32(); recipe = try reader.uint32(); held = try reader.uint32()
        width = try reader.uint16(); height = try reader.uint16()
    }
}
