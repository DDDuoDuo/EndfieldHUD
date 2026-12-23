#include "modules/oem_model_internal.hpp"
#include "core/data/sha256.hpp"
#include "native/layer_image_source.hpp"
#include "native/now_playing_image.hpp"
#include "native/oem_transport.hpp"

#include <algorithm>
#include <cmath>
#include <condition_variable>
#include <deque>
#include <set>
#include <thread>
#include <unordered_map>

namespace endfield::modules {
namespace {
namespace o = oem_detail;
namespace site = native::oem;
using ehud::data::Sha256;
using Frame = std::shared_ptr<const native::NotesImageFrame>;
using Snapshot = std::shared_ptr<const o::Release>;
constexpr std::size_t workers = 4, wantedLimit = 160, memoryCount = 512, memoryBytes = 64u << 20;
constexpr std::size_t visibleTileLimit=64; // OEMRules.Tile.visibleLimit per floor

struct Plan {
    hud_oem_tiles_t result{};
    ~Plan() { hud_oem_tiles_free(&result); }
};
bool safeComponent(std::string_view value) {
    return !value.empty() && value.size()<=64 && value!="." && value!=".." &&
           value.find_first_not_of("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")==value.npos;
}

struct Request {
    std::string url;
    o::fs::path local;
    std::string hash;
    bool tile{};
};
Frame decode(std::string_view data) {
    if (data.empty()) return {};
    auto decoded = native::decodeNowPlayingImage({o::bytes(data),data.size()});
    if (std::uint64_t(decoded.nativeWidth)*decoded.nativeHeight > 2048u*2048u) return {};
    return decoded.image;
}
Frame image(o::Store& store, const Request& request, std::stop_token stop) {
    if (!request.local.empty()) {
        // The bundle contains PNG renders of the original WebP icons, indexed
        // by the source hash. Only original downloads use the source digest.
        if (auto frame=decode(o::read(store.resources/request.local,o::imageLimit))) return frame;
    }
    auto key = Sha256::hex(request.url)+".bin";
    auto valid = [&](const auto& body) {
        return !body.empty() && (request.hash.empty() || Sha256::hex(body)==request.hash);
    };
    auto cached = store.cached(key,o::imageLimit);
    if (valid(cached)) if (auto frame=decode(cached)) return frame;
    if (!store.online || stop.stop_requested()) return {};
    auto raw = site::get(request.url,o::imageLimit,stop);
    if (!valid(raw) || stop.stop_requested()) return {};
    auto frame = decode(raw);
    if (frame) store.save(key,raw,o::imageLimit);
    return frame;
}
}

struct OEMData::Impl {
    o::Store store;
    native::LayerImageSource images{{memoryCount+2,memoryCount+16,memoryBytes + (16u<<20),1024}};
    Snapshot current;
    bool active{}, failed{};
    std::optional<std::size_t> selected;
    struct Viewport {
        std::size_t region,floor;
        std::uint32_t lighting;
        bool dark;
        double zoom;
        design::Rect bounds;
        bool operator==(const Viewport&) const = default;
    };
    struct WantedTile {
        Request request;
        hud_rect_t rect;
        bool backing;
        std::size_t priority;
        bool landed{};
    };
    std::optional<Viewport> viewport;
    std::vector<WantedTile> wanted;
    std::chrono::steady_clock::time_point checked{};
    struct Entry { std::uint64_t stamp, revision; std::size_t bytes,priority; };
    static constexpr auto iconPriority=2*visibleTileLimit+1;
    std::unordered_map<std::string,Entry> published;
    std::uint64_t tick{};
    std::size_t memory{};
    std::set<std::string,std::less<>> misses;

    // Only these queues cross threads. A stop token belongs to one activation,
    // so a late HTTP response cannot replace a newer viewport or release.
    struct Completion { std::string key; Frame frame; bool tile; };
    mutable std::mutex mutex;
    std::condition_variable_any wake;
    std::stop_source session;
    Snapshot base, next;
    bool load{}, loading{}, loaded{};
    std::deque<Request> queue;
    std::set<std::string,std::less<>> pending;
    std::deque<Completion> ready;
    // One expensive model request at a time. Superseding the selection stops
    // its transport and suppresses late results without stopping 2D work.
    struct ModelJob {
        Snapshot release;
        std::size_t region{};
        std::string selection;
        std::stop_source cancel;
        std::shared_ptr<const OEMModel> result;
        bool queued{},done{},failed{};
    } model;
    bool building{};
    std::vector<std::jthread> pool;

