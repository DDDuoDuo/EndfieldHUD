import AppKit
import QuartzCore

/// One picture painted over a rect of world units.
struct TerraWorldImage {
    let image: CGImage
    let rect: CGRect
    var byteCount: Int { Self.bytes(of: image) }

    /// Bytes of a layer's contents when they are an image (0 otherwise):
    /// what the Terra surface's memory rows count.
    static func bytes(of contents: Any?) -> Int {
        guard let contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return 0 }
        let image = contents as! CGImage
        return image.bytesPerRow * image.height
    }
}

/// The country view's art for one sector (DESIGN §2 item 2, §5): the mist
/// with its clearing, the slab and the decoration, painted once on
/// the maps' paint worker (`TerraSurface` starts the job) and kept in a
/// `TerraCountryCache` of two countries.
struct TerraCountryArt {
    /// What the art was painted for: the sector, the slab's and decoration's
    /// px per world unit, the width of the relief its slab texture was
    /// cropped from, and the language its text is shaped for (`HUDTextLanguage.tag()`).
    struct Key: Hashable {
        let sector: Int
        let density: CGFloat
        let reliefWidth: Int
        let language: String
    }

    let key: Key
    /// The mist over the whole fog grid (`TerraMist.image`).
    let mist: CGImage
    let slab: TerraWorldImage
    let decoration: TerraWorldImage

    var byteCount: Int { TerraWorldImage.bytes(of: mist) + slab.byteCount + decoration.byteCount }

    /// The px per world unit of the country camera before its operations
    /// join the frame (the demo's `cvZ`), flat, at `contentsScale`: a
    /// country's art is painted once for it, and a wheel zoom scales it on the GPU.
    static func density(of sector: TerraSector, contentsScale: CGFloat) -> CGFloat {
        MapOperationMetric.countryViewScale(of: sector) * contentsScale
    }

    /// The paint worker's job: the mist, the slab and the decoration.
    /// `keyText` is the decoration's `authorisation key`, resolved on the main
    /// thread. Nil when cancelled or out of memory.
    static func paint(_ key: Key, data: TerraSurfaceData, relief: CGImage?, keyText: String,
                      isCancelled: () -> Bool = { false }) -> TerraCountryArt? {
        guard let mist = TerraMist.image(sector: key.sector, map: data.map, noise: data.fog, isCancelled: isCancelled),
              let slab = TerraSlabPainter.render(sector: key.sector, data: data, relief: relief, density: key.density, isCancelled: isCancelled),
              let decoration = TerraDecorationPainter.render(sector: key.sector, data: data, density: key.density, keyText: keyText,
                                                             language: key.language, isCancelled: isCancelled),
              !isCancelled() else { return nil }
        return TerraCountryArt(key: key, mist: mist, slab: slab, decoration: decoration)
    }
}

/// The last `CountryView.cachedCountries` countries' art, the least recently
/// used out. Main thread only.
final class TerraCountryCache {
    private(set) var entries: [TerraCountryArt] = []

    /// The art for `key`, now the most recently used.
    func art(for key: TerraCountryArt.Key) -> TerraCountryArt? {
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
        let art = entries.remove(at: index)
        entries.append(art)
        return art
    }

    func insert(_ art: TerraCountryArt) {
        entries.removeAll { $0.key.sector == art.key.sector }
        entries.append(art)
        if entries.count > MapOperationMetric.CountryView.cachedCountries { entries.removeFirst(entries.count - MapOperationMetric.CountryView.cachedCountries) }
    }

    func removeAll() { entries = [] }

    var sectors: [Int] { entries.map(\.key.sector) }
    var byteCount: Int { entries.reduce(0) { $0 + $1.byteCount } }
}

/// The country view's slab (DESIGN §5; the demo's `drawSlab`): the sector
/// drawn larger about its centroid, its dark gradient fill dropped under the
/// border with a shadow, the relief faintly screened over it, a light bevel
/// under the border and the border's edges coloured by side. Aegir is deep
/// water with its sonar rings, a light ring and its tinted oval.
enum TerraSlabPainter {
    typealias S = MapOperationMetric.Slab

