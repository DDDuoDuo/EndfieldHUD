#include "native/hud_design_scene.hpp"
#ifdef _WIN32
#include "core/source_camera.hpp"
#include "native/centre_backdrop_ramp.hpp"
#include <algorithm>
#include <atomic>
#include <array>
#include <cmath>
#include <chrono>
#include <limits>
#include <stdexcept>
#include <utility>

namespace endfield::native {
namespace {
namespace d = modules::design;
using Json = ehud::data::Json;
using Matrix = core::Matrix4;
constexpr std::size_t none = std::numeric_limits<std::size_t>::max();
void need(bool v, const char* s) { if (!v) throw std::invalid_argument(s); }
Matrix matrix(const d::Affine& a) {
    Matrix m;
    m.values[0] = a.a; m.values[1] = a.b; m.values[4] = a.c; m.values[5] = a.d; m.values[12] = a.tx; m.values[13] = a.ty;
    return m;
}
// sRGB tint -> the renderer's linear multiply (DrawObject::linearTint).
float linear(double c) { c = std::clamp(c, 0., 1.); return float(c <= .04045 ? c / 12.92 : std::pow((c + .055) / 1.055, 2.4)); }
std::array<float, 4> linearTint(const std::optional<d::Color>& c) {
    if (!c) return {1, 1, 1, 1};
    return designLinearTint(*c);
}
// A lazy surface keeps no bitmap while it does not show (Mac: a layer at
// opacity 0 keeps no backing store): its leaf holds one transparent point
// until it first shows and gets it back after fading out (Clipboard's lazy
// feedback, v1.2.0 native/clipboard_scene.cpp).
Json placeholder(const std::string& id) {
    return Json::Object{{"id", id}, {"kind", "layer"}, {"bounds", Json::Array{0, 0, 1, 1}}, {"position", Json::Array{0, 0}}, {"anchorPoint", Json::Array{0, 0}},
        {"backgroundColor", Json::Object{{"sRGB", Json::Array{0, 0, 0, 0}}}}, {"children", Json::Array{}}};
}
// requiredSourceImage keys resolve to pinned assets or memory images before
// a load; a missing or malformed one aborts the generation (Settings' rule).
void resolveImages(Json& node, const DesignImages& images, unsigned depth) {
    need(depth <= 64, "Design artwork nests too deeply");
    if (!node.isObject()) return;
    const auto& view = std::as_const(node); // reads never insert keys
    if (view.contains("requiredSourceImage")) {
        need(view["requiredSourceImage"].isString(), "Invalid design image key");
        const auto it = images.find(view["requiredSourceImage"].string());
        need(it != images.end() && it->second.isObject(), "Missing design image artwork");
        const auto& c = it->second;
        const bool pinned = c["asset"].isString() && c["sha256"].isString() && c["sha256"].string().size() == 64;
        const bool memory = c["memoryImage"].isString() && c["revision"].isNumber();
        need(pinned || memory, "Invalid design image artwork");
        node["contents"] = c;
        node.erase("requiredSourceImage");
    }
    if (view["children"].isArray()) for (auto& child : const_cast<Json::Array&>(view["children"].array())) resolveImages(child, images, depth + 1);
}
// The deepest layer above (or equal to) both: a part's group layer.
const d::Layer* common(const d::Layer* a, const d::Layer* b) {
    for (const auto* x = a; x; x = x->parent()) for (const auto* y = b; y; y = y->parent()) if (x == y) return x;
    return nullptr;
}
bool intersects(const core::Rect& a, const core::Rect& b) { return a.x < b.x + b.width && b.x < a.x + a.width && a.y < b.y + b.height && b.y < a.y + a.height; }
core::Rect inflated(const core::Rect& r, double vertical) { return {r.x, r.y - vertical, r.width, r.height + 2 * vertical}; }
// An entrance (stagger, wipe, pop, grow) on the layer or an ancestor up to
// `root` is pending (its delay not over yet) or running: the layer is about to
// show. A layer merely resting at opacity 0 (a hidden slider bubble) is not.
// Not design::entranceSlots (HUDMotion.entranceKeys, what a strip keeps):
// a pop counts here and a wipe's fade does not; keep the two sets apart.
bool entering(const d::Layer& layer, const d::Layer& root, double now) noexcept {
    constexpr std::array slots{d::MotionSlot::enter, d::MotionSlot::wipe, d::MotionSlot::pop, d::MotionSlot::grow};
    for (const d::Layer* l = &layer; l; l = l == &root ? nullptr : l->parent()) {
        const auto& tracks = l->tracks();
        for (const auto slot : slots) for (const auto& track : tracks.slots[std::size_t(slot)]) if (track.running(now)) return true;
    }
    return false;
}
}

struct NativeDesignScene::Impl {
    struct Part {
        std::string id;
        Json full;                          // resolved layers, lazy surfaces with their content
        std::vector<d::PartSurface> surfaces;
        std::unique_ptr<LayerScene> scene;  // null: outside the visibility window, parked, or awaiting a stagger
        bool staggered{};
        // Group opacity: while the part fades, a pooled group draws its scene
        // (declared after `scene`: destroyed first). groupLayer: the deepest
        // layer above all its placements; groupWorld/groupOpacity: its pose
        // this frame (opacity without the module's); refused: the renderer's
        // group limits refused it, so this fade draws directly.
        std::unique_ptr<NativeLayerGroup> group;
        const d::Layer* groupLayer{};
        d::Affine groupWorld;
        float groupOpacity{1};
        bool wantsGroup{}, refused{}, prepared{}; // prepared: wanted for the coming fade (NativeDesignScenePose::prepareFade)
        // Group opacity across parts (Layer::groupsParts): this frame, the part
        // whose group draws this one (host), or the parts this one's group draws.
        Part* host{};
        std::vector<Part*> guests;
        std::vector<std::size_t> index;     // part surface -> scene surface (none: no drawing)
        std::vector<std::uint8_t> lazy, painted, wanted;
        std::uint64_t paintRevision{};
        const d::Layer *root{}, *clip{};    // part root and its scroll clip (model tree of this generation)
        std::vector<LayerPlacement> placements; // one per resident surface
        std::vector<std::array<PlaneMask, 8>> masks;
        std::vector<std::size_t> binding;   // per placement: its binding
        std::vector<float> target;          // per surface: this frame's opacity (a lazy one painted at upload shows at once)
        std::size_t kept{};                 // placements handed to the scene
        // A lazy placeholder occupies one cache entry too.
        std::size_t needed() const { return surfaces.size(); }
    };
    LayerRasterizer& raster;
    LayerRasterOptions options;
    std::string prefix;
    std::optional<PlaneAlphaMask> centreMask;
    const PlaneAlphaMask& backdrop(Renderer& renderer) {
        if (!centreMask) {
            static std::atomic<std::uint64_t> serial{};
            const auto key = "design.ramp:" + std::to_string(serial.fetch_add(1, std::memory_order_relaxed));
            const auto ramp = rasterizeCentreBackdropRamp(raster, {}, key);
            raster.remove(key);
            PlaneAlphaMask mask{{}, ramp->bounds, key};
            renderer.setTexture(key, 1, {ramp->width, ramp->height, ramp->straightRGBA, TextureColorSpace::sRGB});
            centreMask = std::move(mask);
        }
        return *centreMask;
    }
    DesignImages images;
    std::vector<std::unique_ptr<Part>> parts;
    std::vector<std::unique_ptr<LayerScene>> retired;
    // Parts that left the tree (a closed pop-over or menu, the rows a filter
    // or a page of the list took away): the Mac rebuilds them as CALayers,
    // cheaply; here showing them again rasterized them again (40-90 ms). Their
    // scenes stay a few seconds while the canvas is shown, so the same part
    // (id, resolved artwork and density) showing again takes its scene back.
    // Bounded in surfaces and pixels; dropped like the retired scenes when
    // they expire, when the canvas is not composed (releaseResources) or parks.
    struct Kept { std::string id; Json full; double density{}; std::unique_ptr<LayerScene> scene; std::vector<std::uint8_t> painted; std::uint64_t paintRevision{}; double since{}; };
    static constexpr double keptSeconds = 8;
    static constexpr std::size_t keptSurfaces = 256, keptPixelBytes = 24 * 1024 * 1024;
    std::vector<Kept> kept;
    d::Artwork artwork;
    std::vector<d::SurfacePose> poses;
    std::vector<std::pair<std::size_t, std::size_t>> slots;    // binding -> (part, surface of the part)
    std::vector<std::size_t> alphaSources;                      // binding -> the binding whose surface alpha clips it (R4b)
    std::vector<std::optional<d::PoseMask>> alphaClips;         // binding -> its clip's model rect when no surface of its part holds it
    std::vector<LayerCompositionEntry> entries;
    // Detached groups keep their target until the list without them is
    // published (collectRetired); then they wait in the pool, target-free.
    std::vector<std::unique_ptr<NativeLayerGroup>> pool, draining;
    std::vector<LayerScene*> sharing;                           // a shared group's guest scenes (attach)
    // This frame's pose (place() runs again when a group attaches).
    Matrix inverseBox;
    float moduleOpacity{1};
    std::array<PlaneMask, 4> ownerMasks{};
    std::size_t ownerMaskCount{};
    std::optional<PlaneShutter> shutter;
    bool entriesChanged{};
    const d::Layer* root{};
    std::uint64_t revision{};
    double density{};
    std::size_t preparedParts{};
    bool synced{}, imagesDirty{}, posed{}, keepsDeparted{};
    double lastTime{};
    Matrix boxWorld;
    const d::Layer* insertionAfter{};
    std::optional<LayerCompositionEntry> insertion;
    NativeDesignSceneStats statistics;
    Impl(LayerRasterizer& r, LayerRasterOptions o, std::string p, DesignImages i) : raster(r), options(std::move(o)), prefix(std::move(p)), images(std::move(i)) {
        need(!prefix.empty() && prefix.size() <= 200, "Design scene needs a source prefix");
        options.textContentsScale = true; // text leaves at textContentsScale (LIB-11, LIB-97)
        options.mipmapped = true;         // its text is drawn 1.3 to 2.6x smaller than rasterised
        entries.reserve(64); retired.reserve(64); pool.reserve(64); draining.reserve(64);
    }
    void time(double now) const { need(std::isfinite(now) && now >= lastTime, "Design scene needs monotonic owner time"); }
    // Loads (rasterizes) a part's resting layers into a new retained scene:
    // its lazy surfaces lend their content to the part for the load and hold
    // their placeholder meanwhile (no copy of the part's tree).
    void load(Part& p) {
        auto scene = std::make_unique<LayerScene>(raster);
        std::fill(p.painted.begin(), p.painted.end(), std::uint8_t{});
        auto& nodes = const_cast<Json::Array&>(std::as_const(p.full)["children"].array());
        std::vector<std::pair<std::size_t, Json>> lent; lent.reserve(p.surfaces.size()); // no growth while a node is out
        const auto restore = [&] { for (auto& [n, node] : lent) nodes[n] = std::move(node); };
        try {
            for (std::size_t n = 0; n < nodes.size() && n < p.surfaces.size(); ++n) if (p.lazy[n]) { auto stand = placeholder(p.surfaces[n].id); lent.emplace_back(n, std::exchange(nodes[n], std::move(stand))); }
            scene->load(p.full, options);
        } catch (...) { restore(); throw; }
        restore();
        need(scene->report().unsupported.empty(), "Design artwork contains unsupported features");
        p.scene = std::move(scene);
        p.staggered = false;
        ++statistics.partsLoaded;
        bindScene(p);
    }
    void bindScene(Part& p) {
        p.index.assign(p.surfaces.size(), none);
        if (p.scene) for (std::size_t n = 0; n < p.surfaces.size(); ++n) p.index[n] = p.scene->surfaceIndex(p.surfaces[n].id).value_or(none);
        order(p);
    }
    // The placements the scene takes come first, in binding order (surfaces
    // without drawing have no index); a frame only rewrites numbers in place.
    void order(Part& p) {
        if (p.binding.size() != p.placements.size() || slots.size() < p.binding.size()) { p.kept = 0; return; }
        std::stable_partition(p.binding.begin(), p.binding.end(), [&](std::size_t b) { return b < slots.size() && p.index.size() > slots[b].second && p.index[slots[b].second] != none; });
        p.kept = 0;
        for (const auto b : p.binding) p.kept += b < slots.size() && p.index.size() > slots[b].second && p.index[slots[b].second] != none;
        for (auto& placement : p.placements) placement.alphaMask.reset(); // texture edges are taken again
    }
    void retire(Part& p) { dropGroup(p); if (p.scene) { retired.push_back(std::move(p.scene)); p.index.assign(p.surfaces.size(), none); } }
    // A part that left the tree: kept (the newest first within the bounds).
    void keep(Part& p, double now) {
        dropGroup(p);
        if (!p.scene) return;
        for (auto& k : kept) if (k.id == p.id && k.scene) retired.push_back(std::move(k.scene));
        kept.push_back({std::move(p.id), std::move(p.full), density, std::move(p.scene), std::move(p.painted), p.paintRevision, now});
        trimKept(now);
    }
    void trimKept(double now) {
        std::size_t surfaces{}, bytes{};
        for (auto k = kept.rbegin(); k != kept.rend(); ++k) {
            if (!k->scene) continue;
            surfaces += k->scene->report().surfaces; bytes += k->scene->report().pixelBytes;
            if (now >= k->since + keptSeconds || surfaces > keptSurfaces || bytes > keptPixelBytes) retired.push_back(std::move(k->scene));
        }
        std::erase_if(kept, [](const Kept& k) { return !k.scene; });
    }
    void dropKept() { for (auto& k : kept) if (k.scene) retired.push_back(std::move(k.scene)); kept.clear(); }
    // The part draws directly again at once; the target goes after the next
    // publication (collectRetired).
    void dropGroup(Part& p) {
        if (!p.group) return;
        p.group->detach();
        draining.push_back(std::move(p.group));
        ++statistics.groupSwitches;
        entriesChanged = true;
    }
    // A group that draws other parts' scenes too: dropped before any of them
    // is replaced, loaded or retired (it takes them again at the next upload).
    void dropShared() { for (auto& p : parts) if (p->group && !p->group->moreScenes().empty()) dropGroup(*p); }
    // Surfaces that paint (a resting lazy one holds its clear placeholder),
    // counted up to two: one alone needs no group.
    std::size_t painting(const Part& p) const {
        std::size_t n{};
        if (p.scene) for (std::size_t k = 0; k < p.kept && n < 2; ++k) {
            const auto b = p.binding[k], surface = slots[b].second;
            n += !p.lazy[surface] || p.painted[surface] || (poses[b].visible && poses[b].opacity > 0);
        }
        return n;
    }
    bool under(const Part& q, const d::Layer& layer) const {
        for (const auto* l = q.root; l; l = l == root ? nullptr : l->parent()) if (l == &layer) return true;
        return false;
    }
    // The group takes exactly the guests' scenes, in order.
    static bool sameGuests(const Part& p) {
        const auto more = p.group->moreScenes();
        if (more.size() != p.guests.size()) return false;
        for (std::size_t k = 0; k < more.size(); ++k) if (more[k] != p.guests[k]->scene.get()) return false;
        return true;
    }
    // One part's placements for this frame's poses: in the module world, or,
    // while a group draws the part, in its group layer's plane (the group's
    // output carries that layer's world, the group opacity and the owner masks).
    void place(Part& p) {
        const Part& owner = p.host ? *p.host : p; // a guest draws in its host's group plane
        const bool grouped = owner.group != nullptr;
        const auto inverseGroup = grouped ? owner.groupWorld.inverse() : std::nullopt;
        need(!grouped || inverseGroup, "A grouped design part needs an invertible group layer");
        const auto mask = [&](const d::PoseMask& m) -> std::optional<PlaneMask> {
            if (!grouped) return designPlaneMask(m, inverseBox);
            const auto inverse = m.world.inverse();
            if (!inverse || !(m.bounds.width > 0) || !(m.bounds.height > 0)) return std::nullopt;
            return PlaneMask{matrix(*inverse * owner.groupWorld), m.bounds, std::clamp(m.cornerRadius, 0., std::min(m.bounds.width, m.bounds.height) * .5)};
        };
        for (std::size_t k = 0; k < p.binding.size(); ++k) {
            const auto b = p.binding[k];
            const auto surface = slots[b].second;
            const auto& s = poses[b];
            auto& placement = p.placements[k];
            auto& masks = p.masks[k];
            const bool lazy = p.lazy[surface];
            const bool shows = s.visible && s.opacity > 0;
            if (lazy) p.wanted[surface] = shows;
            placement.surface = p.index[surface];
            placement.world = grouped ? matrix(*inverseGroup * s.world) : boxWorld * matrix(s.world);
            // Inside a group: the surface's opacity below the group layer.
            p.target[surface] = !shows ? 0.f : grouped ? std::min(1.f, s.opacity / owner.groupOpacity) : moduleOpacity * s.opacity;
            placement.opacity = !lazy || p.painted[surface] ? p.target[surface] : 0.f;
            placement.linearTint = linearTint(s.tint);
            std::size_t count{};
            if (!grouped) for (std::size_t m = 0; m < ownerMaskCount; ++m) masks[count++] = ownerMasks[m];
            for (std::size_t m = 0; m < s.maskCount && count < masks.size(); ++m)
                if (const auto plane = mask(s.masks[m])) masks[count++] = *plane;
                else placement.opacity = p.target[surface] = 0; // clipped away entirely
            if (alphaClips[b] && count < masks.size()) if (const auto plane = mask(*alphaClips[b])) masks[count++] = *plane;
            if (const auto source = alphaSources[b]; source != none && p.scene && p.index[slots[source].second] != none) {
                const auto world = grouped ? matrix(*inverseGroup * poses[source].world) : boxWorld * matrix(poses[source].world);
                // The texture and its edges are taken once per load (content
                // event); a frame only moves the clip (allocation-free).
                if (!placement.alphaMask) placement.alphaMask = p.scene->surfaceAlphaMask(p.index[slots[source].second], world);
                else placement.alphaMask->worldToLocal = core::source::inverseSourceMatrix(world);
            } else placement.alphaMask.reset();
            placement.masks = std::span<const PlaneMask>(masks.data(), count);
        }
        if (!p.scene) return;
        // Surfaces without drawing (no index) sort last and stay out.
        p.scene->setPlacements(std::span<const LayerPlacement>(p.placements.data(), p.kept));
        p.scene->setGroupShutter(grouped ? std::nullopt : shutter);
        if (grouped && p.group && p.group->holdsTarget())
            p.group->setPose(boxWorld * matrix(p.groupWorld), moduleOpacity * p.groupOpacity, std::span<const PlaneMask>(ownerMasks.data(), ownerMaskCount), shutter);
    }
    // Visibility window (LIBRARY-DESIGN.md section 5): scroll content parts are
    // rasterized when they intersect their clip's viewport plus one viewport
    // of slack and dropped beyond two viewports; everything else is resident.
    // Model geometry (the scroll target), content events and scroll steps only.
    static bool within(const Part& p, double viewports) {
        if (!p.clip || !p.root) return true;
        const auto clip = core::Rect{0, 0, p.clip->bounds().width, p.clip->bounds().height};
        const auto r = d::convert(core::Rect{0, 0, p.root->bounds().width, p.root->bounds().height}, *p.root, *p.clip);
        return intersects(r, inflated(clip, clip.height * viewports));
    }
    // A scroll row can own several parts, including its cells. Only an
    // entrance on a whole part boundary can safely delay all its surfaces.
    static bool awaitingStagger(const Part& p, double now) {
        if (!p.clip) return false;
        for (auto* l = p.root; l && l != p.clip; l = l->parent()) {
            if (!l->partRoot() || !l->animatable()) continue;
            const auto& fade = l->tracks().slots[std::size_t(d::MotionSlot::enter)][0];
            if (fade.kind == d::Track::Kind::enterOpacity && fade.start > now &&
                l->presented(d::Channel::opacity, now) <= 0) return true;
        }
        return false;
    }
    void refreshEntries() {
        entries.clear();
        bool anchored = !insertion;
        for (const auto& p : parts) {
            anchored |= insertion && p->root == insertionAfter;
            if (!p->scene) continue;
            if (p->host && p->host->group) { if (insertion && p->root == insertionAfter) entries.push_back(*insertion); continue; } // in its host's group
            entries.push_back(p->group ? p->group->entry() : LayerCompositionEntry{p->scene.get(), {}});
            if (insertion && p->root == insertionAfter) entries.push_back(*insertion);
        }
        // Only when the entries change, and only a miss walks the tree (an
        // anchor that already left it is the owner's to withdraw next).
        if (!anchored && root && holds(*root, insertionAfter)) ++statistics.unanchoredInsertions;
    }
    static bool holds(const d::Layer& l, const d::Layer* x) {
        if (&l == x) return true;
        for (const auto* c : l.children()) if (holds(*c, x)) return true;
        return false;
    }
    void rebuildSlots() {
        slots.assign(artwork.bindings.size(), {none, none});
        alphaClips.assign(artwork.bindings.size(), std::nullopt);
        alphaSources.assign(artwork.bindings.size(), none);
        poses.assign(artwork.bindings.size(), {});
        for (auto& p : parts) { p->placements.clear(); p->masks.clear(); p->binding.clear(); p->target.assign(p->surfaces.size(), 0.f); p->kept = 0; p->groupLayer = nullptr; }
        for (std::size_t b = 0; b < artwork.bindings.size(); ++b) {
            const auto& binding = artwork.bindings[b];
            need(binding.part < parts.size() && binding.surface < parts[binding.part]->surfaces.size(), "Design binding outside its part");
            slots[b] = {binding.part, binding.surface};
            auto& owner = *parts[binding.part];
            owner.groupLayer = owner.groupLayer ? common(owner.groupLayer, binding.placement) : binding.placement;
            // R4b: the surface of the same part that draws the clip layer (its
            // own surface, else the static surface of its nearest placing
            // ancestor) lends its texture's alpha: the sheen inside its
            // chamfered plate. Another part's clip falls back to the clip
            // layer's model rect (the 11 px chamfer corner not cut).
            if (!binding.alphaClip) continue;
            for (const auto* l = binding.alphaClip; l && alphaSources[b] == none; l = l->parent())
                for (std::size_t o = 0; o < artwork.bindings.size(); ++o)
                    if (o != b && artwork.bindings[o].part == binding.part && artwork.bindings[o].placement == l) { alphaSources[b] = o; break; }
            if (alphaSources[b] == none && root) {
                const auto world = d::modelWorld(*binding.alphaClip, *root);
                alphaClips[b] = d::PoseMask{world, {0, 0, binding.alphaClip->bounds().width, binding.alphaClip->bounds().height}, 0};
            }
        }
        for (std::size_t b = 0; b < artwork.bindings.size(); ++b) {
            auto& p = *parts[slots[b].first];
            p.binding.push_back(b);
            p.placements.push_back({});
            p.masks.push_back({});
        }
        for (auto& p : parts) order(*p);
    }
    std::size_t entriesInUse() const { const auto s = raster.stats(); return s.entries; }
};

NativeDesignScene::NativeDesignScene(LayerRasterizer& r, LayerRasterOptions o, std::string prefix, DesignImages images)
    : impl_(std::make_unique<Impl>(r, std::move(o), std::move(prefix), std::move(images))) {}
NativeDesignScene::~NativeDesignScene() = default;
void NativeDesignScene::setImages(DesignImages images) { impl_->images = std::move(images); impl_->imagesDirty = true; }

void NativeDesignScene::setMagnification(double value) {
    auto& i = *impl_;
    if (i.options.magnification == value) return;
    i.options.magnification = value;
    i.synced = false; i.density = 0; // every part rasterizes again at the next sync
}
bool NativeDesignScene::syncContent(const d::Layer& root, const d::TextServices& text, std::uint64_t revision, double pixelsPerPoint, double now, bool incoming) {
    auto& i = *impl_;
    i.time(now);
    // layerContentsScale: 1...4 (x the options' magnification for a tree drawn
    // under an enlarging or shrinking transform, such as the 0.7 bar editor strip).
    const double magnification = core::renderMagnification(i.options.magnification);
    need(std::isfinite(pixelsPerPoint) && pixelsPerPoint >= magnification && pixelsPerPoint <= core::maximumRenderScale * magnification,
         "Design density outside 1...4 (times the magnification)");
    const bool content = !i.synced || i.revision != revision || i.density != pixelsPerPoint || i.root != &root || i.imagesDirty;
    if (!content) {
        // A detached page is not interactive. Leave new parts for its
        // preparation budget until the first attached sync, which must
        // finish them before updatePose can publish any of the page.
        if (incoming) return false;
        // A scroll step or glide (no content event): only the visibility
        // window may change which scroll parts are resident.
        bool changed{};
        std::size_t needed{};
        const auto load = [](const auto& p) { return !p->scene && !p->staggered && Impl::within(*p, 1); };
        for (const auto& p : i.parts) if (load(p)) needed += p->needed();
        if (needed) need(i.entriesInUse() <= LayerRasterizer::maximumEntries && needed <= LayerRasterizer::maximumEntries - i.entriesInUse(), "Design scroll content exceeds the shared raster budget");
        // New residents have no group owner. updatePose picks up their
        // membership without disturbing unrelated composites.
        for (const auto& p : i.parts) if (p->scene && !Impl::within(*p, 2)) { i.dropShared(); break; }
        for (auto& p : i.parts) {
            if (load(p)) { i.load(*p); changed = true; }
            else if (p->scene && !Impl::within(*p, 2)) { i.retire(*p); changed = true; }
        }
        if (changed) i.refreshEntries();
        i.lastTime = now;
        return changed;
    }
    ++i.statistics.emits;
    auto options = i.options;
    options.pixelsPerPoint = pixelsPerPoint;
    auto artwork = d::emit(root, {&text, i.prefix});
    // Plan the generation before touching anything: resolved JSON per part,
    // its predecessor (same id), reuse / per-surface update / load, and the
    // shared raster budget of what it would add.
    struct Plan { std::unique_ptr<Impl::Part> part; Impl::Part* old{}; enum class Kind { reuse, update, load, kept } kind{Kind::load}; std::vector<std::size_t> changed; std::size_t kept{}; };
    std::vector<Plan> plans;
    plans.reserve(artwork.parts.size());
    std::vector<bool> used(i.parts.size());
    std::size_t needed{};
    const bool densityChanged = i.density != pixelsPerPoint;
    for (auto& source : artwork.parts) {
        Plan plan;
        plan.part = std::make_unique<Impl::Part>();
        auto& p = *plan.part;
        p.id = std::move(source.id);
        p.full = std::move(source.layers);
        p.surfaces = std::move(source.surfaces);
        need(p.full["children"].isArray() && p.full["children"].array().size() == p.surfaces.size(), "Design part layers and surfaces diverged");
        resolveImages(p.full, i.images, 0);
        p.lazy.assign(p.surfaces.size(), 0); p.painted.assign(p.surfaces.size(), 0); p.wanted.assign(p.surfaces.size(), 0);
        p.index.assign(p.surfaces.size(), none); // not resident until loaded
        for (std::size_t n = 0; n < p.surfaces.size(); ++n) p.lazy[n] = p.surfaces[n].role == d::SurfaceRole::lazy;
        for (std::size_t n = 0; n < i.parts.size(); ++n) if (!used[n] && i.parts[n]->id == p.id) { used[n] = true; plan.old = i.parts[n].get(); break; }
        if (plan.old && plan.old->scene && !densityChanged) {
            if (plan.old->full == p.full) plan.kind = Plan::Kind::reuse;
            // A caption or button may resize without changing the identities
            // in its part. updateLocalContent also replaces the resized mesh.
            else if (std::equal(plan.old->surfaces.begin(),plan.old->surfaces.end(),
                                p.surfaces.begin(),p.surfaces.end(),[](const auto& a,const auto& b){
                                    return a.id==b.id && a.role==b.role;
                                })) {
                plan.kind = Plan::Kind::update;
                const auto& before = plan.old->full["children"].array();
                const auto& after = p.full["children"].array();
                for (std::size_t n = 0; n < p.surfaces.size(); ++n) if (before[n] != after[n]) plan.changed.push_back(n);
            }
        }
        // Back in the tree unchanged since it left: its kept scene.
        if (plan.kind == Plan::Kind::load && !plan.old && !densityChanged)
            for (std::size_t k = 0; k < i.kept.size(); ++k)
                if (i.kept[k].scene && i.kept[k].id == p.id && i.kept[k].density == pixelsPerPoint && i.kept[k].full == p.full) { plan.kind = Plan::Kind::kept; plan.kept = k; break; }
        plans.push_back(std::move(plan));
    }
    // Part roots and clips (model tree) decide the visibility window before
    // anything is rasterized.
    {
        // The part root: the shallowest layer placing one of its surfaces
        // (it places the part's static content or is the boundary itself).
        const auto roots = d::partRoots(artwork, root);
        for (std::size_t n = 0; n < plans.size(); ++n) plans[n].part->root = roots[n];
        for (auto& plan : plans) {
            auto& p = *plan.part;
            if (!p.root) continue;
            for (auto* l = p.root->parent(); l && l != &root; l = l->parent()) if (l->masksToBounds()) { p.clip = l; break; }
        }
    }
    for (auto& plan : plans) {
        const bool resident = Impl::within(*plan.part, (plan.old && plan.old->scene) || plan.kind == Plan::Kind::kept ? 2 : 1);
        if (!resident) { plan.kind = Plan::Kind::load; continue; }
        if (plan.kind == Plan::Kind::load) needed += plan.part->needed();
    }
    const auto inUse = i.entriesInUse();
    need(inUse <= LayerRasterizer::maximumEntries && needed <= LayerRasterizer::maximumEntries - inUse, "Design generation exceeds the shared raster budget");
    // For a visible page, finish new loads before replacing anything.
    // A detached page can instead paint in prepareIncoming while the
    // previous one fades. Retained scenes still follow the update path.
    i.options = options;
    if (!incoming) for (auto& plan : plans) {
        auto& p = *plan.part;
        const bool resident = plan.old && plan.old->scene;
        if (plan.kind != Plan::Kind::load || !Impl::within(p, resident ? 2 : 1)) continue;
        if (!resident && Impl::awaitingStagger(p, now)) p.staggered = true;
        else i.load(p);
    }
    // A card or a filter can change independently of the masked map. A
    // reused LayerScene keeps its address when the unique_ptr moves. Carry
    // that group only if every borrowed scene survived the reuse plan.
    // updatePose still checks membership, order and scroll clips as usual.
    const auto keepBackdrop = [&](const Impl::Part& old) {
        if (!old.group->draws().front().alphaMask) return false;
        const auto reused = [&](const LayerScene* scene) -> Impl::Part* {
            for (const auto& plan : plans)
                if (plan.kind == Plan::Kind::reuse && plan.old->scene.get() == scene) return plan.part.get();
            return nullptr;
        };
        auto* host = reused(old.scene.get());
        if (!host || !host->root || !host->root->centreBackdropMask()) return false;
        for (const auto* scene : old.group->moreScenes()) {
            auto* guest = reused(scene);
            if (!guest) { host->guests.clear(); return false; }
            host->guests.push_back(guest);
        }
        for (auto* guest : host->guests) guest->host = host;
        return true;
    };
    for (auto& old : i.parts)
        if (old->group && !old->group->moreScenes().empty() && !keepBackdrop(*old)) i.dropGroup(*old);
    for (auto& plan : plans) {
        auto& p = *plan.part;
        if (plan.kind == Plan::Kind::load) { if (plan.old) i.retire(*plan.old); continue; }
        if (plan.kind == Plan::Kind::kept) {
            auto& k = i.kept[plan.kept];
            p.scene = std::move(k.scene);
            p.painted = std::move(k.painted);
            p.paintRevision = k.paintRevision;
            i.bindScene(p);
            ++i.statistics.partsKept;
            continue;
        }
        // Reused or updated: the retained scene moves to the new generation.
        p.scene = std::move(plan.old->scene);
        p.group = std::move(plan.old->group);
        p.refused = plan.old->refused;
        p.painted = plan.old->painted;
        p.paintRevision = plan.old->paintRevision;
        i.bindScene(p);
        ++i.statistics.partsReused;
        for (const auto n : plan.changed) {
            if (p.lazy[n] && !p.painted[n]) continue; // a resting placeholder takes the new content when it shows
            const auto& node = p.full["children"].array()[n];
            bool updated{};
            if (p.index[n] != none) try { updated = p.scene->updateLocalContent(p.surfaces[n].id, ++p.paintRevision, node, options); } catch (const std::exception&) {}
            if (updated) { ++i.statistics.surfacesUpdated; for (auto& placement : p.placements) placement.alphaMask.reset(); continue; }
            // The surface cannot be replaced alone (it gained or lost its
            // drawing): the part loads again.
            i.retire(p);
            --i.statistics.partsReused;
            i.load(p);
            break;
        }
    }
    std::erase_if(i.kept, [](const Impl::Kept& k) { return !k.scene; });
    for (std::size_t n = 0; n < i.parts.size(); ++n) if (!used[n]) { if (i.keepsDeparted) i.keep(*i.parts[n], now); else i.retire(*i.parts[n]); }
    i.trimKept(now);
    std::vector<std::unique_ptr<Impl::Part>> next;
    next.reserve(plans.size());
    for (auto& plan : plans) next.push_back(std::move(plan.part));
    i.parts = std::move(next);
    i.preparedParts=0;
    i.artwork = std::move(artwork);
    i.root = &root;
    i.options = options;
    i.revision = revision;
    i.density = pixelsPerPoint;
    i.synced = true;
    i.imagesDirty = false;
    i.posed = false;
    i.lastTime = now;
    ++i.statistics.generations;
    i.rebuildSlots();
    i.refreshEntries();
    return true;
}

void NativeDesignScene::prepareIncoming(Renderer& renderer,bool atLaunch) {
    auto& i=*impl_;
    // Never publish a hidden page. The regular composition pass finishes
    // any outstanding parts on attachment, including late content edits.
    using Clock=std::chrono::steady_clock;
    const auto until=atLaunch ? Clock::time_point::max() : Clock::now()+std::chrono::milliseconds(3);
    bool loaded = false;
    while (i.preparedParts<i.parts.size()) {
        auto& part=*i.parts[i.preparedParts];
        if (!part.scene && Impl::within(part, 1)) {
            // Another module may have claimed the remaining capacity
            // since syncContent checked this generation.
            const auto used = i.entriesInUse();
            if (used >= LayerRasterizer::maximumEntries || part.needed() > LayerRasterizer::maximumEntries - used) break;
            i.load(part);
            loaded = true;
            if (!atLaunch && Clock::now() >= until) break;
        }
        if (part.scene && !part.scene->uploadResources(renderer,until)) break;
        ++i.preparedParts;
        if (!atLaunch && Clock::now()>=until) break;
    }
    if (loaded) i.refreshEntries();
}

void NativeDesignScene::updatePose(const NativeDesignScenePose& pose) {
    auto& i = *impl_;
    i.time(pose.time);
    need(i.synced, "Synchronize the design scene before its pose");
    need(pose.boxWorld.finite() && std::isfinite(pose.opacity) && pose.opacity >= 0 && pose.opacity <= 1 && pose.ownerMasks.size() <= 4, "Invalid design scene pose");
    if (pose.shutter) validatePlaneShutter(*pose.shutter);
    if (!i.kept.empty()) i.trimKept(pose.time);
    d::samplePoses(i.artwork, pose.time, i.poses);
    i.boxWorld = pose.boxWorld;
    i.inverseBox = core::source::inverseSourceMatrix(pose.boxWorld);
    i.moduleOpacity = pose.opacity;
    std::copy(pose.ownerMasks.begin(), pose.ownerMasks.end(), i.ownerMasks.begin());
    i.ownerMaskCount = pose.ownerMasks.size();
    i.shutter = pose.shutter;
    for (auto& part : i.parts) {
        part->host = nullptr;
        part->guests.clear();
        if (!part->staggered || Impl::awaitingStagger(*part, pose.time)) continue;
        // The delay has elapsed or the entrance was cancelled. Resolve
        // before group selection, even if only the pose advanced this frame.
        part->staggered = false;
        if (!Impl::within(*part, 1)) continue;
        const auto used = i.entriesInUse();
        need(used <= LayerRasterizer::maximumEntries && part->needed() <= LayerRasterizer::maximumEntries - used,
             "Design stagger exceeds the shared raster budget");
        i.load(*part);
        i.entriesChanged = true;
    }
    for (std::size_t n = 0; n < i.parts.size(); ++n) {
        auto& p = *i.parts[n];
        // Group opacity (CALayer opacity composites the subtree as one image):
        // a part of two or more painting surfaces (a resting lazy one holds its
        // clear placeholder) whose group layer (with the module) is translucent
        // is drawn through a group; at rest directly.
        // A fade the host is about to start (prepareFade, the module still at
        // opacity 0) wants the group already: it is attached while nothing shows.
        p.wantsGroup = p.prepared = false;
        if (p.host || !p.scene || !p.groupLayer) continue;
        const bool shares = p.groupLayer->groupsParts();
        const bool masked = p.groupLayer->centreBackdropMask();
        std::size_t painting = i.painting(p);
        if (painting < 2 && !shares) continue;
        const auto g = d::sampleLayer(*p.groupLayer, *i.root, pose.time);
        const double opacity = pose.opacity * g.opacity;
        // Its own opacity may still be 0 while its entrance (a stagger, delay
        // included) has not raised it yet: sampleLayer reports it invisible,
        // and the module's fade-in takes the group either way. A part merely
        // resting at opacity 0 takes none.
        const bool waiting = !g.visible && !(g.opacity > 0) && entering(*p.groupLayer, *i.root, pose.time);
        const bool prepared = pose.prepareFade && pose.opacity <= 0 && (g.visible || waiting);
        // While the module still fades in, a group already taken stays with
        // its part until the part's own stagger shows it (no detach and
        // attach again at the start of the fade).
        const bool kept = p.group && pose.opacity < 1 - 1e-4 && waiting;
        if (!((prepared || kept || (g.visible && opacity > 0 && (masked || opacity < 1 - 1e-4))) && g.world.inverse())) continue;
        // Its group layer groups parts (a long menu): the parts under it that
        // show in their clip (its rows, its ring after them) draw in this group
        // too, the panel and its rows one image as on the Mac.
        if (shares)
            for (std::size_t m = n + 1; m < i.parts.size() && i.under(*i.parts[m], *p.groupLayer); ++m) {
                auto& q = *i.parts[m];
                if (!q.scene || !Impl::within(q, 0)) continue;
                q.host = &p; p.guests.push_back(&q); painting += i.painting(q);
            }
        if (painting < 2 && !masked) { for (auto* q : p.guests) q->host = nullptr; p.guests.clear(); continue; }
        p.groupWorld = g.world;
        p.groupOpacity = float(g.opacity);
        p.wantsGroup = true;
        p.prepared = prepared;
    }
    for (auto& part : i.parts) {
        auto& p = *part;
        // At rest, or a group whose guests changed (it takes them again at the upload).
        if (!p.wantsGroup) { i.dropGroup(p); p.refused = false; }
        else if (p.group && !Impl::sameGuests(p)) i.dropGroup(p);
        i.place(p);
    }
    if (i.entriesChanged) i.refreshEntries();
    i.posed = true;
    i.lastTime = pose.time;
    ++i.statistics.poses;
}

bool NativeDesignScene::uploadAnimations(Renderer& r) {
    auto& i = *impl_;
    need(i.posed, "Pose the design scene before its upload");
    bool changed = std::exchange(i.entriesChanged, false);
    // Groups taken ahead of a fade (prepareFade): a few per frame, so the
    // invisible frames before the fade stay short too.
    constexpr std::size_t preparedPerFrame = 2;
    std::size_t prepared = 0;
    // A lazy surface paints its content once it shows (before this frame is
    // drawn) and gives it back after fading out.
    for (auto& part : i.parts) {
        auto& p = *part;
        if (!p.scene) continue;
        changed |= p.scene->refreshMapFrames();
        for (std::size_t n = 0; n < p.surfaces.size(); ++n) {
            if (!p.lazy[n] || bool(p.wanted[n]) == bool(p.painted[n]) || p.index[n] == none) continue;
            const bool shows = p.wanted[n];
            p.scene->updateLocalContent(p.surfaces[n].id, ++p.paintRevision, shows ? p.full["children"].array()[n] : placeholder(p.surfaces[n].id), i.options);
            p.painted[n] = shows;
            ++(shows ? i.statistics.lazyPaints : i.statistics.lazyReleases);
            changed = true;
            // Painted before this frame is drawn: it shows at this frame's value.
            for (std::size_t k = 0; k < p.kept; ++k) if (p.placements[k].surface == p.index[n]) p.placements[k].opacity = shows ? p.target[n] : 0.f;
            p.scene->setPlacements(std::span<const LayerPlacement>(p.placements.data(), p.kept));
        }
    }
    // A part and the guests its group draws (they follow it in its group plane).
    const auto placeAll = [&](Impl::Part& p) { i.place(p); for (auto* q : p.guests) i.place(*q); };
    for (auto& part : i.parts) {
        auto& p = *part;
        if (!p.scene) continue;
        // A fade starts: a pooled group takes the part (its target is
        // allocated now) and its guests' scenes. The renderer's group limits
        // may refuse it (a part larger than its pixel budget): that fade draws directly.
        bool attached{};
        if (p.wantsGroup && !p.group && !p.refused && (!p.prepared || prepared++ < preparedPerFrame)) {
            if (i.pool.empty()) i.pool.push_back(std::make_unique<NativeLayerGroup>(i.raster, i.prefix + ".group"));
            p.group = std::move(i.pool.back());
            i.pool.pop_back();
            placeAll(p);
            i.sharing.clear();
            for (auto* q : p.guests) i.sharing.push_back(q->scene.get());
            try {
                std::optional<PlaneAlphaMask> mask;
                if (p.groupLayer->centreBackdropMask()) mask = i.backdrop(r);
                // Keep the 860-point backdrop within the native group pixel budget.
                const double density = mask ? std::min(i.density, 2.) : i.density;
                p.group->attach(r, *p.scene, density, std::nullopt, i.sharing, std::move(mask));
                attached = true;
                p.group->setRenderAhead(r, p.prepared);
            }
            catch (const std::invalid_argument&) { i.pool.push_back(std::move(p.group)); p.refused = true; placeAll(p); changed |= !p.guests.empty(); continue; }
            catch (...) { i.pool.push_back(std::move(p.group)); placeAll(p); throw; }
            ++i.statistics.groupSwitches;
            changed = true;
            placeAll(p); // the group's pose, now that it has a target
        }
        // Child constants (and a re-upload when a lazy surface painted or the
        // local ink left the target) before the frame is drawn.
        if (p.group && !attached) try { (void)p.group->updateLocal(r); }
            catch (const std::invalid_argument&) { i.dropGroup(p); p.refused = true; placeAll(p); changed = true; }
    }
    if (changed) i.refreshEntries();
    i.entriesChanged = false;
    return changed;
}

bool NativeDesignScene::requiresFrames(double now) const {
    const auto& i = *impl_;
    i.time(now);
    return i.synced && d::requiresFrames(i.artwork, now);
}
void NativeDesignScene::keepDeparted(bool keep) noexcept { impl_->keepsDeparted = keep; }
std::optional<double> NativeDesignScene::nextKeptExpiry() const noexcept {
    std::optional<double> next;
    for (const auto& k : impl_->kept) if (k.scene) next = std::min(next.value_or(k.since + Impl::keptSeconds), k.since + Impl::keptSeconds);
    return next;
}
bool NativeDesignScene::expireKept(double now, Renderer& r) {
    auto& i = *impl_;
    i.time(now);
    const auto kept = i.kept.size(), before = i.retired.size();
    i.trimKept(now);
    for (auto n = i.retired.size(); n > before; --n)
        if (i.retired[n - 1]->releaseResources(r)) i.retired.erase(i.retired.begin() + std::ptrdiff_t(n - 1));
    return i.kept.size() != kept;
}
bool NativeDesignScene::releaseKept(Renderer& r) {
    auto& i = *impl_;
    const auto kept = i.kept.size(), before = i.retired.size();
    i.dropKept();
    for (auto n = i.retired.size(); n > before; --n)
        if (i.retired[n - 1]->releaseResources(r)) i.retired.erase(i.retired.begin() + std::ptrdiff_t(n - 1));
    return kept != 0;
}
std::span<const LayerCompositionEntry> NativeDesignScene::entries() const noexcept { return impl_->entries; }
bool NativeDesignScene::collectRetired(Renderer& r) {
    auto& i = *impl_;
    // Group targets go first (their children reference the retired scenes).
    for (auto& g : i.draining) if (g->releaseTarget(r)) i.pool.push_back(std::move(g));
    std::erase_if(i.draining, [](const auto& g) { return !g; });
    for (auto& scene : i.retired) if (!scene->releaseResources(r)) return false;
    i.retired.clear();
    return true;
}
bool NativeDesignScene::releaseResources(Renderer& r) {
    auto& i = *impl_;
    i.preparedParts=0;
    for (const auto& p : i.parts) if (p->group && p->group->published()) return false; // still composed
    for (auto& p : i.parts) i.dropGroup(*p);
    i.dropKept();
    if (std::exchange(i.entriesChanged, false)) i.refreshEntries();
    bool ok = collectRetired(r) && i.draining.empty();
    for (auto& p : i.parts) if (p->scene) ok = p->scene->releaseResources(r) && ok;
    if (ok && i.centreMask) {
        if (r.stats().initialized && !r.removeTexture(i.centreMask->textureID)) return false;
        i.centreMask.reset();
    }
    return ok;
}
bool NativeDesignScene::holdsArtwork() const noexcept {
    const auto& i = *impl_;
    if (!i.retired.empty() || !i.kept.empty()) return true;
    for (const auto& p : i.parts) if (p->scene) return true;
    return false;
}
bool NativeDesignScene::park(Renderer& r) noexcept {
    auto& i = *impl_;
    if (!holdsArtwork()) return false;
    // A composed part refuses (before anything is released): stay resident.
    try { if (!releaseResources(r)) return false; } catch (...) { return false; }
    // Destroying the scenes removes their shared raster entries; the next
    // syncContent rebuilds them from the canvas's current tree.
    for (auto& p : i.parts) p->scene.reset();
    i.parts.clear(); i.retired.clear(); i.entries.clear(); i.artwork = {}; i.poses.clear(); i.slots.clear(); i.alphaClips.clear();
    i.synced = false; i.posed = false; i.root = nullptr;
    ++i.statistics.parks;
    return true;
}
void NativeDesignScene::setInsertion(const d::Layer* after, std::optional<LayerCompositionEntry> entry) {
    auto& i = *impl_;
    need(!entry || (after && entry->scene), "A design insertion needs its part root and carrier scene");
    i.insertionAfter = entry ? after : nullptr;
    i.insertion = std::move(entry);
    i.refreshEntries();
}
core::Matrix4 designMatrix(const d::Affine& a) noexcept { return matrix(a); }
std::array<float, 4> designLinearTint(const d::Color& c) noexcept {
    return {linear(c.r), linear(c.g), linear(c.b), float(std::clamp(c.a, 0., 1.))};
}
std::optional<PlaneMask> designPlaneMask(const d::PoseMask& m, const core::Matrix4& inverseBox) noexcept {
    const auto inverse = m.world.inverse();
    if (!inverse || !(m.bounds.width > 0) || !(m.bounds.height > 0)) return std::nullopt;
    return PlaneMask{matrix(*inverse) * inverseBox, m.bounds, std::clamp(m.cornerRadius, 0., std::min(m.bounds.width, m.bounds.height) * .5)};
}
const core::Matrix4& NativeDesignScene::boxWorld() const noexcept { return impl_->boxWorld; }
bool NativeDesignScene::composes(std::string_view source) const noexcept {
    const auto& i = *impl_;
    const auto listed = [&](auto&& match) { return std::any_of(i.entries.begin(), i.entries.end(), match); };
    for (const auto& p : i.parts) {
        if (!p->scene) continue;
        const auto draws = p->scene->draws();
        if (std::none_of(draws.begin(), draws.end(), [&](const DrawObject& d) { return d.opacity > 0 && d.sourceID.find(source) != std::string_view::npos; })) continue;
        const Impl::Part& owner = p->host ? *p->host : *p;
        if (owner.group) {
            const auto output = owner.group->draws();
            if (owner.group->holdsTarget() && output.size() && output[0].opacity > 0 &&
                listed([&](const LayerCompositionEntry& e) { return e.after.data() == output.data(); })) return true;
        } else if (listed([&](const LayerCompositionEntry& e) { return e.scene == p->scene.get(); })) return true;
    }
    return false;
}
NativeDesignSceneStats NativeDesignScene::stats() const noexcept {
    const auto& i = *impl_;
    auto s = i.statistics;
    s.parts = i.parts.size();
    for (const auto& p : i.parts) s.groups += p->group != nullptr;
    for (const auto& g : i.draining) s.groupTargets += g->holdsTarget();
    s.groupTargets += s.groups;
    s.retiredParts = i.retired.size();
    s.keptParts = i.kept.size();
    for (const auto& k : i.kept) if (k.scene) s.keptPixelBytes += k.scene->report().pixelBytes;
    s.residentPixelBytes += s.keptPixelBytes;
    for (const auto& p : i.parts) {
        s.surfaces += p->surfaces.size();
        if (!p->scene) continue;
        s.rasterEntries += p->scene->report().surfaces;
        s.residentPixelBytes += p->scene->report().pixelBytes;
    }
    for (const auto& scene : i.retired) s.residentPixelBytes += scene->report().pixelBytes;
    return s;
}
} // namespace endfield::native
#endif
