import AppKit
import QuartzCore

/// The clouds on the Terra surface (DESIGN §5, MAC-PLAN Phase 3), owned by
/// `TerraSurface`: one image over the fog grid in the world layer, and while
/// a change plays, up to `Fog.maximumDissolveRects` patches over the changed
/// rectangles. A field is built (or read from the disk cache) and rendered on
/// the maps' paint worker; the main thread only installs it. The dissolve is
/// a few alpha masks per patch that one `CAKeyframeAnimation` cross-fades
/// over `MapOperationDuration.fogDissolve`, so nothing runs per frame and
/// nothing loops: clearing, the new picture is the base and the old one's
/// crop fades out through the masks; growing back (a new cycle), the old
/// picture stays the base until the new crop has faded in over it. Each
/// mask's model value is its last frame, so a removed track leaves the end
/// state. A window's commit prepares every new image on the main thread, so
/// a dissolve starts over three run-loop turns: the patches with their first
/// frame (hidden while clearing, as the base still shows the old field), the
/// new base under them (the clearing's patches shown with it), then the
/// tracks. Confined to the main thread except the jobs it starts.
final class TerraFogLayer {
    typealias F = MapOperationMetric.Fog

    /// A field ready to install: the held sectors it was built for, its
    /// density and its picture. `prepare` builds the first one with the data,
    /// on the loader queue (or on the caller's thread for injected data).
    struct Prepared {
        let held: UInt32
        let density: [UInt8]
        let image: CGImage?
        /// The rectangles a dissolve from the field shown before plays, with
        /// the moving picture's copy and the masks of each, and whether the clouds grow back.
        var dissolve: [(rect: TerraFogRect, crop: CGImage, masks: [CGImage])] = []
        var growing = false
    }

    let layer = HUDLayer.plain("terra.fog")
    /// Whether a change may play its dissolve now (active, motion allowed).
    var canAnimate: () -> Bool = { false }
    let cache: TerraFogCache?
    /// The installed field (the target of a dissolve that plays).
    private(set) var held: UInt32?
    private var density: [UInt8]?
    private(set) var image: CGImage?
    private var noise: TerraFogNoise?
    /// The held set the running or waiting job builds, the running job's
    /// cancellation, and the one change waiting for it (never a queue).
    private var target: UInt32?
    private var job: WorldMapPaintScheduler<TerraOutlineFrame>.Cancellation?
    private var waiting: (held: UInt32, animated: Bool, data: TerraSurfaceData)?
    /// The dissolve playing: its patches, the base picture it ends on while
    /// the base still shows the field before (until the clearing's second
    /// turn, or the end of a growing back), and the token its turns and
    /// completion check.
    private var patches: [CALayer] = []
    private var endingBase: CGImage?
    private var dissolveToken = 0
    /// Released (`releaseContents`), the layer lets go of its picture (the field is kept)
    private var isReleased = false
    private static let dissolveKey = "terra.fog.dissolve"

    init(cache: TerraFogCache?) {
        self.cache = cache
        HUDMotion.perform {
            layer.anchorPoint = .zero; layer.contentsGravity = .resize
            layer.minificationFilter = .linear; layer.magnificationFilter = .linear
        }
    }

    var isDissolving: Bool { !patches.isEmpty }
    var isBuilding: Bool { job != nil }

    /// The field for `held`: read from the cache, or built and written to it.
    /// The paint worker is the cache's only writer, so a build elsewhere (the
    /// loader's first field) hands its write to it.
    static func field(held: UInt32, data: TerraSurfaceData, cache: TerraFogCache?, onWorker: Bool) -> [UInt8] {
        let key = TerraFogCache.Key(map: data.map, noise: data.fog, held: held)
        if let stored = cache?.read(key) { return stored }
        let built = TerraFogField.density(held: held, map: data.map, noise: data.fog)
        if let cache {
            if onWorker { cache.write(built, key: key) } else { WorldMapPaintWorker.queue.async { cache.write(built, key: key) } }
        }
        return built
    }

    /// The first field, built with the data so it lands with the relief: the
    /// held set's (from the cache when it is there), or with `held` unknown
    /// (the operations file still being read) the all-cloud field, which is
    /// not cached, so it never replaces the held set's file.
    static func prepare(held: UInt32?, data: TerraSurfaceData, cache: TerraFogCache?) -> Prepared {
        let density = held.map { field(held: $0, data: data, cache: cache, onWorker: false) }
            ?? TerraFogField.density(held: 0, map: data.map, noise: data.fog)
        return Prepared(held: held ?? 0, density: density, image: TerraFogField.render(density: density, noise: data.fog))
    }

