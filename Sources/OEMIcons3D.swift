import AppKit
import Metal
import simd

// MARK: - Points

/// One of the region's points placed in a 3D Map scene.
struct OEMScenePoint: Equatable {
    /// Its index in the region's points.
    let index: Int
    let anchor: SIMD3<Float>
    /// Its floor tier in 3D (0 is the ground); 408 of OEM's points have
    /// another tier in 3D than on the 2D map, and the 3D Map shows this one.
    let tier: Int
}

extension OEMScene3D {
    /// The area's points placed in this level (the plan's section 7), from
    /// the channel, so both views agree also on points OEM added or moved
    /// after its 3D export: game x and z through the level's game-to-map
    /// transform, the channel's height, then the scene's placement. The
    /// level's own `points` give each one's floor (its tier in 3D) and the
    /// height the channel lacks. A point the level does not list shows only
    /// where no other level of the area could hold it (the level has no
    /// portal into its own area), on the channel's tier's floor under it
    /// when the channel has no height. Points only in 3D have no type and
    /// never show.
    func place(_ points: [OEMPoint], region: OEMRegion) -> [OEMScenePoint] {
        guard let transform = OEMLayerResolver.transform(of: level, in: region) else { return [] }
        var tiers: [Int: Int] = [0: 0]
        for floor in source.floors { tiers[floor.id] = floor.tier }
        let alone = !source.portals.contains { $0.subregion == area }
        var placed: [OEMScenePoint] = []
        for (index, point) in points.enumerated() where point.subregion == area {
            let listed = source.points[point.id]
            guard listed != nil || alone else { continue }
            let ground = transform.game(point.position)
            let tier = listed.map { tiers[$0.floor] ?? 0 } ?? point.tier
            let anchor: SIMD3<Float>
            if let height = point.height ?? listed?.position.y {
                anchor = placement.scene(SIMD3(ground.x, height, ground.z))
            } else {
                let flat = placement.scene(SIMD3(ground.x, placement.centre.y, ground.z))
                let tops = grid.surfaces(x: flat.x, z: flat.z)
                let top = tops.filter { tiers[$0.floor] == tier }.max { $0.height < $1.height } ?? tops.max { $0.height < $1.height }
                anchor = SIMD3(flat.x, top?.height ?? flat.y, flat.z)
            }
            guard anchor.x.isFinite, anchor.y.isFinite, anchor.z.isFinite else { continue }
            placed.append(OEMScenePoint(index: index, anchor: anchor, tier: tier))
        }
        return placed
    }

    /// The level's names in `locale` (OEM's Region mode): each floor's at
    /// the middle of its slabs' box, each site's `siteNameLift` over its
    /// point (the HUD's place name for its key, else the file's), and each
    /// portal's where it stands, named for its own text or else its target
    /// area (`areaNames`, as the area strip shows them), with its bearing.
    func names(locale: String, places: OEMPlaces?, areaNames: [String: String]) -> [OEMSceneName] {
        var tiers: [Int: Int] = [0: 0]
        for floor in source.floors { tiers[floor.id] = floor.tier }
        var names: [OEMSceneName] = []
        for floor in source.floors {
            guard let box = floorBoxes[floor.id], let text = OEMSceneName.text(floor.names, locale: locale) else { continue }
            names.append(OEMSceneName(kind: .floor, text: text, anchor: (box.minimum + box.maximum) / 2, tier: floor.tier))
        }
        for (label, anchor) in zip(source.labels, labelAnchors) {
            let own = label.site.flatMap { places?.text($0) }.flatMap { $0.isEmpty ? nil : $0 }
            guard let text = own ?? OEMSceneName.text(label.names, locale: locale) else { continue }
            names.append(OEMSceneName(kind: .site, text: text, anchor: anchor, tier: tiers[label.floor] ?? 0))
        }
        let lift = SIMD3(0, OEMRules.Scene.siteNameLift, 0)
        for (index, portal) in source.portals.enumerated() {
            guard let text = OEMSceneName.text(portal.names, locale: locale) ?? portal.subregion.flatMap({ areaNames[$0] }) else { continue }
            // OEM's `p0` lays the arrow's length along (bz, bx) on the scene's x and z.
            let bearing = SIMD2(Float(portal.bearing.y), Float(portal.bearing.x))
            names.append(OEMSceneName(kind: .portal(index, bearing: bearing), text: text, anchor: placement.scene(portal.position + lift),
                                      tier: tiers[portal.floor] ?? 0))
        }
        return names
    }
}