    Impl(o::fs::path data,o::fs::path cache,bool online)
        : store(std::move(data),std::move(cache),online) {}

    ~Impl() {
        session.request_stop();
        model.cancel.request_stop();
        for (auto& thread : pool) thread.request_stop();
        wake.notify_all();
    }

    void work(std::stop_token quitting) {
        for (;;) {
            std::unique_lock lock(mutex);
            if (!wake.wait(lock,quitting,[&]{return (load && !loading) ||
                (model.queued && !building) || (!queue.empty() && ready.size()<16);})) return;
            if (quitting.stop_requested()) return;
            auto stop = session.get_token();
            if (load && !loading) {
                loading = true;
                load = false;
                auto snapshot = base;
                lock.unlock();
                if (!snapshot) {
                    try { snapshot=store.open(); } catch (...) {}
                    if (snapshot && !stop.stop_requested()) {
                        std::lock_guard guard(mutex);
                        if (!stop.stop_requested()) next=snapshot;
                    }
                }
                try {
                    auto updated = store.update(snapshot,stop);
                    if (updated) snapshot=std::move(updated);
                } catch (...) {}
                lock.lock();
                if (!stop.stop_requested()) {
                    next=std::move(snapshot);
                    loaded=true;
                }
                loading=false;
                if (load) wake.notify_one();
                continue;
            }
            if (model.queued && !building) {
                building=true;
                model.queued=false;
                auto release=model.release;
                auto region=model.region;
                auto selection=model.selection;
                auto token=model.cancel.get_token();
                lock.unlock();
                std::shared_ptr<const OEMModel> scene;
                try { scene=o::loadModel(store,*release,region,selection,token); } catch (...) {}
                lock.lock();
                building=false;
                if (!token.stop_requested()) {
                    model.result=std::move(scene);
                    model.failed=!model.result;
                    model.done=true;
                }
                if (model.queued) wake.notify_one();
                continue;
            }
            auto request = std::move(queue.front());
            queue.pop_front();
            lock.unlock();
            Frame frame;
            try { frame=image(store,request,stop); } catch (...) {}
            lock.lock();
            if (!stop.stop_requested()) ready.push_back({std::move(request.url),std::move(frame),request.tile});
        }
    }

    void resetModel() {
        model.cancel.request_stop();
        model={};
    }

    // A visible layer keeps its descriptor. Drop old entries before publishing
    // the next batch, staying within both of the Mac memory limits.
    void publish(Completion& result) {
        auto& frame = result.frame;
        if (!frame) {
            if (misses.size() < memoryCount) misses.insert(result.key);
            return;
        }
        // A full padded satellite view plus its stand-ins can exceed 64 MiB.
        // Keep the visible details before their coarser stand-ins, centre
        // first within each floor. An evicted margin tile retries only after
        // the viewport changes, never in a loop driven by its own completion.
        auto priority=iconPriority;
        if (result.tile) {
            auto tile=std::find_if(wanted.begin(),wanted.end(),
                [&](const auto& row){return row.request.url==result.key;});
            if (tile==wanted.end()) { frame.reset(); return; }
            tile->landed=true;
            priority=tile->priority;
        }
        const auto size = frame->straightRGBA.size();
        while (!published.empty() && (memory + size > memoryBytes || published.size() >= memoryCount)) {
            auto old = std::min_element(published.begin(),published.end(),
                [](const auto& a,const auto& b){
                    return a.second.priority==b.second.priority ? a.second.stamp<b.second.stamp :
                                                                 a.second.priority<b.second.priority;
                });
            if (old->second.priority>priority) { frame.reset(); return; }
            images.retire(old->first);
            memory -= old->second.bytes;
            published.erase(old);
        }
        auto revision = ++tick;
        images.publish(result.key,revision,frame->width,frame->height,frame->straightRGBA);
        memory += size;
        published.emplace(std::move(result.key),Entry{tick,revision,size,priority});
    }
    std::optional<design::ImageSource> request(const Request& job,std::size_t priority=iconPriority) {
        if (auto pos=published.find(job.url); pos!=published.end()) {
            pos->second.stamp=++tick;
            pos->second.priority=priority;
            return design::ImageSource{design::ImageSource::Kind::memory,job.url,{},pos->second.revision};
        }
        if (!active || job.url.size()>native::LayerImageSource::maximumKeyBytes || misses.contains(job.url)
            || !site::allowed(job.url) || (!store.online && job.local.empty() && !store.hasCache())) return {};
        std::lock_guard lock(mutex);
        if (queue.size()<wantedLimit && pending.insert(job.url).second) {
            queue.push_back(job);
            wake.notify_one();
        }
        return {};
    }