    /// The data's grid and its first field, without a dissolve.
    func install(_ prepared: Prepared, noise: TerraFogNoise) {
        self.noise = noise
        HUDMotion.perform { layer.frame = noise.worldRect }
        show(prepared, animated: false)
    }

    /// Asks for the field of `next`. A change while a job runs cancels it and
    /// waits for it; the latest change wins.
    func setHeld(_ next: UInt32, data: TerraSurfaceData, animated: Bool) {
        guard next != (target ?? held) else { return }
        if let job {
            job.cancel()
            waiting = (next, animated, data)
            target = next
            return
        }
        start(next, animated: animated, data: data)
    }

    /// Starts a job for `next`; `retry` is false for the one retry of a job
    /// that failed.
    private func start(_ next: UInt32, animated: Bool, data: TerraSurfaceData, retry: Bool = true) {
        let cancellation = WorldMapPaintScheduler<TerraOutlineFrame>.Cancellation()
        job = cancellation; target = next
        let old = animated ? density.map { (held: held ?? 0, density: $0, image: image) } : nil, cache = self.cache
        WorldMapPaintWorker.queue.async { [weak self] in
            let prepared = autoreleasepool {
                Self.change(to: next, from: old, data: data, cache: cache, isCancelled: { cancellation.isCancelled })
            }
            DispatchQueue.main.async { [weak self] in
                self?.finish(prepared, cancellation: cancellation, retry: retry ? (next, data) : nil)
            }
        }
    }

    /// A paint job's work: the field for `next` (from the cache or built),
    /// its picture, and with the field shown before (`old`) the changed
    /// rectangles, each with its copy of the moving picture (the old one
    /// clearing, the new one growing back) and its masks. Nil when cancelled
    /// or when the picture could not be made; masks that could not be made
    /// leave the field to land without its dissolve.
    static func change(to next: UInt32, from old: (held: UInt32, density: [UInt8], image: CGImage?)?, data: TerraSurfaceData,
                       cache: TerraFogCache?, isCancelled: () -> Bool = { false }) -> Prepared? {
        guard !isCancelled() else { return nil }
        let density = field(held: next, data: data, cache: cache, onWorker: true)
        guard !isCancelled(), let image = TerraFogField.render(density: density, noise: data.fog) else { return nil }
        var prepared = Prepared(held: next, density: density, image: image)
        if let old, let oldImage = old.image {
            prepared.growing = old.held & ~next != 0
            let moving = prepared.growing ? image : oldImage
            for rect in TerraFogField.changedRects(old: old.density, new: density, width: data.fog.width, height: data.fog.height) {
                let masks = TerraFogField.dissolveMasks(rect: rect, old: old.density, new: density, noise: data.fog, growing: prepared.growing,
                                                        isCancelled: isCancelled)
                guard !isCancelled() else { return nil }
                guard !masks.isEmpty, let crop = TerraFogField.crop(moving, to: rect) else {
                    prepared.dissolve = []
                    break
                }
                prepared.dissolve.append((rect, crop, masks))
            }
        }
        return isCancelled() ? nil : prepared
    }

    /// A finished job's field lands (with its dissolve when the surface may
    /// animate), then the change waiting for it starts. A job that failed
    /// (a picture it could not make) is tried once more without a dissolve,
    /// so the clouds still end at the held set.
    private func finish(_ prepared: Prepared?, cancellation: WorldMapPaintScheduler<TerraOutlineFrame>.Cancellation,
                        retry: (held: UInt32, data: TerraSurfaceData)?) {
        guard cancellation === job else { return }
        job = nil
        if let prepared, !cancellation.isCancelled { show(prepared, animated: canAnimate()) }
        if let next = waiting {
            waiting = nil
            start(next.held, animated: next.animated, data: next.data)
        } else if prepared == nil, !cancellation.isCancelled, let retry {
            start(retry.held, animated: false, data: retry.data, retry: false)
        } else {
            target = nil
        }
    }