    static func render(sector index: Int, data: TerraSurfaceData, relief: CGImage?, density: CGFloat,
                       isCancelled: () -> Bool = { false }) -> TerraWorldImage? {
        let sector = data.map.sectors[index], geometry = data.sectors[index]
        let f = MapOperationMetric.enlargement(of: sector), c = sector.centroid
        let reach = 2 * S.drop + S.edgeWidth + S.bevelOffset + S.bevelWidth
        let rect = TerraProjection.enlarged(geometry.bounds, in: sector).insetBy(dx: -reach, dy: -reach).integral
        let scale = min(density, CGFloat(WorldMapRasterPainter.maximumPixelDimension) / max(rect.width, rect.height))
        guard !isCancelled(), let ctx = TerraOutlinePainter.context(for: rect, density: scale) else { return nil }
        ctx.translateBy(x: c.x, y: c.y); ctx.scaleBy(x: f, y: f); ctx.translateBy(x: -c.x, y: -c.y)
        let dy = S.drop / f
        func shifted(_ path: CGPath, by offset: CGFloat) -> CGPath {
            var shift = CGAffineTransform(translationX: 0, y: offset)
            return path.copy(using: &shift) ?? path
        }
        ctx.setFillColor(MapOperationPalette.slabShadow)
        ctx.addPath(shifted(geometry.wash, by: 2 * dy)); ctx.fillPath()
        let fill = shifted(geometry.wash, by: dy)
        let stops = sector.oval == nil ? MapOperationPalette.slabFill : MapOperationPalette.seaSlabFill
        ctx.saveGState()
        ctx.addPath(fill); ctx.clip()
        if let gradient = CGGradient(colorsSpace: TerraOutlinePainter.colorSpace, colors: stops.map(\.colour) as CFArray, locations: stops.map(\.location)) {
            // Its end colours carry on beyond the box, as a canvas gradient does (the wash reaches past it).
            ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: sector.bounds.minY), end: CGPoint(x: 0, y: sector.bounds.maxY + dy),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        if let relief, let texture = reliefTexture(sector: sector, relief: relief, worldSize: data.map.worldSize) {
            ctx.setBlendMode(.screen); ctx.setAlpha(S.reliefAlpha)
            // The image's top row at the rect's top (world y down).
            ctx.translateBy(x: texture.rect.minX, y: texture.rect.maxY + dy); ctx.scaleBy(x: 1, y: -1)
            ctx.draw(texture.image, in: CGRect(origin: .zero, size: texture.rect.size))
        }
        ctx.restoreGState()
        guard !isCancelled() else { return nil }
        if let oval = sector.oval {
            TerraOutlinePainter.drawSea(geometry, oval: oval, in: ctx)
            ctx.setStrokeColor(MapOperationPalette.seaBevel); ctx.setLineWidth(S.bevelWidth)
            ctx.addPath(shifted(geometry.outline, by: S.seaBevelOffset)); ctx.strokePath()
            ctx.setStrokeColor(HUDTheme.mixed(geometry.colour, HUDColor.white(1), S.seaEdgeTint)); ctx.setLineWidth(S.edgeWidth)
            ctx.addPath(geometry.outline); ctx.strokePath()
        } else {
            let sides = (0..<6).map { _ in CGMutablePath() }
            for edge in geometry.edges { sides[edge.side].move(to: edge.a); sides[edge.side].addLine(to: edge.b) }
            ctx.saveGState()
            ctx.setStrokeColor(MapOperationPalette.slabBevel); ctx.setLineWidth(S.bevelWidth / f)
            ctx.translateBy(x: 0, y: S.bevelOffset / f)
            for path in sides { ctx.addPath(path); ctx.strokePath() }
            ctx.restoreGState()
            // A touch darker on the upper edges, lighter on the lower ones (sides 0 right to 5 up-right).
            let white = HUDColor.white(1), colour = geometry.colour
            let side = HUDTheme.mixed(colour, white, S.edgeTints.side), lower = HUDTheme.mixed(colour, white, S.edgeTints.lower)
            let upper = HUDTheme.darkened(colour, by: 1 - S.edgeShade)
            ctx.setLineWidth(S.edgeWidth / f)
            for (path, tone) in zip(sides, [side, lower, lower, side, upper, upper]) { ctx.setStrokeColor(tone); ctx.addPath(path); ctx.strokePath() }
        }
        guard !isCancelled(), let image = ctx.makeImage() else { return nil }
        return TerraWorldImage(image: image, rect: rect)
    }