    void discardTiles() {
        viewport.reset();
        wanted.clear();
        for (auto& item:published) item.second.priority=0;
        std::lock_guard lock(mutex);
        std::erase_if(queue,[&](const auto& job) {
            if (!job.tile) return false;
            pending.erase(job.url);
            return true;
        });
    }
};

OEMData::OEMData(std::filesystem::path resources, std::filesystem::path cache, bool online)
    : impl_(std::make_unique<Impl>(std::move(resources),std::move(cache),online)) {}
OEMData::~OEMData() = default;

void OEMData::start() {
    auto& i=*impl_;
    if (i.active) return;
    i.active=true;
    i.failed=false;
    const auto now=std::chrono::steady_clock::now();
    if (i.current && (!i.store.online || (i.checked!=decltype(i.checked){} && now-i.checked < std::chrono::hours(24)))) {
        std::lock_guard lock(i.mutex);
        i.session=std::stop_source{};
        return;
    }
    i.checked=now;
    if (i.pool.empty()) {
        for (std::size_t n=0; n<workers; ++n)
            i.pool.emplace_back([state=&i](std::stop_token token){state->work(token);});
    }
    std::lock_guard lock(i.mutex);
    i.session=std::stop_source{};
    i.load=true;
    i.base=i.current;
    i.wake.notify_one();
}

void OEMData::idle() {
    auto& i=*impl_;
    i.active=false;
    i.misses.clear();
    i.viewport.reset();
    i.wanted.clear();
    std::lock_guard lock(i.mutex);
    if (i.loading || i.load) i.checked={};
    i.session.request_stop();
    // A completed refresh can land after the final UI poll. Keep its snapshot
    // for didActivate(), even when the next check is still a day away.
    if (i.next) i.current=std::move(i.next);
    i.resetModel();
    i.load=false;
    i.loaded=false;
    i.base.reset();
    i.pending.clear();
    i.queue.clear();
    i.ready.clear();
}
bool OEMData::busy() const {
    const auto& i=*impl_;
    std::lock_guard lock(i.mutex);
    return i.active && (i.load || i.loading || i.loaded || i.next || !i.pending.empty() || i.model.queued || i.model.done ||
                        (i.building && i.model.release));
}
bool OEMData::poll() {
    auto& i=*impl_;
    std::deque<Impl::Completion> completed;
    bool changed=false;
    {
        std::lock_guard lock(i.mutex);
        if (i.model.done) {
            changed=true;
            i.model.done=false;
        }
        if (i.next && i.next!=i.current) {
            if (i.model.release && i.model.release->channel!=i.next->channel) i.resetModel();
            i.current=std::move(i.next);
            i.viewport.reset();
            i.failed=false;
            i.misses.clear();
            changed=true;
        }
        if (i.loaded) {
            i.base.reset();
            i.next.reset();
            i.loaded=false;
            if (!i.current) changed=i.failed=true;
        }
        completed.swap(i.ready);
        for (auto& item : completed) i.pending.erase(item.key);
    }
    if (!completed.empty()) i.wake.notify_all();
    for (auto& item : completed) {
        try {
            i.publish(item);
            changed |= bool(item.frame);
        } catch (...) { i.misses.insert(item.key); }
    }
    return changed;
}
bool OEMData::error() const { return impl_->failed; }
const hud_oem_source_t* OEMData::source() const { return impl_->current ? &impl_->current->source : nullptr; }
native::LayerImageSource& OEMData::images() { return impl_->images; }
void OEMData::select(std::size_t index) {
    if (impl_->selected!=index) {
        cancelModel();
        impl_->discardTiles();
        impl_->selected=index;
    }
}
bool OEMData::modelAvailable(std::size_t region,std::string_view selection) const {
    return impl_->current && o::available(*impl_->current,region,selection);
}
std::optional<OEMPlace> OEMData::modelPlace(std::string_view mapID,std::string_view levelID,OEMVec3 game) const {
    if (!impl_->current) return {};
    return o::resolvePlace(*impl_->current,mapID,levelID,game);
}
void OEMData::cancelModel() {
    std::lock_guard lock(impl_->mutex);
    impl_->resetModel();
}
bool OEMData::modelError() const {
    std::lock_guard lock(impl_->mutex);
    return impl_->model.failed;
}
std::shared_ptr<const OEMModel> OEMData::model(std::size_t region,std::string_view selection) {
    auto& i=*impl_;
    if (!i.active || !modelAvailable(region,selection)) return {};
    std::lock_guard lock(i.mutex);
    auto& m=i.model;
    if (m.release && m.region==region && m.selection==selection) return m.result;
    i.resetModel();
    m.release=i.current;
    m.region=region;
    m.selection=selection;
    m.queued=true;
    i.wake.notify_one();
    return {};
}
const std::vector<OEMPoint>& OEMData::points(std::size_t index) const {
    static const std::vector<OEMPoint> empty;
    return source() && index<source()->region_count ? impl_->current->regions[index].points : empty;
}
const std::vector<OEMArea>& OEMData::areas(std::size_t index) const {
    static const std::vector<OEMArea> empty;
    return source() && index<source()->region_count ? impl_->current->regions[index].areas : empty;
}
const std::vector<OEMLabel>& OEMData::labels(std::size_t index) const {
    static const std::vector<OEMLabel> empty;
    return source() && index<source()->region_count ? impl_->current->regions[index].labels : empty;
}
const std::vector<std::vector<hud_point_t>>& OEMData::borders(std::size_t index) const {
    static const std::vector<std::vector<hud_point_t>> empty;
    return source() && index<source()->region_count ? impl_->current->regions[index].borders : empty;
}
std::string OEMLabel::text(core::Language language) const {
    return o::localizedName(names,language,std::string_view(id).substr(id.rfind('/')+1));
}
OEMView OEMData::initial(std::size_t index) const {
    return source() && index<source()->region_count ? impl_->current->regions[index].initial : OEMView{};
}
std::string OEMData::regionName(std::size_t index, core::Language language) const {
    if (!source() || index>=source()->region_count) return {};
    return o::localizedName(impl_->current->regions[index].names,language,o::text(source()->regions[index].id));
}
std::string OEMData::areaName(std::size_t region,std::string_view area,core::Language language,bool abbreviated) const {
    if (source() && region<source()->region_count) {
        const auto& info=impl_->current->regions[region];
        const auto& names=abbreviated?info.areaShortNames:info.areaNames;
        auto found=names.find(area);
        if (found!=names.end()) return o::localizedName(found->second,language,area);
    }
    return std::string(area);
}
std::string OEMData::kindName(std::string_view kind, core::Language language) const {
    if (auto& release=impl_->current) {
        auto found=release->kinds.find(kind);
        if (found!=release->kinds.end()) return o::localizedName(found->second.names,language,kind);
    }
    return std::string(kind);
}
std::vector<OEMCategory> OEMData::categories(core::Language language) const {
    std::vector<OEMCategory> result;
    if (const auto& release=impl_->current) {
        std::map<std::string,std::vector<std::string>> grouped;
        for (const auto& kind:release->typeOrder) grouped[release->kinds.at(kind).category].push_back(kind);
        for (auto& [key,kinds]:grouped) {
            const auto name=release->categories.find(key);
            result.push_back({key,name==release->categories.end()?key:o::localizedName(name->second,language,key),std::move(kinds)});
        }
    }
    return result;
}
const std::vector<OEMRoute>& OEMData::routes(std::size_t region) const {
    static const std::vector<OEMRoute> empty;
    return source() && region<source()->region_count ? impl_->current->regions[region].routes : empty;
}
bool OEMData::bare(std::string_view kind) const {
    if (!source()) return false;
    auto& choices=impl_->current->kinds;
    auto found=choices.find(kind);
    return found!=choices.end() && found->second.bare;
}
std::optional<design::ImageSource> OEMData::icon(std::string_view kind,OEMInk ink,bool sub) {
    if (!source()) return {};
    auto& choices=impl_->current->kinds;
    auto found=choices.find(kind);
    if (found==choices.end()) return {};
    const auto& value=sub?found->second.subIcon:found->second.icon;
    if (value.url.empty()) return {};
    std::filesystem::path local;
    if (!value.hash.empty()) local=std::filesystem::path("icons")/(value.hash+".png");
    auto icon=impl_->request({value.url,std::move(local),value.hash,false});
    if (!icon || ink==OEMInk::normal) return icon;
    // Mac caches the grey / inverted artwork per icon.
    // Use the same LRU and byte ceiling as originals, never a separate cache.
    const auto key=std::string(ink==OEMInk::grey?"oem:grey:":"oem:inverse:")+
                   (value.hash.empty()?Sha256::hex(value.url):value.hash);
    if (!impl_->published.contains(key)) {
        const auto original=impl_->images.acquire(icon->key,icon->revision);
        if (!original) return icon;
        auto frame=std::make_shared<native::NotesImageFrame>();
        frame->width=original->width();
        frame->height=original->height();
        const auto src=original->premultipliedBGRA();
        auto& rgba=frame->straightRGBA;
        rgba.resize(src.size());
        for (std::size_t i=0;i<src.size();i+=4) {
            const unsigned a=src[i+3];
            if (!a) continue;
            const unsigned grey=(30u*src[i+2]+59u*src[i+1]+11u*src[i]+50)/100;
            for (unsigned c=0;c<3;++c) {
                const auto channel=ink==OEMInk::grey?grey:a-std::min<unsigned>(a,src[i+2-c]);
                rgba[i+c]=std::uint8_t(std::min(255u,(channel*255+a/2)/a));
            }
            rgba[i+3]=src[i+3];
        }
        Impl::Completion result{key,std::move(frame),false};
        impl_->publish(result);
    }
    return impl_->request({key,{},{},false});
}

std::vector<OEMTile> OEMData::tiles(std::size_t region,std::size_t floor,std::uint32_t lighting,
                                    bool dark,double zoom,hud_rect_t rect) {
    if (!source() || region>=source()->region_count) return {};
    const auto& spec=source()->regions[region];
    if (floor>=spec.floor_count) return {};
    // A completion should only install the newly available images. Re-running
    // the selector and tearing down queued downloads for every icon or tile
    // arrival can otherwise starve the outer tiles on a slow connection.
    const Impl::Viewport desired{region,floor,lighting,dark,zoom,{rect.x,rect.y,rect.width,rect.height}};
    if (impl_->viewport!=desired) {
        impl_->discardTiles();
        auto append = [&](std::uint32_t light, double level, bool backing) {
            Plan plan;
            auto& viewport=plan.result;
            if (hud_oem_tiles(source(),region,floor,light,dark,level,rect,&viewport)!=HUD_STATUS_OK) return;
            auto area=o::text(spec.id), base=o::text(spec.floors[floor]);
            for (std::size_t i=0; i<std::min(viewport.len,visibleTileLimit); ++i) {
                auto& tile=viewport.tiles[i];
                auto version=o::text(tile.version);
                std::filesystem::path local;
                if (viewport.view==HUD_OEM_FLOOR && viewport.zoom<=1 && safeComponent(area)
                    && safeComponent(base) && safeComponent(version)) {
                    local=std::filesystem::path("tiles")/area/base/std::to_string(viewport.zoom)/
                        (std::to_string(tile.x)+"_"+std::to_string(tile.y)+"_"+version+".webp");
                }
                impl_->wanted.push_back({{o::text(tile.url),std::move(local),{},true},
                    {tile.x*viewport.span,tile.y*viewport.span,viewport.span,viewport.span},backing,
                    (backing?1:2)*visibleTileLimit-i});
            }
        };
        // The built-in z0/1 floor stays behind missing or still loading images.
        if (lighting!=HUD_OEM_MAP || zoom>=1.5) append(HUD_OEM_MAP,std::min(1.,zoom),true);
        append(lighting,zoom,false);
        impl_->viewport=desired;
    }
    std::vector<OEMTile> result;
    result.reserve(impl_->wanted.size());
    for (auto& tile:impl_->wanted) {
        if (tile.landed && !impl_->published.contains(tile.request.url)) continue;
        auto image=impl_->request(tile.request,tile.priority);
        if (image) {
            tile.landed=true;
            result.push_back({tile.rect,std::move(*image),tile.backing});
        }
    }
    return result;
}
}