/// A name of the 3D Map: a floor's, a site's or a portal's.
struct OEMSceneName: Equatable {
    enum Kind: Equatable {
        case floor, site
        /// The level's portal at this index; its bearing on the scene's x and z.
        case portal(Int, bearing: SIMD2<Float>)
    }
    let kind: Kind
    let text: String
    let anchor: SIMD3<Float>
    let tier: Int

    /// A name map's text for `locale` (OEM's rule, then `nameFallbacks`), trimmed; nil when it has none.
    static func text(_ names: [String: String], locale: String) -> String? {
        guard !names.isEmpty else { return nil }
        let chosen = OEMLocale.resolve(locale, available: Array(names.keys), fallback: OEMRules.Scene.nameFallbacks[0])
        for key in [chosen] + OEMRules.Scene.nameFallbacks {
            if let text = names[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
        }
        return nil
    }

    /// OEM's rule for which names show (`fn`): with every floor, each
    /// floor's name and the ground's site and portal names; with a tier
    /// picked, that tier's names. A floor name a shown site name repeats
    /// shows once (as the site's). Never hidden for overlapping (D47).
    static func shown(_ names: [OEMSceneName], tier: Int?) -> [OEMSceneName] {
        let picked = names.filter { name in
            if name.kind == .floor { return tier.map { name.tier == $0 } ?? true }
            return name.tier == (tier ?? 0)
        }
        let sites = Set(picked.filter { $0.kind == .site }.map(\.text))
        return picked.filter { $0.kind != .floor || !sites.contains($0.text) }
    }
}

// MARK: - Atlas

/// The 3D Map's marker, badge, ring and name pictures in one texture
/// (paint queue only): a shelf packer over `atlasSide` px, private storage
/// filled by blits (a frame in flight never sees a picture change under
/// it: new pictures go in free space, and a reset or a repack starts a new
/// texture). Full, it grows once to `atlasMaximumSide`, keeping every
/// picture; full again, it keeps the pictures the last layout used and
/// the ones asked for now, packs them into a new texture, and leaves out
/// what still does not fit (drawn missing, never a stop).
final class OEMSpriteAtlas {
    /// The atlas's and the pictures' texel format.
    static let format = MTLPixelFormat.rgba8Unorm

    enum Key: Hashable {
        case marker(type: String, look: OEMPointsPainter.Look)
        /// A badge by the painter's key ("floor:L2", "count:12:false").
        case badge(String)
        /// OEM's hover ring round a framed single or group.
        case ring(cluster: Bool)
        case name(String)
        case arrow
    }

    /// A picture's place: its px square in the atlas, and its rect from its
    /// anchor in device px (whole px, the picture's own size).
    struct Entry: Equatable {
        let x: Int, y: Int, width: Int, height: Int
        let rect: SIMD4<Float>
    }

    /// What every picture is drawn for: a change starts the atlas over.
    struct Look: Equatable {
        let density: CGFloat
        let accent: CGColor
        let language: String
        let icons: Int
    }

    private(set) var side = 0
    private(set) var texture: MTLTexture?
    private(set) var entries: [Key: Entry] = [:]
    private var pictures: [Key: TerraMarkPicture] = [:]
    private var pending: [(key: Key, entry: Entry)] = []
    private var shelf = (x: 0, y: 0, height: 0)
    private var look: Look?
    /// The keys the last layout drew.
    private var lastUsed: Set<Key> = []
    /// Times the atlas grew and was packed again (tests).
    private(set) var growths = 0, repacks = 0

    var allocatedBytes: Int { texture?.allocatedSize ?? 0 }

    /// Starts over when the pictures' look changed (or `look` is nil: the page let go).
    func use(_ next: Look?) {
        guard next != look else { return }
        look = next
        reset(side: 0)
    }