    /// Installs a field: at once, or with its dissolve when it has one and
    /// the surface may animate. A dissolve still playing ends first. Main
    /// thread (the performance harness times its turns in a window).
    func show(_ prepared: Prepared, animated: Bool) {
        endDissolve()
        let hadPicture = image != nil
        held = prepared.held; density = prepared.density; image = prepared.image
        guard animated, hadPicture, let noise, !prepared.dissolve.isEmpty, !isReleased else {
            HUDMotion.perform { layer.contents = isReleased ? nil : image }
            return
        }
        dissolveToken += 1
        let token = dissolveToken
        // The base keeps the field shown before until the patches cover the change.
        endingBase = image
        // First turn: each patch with its first frame. Growing back, the new
        // crop through it looks as the old base does; clearing, the old crop
        // through it matches only over the new base, so it waits hidden (its
        // images still committed this turn) until the second turn swaps the base.
        HUDMotion.perform {
            for (rect, crop, masks) in prepared.dissolve {
                let patch = HUDLayer.plain("terra.fog.patch"), mask = HUDLayer.plain("terra.fog.mask")
                let world = noise.worldRect(of: rect)
                patch.frame = CGRect(x: world.minX - noise.origin.x, y: world.minY - noise.origin.y, width: world.width, height: world.height)
                patch.contents = crop
                for item in [patch, mask] {
                    item.contentsGravity = .resize; item.minificationFilter = .linear; item.magnificationFilter = .linear
                }
                mask.frame = patch.bounds
                mask.contents = masks[0]
                patch.mask = mask
                patch.opacity = prepared.growing ? 1 : 0
                layer.addSublayer(patch)
                patches.append(patch)
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.dissolveToken == token else { return }
            // Second turn, clearing: the new field goes under the old crops, shown in the same commit.
            if !prepared.growing {
                HUDMotion.perform {
                    self.layer.contents = self.image
                    self.patches.forEach { $0.opacity = 1 }
                }
                self.endingBase = nil
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.dissolveToken == token else { return }
                self.startTracks(prepared.dissolve.map(\.masks), token: token)
            }
        }
    }

    /// Third turn: every patch's masks play as one keyframed track.
    private func startTracks(_ frames: [[CGImage]], token: Int) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        // Fires once every patch's track has played or been removed.
        CATransaction.setCompletionBlock { [weak self] in self?.dissolveEnded(token) }
        let duration = MapOperationDuration.fogDissolve, now = CACurrentMediaTime()
        for (patch, masks) in zip(patches, frames) {
            guard let mask = patch.mask else { continue }
            mask.contents = masks[masks.count - 1]
            let track = CAKeyframeAnimation(keyPath: "contents")
            track.values = masks; track.duration = duration; track.timingFunction = HUDEasing.linear
            track.beginTime = mask.convertTime(now, from: nil)
            mask.add(track, forKey: Self.dissolveKey)
        }
        CATransaction.commit()
    }

    private func dissolveEnded(_ token: Int) {
        guard token == dissolveToken else { return }
        endDissolve()
    }

    /// A dissolve still playing jumps to its end: the patches go and the base
    /// holds the new picture (hidden, a change landing, the layer released).
    func endDissolve() {
        guard !patches.isEmpty || endingBase != nil else { return }
        dissolveToken += 1
        HUDMotion.perform {
            patches.forEach { $0.removeFromSuperlayer() }
            if endingBase != nil { layer.contents = isReleased ? nil : image }
        }
        patches = []; endingBase = nil
    }

    /// While the map is hidden the layer lets go of its picture; the field and
    /// the picture are kept, so the map shown again never shows land uncovered
    func releaseContents() {
        endDissolve()
        isReleased = true
        HUDMotion.perform { layer.contents = nil }
    }

    func restoreContents() {
        guard isReleased else { return }
        isReleased = false
        HUDMotion.perform { layer.contents = image }
    }

    /// Bytes of the distinct pictures on the layers, read back from them:
    /// the base, and while a dissolve plays the picture it ends on, every
    /// patch's copy, its mask and each frame of its track.
    var retainedImageBytes: Int {
        var seen = Set<ObjectIdentifier>(), total = 0
        func add(_ contents: Any?) {
            guard let contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return }
            if seen.insert(ObjectIdentifier(contents as AnyObject)).inserted { total += TerraWorldImage.bytes(of: contents) }
        }
        add(layer.contents); add(endingBase)
        for patch in patches {
            add(patch.contents); add(patch.mask?.contents)
            (patch.mask?.animation(forKey: Self.dissolveKey) as? CAKeyframeAnimation)?.values?.forEach(add)
        }
        return total
    }

    /// Bytes of the field and the noise it reads (the picture is in `retainedImageBytes`).
    var fieldBytes: Int { (density?.count ?? 0) + (noise?.byteCount ?? 0) }

    var patchLayersForVerification: [CALayer] { patches }
}