    /// The sector's box (with `reliefPadding`) cropped from the relief the
    /// map shows (decoded already), in grey with the demo's level curve:
    /// `reliefFloor` levels darker, scaled by `reliefGain`.
    static func reliefTexture(sector: TerraSector, relief: CGImage, worldSize: CGSize) -> (image: CGImage, rect: CGRect)? {
        let perUnit = CGFloat(relief.width) / worldSize.width
        let box = sector.bounds.insetBy(dx: -S.reliefPadding, dy: -S.reliefPadding).intersection(CGRect(origin: .zero, size: worldSize))
        let pixels = CGRect(x: box.minX * perUnit, y: box.minY * perUnit, width: box.width * perUnit, height: box.height * perUnit).integral
            .intersection(CGRect(x: 0, y: 0, width: relief.width, height: relief.height))
        guard !pixels.isEmpty, let crop = relief.cropping(to: pixels) else { return nil }
        let width = crop.width, height = crop.height
        guard let grey = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let raw = grey.data else { return nil }
        grey.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = raw.assumingMemoryBound(to: UInt8.self), rowBytes = grey.bytesPerRow
        for y in 0..<height {
            for x in 0..<width {
                let value = Float(bytes[y * rowBytes + x])
                bytes[y * rowBytes + x] = UInt8(max(0, value - S.reliefFloor) * S.reliefGain)
            }
        }
        guard let image = grey.makeImage() else { return nil }
        return (image, CGRect(x: pixels.minX / perUnit, y: pixels.minY / perUnit, width: pixels.width / perUnit, height: pixels.height / perUnit))
    }
}

/// The country view's decoration (DESIGN §2 item 2; the demo's `drawDeco`),
/// one picture around the enlarged sector, all neutral grey or white: a faint
/// dot grid fading out before the edge, two long lines and a ring, a network
/// of square nodes with their codes linked to the border's corners, short
/// connectors, a dot matrix, mosaics, a hatched band, crosses, a barcode,
/// the authorisation key, the country's emblem in dark grey at the upper
/// right, fading out, and striped hexagons, with a white puff over the
/// emblem's lower half. Seeded from the sector's
/// ID, drawing in the demo's order, so each country's layout matches it.
/// Sizes are demo px at the country's zoom (`u` world units each).
enum TerraDecorationPainter {
    typealias D = MapOperationMetric.Decoration
    typealias P = MapOperationPalette.Decoration

    private struct Tile: Hashable { let i: Int, j: Int }