    private func reset(side next: Int) {
        side = next; texture = nil; grown = nil; entries = [:]; pictures = [:]; pending = []; shelf = (0, 0, 0)
    }

    /// Makes sure every key in `keys` (one layout's, in draw order) has its
    /// place, drawing the new ones with `make`; `commit` then uploads them.
    func place(_ keys: [Key], make: (Key) -> TerraMarkPicture?) {
        let rules = OEMRules.Scene.self
        if side == 0 { side = rules.atlasSide }
        for key in keys where entries[key] == nil && pictures[key] == nil { pictures[key] = make(key) }
        for key in keys where entries[key] == nil && pictures[key] != nil && !insert(key) {
            if side < rules.atlasMaximumSide {
                grow(to: rules.atlasMaximumSide)
                if insert(key) { continue }
            }
            // Full at the largest side: this layout's pictures and the last one's, packed again from the start.
            let asked = Set(keys)
            repack(keeping: keys + lastUsed.filter { !asked.contains($0) })
            break
        }
        lastUsed = Set(keys)
    }

    /// The picture's place on the current shelf, a new shelf, or false when full.
    private func insert(_ key: Key) -> Bool {
        guard let picture = pictures[key], let density = look?.density else { return false }
        let gutter = OEMRules.Scene.atlasGutter
        let width = picture.image.width, height = picture.image.height
        if shelf.x + width + gutter > side { shelf = (0, shelf.y + shelf.height + gutter, 0) }
        guard shelf.x + width + gutter <= side, shelf.y + height + gutter <= side else { return false }
        let rect = SIMD4(Float((picture.rect.minX * density).rounded()), Float((picture.rect.minY * density).rounded()), Float(width), Float(height))
        let entry = Entry(x: shelf.x + gutter, y: shelf.y + gutter, width: width, height: height, rect: rect)
        entries[key] = entry
        pending.append((key, entry))
        shelf.x += width + gutter
        shelf.height = max(shelf.height, height)
        return true
    }

    /// A larger texture holding every picture where it was (the old one is
    /// copied into it on the GPU at the next commit).
    private func grow(to next: Int) {
        growths += 1
        if let texture { grown = texture }
        texture = nil
        side = next
    }
    private var grown: MTLTexture?

    /// A new texture with `kept` only (the ones that fit), packed from the start.
    private func repack(keeping kept: [Key]) {
        repacks += 1
        let held = pictures
        reset(side: side)
        for key in kept where pictures[key] == nil {
            pictures[key] = held[key]
            if pictures[key] != nil { _ = insert(key) }
        }
    }

    /// Uploads the pictures placed since the last commit (one blit pass on
    /// `queue`, committed before the layout lands, so every frame that
    /// draws them comes after it on the same queue). Returns the texture.
    func commit(device: MTLDevice, queue: MTLCommandQueue) -> MTLTexture? {
        if texture == nil, side > 0 {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.format, width: side, height: side, mipmapped: false)
            descriptor.usage = .shaderRead
            descriptor.storageMode = .private
            texture = device.makeTexture(descriptor: descriptor)
            if texture == nil { reset(side: 0); return nil }
        }
        guard let texture, !pending.isEmpty || grown != nil else { return texture }
        let uploads = pending
        pending = []
        var bytes: [UInt8] = []
        var offsets: [Int] = []
        let space = TerraOutlinePainter.colorSpace
        for upload in uploads {
            guard let picture = pictures[upload.key] else { offsets.append(-1); continue }
            let width = upload.entry.width, height = upload.entry.height, row = width * 4
            offsets.append(bytes.count)
            var pixels = [UInt8](repeating: 0, count: row * height)
            pixels.withUnsafeMutableBytes { raw in
                guard let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: row, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
                ctx.setBlendMode(.copy)
                ctx.draw(picture.image, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            bytes += pixels
            // Each picture starts on the blit's alignment (every GPU's).
            let alignment = OEMRules.Scene.atlasUploadAlignment
            bytes += [UInt8](repeating: 0, count: (alignment - bytes.count % alignment) % alignment)
        }
        guard let commands = queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else { return texture }
        if let grown {
            blit.copy(from: grown, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: min(grown.width, side), height: min(grown.height, side), depth: 1),
                      to: texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            self.grown = nil
        }
        if !bytes.isEmpty, let staging = bytes.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }) {
            for (upload, offset) in zip(uploads, offsets) where offset >= 0 {
                blit.copy(from: staging, sourceOffset: offset, sourceBytesPerRow: upload.entry.width * 4, sourceBytesPerImage: upload.entry.width * 4 * upload.entry.height,
                          sourceSize: MTLSize(width: upload.entry.width, height: upload.entry.height, depth: 1), to: texture, destinationSlice: 0,
                          destinationLevel: 0, destinationOrigin: MTLOrigin(x: upload.entry.x, y: upload.entry.y, z: 0))
            }
        }
        blit.endEncoding()
        commands.commit()
        return texture
    }

