#include "modules/oem_model_internal.hpp"
#include "core/data/file_io.hpp"
#include "core/data/sha256.hpp"
#include <algorithm>
#include <chrono>
#include <cmath>
#include <set>
#include <stdexcept>

namespace endfield::modules::oem_detail {
using ehud::data::Sha256;
namespace io = ehud::data::detail;
namespace site = native::oem;
namespace {
// OEMRules.Channel, Network, Cache and Atlos.
constexpr std::size_t jsonLimit = 16u << 20, channelLimit = 4u << 20;
constexpr std::size_t pageLimit = 256u << 10, scriptLimit = 8u << 20;
constexpr std::size_t diskLimit = 256u << 20, reserve = 16u << 20;
constexpr std::string_view locales[] = {"en-US", "zh-CN", "zh-HK", "ja-JP", "ko-KR"};

void require(bool valid) {
    if (!valid) throw std::runtime_error("Invalid Open Endfield Map release");
}
std::string urlFor(std::string_view path) {
    if (path.starts_with('/')) path.remove_prefix(1);
    return std::string(site::dataHost) + std::string(path);
}
std::string string(const Json& value) { return value.isString() ? value.string() : std::string{}; }
Names names(const Json& row, bool nested, const char* field="name") {
    Names result;
    for (auto locale : locales) {
        const auto& item = row["locales"][locale];
        auto name = string(nested ? item[field] : item);
        if (!name.empty()) result.emplace(locale, std::move(name));
    }
    return result;
}
void regionInfo(Region& dst, const Json& row, const hud_oem_region_t& region) {
    dst.names = names(row, false);
    const auto& v = row["initialView"];
    auto bounds = region.bounds;
    dst.initial = {{bounds.x + bounds.width / 2, bounds.y + bounds.height / 2}, region.min_zoom};
    if (v["x"].isNumber() && v["z"].isNumber() && v["zoom"].isNumber())
        dst.initial = {{v["x"].number(), -v["z"].number()},
                       std::clamp(v["zoom"].number(), region.min_zoom, region.max_zoom)};
    if (!row["subregions"].isArray()) return;
    for (const auto& sub : row["subregions"].array()) {
        auto id = string(sub["id"]);
        if (id.empty() || !dst.areaNames.emplace(id, names(sub, true)).second) continue;
        dst.areaShortNames.emplace(id,names(sub,true,"short"));
        const auto& value = sub["bounds"];
        if (!value.isArray() || value.array().size() != 2) continue;
        const auto& corners = value.array();
        if (!std::all_of(corners.begin(), corners.end(), [](const Json& p) {
            return p.isArray() && p.array().size() == 2 && p.array()[0].isNumber() && p.array()[1].isNumber();
        })) continue;
        const auto& a = corners[0].array();
        const auto& b = corners[1].array();
        double x = a[0].number(), y = -a[1].number(), x2 = b[0].number(), y2 = -b[1].number();
        dst.areas.push_back({std::move(id), {std::min(x,x2), std::min(y,y2), std::abs(x-x2), std::abs(y-y2)}});
    }
}
// SDK place labels and border vertices are already in image pixels, unlike
// point files, which use map coordinates and pass through hud_oem_project.
using Places = std::map<std::string,Json,std::less<>>;
void placeLabels(Region& target, const Json& data, std::string_view region, const Places& places) {
    if (!data.isArray()) return;
    for (const auto& label : data.array()) {
        const auto& p=label["position"];
        if (p["regionId"].isString() && p["regionId"].string()!=region) continue;
        auto type=string(label["type"]);
        if ((type!="sub" && type!="site") || !label["id"].isString() ||
            !p["x"].isNumber() || !p["z"].isNumber()) continue;
        OEMLabel item{label["id"].string(), {p["x"].number(),-p["z"].number()}, type=="sub", {}};
        auto key=string(label["textKey"]);
        for (const auto& [locale,table] : places) {
            auto name=string(table[key]);
            if (!name.empty()) item.names.emplace(locale,std::move(name));
        }
        target.labels.push_back(std::move(item));
    }
}
void borders(Region& target, const Json& data) {
    if (!data["boundaries"].isArray()) return;
    for (const auto& area : data["boundaries"].array()) {
        if (!area["rings"].isArray()) continue;
        for (const auto& ring : area["rings"].array()) {
            if (!ring.isArray() || ring.array().size()<3) continue;
            std::vector<hud_point_t> points;
            for (const auto& p : ring.array()) {
                if (!p["x"].isNumber() || !p["z"].isNumber()) break;
                points.push_back({p["x"].number(),-p["z"].number()});
            }
            if (points.size()==ring.array().size()) {
                target.borders.push_back(std::move(points));
                target.borderAreas.push_back(string(area["id"]));
            }
        }
    }
}
Kind::Picture picture(const Json& value) {
    const auto path=string(value);
    if (path.empty()) return {};
    auto url=urlFor(path);
    if (!site::allowed(url)) return {};
    Kind::Picture result{std::move(url),{}};
    constexpr std::string_view prefix="/marker/assets/";
    if (path.starts_with(prefix)) {
        auto hash=path.substr(prefix.size(),path.find('/',prefix.size())-prefix.size());
        if (hash.size()==64 && hash.find_first_not_of("0123456789abcdef")==hash.npos) result.hash=std::move(hash);
    }
    return result;
}
void types(Release& release, const Json& raw, const Json& labels) {
    const auto translated=[&](const Json& values) {
        Names result;
        const auto& columns=labels["locales"];
        if (values.isArray() && columns.isArray() && values.array().size()==columns.array().size())
            for (std::size_t i=0;i<values.array().size();++i) {
                auto value=string(values.array()[i]);
                if (!value.empty()) result.emplace(string(columns.array()[i]),std::move(value));
            }
        return result;
    };
    if (labels["categories"].isObject())
        for (const auto& [id,row]:labels["categories"].object()) release.categories.emplace(id,translated(row));
    for (const auto& [id,row] : raw.object()) {
        Kind kind;
        kind.icon=picture(row["icon"]);
        if (id.empty() || kind.icon.url.empty()) continue;
        kind.subIcon=picture(row["subIcon"]);
        kind.bare = row["noFrame"].isBool() && row["noFrame"].boolean();
        kind.names=translated(labels["names"][id]);
        kind.category=string(row["category"]["sub"]);
        if (kind.category.empty() || kind.category.size()>64 || kind.category.find_first_not_of("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")!=std::string::npos) kind.category="other";
        release.kinds.emplace(id, std::move(kind));
    }
    require(!release.kinds.empty());
    std::set<std::string> ranked;
    if (labels["order"].isArray())
        for (const auto& item:labels["order"].array()) {
            auto key=string(item);
            if (release.kinds.contains(key) && ranked.insert(key).second) release.typeOrder.push_back(key);
        }
    for (const auto& [key,kind]:release.kinds)
        if (!ranked.contains(key)) release.typeOrder.push_back(key);
}
// OEMBehaviors tuple-v1. Decode into plane geometry once on the release
// worker. An invalid optional record cannot invalidate adjacent map points.
bool routeIndex(const Json& index) try {
    if (index["schemaVersion"].integer()!=6 || string(index["encoding"])!="tuple-v1") return false;
    const auto& layout=index["layout"];
    std::set<std::string> letters;
    for (auto key:{"relation","unlockGroup","trajectory","butterflyPath"})
        if (auto letter=string(layout["records"][key]);letter.empty() || !letters.insert(letter).second) return false;
    std::set<std::int64_t> modes;
    for (auto key:{"branch","collinear","multiline"}) {
        const auto& mode=layout["stageModes"][key];
        if (!mode.isNumber() || !modes.insert(mode.integer()).second) return false;
    }
    return true;
} catch (const std::invalid_argument&) { return false; }

// OEMBehaviorPath.spline: natural cubic for open trails, periodic cubic
// around a loop. Store the initial point followed by each cubic triple.
std::vector<design::Point> trail(const std::vector<design::Point>& points,bool closed) {
    using Point=design::Point;
    auto distinct=[](Point a,Point b){return std::hypot(a.x-b.x,a.y-b.y)>.01;};
    std::vector<Point> knots{points.front()};
    for (std::size_t i=1;i<points.size();++i) if (distinct(points[i],points[i-1])) knots.push_back(points[i]);
    if (closed && knots.size()>1 && !distinct(knots.front(),knots.back())) knots.pop_back();
    require(knots.size()>=2);
    const auto n=closed?knots.size():knots.size()-1;
    const auto controls=[&](auto axis) {
        const auto at=[&](std::size_t i){return knots[i%knots.size()].*axis;};
        std::vector<double> rhs(n),diagonal(n,4);
        for (std::size_t i=0;i<n;++i) rhs[i]=4*at(i)+2*at(i+1);
        if (n==1) return std::vector<double>{(2*at(0)+at(1))/3};
        if (closed && n==2) return std::vector<double>{at(0),at(1)};
        if (!closed) {
            diagonal.front()=2; diagonal.back()=7;
            rhs.front()=at(0)+2*at(1); rhs.back()=8*at(n-1)+at(n);
        } else {
            diagonal.front()=8; diagonal.back()=4.25;
        }
        // Strict diagonal dominance keeps every pivot positive.
        const auto solve=[&](std::vector<double> b) {
            auto d=diagonal;
            for (std::size_t i=1;i<n;++i) {
                const auto factor=(!closed && i==n-1?2.:1.)/d[i-1];
                d[i]-=factor; b[i]-=factor*b[i-1];
            }
            b.back()/=d.back();
            for (auto i=n-1;i>0;--i) b[i-1]=(b[i-1]-b[i])/d[i-1];
            return b;
        };
        auto x=solve(std::move(rhs));
        if (closed) {
            std::vector<double> u(n);
            u.front()=-4; u.back()=1;
            auto z=solve(std::move(u));
            const auto factor=(x.front()-.25*x.back())/(1+z.front()-.25*z.back());
            for (std::size_t i=0;i<n;++i) x[i]-=factor*z[i];
        }
        return x;
    };
    const auto x=controls(&Point::x), y=controls(&Point::y);
    std::vector<Point> path{knots.front()};
    path.reserve(1+n*3);
    for (std::size_t i=0;i<n;++i) {
        const auto j=(i+1)%n;
        const auto end=knots[(i+1)%knots.size()];
        path.push_back({x[i],y[i]});
        path.push_back((closed || j)?Point{2*end.x-x[j],2*end.y-y[j]}:Point{(end.x+x[i])/2,(end.y+y[i])/2});
        path.push_back(end);
    }
    return path;
}
void routes(Region& region,const hud_oem_region_t& spec,const Json& rows,const Json& layout) {
    if (!rows.isArray()) return;
    using Style=OEMRoute::Style;
    using Point=design::Point;
    const auto scale=std::exp2(double(spec.native_zoom));
    const auto bounds=spec.bounds;
    const auto position=[&](const Json& v) {
        require(v.isArray() && v.array().size()==2 && v.array()[0].isNumber() && v.array()[1].isNumber());
        Point p{v.array()[1].number()*scale,-v.array()[0].number()*scale};
        require(p.x>=bounds.x && p.y>=bounds.y && p.x<bounds.x+bounds.width && p.y<bounds.y+bounds.height);
        return p;
    };
    const auto line=[&](const Json& values,std::size_t minimum) {
        require(values.isArray() && values.array().size()>=minimum && values.array().size()<=4096);
        std::vector<Point> result;
        result.reserve(values.array().size());
        for (const auto& v:values.array()) result.push_back(position(v));
        return result;
    };
    const auto id=[](const Json& value) {
        auto key=string(value);
        if (value.isNumber() && value.integer()>=0) key=std::to_string(value.integer());
        require(!key.empty() && key.size()<=32);
        return key;
    };
    const auto& kinds=layout["records"];
    const auto& modes=layout["stageModes"];
    for (const auto& row:rows.array()) try {
        require(row.isArray() && row.array().size()>=4);
        const auto& tuple=row.array();
        auto tag=string(tuple[0]);
        OEMRoute route;
        route.anchor=id(tuple[1]);
        if (tag==string(kinds["relation"])) {
            require(tuple.size()>=5);
            route.target=id(tuple[2]);
            route.lines.push_back({Style::relation,{position(tuple[3]),position(tuple[4])}});
        } else if (tag==string(kinds["unlockGroup"])) {
            const auto at=position(tuple[2]);
            const auto helpers=line(tuple[3],3);
            require(helpers.size()==3);
            for (auto helper:helpers) route.lines.push_back({Style::unlock,{at,helper}});
        } else if (tag==string(kinds["trajectory"])) {
            require(tuple[3].isBool());
            route.lines.push_back({Style::trail,trail(line(tuple[2],2),tuple[3].boolean())});
        } else if (tag==string(kinds["butterflyPath"])) {
            require(tuple.size()>=5 && tuple[4].isArray() && tuple[4].array().size()<=64);
            auto at=position(tuple[2]);
            const auto connect=[&](Point to) {
                if (std::hypot(at.x-to.x,at.y-to.y)>.01*scale)
                    route.lines.push_back({Style::butterfly,{at,to}});
                at=to;
            };
            const auto members=[&](std::vector<Point> points) {
                connect(points.front());
                at=points.back();
                route.lines.push_back({Style::branch,std::move(points)});
            };
            for (const auto& stage:tuple[4].array()) {
                require(stage.isArray() && stage.array().size()>=2 && stage.array()[0].isNumber());
                const auto mode=stage.array()[0].integer();
                const auto& values=stage.array()[1];
                if (mode==modes["branch"].integer()) {
                    require(stage.array().size()>=3);
                    connect(position(stage.array()[2]));
                    for (auto end:line(values,1)) route.lines.push_back({Style::branch,{at,end},true});
                } else if (mode==modes["collinear"].integer()) {
                    members(line(values,1));
                } else {
                    require(mode==modes["multiline"].integer() && values.isArray() &&
                            values.array().size()>=2 && values.array().size()<=256);
                    for (const auto& path:values.array()) members(line(path,2));
                }
            }
            if (!tuple[3].isNull()) connect(position(tuple[3]));
        }
        if (!route.lines.empty()) region.routes.push_back(std::move(route));
    } catch (const std::runtime_error&) { continue; }
      catch (const std::invalid_argument&) { continue; }
}
struct Points {
    hud_oem_points_t value{};
    ~Points() { hud_oem_points_free(&value); }
};
void projectPoints(Release& release, std::size_t region, const std::vector<hud_oem_point_file_t>& files) {
    if (files.empty()) return;
    Points decoded;
    require(hud_oem_points_decode(files.data(), files.size(), &decoded.value) == HUD_STATUS_OK);
    auto& rows = release.regions[region].points;
    std::vector<hud_oem_projection_t> input;
    for (std::size_t i = 0; i < decoded.value.len; ++i) {
        const auto& p = decoded.value.points[i];
        auto kind = text(p.kind);
        if (!release.kinds.contains(kind)) continue;
        auto floor = p.tier == 0 ? "M" : (p.tier < 0 ? "B" : "L") + std::to_string(std::abs(p.tier));
        rows.push_back({text(p.id),std::move(kind),text(p.subregion),std::move(floor),p.position,{},{},
                        p.has_height?std::optional<float>(float(p.height)):std::nullopt,p.tier});
        input.push_back({region, p.subregion, {}, {}, p.position, HUD_OEM_MAP_TO_PLANE});
    }
    if (rows.empty()) return;
    std::vector<hud_oem_position_t> projected(rows.size());
    require(hud_oem_project(&release.source, input.data(), rows.size(), projected.data()) == HUD_STATUS_OK);
    for (std::size_t i = 0; i < rows.size(); ++i) rows[i].plane = projected[i].position;
    // The same channel coordinates feed both views. Resolve subregion
    // transforms here while the Rust point file still owns its string views.
    for (auto& request:input) request.space=HUD_OEM_MAP_TO_GAME;
    require(hud_oem_project(&release.source,input.data(),rows.size(),projected.data())==HUD_STATUS_OK);
    for (std::size_t i=0;i<rows.size();++i) rows[i].game=projected[i].position;
}
bool acceptTables(Release& release, const std::string& tables) {
    if (tables.empty() || hud_oem_satellite_replace(&release.source, bytes(tables), tables.size()) != HUD_STATUS_OK)
        return false;
    release.tables = tables;
    return true;
}
}

std::string localizedName(const Names& names, core::Language language, std::string_view fallback) {
    auto column = static_cast<std::size_t>(language);
    if (column && column <= std::size(locales)) {
        auto found = names.find(locales[column-1]);
        if (found != names.end()) return found->second;
    }
    auto en = names.find("en-US");
    return en != names.end() ? en->second : std::string(fallback);
}

// OEMSatellite.entry and tables: read only the deployment identifier and the
// literal coverage data. No script is run. Rust validates the sparse rows and
// refuses a replacement that drops a previously available region or zoom.
std::string entryScript(std::string_view input) {
    std::string result;
    for (;;) {
        auto start = input.find(site::entryPrefix);
        if (start == input.npos) break;
        // Atlos deploys a stylesheet with the same index- prefix. Only
        // consider a full, valid script URL, as OEMSatellite.entry does.
        input.remove_prefix(start);
        const auto suffix=input.substr(site::entryPrefix.size());
        const auto end=suffix.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-");
        if (end==suffix.npos) break;
        if (!suffix.substr(end).starts_with(".js") || end==0 || end>64) {
            input=suffix;
            continue;
        }
        auto address=input.substr(0,site::entryPrefix.size()+end+3);
        if (!site::allowed(address) || (!result.empty() && result != address)) return {};
        result = address;
        input.remove_prefix(address.size());
    }
    return result;
}
std::string satelliteTables(std::string_view script) {
    constexpr std::string_view versionsKey = "satellite:{", parse = "JSON.parse('";
    auto start = script.find(versionsKey);
    if (start == script.npos) return {};
    auto field = script.substr(start + versionsKey.size());
    auto end = field.find('}');
    if (end == field.npos || end > pageLimit) return {};
    field = field.substr(0, end);
    Names versions;
    while (!field.empty()) {
        auto comma = field.find(',');
        auto item = field.substr(0, comma);
        auto separator = item.find(":\"");
        if (!separator || separator == item.npos || item.size() < separator + 4 || !item.ends_with('"')) return {};
        if (!versions.emplace(item.substr(0, separator), item.substr(separator+2, item.size()-separator-3)).second) return {};
        field.remove_prefix(comma == field.npos ? field.size() : comma+1);
    }
    Json::Object tables;
    while ((start = script.find(parse)) != script.npos) {
        script.remove_prefix(start + parse.size());
        end = script.find('\'');
        if (end == script.npos) break;
        auto body = script.substr(0, end);
        script.remove_prefix(end + 1);
        if (body.size() > pageLimit || body.find("\"night\":{") == body.npos) continue;
        Json coverage;
        try { coverage = Json::parse(body, pageLimit); } catch (...) { continue; }
        if (!coverage.isObject() || coverage.object().size() != versions.size()
            || !std::all_of(versions.begin(), versions.end(), [&](const auto& entry){ return coverage.contains(entry.first); })) continue;
        if (!tables.empty()) return {};
        for (const auto& [id,levels] : coverage.object()) {
            if (!levels.isObject()) return {};
            if (std::none_of(levels.object().begin(), levels.object().end(), [](const auto& level){return level.second.contains("night");})) continue;
            Json::Object zooms;
            for (const auto& [zoom, variants] : levels.object()) {
                if (!variants["light"].isObject() || variants["light"] != variants["night"]) return {};
                zooms.emplace(zoom, Json::Object{{"M", variants["light"]}});
            }
            tables.emplace(id, Json::Object{{"version",versions.at(id)},{"coverage",std::move(zooms)}});
        }
    }
    return tables.empty() ? std::string{} : Json(std::move(tables)).encode(pageLimit);
}

std::string read(const fs::path& file, std::size_t limit) {
    if (!file.is_absolute()) return {};
    try {
        auto data = io::readFile(file, limit);
        if (data) return std::move(*data);
    } catch (...) {}
    return {};
}

Store::Store(fs::path directory, fs::path cache, bool canFetch, Download download)
    : resources(std::move(directory)), online(canFetch), cache_(std::move(cache)), download_(std::move(download)) {}

std::string Store::cached(const std::string& key, std::size_t limit) const {
    return cache_.empty() ? std::string{} : read(cache_ / key, limit);
}
bool Store::due(const std::string& key) const {
    if (cache_.empty()) return true;
    std::error_code ec;
    const auto date = fs::last_write_time(cache_ / key,ec);
    if (ec) return true;
    auto age = fs::file_time_type::clock::now() - date;
    return age < std::chrono::hours(0) || age >= std::chrono::hours(24);
}
void Store::trim() {
    // Restrict eviction to our content-addressed files. Keep the last
    // successful channel pointer and the satellite metadata independently.
    io::validateRoot(cache_);
    struct Entry { fs::path file; fs::file_time_type date; std::uintmax_t size; };
    // JSON has its own reserve. Downloading a large number of tiles must
    // never force the next offline open to fall back to the bundled release.
    struct Group { std::vector<Entry> files; std::uintmax_t size{}; };
    Group images, data, models;
    for (const auto& item : fs::directory_iterator(cache_)) {
        auto file = item.path();
        const bool catalog = file.extension()==".json";
        const bool model = file.extension()==".layer";
        if ((!catalog && !model && file.extension()!=".bin") || file.stem().native().size() != 64
            || file.stem().string().find_first_not_of("abcdef0123456789") != std::string::npos) continue;
        io::validateDataFile(file);
        auto& group = catalog ? data : model ? models : images;
        group.files.push_back({file,item.last_write_time(),item.file_size()});
        group.size += group.files.back().size;
    }
    auto evict=[](Group& group,std::uintmax_t limit) {
        if (group.size<=limit) return;
        std::sort(group.files.begin(),group.files.end(),[](const auto& a,const auto& b){return a.date<b.date;});
        for (const auto& entry : group.files) {
            if (group.size<=limit*9/10) break;
            std::error_code ec;
            if (fs::remove(entry.file,ec)) {
                group.size-=entry.size;
                auto lock=entry.file;
                lock+=".lock";
                fs::remove(lock,ec);
            }
        }
    };
    evict(images,diskLimit-reserve);
    evict(data,reserve);
    evict(models,96u<<20);
}
void Store::save(const std::string& key, const std::string& body, std::size_t limit) {
    if (!online || cache_.empty() || body.empty() || body.size() > limit) return;
    std::lock_guard guard(writing_);
    try {
        auto file = cache_ / key;
        io::validateRoot(cache_);
        io::replaceFile(file, io::readFile(file,limit), body, limit);
        if (key=="channel.json" || key.ends_with(".layer") || bytesWritten_ == 0 || bytesWritten_ + body.size() >= reserve) {
            trim();
            bytesWritten_ = 1;
        } else bytesWritten_ += body.size();
    } catch (...) {
        // Read-only or full cache: the verified in-memory result remains usable.
    }
}
std::string Store::asset(const hud_oem_asset_t& asset, bool fetch, std::stop_token stop) {
    auto hash = text(asset.sha256);
    auto url = urlFor(text(asset.path));
    if (hash.size()!=64 || hash.find_first_not_of("0123456789abcdef")!=hash.npos ||
        !asset.bytes || asset.bytes>jsonLimit || !site::allowed(url)) return {};
    auto valid = [&](const auto& data){return data.size()==asset.bytes && Sha256::hex(data)==hash;};
    auto body = read(resources/"data"/(hash+".json"),asset.bytes);
    if (valid(body)) return body;
    auto key = hash + ".json";
    body = cached(key,asset.bytes);
    if (valid(body)) return body;
    if (!fetch || !online || stop.stop_requested()) return {};
    body = download_(url,asset.bytes,stop);
    if (!valid(body)) return {};
    save(key,body,jsonLimit);
    return body;
}

std::shared_ptr<Release> Store::load(std::string channel, bool fetch, std::stop_token stop) {
    if (channel.empty()) return {};
    auto result = std::make_shared<Release>();
    auto& source = result->source;
    result->channel = std::move(channel);
    auto& pointer = result->channel;
    require(hud_oem_source_decode(bytes(pointer),pointer.size(),&source)==HUD_STATUS_OK);
    std::string manifest;
    if (!source.region_count) {
        manifest = asset(source.asset,fetch,stop);
        hud_oem_source_free(&source);
        require(!manifest.empty() && hud_oem_source_decode(bytes(manifest),manifest.size(),&source)==HUD_STATUS_OK);
    }
    require(source.region_count && source.region_count <= 64);
    const auto raw = Json::parse(manifest.empty() ? pointer : manifest,jsonLimit);
    result->generatedAt = string(raw["generatedAt"]);
    const auto labelData = read(resources/"OEMTypeNames.json",jsonLimit);
    types(*result,Json::parse(asset(source.asset,fetch,stop),jsonLimit),
          labelData.empty() ? Json{} : Json::parse(labelData,jsonLimit));
    // A release may omit an overlay. A referenced overlay that failed to load
    // leaves the map usable offline, but must be retried on the next check.
    std::size_t overlayBudget = jsonLimit;
    auto overlay = [&](const Json& file, bool labels=false) -> Json {
        if (file.isNull()) return {};
        try {
            auto size=file["bytes"].integer();
            require(!stop.stop_requested() && size>0 && static_cast<std::size_t>(size)<=overlayBudget);
            overlayBudget-=static_cast<std::size_t>(size);
            auto path=string(file["path"]), hash=string(file["sha256"]);
            auto payload=asset({{bytes(path),path.size()},{bytes(hash),hash.size()},static_cast<std::size_t>(size)},fetch,stop);
            auto decoded=Json::parse(payload,jsonLimit);
            require(labels ? decoded.isArray() : decoded.isObject());
            return decoded;
        } catch (...) {
            result->overlaysComplete=false;
            return {};
        }
    };
    const auto& behavior=raw["behaviors"];
    const bool hasRoutes=routeIndex(behavior);
    if (hasRoutes) {
        Kind bubble;
        bubble.icon=picture(behavior["unlockIcon"]);
        if (!bubble.icon.url.empty()) result->kinds.emplace("@unlock",std::move(bubble));
    }
    Places places;
    for (auto locale : locales) places.emplace(locale,overlay(raw["locales"][locale]));
    result->regions.resize(source.region_count);
    std::size_t remaining = jsonLimit;
    for (std::size_t i=0; i<source.region_count; ++i) {
        const auto& spec = source.regions[i];
        const auto& rows = raw["regions"].array();
        const auto id = text(spec.id);
        auto match = std::find_if(rows.begin(),rows.end(),[&](const auto& r){return string(r["id"])==id;});
        require(match!=rows.end() && spec.point_count <= 256);
        auto& region=result->regions[i];
        regionInfo(region,*match,spec);
        placeLabels(region,overlay((*match)["labels"],true),id,places);
        borders(region,overlay((*match)["boundaries"]));
        std::vector<std::string> names, payloads;
        names.reserve(spec.point_count);
        payloads.reserve(spec.point_count);
        std::vector<hud_oem_point_file_t> files;
        for (std::size_t j=0; j<spec.point_count; ++j) {
            auto& item = spec.points[j];
            require(!stop.stop_requested() && item.bytes<=remaining);
            remaining-=item.bytes;
            auto path = text(item.path);
            auto base = path.substr(path.rfind('/')+1);
            auto& area = names.emplace_back(base.substr(0,base.rfind('.')));
            auto& body = payloads.emplace_back(asset(item,fetch,stop));
            require(!body.empty());
            files.push_back({{bytes(area),area.size()},bytes(body),body.size()});
            if (hasRoutes && behavior["files"].contains(area))
                routes(region,spec,overlay(behavior["files"][area],true),behavior["layout"]);
        }
        projectPoints(*result,i,files);
    }
    try {
        // Only the bundled release predating the SDK catalog uses the separate index.
        if (raw.contains("layers")) result->layers=layerCatalog(raw["layers"]);
        else if (string(raw["releaseId"])=="atlos-fece3f7")
            result->layers=layerCatalog(Json::parse(read(resources/"Atlos"/"layers.json",channelLimit)));
    } catch (...) {} // A malformed catalog disables 3D without affecting the 2D release.
    result->bundledScript = entryScript(read(resources/"Atlos"/"sources.json",pageLimit));
    result->script = result->bundledScript;
    acceptTables(*result,read(resources/"Atlos"/"satellite.json",pageLimit));
    auto saved = cached("satellite.json",pageLimit);
    if (!saved.empty()) {
        try {
            const auto record = Json::parse(saved,pageLimit);
            auto script = string(record["script"]);
            if (string(record["bundled"]) == result->bundledScript && !script.empty()
                && entryScript(script)==script && acceptTables(*result,record["tables"].encode(pageLimit)))
                result->script = std::move(script);
        } catch (...) {}
    }
    return result;
}

std::shared_ptr<const Release> Store::open() {
    auto shipped = read(resources/"channel.json",channelLimit);
    std::shared_ptr<Release> saved;
    try { saved = load(cached("channel.json",channelLimit),false,{}); } catch (...) {}
    if (!saved) return load(std::move(shipped),false,{});
    if (saved->channel==shipped || shipped.empty()) return saved;
    // OEM publishes fixed-width UTC timestamps with milliseconds. Prefer a
    // newer snapshot installed by an app update, as OEMLoader.currentRecord.
    try {
        auto bundled = load(std::move(shipped),false,{});
        const auto& a=bundled->generatedAt;
        const auto& b=saved->generatedAt;
        if (a.size()==24 && b.size()==24 && a.back()=='Z' && b.back()=='Z' && a>b) return bundled;
    } catch (...) {}
    return saved;
}

std::shared_ptr<const Release> Store::update(const std::shared_ptr<const Release>& current, std::stop_token stop) {
    if (!online) return current;
    std::shared_ptr<Release> changed;
    if (!current || due("channel.json") || current->channel!=cached("channel.json",channelLimit)) {
        try {
            auto channel = download_(std::string(site::dataHost)+"channels/stable.json",channelLimit,stop);
            if (!channel.empty() && !stop.stop_requested()) {
                bool unchanged=current && current->overlaysComplete && current->channel==channel;
                if (!unchanged) {
                    auto candidate=load(channel,true,stop);
                    if (stop.stop_requested()) return current;
                    if (candidate->overlaysComplete || !current) changed=std::move(candidate);
                }
                if (unchanged || (changed && changed->overlaysComplete)) save("channel.json",channel,channelLimit);
            }
        } catch (...) {}
    }
    auto latest = changed ? changed : current;
    if (latest && !latest->bundledScript.empty() && due("satellite.json") && !stop.stop_requested()) {
        try {
            auto entry = entryScript(download_(site::homepage,pageLimit,stop));
            if (entry.empty()) return latest;
            if (entry!=latest->script) {
                auto tables = satelliteTables(download_(entry,scriptLimit,stop));
                if (tables.empty()) return latest;
                // Never change the Rust object currently borrowed by the UI.
                auto next = changed ? changed : load(latest->channel,false,stop);
                if (!next || (!next->overlaysComplete && latest->overlaysComplete) || !acceptTables(*next,tables)) return latest;
                next->script = std::move(entry);
                latest = std::move(next);
            }
            Json record(Json::Object{{"script",latest->script},{"bundled",latest->bundledScript},
                                     {"tables",Json::parse(latest->tables,pageLimit)}});
            save("satellite.json",record.encode(pageLimit),pageLimit);
        } catch (...) {}
    }
    return latest;
}
}