    /// `language` shapes the key's text with its regional glyph forms (`HUDTextLanguage.tag()`).
    static func render(sector index: Int, data: TerraSurfaceData, density: CGFloat, keyText: String, language: String,
                       isCancelled: () -> Bool = { false }) -> TerraWorldImage? {
        let sector = data.map.sectors[index], geometry = data.sectors[index]
        let box = TerraProjection.enlarged(sector.bounds, in: sector), w = box.width, h = box.height
        let u = MapOperationMetric.demoScale / MapOperationMetric.countryViewScale(of: sector)
        let pad = max(D.padding * u, max(w, h) * D.paddingShare)
        let canvas = CGRect(x: box.minX - pad, y: box.minY - pad * D.topShare, width: w + 2 * pad, height: h + 2 * pad * D.topShare)
        let scale = min(density, CGFloat(WorldMapRasterPainter.maximumPixelDimension) / max(canvas.width, canvas.height))
        guard !isCancelled(), let g = TerraOutlinePainter.context(for: canvas, density: scale) else { return nil }
        g.setLineCap(.butt); g.setLineJoin(.miter)
        var random = SeededRandom(seed: SeededRandom.hash(sector.id + "deco"))
        func rnd() -> CGFloat { CGFloat(random.next()) }
        let cx = box.midX, cy = box.midY, r0 = max(w, h) / 2, turn = 2 * CGFloat.pi
        func ink(_ alpha: CGFloat) -> CGColor { P.ink(alpha) }
        func text(_ value: String, size: CGFloat, colour: CGColor, at point: CGPoint, centred: Bool) {
            let style = HUDTextStyle(size: size, weight: .regular, color: colour, tabular: true)
            let width = HUDText.width(value, style, language: language)
            HUDArtwork.draw(value, style: style, in: CGRect(x: centred ? point.x - width / 2 : point.x, y: point.y - size / 2, width: width, height: size),
                            ctx: g, language: language)
        }
        /// Draws `body` in a space of demo px whose origin is `origin`.
        func inDemoPx(at origin: CGPoint, _ body: () -> Void) {
            g.saveGState(); g.translateBy(x: origin.x, y: origin.y); g.scaleBy(x: u, y: u); body(); g.restoreGState()
        }

        // The faint dot grid, fading out well before the image's edge (no visible cut).
        g.beginTransparencyLayer(auxiliaryInfo: nil)
        g.setFillColor(P.dots)
        let pitch = D.dotPitch * u, dot = D.dotSize * u
        var y = canvas.minY + pitch / 2
        while y < canvas.maxY {
            var x = canvas.minX + pitch / 2
            while x < canvas.maxX { g.addRect(CGRect(x: x - dot / 2, y: y - dot / 2, width: dot, height: dot)); x += pitch }
            y += pitch
        }
        g.fillPath()
        g.setBlendMode(.destinationIn)
        if let fade = CGGradient(colorsSpace: TerraOutlinePainter.colorSpace, colors: [HUDColor.black(1), HUDColor.black(0)] as CFArray, locations: [0, 1]) {
            g.drawRadialGradient(fade, startCenter: CGPoint(x: cx, y: cy), startRadius: r0 * D.fadeInner, endCenter: CGPoint(x: cx, y: cy),
                                 endRadius: min(canvas.width, canvas.height) / 2, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        g.endTransparencyLayer()
        guard !isCancelled() else { return nil }

        // Two long faint lines and a ring through the country.
        g.setStrokeColor(ink(P.faint)); g.setLineWidth(D.lineWidth * u)
        let a = D.firstLine, b = D.secondLine
        g.move(to: CGPoint(x: box.minX - pad * a[0], y: box.minY - pad * a[1])); g.addLine(to: CGPoint(x: box.maxX + pad * a[2], y: box.maxY + pad * a[3]))
        g.move(to: CGPoint(x: box.maxX + pad * b[0], y: box.minY - pad * b[1])); g.addLine(to: CGPoint(x: box.minX - pad * b[2], y: box.maxY + pad * b[3]))
        g.strokePath()
        let ring = r0 + D.ringGap * u
        g.addEllipse(in: CGRect(x: cx - ring, y: cy - ring, width: 2 * ring, height: 2 * ring)); g.strokePath()

        // The node network: square nodes around the country joined in a loop
        // with one gap, every other one linked to the nearest border corner.
        let corners = geometry.edges.map { TerraProjection.enlarged($0.a, in: sector) }
        func node(_ point: CGPoint) {
            let half = D.nodeSize * u / 2, square = CGRect(x: point.x - half, y: point.y - half, width: 2 * half, height: 2 * half)
            g.setFillColor(P.nodeFill); g.fill(square)
            g.setStrokeColor(ink(P.nodeLine)); g.setLineWidth(D.nodeOutline * u); g.stroke(square)
            g.setFillColor(ink(P.nodeInk))
            let i = D.iconHalf * u, bar = D.iconBar * u
            for top in [-i, -D.iconMiddle * u, D.iconLower * u] { g.fill(CGRect(x: point.x - i, y: point.y + top, width: 2 * i, height: bar)) }
            g.fill(CGRect(x: point.x - D.iconMiddle * u, y: point.y - i, width: bar, height: 2 * i))
        }
        let count = D.nodeCount + Int(rnd() * CGFloat(D.nodeExtra)), start = rnd() * turn
        var nodes: [CGPoint] = []
        for i in 0..<count {
            let angle = start + CGFloat(i) / CGFloat(count) * turn + (rnd() - 0.5) * D.nodeJitter
            let reachX = (D.nodeReach.width + rnd() * D.nodeReachRandom.width) * u
            let reachY = (D.nodeReach.height + rnd() * D.nodeReachRandom.height) * u
            nodes.append(CGPoint(x: cx + cos(angle) * (w / 2 + reachX), y: cy + sin(angle) * (h / 2 + reachY)))
        }
        g.setStrokeColor(ink(P.loop)); g.setLineWidth(D.loopWidth * u)
        let gap = Int(CGFloat(count) * D.loopGapShare)
        for (i, point) in nodes.enumerated() where i != gap {
            g.move(to: point); g.addLine(to: nodes[(i + 1) % count])
        }
        g.strokePath()
        for (i, point) in nodes.enumerated() {
            if !corners.isEmpty, i % 2 == 0 {
                let nearest = corners.min { hypot($0.x - point.x, $0.y - point.y) < hypot($1.x - point.x, $1.y - point.y) }!
                // The line keeps the width last set, as the demo's canvas does.
                g.setStrokeColor(ink(P.link)); g.move(to: point); g.addLine(to: nearest); g.strokePath()
            }
            node(point)
            let number = D.codeNumbers.lowerBound + Int(rnd() * CGFloat(D.codeNumbers.count))
            text(sector.code + D.codeSeparator + String(number), size: D.codeSize * u, colour: ink(P.nodeInk),
                 at: CGPoint(x: point.x + (point.x >= cx ? D.codeOffsets.right : D.codeOffsets.left) * u, y: point.y), centred: false)
        }
        guard !isCancelled() else { return nil }

        // Short connectors from border corners to small nodes.
        if !corners.isEmpty {
            for _ in 0..<D.connectorCount {
                let corner = corners[Int(rnd() * CGFloat(corners.count))]
                let length = hypot(corner.x - cx, corner.y - cy), dx = (corner.x - cx) / max(length, 1), dy = (corner.y - cy) / max(length, 1)
                let reach = (D.connectorLength + rnd() * D.connectorRandom) * u
                let end = CGPoint(x: corner.x + dx * reach, y: corner.y + dy * reach)
                g.setStrokeColor(ink(P.connector)); g.setLineWidth(D.connectorWidth * u)
                g.move(to: corner); g.addLine(to: end); g.strokePath()
                node(end)
            }
        }

        // The dot matrix (lower left).
        g.setFillColor(ink(P.matrix))
        let matrix = CGPoint(x: box.minX - pad * D.matrixSpot.x, y: box.maxY - h * D.matrixSpot.y), radius = D.matrixDot * u
        for i in 0..<D.matrixColumns {
            for j in 0..<D.matrixRows where rnd() > CGFloat(D.matrixGaps) {
                let centre = CGPoint(x: matrix.x + CGFloat(i) * D.matrixPitch * u, y: matrix.y + CGFloat(j) * D.matrixPitch * u)
                g.addEllipse(in: CGRect(x: centre.x - radius, y: centre.y - radius, width: 2 * radius, height: 2 * radius))
            }
        }
        g.fillPath()

        // A uniform mosaic: one tile size on one grid, never overlapping.
        func mosaic(_ origin: CGPoint, length: Int, tile: CGFloat) {
            var order: [Tile] = [], seen = Set<Tile>()
            func set(_ i: Int, _ j: Int) { let key = Tile(i: i, j: j); if seen.insert(key).inserted { order.append(key) } }
            var i = 0, j = 0
            for _ in 0..<length {
                var t = 0
                while t < D.mosaicHeights + Int(rnd() * CGFloat(D.mosaicHeightSpread)) { set(i, j + t); t += 1 }
                i += 1
                if rnd() < CGFloat(D.mosaicTurnChance) { j += rnd() < 0.5 ? -1 : 1 }
            }
            var n = 0
            while CGFloat(n) < CGFloat(length) * D.mosaicStrayShare {
                let pick = order[Int(rnd() * CGFloat(order.count))]
                let di = rnd() < 0.5 ? 1 : -1, dj = rnd() < 0.5 ? 1 : -1
                set(pick.i + di, pick.j + dj)
                n += 1
            }
            // A few loose tiles.
            for _ in 0..<D.mosaicLooseTiles {
                let column = Int(rnd() * CGFloat(length))
                let row = (rnd() < 0.5 ? D.mosaicLooseRows.above : D.mosaicLooseRows.below) + Int(rnd() * CGFloat(D.mosaicLooseSpread))
                set(column, row)
            }
            var tone = D.mosaicToneStart
            for key in order {
                tone = min(D.mosaicToneRange.upperBound, max(D.mosaicToneRange.lowerBound, tone + (rnd() - 0.5) * D.mosaicToneStep))
                g.setFillColor(CGColor(srgbRed: tone.rounded(.down) / 255, green: (tone + P.mosaicLifts.green).rounded(.down) / 255,
                                       blue: (tone + P.mosaicLifts.blue).rounded(.down) / 255, alpha: P.mosaicAlpha))
                g.fill(CGRect(x: origin.x + CGFloat(key.i) * tile, y: origin.y + CGFloat(key.j) * tile, width: tile, height: tile))
            }
        }
        let lower = D.lowerMosaic, left = D.leftMosaic
        mosaic(CGPoint(x: cx + lower.x * u, y: box.maxY + lower.y * u), length: lower.length, tile: lower.tile * u)
        mosaic(CGPoint(x: box.minX - pad * left.padding, y: cy + left.y * u), length: left.length, tile: left.tile * u)
        guard !isCancelled() else { return nil }

        // The hatched band (upper left), drawn in demo px so the hatch keeps its pitch.
        inDemoPx(at: CGPoint(x: box.minX - pad * D.band.minX, y: box.minY - D.band.minY * u)) {
            HUDArtwork.drawHatch(.dark, in: CGRect(x: 0, y: 0, width: D.band.width, height: D.band.height), ctx: g)
        }
        // Crosses around the country.
        g.setFillColor(ink(P.cross))
        for _ in 0..<D.crossCount {
            let angle = rnd() * turn, distance = r0 + (D.crossReach + rnd() * D.crossRandom) * u
            let centre = CGPoint(x: cx + cos(angle) * distance, y: cy + sin(angle) * distance * D.crossSquash)
            inDemoPx(at: CGPoint(x: centre.x - D.crossSize / 2 * u, y: centre.y - D.crossSize / 2 * u)) {
                g.addPath(HUDShape.crosshair(size: D.crossSize)); g.fillPath()
            }
        }
        // The barcode.
        g.setFillColor(P.barcode)
        for n in 0..<D.barCount {
            let bar = CGFloat(1 + Int(rnd() * CGFloat(D.barWidths))) * u
            g.fill(CGRect(x: box.maxX + D.barSpot.x * u + CGFloat(n) * D.barPitch * u, y: box.maxY + D.barSpot.y * u, width: bar, height: D.barHeight * u))
        }
        // The authorisation key and its number.
        let keyPoint = CGPoint(x: cx, y: box.maxY + pad * D.keySpot)
        let number = String(abs(Int(Int32(bitPattern: SeededRandom.hash(sector.id)))) % Int(pow(10, Double(D.keyDigits))))
        text(keyText, size: D.keySize * u, colour: P.key, at: keyPoint, centred: true)
        text(String(repeating: "0", count: max(0, D.keyDigits - number.count)) + number, size: D.keySize * u, colour: P.key,
             at: CGPoint(x: keyPoint.x, y: keyPoint.y + D.keyLine * u), centred: true)

        // The emblem: dark grey, fading out towards its lower right; the hexagons and the puff are placed around it.
        let emblemSpot = TerraProjection.emblemSpot(sector)
        let emblem = emblemSpot.width, ex = emblemSpot.minX, ey = emblemSpot.minY
        g.saveGState()
        data.emblems.emblem(sector.id)!.clip(g, frame: emblemSpot)
        if let fade = CGGradient(colorsSpace: TerraOutlinePainter.colorSpace, colors: D.emblemFadeStops.map { P.emblem.copy(alpha: $0.alpha)! } as CFArray,
                                 locations: D.emblemFadeStops.map(\.location)) {
            let centre = CGPoint(x: ex + emblem * D.emblemFadeCentre.x, y: ey + emblem * D.emblemFadeCentre.y)
            g.drawRadialGradient(fade, startCenter: centre, startRadius: 0, endCenter: centre, endRadius: emblem * D.emblemFadeRadius, options: [])
        }
        g.restoreGState()
        // Striped hexagons near the emblem and around the country, never overlapping.
        var hexes: [(centre: CGPoint, radius: CGFloat)] = []
        func tryHex(_ centre: CGPoint, _ radius: CGFloat) -> Bool {
            if hexes.contains(where: { hypot(centre.x - $0.centre.x, centre.y - $0.centre.y) < radius + $0.radius + D.hexGap * u }) { return false }
            hexes.append((centre, radius))
            return true
        }
        let near = D.emblemHexes, spot = D.emblemHexSpot
        for _ in 0..<near.count {
            for _ in 0..<near.tries {
                let radius = (near.radius + rnd() * near.random) * u
                let x = ex + emblem * (spot.minX + rnd() * spot.width), y = ey + emblem * (spot.minY + rnd() * spot.height)
                if tryHex(CGPoint(x: x, y: y), radius) { break }
            }
        }
        let around = D.aroundHexes
        for _ in 0..<around.count {
            for _ in 0..<around.tries {
                let angle = rnd() * turn, distance = r0 + (D.hexReach + rnd() * D.hexReachRandom) * u, radius = (around.radius + rnd() * around.random) * u
                if tryHex(CGPoint(x: cx + cos(angle) * distance, y: cy + sin(angle) * distance * D.hexSquash), radius) { break }
            }
        }
        for hex in hexes {
            let outline = CGMutablePath()
            TerraSectorGeometry.addHexagon(to: outline, centre: hex.centre, radius: hex.radius)
            g.saveGState()
            g.addPath(outline); g.clip()
            inDemoPx(at: CGPoint(x: hex.centre.x - hex.radius, y: hex.centre.y - hex.radius)) {
                HUDArtwork.drawHatch(.dark, in: CGRect(x: 0, y: 0, width: 2 * hex.radius / u, height: 2 * hex.radius / u), ctx: g)
            }
            g.restoreGState()
            g.setStrokeColor(P.hexOutline); g.setLineWidth(D.hexOutline * u)
            g.addPath(outline); g.strokePath()
        }
        let emblemMosaic = D.emblemMosaic
        mosaic(CGPoint(x: ex + emblem * emblemMosaic.x, y: ey + emblem * emblemMosaic.y), length: emblemMosaic.length, tile: emblemMosaic.tile * u)
        // The white puff over the emblem's lower half: the whole gradient, no cut line.
        let puff = CGPoint(x: ex + emblem * D.puffCentre.x, y: ey + emblem * D.puffCentre.y)
        if let gradient = CGGradient(colorsSpace: TerraOutlinePainter.colorSpace, colors: D.puffStops.map { P.puff.copy(alpha: $0.alpha)! } as CFArray,
                                     locations: D.puffStops.map(\.location)) {
            g.drawRadialGradient(gradient, startCenter: puff, startRadius: 0, endCenter: puff, endRadius: emblem * D.puffRadius, options: [])
        }
        guard !isCancelled(), let image = g.makeImage() else { return nil }
        return TerraWorldImage(image: image, rect: canvas)
    }
}