    /// A texture of `image` made once and never changed (the header's
    /// veil): shared on unified memory, managed elsewhere.
    static func texture(_ image: CGImage, device: MTLDevice) -> MTLTexture? {
        let width = image.width, height = image.height, row = width * 4
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: row * height)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: row,
                                      space: TerraOutlinePainter.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.format, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = device.hasUnifiedMemory ? .shared : .managed
        guard drawn, let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels, bytesPerRow: row)
        return texture
    }

    /// An entry's texture coordinates (u0, v0, u1, v1).
    func uv(_ entry: Entry) -> SIMD4<Float> {
        let s = Float(max(1, side))
        return SIMD4(Float(entry.x) / s, Float(entry.y) / s, Float(entry.x + entry.width) / s, Float(entry.y + entry.height) / s)
    }
}

// MARK: - Overlay

/// What the 3D Map draws over its scene, laid out on the paint queue
/// whenever what it shows changes or the camera rests at another turn,
/// tilt or zoom (the plan's sections 7 and 8; owner decisions 2 to 4):
/// - Markers: flat on the disc as on the 2D map, the same painter's
///   pictures in the same looks (collected, next goal, another floor
///   grey), each at its point with one depth pulled `iconPull` toward the
///   camera, so a solid floor in front cuts the part it covers (OEM's).
///   With stacking on, a type's points on one floor within a marker's
///   width on the disc stand as one group with its count; with it off,
///   only points on one spot do. Next goals, route ends and the card's
///   point stand alone. Drawn collected first, then singles, groups and
///   those standing alone, each far to near; the card's point last.
/// - Names (OEM's rules, `OEMSceneName.shown`) over everything, never
///   hidden by floors or each other; portals under their arrow.
/// - A spread group's ring: its members round the group's spot on the
///   disc (placed in the scene across the view, so a pan carries it), a
///   thin line to each one's own place.
/// Instances name their pictures in the atlas; per frame only the
/// camera changes, so turning between rests moves the last layout.
final class OEMSceneOverlay {
    /// One sprite to draw (the shaders' `Sprite`, 64 bytes): its anchor
    /// and depth pull, its rect from the anchor in device px (for a
    /// `turned` one, its centre and size), its atlas coordinates, opacity,
    /// `Flags` and a turned one's direction on the scene's x and z.
    struct Sprite: Equatable {
        var x, y, z: Float
        var pull: Float
        var rect: SIMD4<Float>
        var uv: SIMD4<Float>
        var alpha: Float
        var flags: UInt32
        var turn: SIMD2<Float>
    }
    enum Flags {
        /// Over everything: never hidden by a floor.
        static let over: UInt32 = 1
        /// Turned about its centre to `turn` as the disc shows it.
        static let turned: UInt32 = 2
        /// In device px from the disc's corner, not at an anchor.
        static let screen: UInt32 = 4
    }

    /// A drawn marker, for presses and hover.
    struct Marker: Equatable {
        let anchor: SIMD3<Float>
        let type: String
        let framed: Bool
        /// Its points (indices into the region's points).
        let members: [Int]
        /// A group's points with the card's point it gave up, which a press spreads together.
        let group: [Int]
        let tier: Int
        let look: OEMPointsPainter.Look
        let over: Bool
        /// Its picture's and its badge's sprites.
        let sprites: Range<Int>
    }

