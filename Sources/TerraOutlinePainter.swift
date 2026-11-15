import AppKit
import QuartzCore

/// One outline raster as the camera asked for it: the world rect to cover, the
/// pixels per world unit, and what is drawn (held sectors, pickable sectors and
/// held sectors with an overdue assignment, as `TerraMap` sector bits).
struct TerraOutlineRequest: Equatable {
    let worldRect: CGRect
    let density: CGFloat
    /// The camera it was painted for, and the pixels per box px it was asked
    /// for (the density may fall short of it under the pixel limit).
    let camera: TerraCamera
    let contentsScale: CGFloat
    let held: UInt32
    let pickable: UInt32
    let overdue: UInt32
    /// The theme colour of the pick outlines.
    let accent: CGColor
}

struct TerraOutlineFrame {
    /// The held sectors, under the clouds; nil when the rect holds none.
    let image: CGImage?
    /// The pickable sectors' dashed outlines, over the clouds (the demo draws
    /// them with the blocks); nil when the rect holds none.
    let overlay: CGImage?
    let request: TerraOutlineRequest
    var byteCount: Int { [image, overlay].reduce(0) { $0 + ($1.map { $0.bytesPerRow * $0.height } ?? 0) } }
}

/// Paints the Terra map's held-sector outlines and its raised blocks with
/// Core Graphics on the map's paint worker (`WorldMapPaintScheduler`), from
/// the sector paths `TerraSurfaceData` built once. The demo's look: a light
/// grey wash inside a held sector, its outline traced along the hexagon edges
/// over a thin dark line, the faint ring around it, and Aegir as deep water
/// with sonar rings and a dashed oval; while picking, pickable sectors are
/// outlined dashed in the theme colour, in a second image shown over the
/// clouds (`TerraFogLayer`), which cover land not held.
enum TerraOutlinePainter {
    typealias S = MapOperationMetric.Sector
    /// The sRGB space every Terra painter draws in (the fog, the mist, the
    /// country art, the plates and tags).
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    /// A bitmap for `rect` at `density` with world units y down, or nil when
    /// too large (the country view's slab and decoration paint in one too).
    static func context(for rect: CGRect, density: CGFloat) -> CGContext? {
        let limit = WorldMapRasterPainter.maximumPixelDimension
        let width = min(limit, Int((rect.width * density).rounded(.up))), height = min(limit, Int((rect.height * density).rounded(.up)))
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: 0, y: CGFloat(height)); context.scaleBy(x: density, y: -density)
        context.translateBy(x: -rect.minX, y: -rect.minY)
        context.setLineJoin(.round); context.setLineCap(.round)
        return context
    }

    static func render(_ request: TerraOutlineRequest, data: TerraSurfaceData, isCancelled: () -> Bool = { false }) -> TerraOutlineFrame? {
        let rect = request.worldRect
        func drawn(_ mask: UInt32) -> [Int] {
            data.sectors.indices.filter { index in
                mask & (1 << UInt32(index)) != 0 && data.sectors[index].bounds.union(ringBounds(data.sectors[index])).intersects(rect)
            }
        }
        let held = drawn(request.held), pickable = drawn(request.pickable)
        var image: CGImage?, overlay: CGImage?
        if !held.isEmpty {
            guard !isCancelled(), let context = context(for: rect, density: request.density) else { return nil }
            for index in held {
                guard !isCancelled() else { return nil }
                drawHeld(data.sectors[index], overdue: request.overdue & (1 << UInt32(index)) != 0, in: context)
            }
            guard !isCancelled(), let made = context.makeImage() else { return nil }
            image = made
        }
        if !pickable.isEmpty {
            guard !isCancelled(), let context = context(for: rect, density: request.density) else { return nil }
            context.setStrokeColor(request.accent.copy(alpha: S.pickAlpha) ?? request.accent)
            context.setLineWidth(S.pickWidth); context.setLineDash(phase: 0, lengths: S.pickDash)
            for index in pickable { context.addPath(data.sectors[index].outline); context.strokePath() }
            guard !isCancelled(), let made = context.makeImage() else { return nil }
            overlay = made
        }
        return TerraOutlineFrame(image: image, overlay: overlay, request: request)
    }

    private static func ringBounds(_ sector: TerraSectorGeometry) -> CGRect {
        CGRect(x: sector.ring.centre.x - sector.ring.radius, y: sector.ring.centre.y - sector.ring.radius,
               width: 2 * sector.ring.radius, height: 2 * sector.ring.radius).insetBy(dx: -S.ringWidth, dy: -S.ringWidth)
    }

    private static func drawHeld(_ sector: TerraSectorGeometry, overdue: Bool, in context: CGContext) {
        if let oval = sector.oval {
            drawSea(sector, oval: oval, in: context)
            context.setStrokeColor(HUDTheme.mixed(sector.colour, HUDColor.white(1), S.seaOutlineTint))
            context.setLineWidth(S.seaOutlineWidth); context.setLineDash(phase: 0, lengths: S.seaOutlineDash)
            context.addPath(sector.outline); context.strokePath(); context.setLineDash(phase: 0, lengths: [])
            return
        }
        context.setFillColor(MapOperationPalette.heldWash); context.addPath(sector.wash); context.fillPath()
        context.setStrokeColor(MapOperationPalette.edgeShadow); context.setLineWidth(S.edgeShadowWidth)
        for border in sector.borders { context.addPath(border.path) }
        context.strokePath()
        context.setLineWidth(S.edgeWidth)
        for border in sector.borders { context.setStrokeColor(border.colour); context.addPath(border.path); context.strokePath() }
        context.setStrokeColor(overdue ? HUDColor.red.copy(alpha: S.overdueRingAlpha)! : HUDColor.white(S.ringAlpha))
        context.setLineWidth(S.ringWidth); context.setLineDash(phase: 0, lengths: S.ringDash)
        context.addEllipse(in: CGRect(x: sector.ring.centre.x - sector.ring.radius, y: sector.ring.centre.y - sector.ring.radius,
                                      width: 2 * sector.ring.radius, height: 2 * sector.ring.radius))
        context.strokePath(); context.setLineDash(phase: 0, lengths: [])
    }

    /// Aegir: deep water lit from the centre, sonar rings and the cross-hair
    /// (the held sector, and the country view's slab).
    static func drawSea(_ sector: TerraSectorGeometry, oval: TerraOval, in context: CGContext) {
        let c = oval.centre, r = oval.radii
        context.saveGState()
        context.addPath(sector.outline); context.clip()
        if let glow = CGGradient(colorsSpace: colorSpace, colors: [MapOperationPalette.seaGlowCentre, MapOperationPalette.seaGlowEdge] as CFArray,
                                 locations: [0, 1]) {
            context.drawRadialGradient(glow, startCenter: c, startRadius: 0, endCenter: c, endRadius: r.width,
                                       options: [.drawsAfterEndLocation])
        }
        context.setStrokeColor(MapOperationPalette.seaRing); context.setLineWidth(S.sonarWidth)
        for share in S.sonarRings {
            context.addEllipse(in: CGRect(x: c.x - r.width * share, y: c.y - r.height * share, width: 2 * r.width * share, height: 2 * r.height * share))
        }
        context.strokePath()
        context.setLineDash(phase: 0, lengths: S.sonarDash)
        context.move(to: CGPoint(x: c.x - r.width, y: c.y)); context.addLine(to: CGPoint(x: c.x + r.width, y: c.y))
        context.move(to: CGPoint(x: c.x, y: c.y - r.height)); context.addLine(to: CGPoint(x: c.x, y: c.y + r.height))
        context.strokePath(); context.setLineDash(phase: 0, lengths: [])
        context.restoreGState()
    }

    enum Block: Equatable {
        /// Hover and the home sector: the country raised as one translucent block in its own colour.
        case raised
        /// A pickable sector under the pointer: a darker fill and a solid outline in the theme colour.
        case pick(accent: CGColor)
    }

    /// One sector's block image and the world rect it covers; nil when
    /// cancelled (checked between the fills) or out of memory.
    static func renderBlock(_ block: Block, sector: TerraSectorGeometry, density: CGFloat,
                            isCancelled: () -> Bool = { false }) -> (image: CGImage, rect: CGRect)? {
        let lift = S.blockLift + S.blockEdgeWidth
        let rect = sector.bounds.insetBy(dx: -S.pickHoverWidth, dy: -S.pickHoverWidth)
            .union(sector.bounds.offsetBy(dx: 0, dy: -lift)).integral
        let scale = min(density, CGFloat(WorldMapRasterPainter.maximumPixelDimension) / max(rect.width, rect.height))
        guard !isCancelled(), let context = context(for: rect, density: scale) else { return nil }
        switch block {
        case .raised:
            func lifted(_ path: CGPath, by dy: CGFloat) -> CGPath {
                var shift = CGAffineTransform(translationX: 0, y: -dy)
                return path.copy(using: &shift) ?? path
            }
            context.setFillColor(HUDTheme.darkened(sector.colour, by: 1 - S.blockSideShade).copy(alpha: S.blockSideAlpha)!)
            for layer in stride(from: S.blockLayers, through: 1, by: -1) {
                guard !isCancelled() else { return nil }
                context.addPath(lifted(sector.wash, by: CGFloat(layer) * S.blockStep)); context.fillPath()
            }
            context.setFillColor(HUDTheme.darkened(sector.colour, by: 1 - S.blockTopShade).copy(alpha: S.blockTopAlpha)!)
            context.addPath(lifted(sector.wash, by: S.blockLift)); context.fillPath()
            context.setStrokeColor(HUDTheme.mixed(sector.colour, HUDColor.white(1), S.blockEdgeTint).copy(alpha: S.blockEdgeAlpha)!)
            context.setLineWidth(S.blockEdgeWidth)
            context.addPath(lifted(sector.outline, by: S.blockLift)); context.strokePath()
        case .pick(let accent):
            context.setFillColor(HUDTheme.darkened(sector.colour, by: 1 - S.pickHoverShade).copy(alpha: S.pickHoverAlpha)!)
            context.addPath(sector.wash); context.fillPath()
            context.setStrokeColor(accent); context.setLineWidth(S.pickHoverWidth)
            context.addPath(sector.outline); context.strokePath()
        }
        guard !isCancelled(), let image = context.makeImage() else { return nil }
        return (image, rect)
    }
}
