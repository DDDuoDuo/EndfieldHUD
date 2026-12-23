#include "modules/operation_canvas.hpp"
#include "modules/map_state.hpp"
#include "native/layer_image_source.hpp"
#include <algorithm>
#include <cmath>

namespace endfield::modules {
namespace d = design;
namespace {
constexpr d::Point center = d::centreBackdropCentre;
constexpr double radius = d::centreBackdropRadius, side = radius * 2;
constexpr d::Rect disc{center.x-radius, center.y-radius, side, side};
constexpr hud_terra_camera_t overview{{600, 800}, .62, 0};
hud_point_t local(d::Point p) { return {p.x-disc.x, p.y-disc.y}; }

hud_point_t world(const OperationState& state, const OperationState::Json& op) {
    const auto& point = op["position"];
    const auto size = state.map().world_size;
    return {point["x"].number()*size.width, point["y"].number()*size.height};
}

// TerraEmblems carries cropped 8-bit alpha masks. Paint the two hard
// silhouettes into the existing relief image so dragging a map never has to
// allocate a separate native texture per sector.
void emblems(std::vector<std::uint8_t>& pixels, unsigned n, const OperationState& state, hud_terra_camera_t camera) {
    const auto& atlas = state.resources().surface.emblems;
    const auto entries = std::span(atlas.emblems, atlas.emblems_len);
    const auto scale = n/side;
    for (std::size_t i=0; i<state.map().sectors_len; ++i) {
        hud_terra_projection_t p{};
        if (hud_terra_project(camera, &state.sector(i).label, 1, &p)!=HUD_STATUS_OK || p.depth_scale<=0) continue;
        if (p.point.y+disc.y<d::metric::headerHeight+16 || std::hypot(p.point.x-radius,p.point.y-radius)>MapSurfaceGeometry::radius) continue;
        const auto id = state.sectorID(i);
        const auto match = std::find_if(entries.begin(), entries.end(), [&](const auto& entry) {
            return std::string_view(reinterpret_cast<const char*>(entry.id.data),entry.id.len)==id;
        });
        if (match==entries.end()) continue;
        const auto& mask=*match;
        const bool held = !state.heldMask() || state.progress(i).held;
        const auto length = int(std::round((held ? 54 : 38)*std::clamp(camera.zoom*p.depth_scale,.5,1.)*scale));
        const int left=int(std::round(p.point.x*scale))-length/2;
        const int top=int(std::round((p.point.y-16)*scale))-length;
        for (const int offset : {std::max(1,length/12),0}) {
            for (int y=0; y<length; ++y) {
                const int srcY = y*mask.side/length-mask.y, dstY=top+y+offset;
                if (srcY<0 || srcY>=mask.height || dstY<0 || dstY>=int(n)) continue;
                for (int x=0; x<length; ++x) {
                    const int srcX=x*mask.side/length-mask.x, dstX=left+x-offset;
                    if (srcX<0 || srcX>=mask.width || dstX<0 || dstX>=int(n)) continue;
                    const auto a=mask.mask[srcY*mask.width+srcX];
                    const int ink=offset ? 0 : held ? 255 : 170;
                    auto dst=&pixels[4*(dstY*int(n)+dstX)];
                    for (int c=0;c<3;++c) dst[c]=std::uint8_t((ink*a+dst[c]*(255-a))/255);
                }
            }
        }
    }
}

// Projection is linear along each scanline. Ask Rust for both endpoints
// per row, including the inverse country enlargement, then sample the
// decoded relief and fog at the same world points used by sector picking.
std::vector<std::uint8_t> raster(const OperationState& state, hud_terra_camera_t camera,
                                std::optional<std::size_t> country, bool fogEnabled, unsigned n) {
    std::vector<hud_point_t> ends(n*2), rows(n*2);
    const double step = side/n;
    for (unsigned y=0; y<n; ++y) {
        ends[2*y] = {.5*step, (y+.5)*step};
        ends[2*y+1] = {side-.5*step, (y+.5)*step};
    }
    if (hud_terra_unproject(camera, ends.data(), ends.size(), rows.data()) != HUD_STATUS_OK) return {};
    if (country) {
        if (hud_terra_country_points(state.view(), *country, rows.data(), rows.size(), 1, ends.data()) != HUD_STATUS_OK) return {};
        rows.swap(ends);
    }
    const auto& relief = state.resources().relief;
    const auto& surface = state.resources().surface;
    const auto& grid = surface.hover;
    const auto& fog = surface.fog;
    const auto size = state.map().world_size;
    const bool started = state.heldMask() != 0;
    std::vector<std::uint8_t> out(n*n*4);
    for (unsigned y=0; y<n; ++y) {
        const auto a = rows[2*y], b = rows[2*y+1];
        if (!std::isfinite(a.y) || !std::isfinite(a.x) || !std::isfinite(b.x)) continue;
        const double dx = (b.x-a.x)/(n-1), py = (y+.5)*step-radius;
        const double scrim = std::clamp((py+center.y-d::metric::headerHeight+60)/86., .3, 1.);
        for (unsigned x=0; x<n; ++x) {
            const double px = (x+.5)*step-radius, r2 = px*px+py*py;
            if (r2 >= radius*radius) continue;
            const double u = a.x+dx*x, v = a.y;
            double shade = 27, tint{};
            hud_colour_t color{};
            if (u>=0 && u<size.width && v>=0 && v<size.height) {
                if (!relief.rgba.empty()) {
                    const auto rx = std::min(relief.width-1,unsigned(u*relief.width/size.width));
                    const auto ry = std::min(relief.height-1,unsigned(v*relief.height/size.height));
                    const auto src = &relief.rgba[4*(ry*relief.width+rx)];
                    shade = 22 + .13*src[0] + .32*src[1] + .05*src[2];
                }
                const auto i = unsigned(u/grid.step), j = unsigned(v/grid.step);
                if (i < grid.columns && j < grid.rows) {
                    const auto cell = j*grid.columns+i;
                    const auto owner = grid.owners[cell];
                    if (owner < state.map().sectors_len) {
                        const bool held = state.progress(owner).held;
                        const bool border = (i && grid.owners[cell-1] != owner) ||
                                            (j && grid.owners[cell-grid.columns] != owner);
                        color = state.sector(owner).colour;
                        tint = held || !started ? .50 : .28;
                        if (started && !held && fogEnabled) {
                            const auto fx = (u-fog.origin.x)/fog.step, fy = (v-fog.origin.y)/fog.step;
                            if (fx>=0 && fy>=0 && fx<fog.width && fy<fog.height) {
                                const auto k = unsigned(fy)*fog.width+unsigned(fx);
                                shade = .35*shade+fog.noise[k]*.17+fog.light[k]*.15+fog.fine[k]*.08;
                            }
                        }
                        if (border) { shade += held ? 93 : 55; tint *= .6; }
                        if (country && owner != *country) { shade *= .38; tint *= .25; }
                    } else shade *= .49;
                }
            }
            auto* dst = &out[4*(y*n+x)];
            const auto channel = [&](double c) {
                return static_cast<std::uint8_t>(std::min(255., (shade*(1-tint)+c*tint)*scrim));
            };
            dst[0] = channel(color.red); dst[1] = channel(color.green); dst[2] = channel(color.blue);
            // HUDCentreBackdrop's radial opacity stops.
            const double t = std::sqrt(r2)/radius;
            const double alpha = t<.52 ? 1 : t<.74 ? 1-.45*(t-.52)/.22 : .55*(1-t)/.26;
            dst[3] = static_cast<std::uint8_t>(255*alpha);
        }
    }
    if (!country) emblems(out,n,state,camera);
    return out;
}
} // namespace

void OperationCanvas::frame() {
    if (!country_) {
        camera_ = overview;
        const auto& home = state_->progress()["home"];
        if (home.isString()) if (const auto i = state_->sectorIndex(home.string()))
            hud_terra_framing(state_->view(), *i, &camera_);
        const auto initial = camera_;
        hud_terra_constrain(state_->view(), initial, nullptr, nullptr, &camera_);
        return;
    }
    std::vector<hud_point_t> points;
    for (const auto& a : state_->assignments()) if (a["sector"].string() == state_->sectorID(*country_))
        for (const auto& op : a["operations"].array()) points.push_back(world(*state_, op));
    hud_terra_country_framing(state_->view(), *country_, points.data(), points.size(), &camera_, &limit_);
    if (assignment_) {
        points.clear();
        for (const auto& op : assignment()["operations"].array()) points.push_back(world(*state_, op));
        hud_terra_assignment_framing(state_->view(), *country_, points.data(), points.size(), &camera_);
    }
}

void OperationCanvas::buildSurface(d::Page& page) {
    auto& surface = page.makeLayer("operation.surface");
    surface.setFrame(disc);
    surface_ = &surface;
    page.layer().add(surface);
    route_ = nullptr;
    if (assignment_) {
        route_ = &page.makeLayer("operation.route");
        route_->setFrame(disc);
        page.layer().add(*route_);
    }
    markers_.clear();
    const auto marker = [&](std::size_t index, hud_point_t point, std::string name, bool active) {
        const auto id = "operation.marker." + std::to_string(index);
        if (country_) {
            const auto stored = point;
            if (hud_terra_country_points(state_->view(), *country_, &stored, 1, 0, &point)!=HUD_STATUS_OK) return;
        }
        auto& plate = page.makeLayer(id);
        auto style = d::type::chip().sized(country_ ? 12. : 10.).colored(active ? env().palette.yellow() : d::fixed::onDarkTag);
        auto& label = d::makeText(page.builder(), id+".label", name, style, {0, 2, 100, 14}, d::TextAlignment::center);
        const auto width = std::clamp(std::ceil(d::preferredWidth(d::textOf(label), env().text))+10, 36., 128.);
        d::setLine(label, {0,2,width,14});
        plate.setFrame({0,0,width,18});
        plate.setContent(d::solid(id+".plate", {0,0,width,18}, d::black(.72)));
        plate.add(label);
        page.layer().add(plate);
        markers_.push_back({index,point,&plate,std::move(name)});
    };
    if (!country_) {
        for (std::size_t i=0; i<state_->map().sectors_len; ++i) {
            const auto progress = state_->progress(i);
            marker(i, state_->sector(i).label, sectorName(i), unlocking_ ? progress.can_unlock : progress.held);
        }
    } else if (assignment_) {
        const auto& ops = assignment()["operations"].array();
        const auto& rows = state_->score(*assignment_)["rows"].array();
        for (std::size_t i=0; i<ops.size(); ++i)
            marker(i, world(*state_,ops[i]), rows[i]["label"].string(), operation_ == i);
    } else {
        const auto& assignments = state_->assignments();
        for (std::size_t i=0; i<assignments.size(); ++i) {
            const auto& a = assignments[i];
            if (a["sector"].string()==state_->sectorID(*country_))
                marker(i, world(*state_,a["operations"].array().front()), env().recordingMode ? "••" : a["code"].string(), true);
        }
    }
    struct Tool { const char* id; std::string label; d::Icon icon; double adjustment; };
    const Tool tools[] = {
        {"operation.zoomIn", text("Zoom in","放大"), d::Icon::plus, 1.5},
        {"operation.zoomOut", text("Zoom out","缩小"), d::Icon::minus, 1/1.5},
        {"operation.reset", text("Reset view","重置视图"), d::Icon::reset, 0}
    };
    double y = center.y-60;
    for (const auto& item : tools) {
        auto& control = page.make<d::IconButton>(item.id,item.label,item.icon,d::IconButton::Style::dark);
        control.layer().setPosition({15,y});
        y += 34;
        control.onActivate = [this,factor=item.adjustment] {
            if (factor) zoom(center,factor);
            else { frame(); drawSurface(); }
        };
        page.layer().add(control.layer()); page.add(control);
    }
    zoomText_ = &d::makeText(page.builder(), "operation.zoom", "", d::type::chip().colored(env().palette.yellow()),
                             {-9,y-6,48,15},d::TextAlignment::center);
    page.layer().add(*zoomText_);
    drawSurface();
}

void OperationCanvas::drawSurface() {
    if (options_.images) {
        const unsigned n = drag_ && drag_->moved ? 430 : 860;
        const RasterKey key{camera_.center.x,camera_.center.y,camera_.zoom,country_,heldMask(),n,showFog_};
        if (painted_!=key || !options_.images->acquire("operation.terra",revision_)) {
            const auto pixels = raster(*state_, camera_, country_, showFog_, n);
            if (pixels.empty()) return;
            options_.images->publish("operation.terra", ++revision_, n,n,pixels);
            painted_=key;
        }
        surface_->setContent(d::image("operation.terra", {0,0,side,side},
            {d::ImageSource::Kind::memory,"operation.terra",{},revision_},"resize"));
    }
    d::editText(*zoomText_, [this](d::TextBlock& b){ b.setText(std::to_string(std::lround(camera_.zoom*100))+"%"); });
    labels_.clear(); pins_.clear();
    for (auto& marker : markers_) {
        hud_terra_projection_t projected{};
        hud_terra_project(camera_, &marker.world, 1, &projected);
        const auto p = projected.point;
        auto& layer = *marker.layer;
        const auto width = layer.frame().width;
        const auto box = d::Point{disc.x+p.x,disc.y+p.y};
        layer.setHidden(projected.depth_scale<=0 || !terrain(box) || box.y<d::metric::headerHeight+16);
        layer.setOrigin({box.x-width/2,box.y-(country_ ? 9 : 18)});
        if (country_) pins_.push_back({marker.world, 12, {-width/2,-9,width,18}});
        else if (!layer.hidden()) {
            const double scale = std::clamp(camera_.zoom,.3,3.4)*projected.depth_scale;
            labels_.push_back({marker.index,marker.world,{width/scale,18/scale}});
        }
    }
    if (route_) {
        const auto& rows=state_->score(*assignment_)["rows"].array();
        d::PathBuilder path;
        bool visible=false;
        const auto point = [&](std::size_t i) {
            const auto r = markers_[i].layer->frame();
            return d::Point{r.x+r.width/2-disc.x,r.y+r.height/2-disc.y};
        };
        for (std::size_t i=0; i<markers_.size(); ++i) {
            const auto& previous = rows[markers_[i].index]["predecessor"];
            if (previous.isNull() || markers_[i].layer->hidden()) continue;
            const auto before = std::size_t(previous.integer());
            if (before>=markers_.size() || markers_[before].layer->hidden()) continue;
            path.move(point(before)).line(point(i));
            visible=true;
        }
        route_->setHidden(!visible);
        if (visible) {
            d::StrokeStyle stroke;
            stroke.width=1.5; stroke.dash={3,2.5};
            route_->setContent(d::shape("operation.route.path",{0,0,side,side},path,{},env().palette.yellow(),stroke));
        }
    }
}

d::Rect OperationCanvas::hitBounds() const {
    constexpr double r = MapSurfaceGeometry::radius;
    return {center.x-r,center.y-r,2*r,2*r};
}

bool OperationCanvas::terrain(d::Point p) const {
    if (!state_ || edit_ != Edit::none || p.y < d::metric::headerHeight) return false;
    if (panel_.width && p.x>=panel_.x && p.x<panel_.x+panel_.width && p.y>=panel_.y && p.y<panel_.y+panel_.height) return false;
    return std::hypot(p.x-center.x,p.y-center.y) <= MapSurfaceGeometry::radius;
}

bool OperationCanvas::handlePointerDown(d::Point p, const d::PointerInput&) {
    if (!terrain(p)) return false;
    const auto start = local(p);
    hud_point_t at{};
    if (hud_terra_unproject(camera_, &start, 1, &at)!=HUD_STATUS_OK || !std::isfinite(at.x)) return false;
    drag_ = hud_terra_drag_t{start,at,camera_,0};
    return true;
}

void OperationCanvas::handlePointerDragged(d::Point p) {
    if (!drag_) return;
    hud_terra_camera_t next{};
    if (hud_terra_drag_step(state_->view(),camera_,limit(),local(p),&*drag_,&next)==HUD_STATUS_OK && drag_->moved) {
        camera_ = next;
        drawSurface();
    }
}

void OperationCanvas::handlePointerUp(d::Point p) {
    if (!drag_) return;
    const bool moved = drag_->moved;
    drag_.reset();
    if (moved) { drawSurface(); return; }
    if (!terrain(p)) return;
    std::size_t index{};
    if (!country_) {
        if (hud_terra_pick_sector(state_->view(), camera_, local(p), labels_.data(), labels_.size(), &index)==HUD_STATUS_OK &&
            index<state_->map().sectors_len) select(index);
    } else if (hud_terra_pick_pin(camera_,local(p),pins_.data(),pins_.size(),&index)==HUD_STATUS_OK &&
               index<markers_.size() && !markers_[index].layer->hidden()) select(markers_[index].index);
}

void OperationCanvas::zoom(d::Point p, double factor) {
    hud_terra_camera_t next{};
    if (factor>0 && hud_terra_zoom(state_->view(),camera_,limit(),local(p),factor,&next)==HUD_STATUS_OK) {
        camera_ = next;
        drawSurface();
    }
}

bool OperationCanvas::handleScroll(d::Point p, d::Point delta) {
    if (!terrain(p)) return false;
    hud_terra_gestures_t gesture{};
    if (hud_terra_gesture_factors(-delta.y/12,0,&gesture)==HUD_STATUS_OK) zoom(p,gesture.wheel_factor);
    return true;
}
bool OperationCanvas::handleMagnify(d::Point p, double amount) {
    if (!terrain(p)) return false;
    hud_terra_gestures_t gesture{};
    if (hud_terra_gesture_factors(0,amount,&gesture)==HUD_STATUS_OK) zoom(p,gesture.pinch_factor);
    return true;
}

bool OperationCanvas::handleKey(const d::KeyInput& k) {
    if (!state_ || edit_ != Edit::none || k.commandModifiers()) return false;
    hud_terra_gestures_t gesture{};
    if (hud_terra_gesture_factors(0,0,&gesture)!=HUD_STATUS_OK) return false;
    const auto step = gesture.key_pan_step;
    hud_point_t delta{};
    switch (k.virtualKey) {
    case d::key::left: delta.x = step; break;
    case d::key::right: delta.x = -step; break;
    case d::key::up: delta.y = step; break;
    case d::key::down: delta.y = -step; break;
    case 0xBB: case 0x6B: zoom(center,gesture.key_zoom_step); return true;
    case 0xBD: case 0x6D: zoom(center,1/gesture.key_zoom_step); return true;
    default: return false;
    }
    hud_terra_camera_t next{};
    if (hud_terra_pan(state_->view(),camera_,limit(),delta,&next)==HUD_STATUS_OK) { camera_=next; drawSurface(); }
    return true;
}

void OperationCanvas::accessibilityItems(std::vector<d::AccessibilityItem>& out) const {
    Canvas::accessibilityItems(out);
    if (!state_ || !isActive() || transitioning() || country_ || edit_ != Edit::none) return;
    for (const auto& marker : markers_) {
        if (marker.layer->hidden()) continue;
        d::AccessibilityItem item;
        item.id = "operation.sector:"+std::to_string(marker.index);
        item.label = marker.label;
        item.rect = marker.layer->frame();
        out.push_back(std::move(item));
    }
}
bool OperationCanvas::accessibilityAction(std::string_view id) {
    if (!state_ || !isActive() || transitioning() || country_ || edit_ != Edit::none) return false;
    for (const auto& marker : markers_) if (id=="operation.sector:"+std::to_string(marker.index)) {
        select(marker.index);
        return true;
    }
    return false;
}
} // namespace endfield::modules