    /// A shown name, for presses on a portal's.
    struct Name: Equatable {
        let anchor: SIMD3<Float>
        /// The text's and the arrow's box from the anchor (box px).
        let box: CGRect
        let portal: Int?
    }

    /// An open ring: its points, each one's spot in the scene and the group's.
    struct Spread: Equatable {
        let members: [Int]
        let spots: [SIMD3<Float>]
        let anchor: SIMD3<Float>
    }

    /// Everything a layout reads, taken on the main thread.
    struct Request {
        let revision: Int
        let scene: OEMScene3D
        let placed: [OEMScenePoint]
        let points: [OEMPoint]
        let types: OEMTypes
        let filter: OEMSurface.Filter
        let tier: Int?
        let selected: Int?
        let spread: Spread?
        let camera: OEMOrbitCamera
        let names: [OEMSceneName]
        let icons: [String: CGImage]
        let iconsRevision: Int
        let accent: CGColor
        let density: CGFloat
        let language: String
        let device: MTLDevice
        let queue: MTLCommandQueue
    }

    let revision: Int
    let scene: OEMScene3D
    /// The camera the markers were grouped at.
    let camera: OEMOrbitCamera
    let sprites: [Sprite]
    let buffer: MTLBuffer?
    let atlas: MTLTexture?
    /// The atlas's side (px) and the hover rings' places in it.
    let rings: [Bool: (rect: SIMD4<Float>, uv: SIMD4<Float>)]
    /// Ranges of `sprites`: the markers under the veil, the names over it,
    /// the ring's members, and the card's point.
    let icons: Range<Int>
    let names: Range<Int>
    let ring: Range<Int>
    let selected: Range<Int>
    let markers: [Marker]
    let shownNames: [Name]
    /// The ring's lines (loose pairs) and how they are drawn.
    let lines: MTLBuffer?
    let lineRun: HUDMetalShaders.LineRun?
    let density: CGFloat

    private init(request r: Request, sprites: [Sprite], atlas: MTLTexture?, rings: [Bool: (rect: SIMD4<Float>, uv: SIMD4<Float>)],
                 ranges: (Range<Int>, Range<Int>, Range<Int>, Range<Int>), markers: [Marker], names: [Name],
                 lines: [HUDMetalShaders.LinePoint]) {
        revision = r.revision; scene = r.scene; camera = r.camera; self.sprites = sprites
        buffer = HUDMetalFrames.buffer(sprites, device: r.device)
        self.atlas = atlas; self.rings = rings
        (icons, self.names, ring, selected) = ranges
        self.markers = markers; shownNames = names
        self.lines = HUDMetalFrames.buffer(lines, device: r.device)
        let colour = HUDMetalShaders.packed(r.accent.copy(alpha: OEMRules.Cluster.ringLineAlpha) ?? r.accent)
        lineRun = lines.isEmpty ? nil : HUDMetalShaders.LineRun(start: 0, count: UInt32(lines.count), closed: 0, colour: colour,
                                                               width: Float(OEMRules.Cluster.ringLineWidth), dashOn: 0, dashOff: 0, pairs: 1)
        density = r.density
    }

    /// The layout (paint queue only; `atlas` and `cache` are confined to it).
    static func make(_ r: Request, atlas: OEMSpriteAtlas, cache: OEMPointsPainter.Cache) -> OEMSceneOverlay {
        cache.use(accent: r.accent)
        atlas.use(OEMSpriteAtlas.Look(density: r.density, accent: r.accent, language: r.language, icons: r.iconsRevision))
        let view = r.camera.view
        func depth(_ point: SIMD3<Float>) -> Float { simd_dot(point - r.camera.target, view.forward) }
        let shownTier = r.tier ?? 0
        let ringMembers = Set(r.spread?.members ?? [])
        // The points the filters show, on the floor shown (the card's point on any floor).
        var standing: [OEMScenePoint] = [], grouped: [String: [OEMScenePoint]] = [:], groupOrder: [String] = []
        var ringPoints: [Int: OEMScenePoint] = [:]
        let anyStand = !r.filter.goals.isEmpty || !r.filter.extras.isEmpty
        for placed in r.placed {
            let point = r.points[placed.index]
            guard r.types[point.type] != nil, r.filter.shows(point, index: placed.index),
                  r.tier == nil || placed.tier == r.tier || placed.index == r.selected else { continue }
            if ringMembers.contains(placed.index) { ringPoints[placed.index] = placed; continue }
            if anyStand, r.filter.goals.contains(point.id) || r.filter.extras.contains(placed.index) { standing.append(placed); continue }
            let key = point.type + "\u{1F}" + String(placed.tier)
            if grouped[key] == nil { groupOrder.append(key) }
            grouped[key, default: []].append(placed)
        }
        func look(_ members: [OEMScenePoint], tier: Int) -> OEMPointsPainter.Look {
            OEMPointsPainter.Look(collected: members.allSatisfy { r.filter.collected.contains(r.points[$0.index].id) }, offFloor: tier != shownTier,
                                  goal: members.count == 1 && r.filter.goals.contains(r.points[members[0].index].id))
        }
        struct Entry {
            let anchor: SIMD3<Float>, type: String, framed: Bool, members: [Int], group: [Int], tier: Int
            let look: OEMPointsPainter.Look, badge: String?, over: Bool
        }
        func single(_ placed: OEMScenePoint, at anchor: SIMD3<Float>? = nil, over: Bool = false) -> Entry? {
            guard let type = r.types[r.points[placed.index].type] else { return nil }
            return Entry(anchor: anchor ?? placed.anchor, type: type.key, framed: !type.noFrame, members: [placed.index], group: [placed.index],
                         tier: placed.tier, look: look([placed], tier: placed.tier),
                         badge: placed.tier != 0 ? "floor:" + OEMFloorID.from(tier: placed.tier) : nil, over: over)
        }
        var beneath: [Entry] = [], middle: [Entry] = [], groups: [Entry] = [], raised: [Entry] = [], top: [Entry] = [], ring: [Entry] = []
        for key in groupOrder {
            let members = grouped[key] ?? []
            guard let type = r.types[r.points[members[0].index].type] else { continue }
            // One floor's points of one type: within a marker's width on the disc (stacking on), else on one spot.
            let spots: [[OEMScenePoint]]
            if r.filter.stacks {
                let screen = members.map { r.camera.project($0.anchor) }
                spots = OEMGrouping.gather(Array(members.indices), at: screen, reach: OEMGrouping.width(type)).map { $0.members.map { members[$0] } }
            } else {
                let byIndex = Dictionary(uniqueKeysWithValues: members.map { ($0.index, $0) })
                spots = OEMPointsPainter.spots(members.map(\.index), of: r.points).map { $0.members.compactMap { byIndex[$0] } }
            }
            for spot in spots where !spot.isEmpty {
                // The card's point leaves its group to stand alone; a press on the group spreads it again with the rest.
                let kept = spot.filter { $0.index != r.selected }
                if kept.count < spot.count, let selected = spot.first(where: { $0.index == r.selected }), let entry = single(selected) { top.append(entry) }
                guard !kept.isEmpty else { continue }
                if kept.count == 1 {
                    guard let entry = single(kept[0]) else { continue }
                    if entry.look.collected { beneath.append(entry) } else { middle.append(entry) }
                    continue
                }
                let anchor = kept.reduce(SIMD3<Float>.zero) { $0 + $1.anchor } / Float(kept.count)
                groups.append(Entry(anchor: anchor, type: type.key, framed: !type.noFrame, members: kept.map(\.index), group: spot.map(\.index),
                                    tier: kept[0].tier, look: look(kept, tier: kept[0].tier), badge: "count:\(kept.count):\(type.noFrame)", over: false))
            }
        }
        for placed in standing {
            guard let entry = single(placed) else { continue }
            if placed.index == r.selected { top.append(entry) } else { raised.append(entry) }
        }
        var lines: [HUDMetalShaders.LinePoint] = []
        if let spread = r.spread {
            for (member, spot) in zip(spread.members, spread.spots) {
                guard let placed = ringPoints[member], let entry = single(placed, at: spot, over: true) else { continue }
                ring.append(entry)
                lines.append(HUDMetalShaders.LinePoint(x: spot.x, y: spot.y, z: spot.z, along: 0))
                lines.append(HUDMetalShaders.LinePoint(x: placed.anchor.x, y: placed.anchor.y, z: placed.anchor.z, along: 0))
            }
        }
        let markerOrder = [beneath, middle, groups, raised].flatMap { $0.sorted { depth($0.anchor) > depth($1.anchor) } }
        let names = OEMSceneName.shown(r.names, tier: r.tier)

        // Every picture this layout draws, in draw order, then their places.
        func markerKey(_ entry: Entry) -> OEMSpriteAtlas.Key { .marker(type: entry.type, look: entry.look) }
        var keys: [OEMSpriteAtlas.Key] = []
        for entry in markerOrder + ring + top {
            keys.append(markerKey(entry))
            if let badge = entry.badge { keys.append(.badge(badge)) }
        }
        keys += names.map { .name($0.text) }
        if names.contains(where: { if case .portal = $0.kind { return true } else { return false } }) { keys.append(.arrow) }
        keys += [.ring(cluster: false), .ring(cluster: true)]
        atlas.place(keys) { key in picture(key, r, cache: cache) }

        var sprites: [Sprite] = [], markers: [Marker] = []
        func sprite(_ key: OEMSpriteAtlas.Key, at anchor: SIMD3<Float>, rect: SIMD4<Float>? = nil, alpha: Float = 1, flags: UInt32 = 0,
                    turn: SIMD2<Float> = .zero) {
            guard let entry = atlas.entries[key] else { return }
            sprites.append(Sprite(x: anchor.x, y: anchor.y, z: anchor.z, pull: OEMRules.Scene.iconPull, rect: rect ?? entry.rect, uv: atlas.uv(entry),
                                  alpha: alpha, flags: flags, turn: turn))
        }
        func emit(_ entry: Entry) {
            let first = sprites.count, flags = entry.over ? Flags.over : 0
            sprite(markerKey(entry), at: entry.anchor, flags: flags)
            if let key = entry.badge, let placedBadge = atlas.entries[.badge(key)], let type = r.types[entry.type] {
                let size = CGSize(width: CGFloat(placedBadge.width) / r.density, height: CGFloat(placedBadge.height) / r.density)
                let box = OEMPointsPainter.badgeRect(size, framed: entry.framed, cluster: entry.members.count > 1)
                let rect = SIMD4(Float((box.minX * r.density).rounded()), Float((box.minY * r.density).rounded()), Float(placedBadge.width), Float(placedBadge.height))
                sprite(.badge(key), at: entry.anchor, rect: rect, alpha: entry.look.collected ? Float(OEMPointsPainter.fade(type)) : 1, flags: flags)
            }
            markers.append(Marker(anchor: entry.anchor, type: entry.type, framed: entry.framed, members: entry.members, group: entry.group, tier: entry.tier,
                                  look: entry.look, over: entry.over, sprites: first..<sprites.count))
        }
        markerOrder.forEach(emit)
        let iconRange = 0..<sprites.count
        var shownNames: [Name] = []
        let arrow = OEMRules.Scene.portalArrow, gap = OEMRules.Scene.portalArrowGap
        for name in names {
            guard let entry = atlas.entries[.name(name.text)] else { continue }
            sprite(.name(name.text), at: name.anchor, flags: Flags.over)
            var box = CGRect(x: CGFloat(entry.rect.x) / r.density, y: CGFloat(entry.rect.y) / r.density,
                             width: CGFloat(entry.rect.z) / r.density, height: CGFloat(entry.rect.w) / r.density)
            var portal: Int?
            if case .portal(let index, let bearing) = name.kind, let placedArrow = atlas.entries[.arrow] {
                let centreY = box.minY - gap - arrow.height / 2
                sprite(.arrow, at: name.anchor, rect: SIMD4(0, Float((centreY * r.density).rounded()), Float(placedArrow.width), Float(placedArrow.height)),
                       flags: Flags.over | Flags.turned, turn: bearing)
                box = box.union(CGRect(x: -arrow.width / 2, y: centreY - arrow.width / 2, width: arrow.width, height: arrow.width))
                portal = index
            }
            shownNames.append(Name(anchor: name.anchor, box: box, portal: portal))
        }
        let nameRange = iconRange.upperBound..<sprites.count
        ring.forEach(emit)
        let ringRange = nameRange.upperBound..<sprites.count
        top.forEach(emit)
        let selectedRange = ringRange.upperBound..<sprites.count
        var rings: [Bool: (rect: SIMD4<Float>, uv: SIMD4<Float>)] = [:]
        for cluster in [false, true] { if let entry = atlas.entries[.ring(cluster: cluster)] { rings[cluster] = (entry.rect, atlas.uv(entry)) } }
        let texture = atlas.commit(device: r.device, queue: r.queue)
        return OEMSceneOverlay(request: r, sprites: sprites, atlas: texture, rings: rings, ranges: (iconRange, nameRange, ringRange, selectedRange),
                               markers: markers, names: shownNames, lines: lines)
    }

    /// One atlas picture: the 2D map's marker and badge pictures, OEM's
    /// hover ring, a name in the 2D map's site look, a portal's chevrons.
    private static func picture(_ key: OEMSpriteAtlas.Key, _ r: Request, cache: OEMPointsPainter.Cache) -> TerraMarkPicture? {
        switch key {
        case .marker(let type, let look):
            return r.types[type].flatMap { OEMPointsPainter.sprite($0, look: look, icons: r.icons, accent: r.accent, pixels: r.density, cache: cache) }
        case .badge(let badge):
            return OEMPointsPainter.badge(badge, accent: r.accent, language: r.language, pixels: r.density, cache: cache)
        case .ring(let cluster):
            guard let ring = OEMPointsPainter.hoverRing(framed: true, cluster: cluster, goal: false) else { return nil }
            let m = OEMRules.Marker.self, reach = ring.radius + m.ringWidth
            let rect = CGRect(x: -reach, y: -m.frameCentreLift - reach, width: 2 * reach, height: 2 * reach)
            guard let ctx = TerraOutlinePainter.context(for: rect, density: r.density) else { return nil }
            ctx.setStrokeColor(HUDColor.rgb(m.discFill, ring.alpha))
            ctx.setLineWidth(m.ringWidth)
            ctx.strokeEllipse(in: CGRect(x: -ring.radius, y: -m.frameCentreLift - ring.radius, width: 2 * ring.radius, height: 2 * ring.radius))
            return ctx.makeImage().map { TerraMarkPicture(image: $0, rect: rect) }
        case .name(let text):
            let kind = OEMLabel.Kind.site, size = kind.size(of: text, language: r.language), layout = OEMLabel.Kind.layout
            let shadow = layout.hardShadow?.offset ?? .zero
            let box = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
            let rect = box.union(box.offsetBy(dx: shadow.width, dy: shadow.height)).integral
            guard let ctx = TerraOutlinePainter.context(for: rect, density: r.density) else { return nil }
            HUDTextLayer.draw([HUDText.Run(text, kind.style)], in: box, canvasHeight: rect.height, language: r.language, layout: layout, ctx: ctx)
            return ctx.makeImage().map { TerraMarkPicture(image: $0, rect: rect) }
        case .arrow:
            // OEM's three chevrons pointing along +x, centred on the anchor: HUD's right chevron three times.
            let size = OEMRules.Scene.portalArrow, rect = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
            guard let ctx = TerraOutlinePainter.context(for: rect, density: r.density) else { return nil }
            let box = HUDIcon.standardViewBox, factor = size.height / box.height, step = (size.width - size.height) / 2
            ctx.setStrokeColor(HUDColor.rgb(OEMRules.Labels.ink))
            ctx.setLineJoin(.miter)
            for part in HUDIcon.right.parts {
                guard case .stroke(let width, let square) = part.mode else { continue }
                ctx.setLineCap(square ? .square : .butt)
                ctx.setLineWidth(width * factor)
                for k in 0..<3 {
                    var place = CGAffineTransform(translationX: rect.minX + CGFloat(k) * step, y: rect.minY).scaledBy(x: factor, y: factor)
                    if let path = HUDIcon.path(part.svg).copy(using: &place) { ctx.addPath(path) }
                }
                ctx.strokePath()
            }
            return ctx.makeImage().map { TerraMarkPicture(image: $0, rect: rect) }
        }
    }
}
