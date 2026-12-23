#include "modules/operation_canvas.hpp"
#include "modules/operation_names.hpp"
#include "core/data/data_store.hpp"
#include "modules/hud_design_format.hpp"
#include "modules/hud_design_badges.hpp"
#include <algorithm>
#include <cmath>

namespace endfield::modules {
namespace d = design;
namespace {
using Json = OperationState::Json;
using Button = d::Button;
using Icon = d::Icon;
} // namespace
CalendarDay OperationCanvas::due(const Json& a) {
    const auto& d = a["deadline"];
    return {int(d["year"].integer()),int(d["month"].integer()),int(d["day"].integer())};
}

OperationCanvas::OperationCanvas(d::Context& context, OperationOptions options)
    : Canvas(core::Module::map, context), options_(std::move(options)) {}

void OperationCanvas::didActivate() {
    if (state_ && state_->refreshDate()) rerender();
    wakeFocus(now());
}

void OperationCanvas::recordingModeChanged() {
    if (env().recordingMode) briefing_.reset();
    if (env().recordingMode && edit_!=Edit::none) {
        endEditing(false);
        draft_={};
        edit_=Edit::none;
    }
    Canvas::recordingModeChanged();
}

std::string OperationCanvas::sectorName(std::size_t index) const {
    return operationSectorName(state_->sectorID(index),env().language);
}

const Json& OperationCanvas::assignment() const { return state_->assignments().at(*assignment_); }
const Json& OperationCanvas::operation() const { return assignment()["operations"].array().at(*operation_); }

Json::Object OperationCanvas::command(std::string verb) const {
    Json::Object result{{"verb",std::move(verb)}};
    if (assignment_) result["assignment"] = assignment()["id"];
    if (operation_) result["operation"] = operation()["id"];
    return result;
}

bool OperationCanvas::apply(Json::Object change) {
    if (archiving_) return false;
    if (state_->apply(std::move(change))) {
        reconcileFocus();
        return true;
    }
    toast(Icon::warn, "Notice", "提示", state_->readOnly()
        ? text("Could not save changes", "无法保存更改") : text("Check your entry and try again", "请检查输入并重试"));
    return false;
}

void OperationCanvas::buildPage(d::Page& page) {
    header().setStaysOnDark(true);
    if (foldDeadline_) { folded_=true; foldDeadline_.reset(); }
    surface_ = clock_ = panelLayer_ = nullptr;
    location_={};
    list_=nullptr;
    rowDrag_.reset();
    grips_.clear(); rows_.clear(); draftFields_.clear();
    dropRings_.clear(); dropCorners_.clear();
    drag_.reset();
    markDrag_.reset();
    if (!state_) {
        try {
            state_ = std::make_unique<OperationState>(options_);
            frame(0);
        } catch (const std::exception&) {
            header().configure({"OPERATION",text("TERRA","泰拉")}, "MOD-13", title("Operation","作战"), "", false);
            page.layer().add(d::makeText(page.builder(),"map.error", text("Unable to load the map or assignments","无法加载地图或委托"),
                                         d::type::label(env().palette),{0,244,590,22},d::TextAlignment::center));
            return;
        }
    }
    const bool focusing=ownsFocus();
    setShowsHeader(!focusing);
    const bool picking = !heldMask() || unlocking_;
    const bool editing = edit_ != Edit::none;
    const bool goesUp = country_ || unlocking_ || editing;
    std::vector<d::Control*> actions;
    if (heldMask() && !editing) {
        bool ready=false,all=true;
        for (std::size_t i=0; i<state_->map().sectors_len; ++i) {
            ready=ready || state_->progress(i).can_unlock;
            all=all && state_->progress(i).held;
        }
        ready = !archiving_ && !state_->readOnly() && !picking &&
            (all ? state_->progress()["cycle"].integer()<999 && !focusing : ready);
        const auto pointsTitle = all ? text("TERRA SURVEYED / NEW CYCLE","泰拉已全部勘测 / 新周期") :
            (ready ? text("NEW SECTOR AVAILABLE","可解锁新区域") : text("SURVEY","勘测点")) +
            "  " + d::format::pad2(state_->progress()["surveyPoints"].integer());
        auto& points = page.make<Button>("map.points",pointsTitle,std::nullopt,
            ready ? Button::Kind::primary : Button::Kind::secondary,Button::Height::compact);
        points.place({});
        points.setEnabled(ready);
        points.onActivate = [this,all] {
            if (all) { requestCycle(); return; }
            unlocking_=true; operation_.reset(); assignment_.reset(); country_.reset(); frame(); rerender();
        };
        actions.push_back(&points);
        if (!picking) {
            auto& add = page.make<Button>("map.new",text("NEW","新建"),Icon::plus,Button::Kind::primary,Button::Height::compact);
            add.place({});
            add.setEnabled(state_->assignments().size()<64 && !state_->readOnly() && !env().recordingMode);
            add.onActivate = [this] { begin(Edit::create); };
            actions.push_back(&add);
        }
    }
    auto& fog = page.make<d::IconButton>("map.fog",showFog_ ? text("Reveal map","显示全图") : text("Show fog","显示迷雾"),
                                       showFog_ ? Icon::eye : Icon::eyeoff,d::IconButton::Style::dark,false,false,26.);
    fog.setOn(!showFog_);
    fog.onActivate = [this] { changeFog(); showFog_=!showFog_; rerender(); };
    actions.push_back(&fog);
    std::vector<std::string> crumbs{"OPERATION",text("TERRA","泰拉")};
    if (country_) crumbs.push_back(sectorName(*country_));
    if (assignment_ && !env().recordingMode) crumbs.push_back(assignment()["code"].string());
    const auto counter=text("CYCLE","周期")+" "+d::format::pad2(state_->progress()["cycle"].integer())+"  "+
        d::format::pad2(std::int64_t(state_->progress()["unlocked"].array().size()))+"/"+d::format::pad2(std::int64_t(state_->map().sectors_len));
    header().configure(std::move(crumbs), "MOD-13", title("Operation","作战"), counter, goesUp, actions);
    if (goesUp) wireBack(page, [this] { back(); });
    const bool list = !picking && !assignment_ && !editing;
    const bool opening = panel_.x <= 0;
    const double left = d::centreBackdropCentre.x - d::centreBackdropRadius;
    const double top = d::metric::headerHeight + d::metric::rowGap;
    if (picking || (list && folded_)) panel_ = {};
    else if (list) panel_ = {left + 96 * demoScale,top,236 * demoScale,34 + (18 + 8 + 8 + 214) * demoScale};
    else panel_ = {left + 438 * demoScale,top,320 * demoScale,481};
    buildSurface(page);
    if (list) buildList(page);
    if (picking) {
        auto& banner = page.makeLayer("map.pick");
        banner.setFrame({47,d::metric::headerHeight+d::metric::rowGap,496,26});
        banner.setContent(d::solid("map.pick.bg",{0,0,496,26},d::black(.8)));
        auto& lead = page.makeLayer("map.pick.lead");
        lead.setFrame({0,0,3,26});
        lead.setContent(d::solid("map.pick.accent",{0,0,3,26},env().palette.yellow()));
        banner.add(lead);
        auto& hatch = page.makeLayer("map.pick.hatch");
        hatch.setFrame({3,0,22,26});
        hatch.setContent(d::hatch("map.pick.stripes",{0,0,22,26},d::Hatch::light,env().palette));
        banner.add(hatch);
        const auto prompt = unlocking_ ? text("SELECT A BORDERING SECTOR TO UNLOCK","选择一个相邻区域解锁")
                                       : text("SELECT A STARTING SECTOR","选择起始区域");
        banner.add(d::makeText(page.builder(),"map.pick.title",prompt,d::type::chip().sized(11).colored(d::fixed::onDarkTag),
                               {31,5,unlocking_ ? 356. : 455.,16}));
        if (unlocking_) {
            auto& cancel = page.make<Button>("map.pick.cancel",text("Cancel","取消"),std::nullopt,Button::Kind::secondary,Button::Height::compact);
            cancel.place({490-cancel.preferredWidth(),0});
            cancel.onActivate = [this]{ back(); };
            banner.add(cancel.layer()); page.add(cancel);
        }
        page.layer().add(banner);
    } else if (!list) buildPanel(page,opening);
    if (briefing_ && focusing) buildBriefing(page);
    else if (focusing) buildFocusBar(page);
    intro_.build(page,env(),text("ESTABLISHING UPLINK","正在建立连接"),text("COMMENCE BRIEFING","开始任务简报"),
                 text("TERRA_CARTOGRAPHY / SURVEY NET","泰拉测绘 / 勘测网络"));
}

void OperationCanvas::select(std::size_t index) {
    if (country_) {
        if (assignment_) {
            if (operation_==index) operation_.reset();
            else operation_=index;
        } else assignment_=index;
        frame(); rerender(); return;
    }
    const auto sector = state_->sectorID(index);
    const auto progress = state_->progress(index);
    if (progress.held && !unlocking_) {
        if (!apply({{"verb","home"},{"sector",sector}})) return;
        country_ = index; folded_=false;
        frame(); rerender(); return;
    }
    if (heldMask() && !progress.can_unlock) {
        toast(Icon::warn,"Notice","提示",text("Select a bordering sector to unlock","选择一个相邻区域解锁"));
        return;
    }
    const bool first = !heldMask();
    d::ConfirmRequest request;
    request.id = first ? "map.start" : "map.unlock";
    request.title = sectorName(index);
    request.message = first ? text("Your assignments begin here. This starting pick is free; every later sector costs survey points and must border one you hold",
                                   "你的委托从这里开始。起始区域免费，此后需消耗勘测点解锁相邻区域")
                            : text("SURVEY","勘测点")+"   −"+std::to_string(state_->sector(index).cost);
    request.confirmTitle = first ? text("Start","开始") : text("Unlock","解锁");
    confirm(std::move(request), [this,sector,first] {
        changeFog();
        if (!apply({{"verb",first ? "start" : "unlock"},{"sector",sector}})) { fogChange_.reset(); return; }
        unlocking_ = false;
        frame(1.3); rerender();
    });
}

void OperationCanvas::back() {
    endEditing(false);
    if (edit_ != Edit::none) { edit_=Edit::none; draft_={}; }
    else if (unlocking_) unlocking_=false;
    else if (operation_) operation_.reset();
    else if (assignment_) assignment_.reset();
    else country_.reset();
    frame(); rerender();
}

void OperationCanvas::begin(Edit edit) {
    draft_={};
    if (edit==Edit::duration || (edit==Edit::rename && operation_))
        draft_.duration=workModeDurationEditText(operation()["focusSeconds"].number());
    if (edit==Edit::rename) draft_.title=(operation_ ? operation() : assignment())["title"].string();
    if (edit==Edit::create) {
        auto& target=draft_.sector;
        target=country_;
        if (!target && state_->progress()["home"].isString()) {
            const auto home=state_->sectorIndex(state_->progress()["home"].string());
            if (home && state_->progress(*home).held) target=home;
        }
        if (!target) for (const auto& id:state_->progress()["unlocked"].array()) {
            if (const auto index=state_->sectorIndex(id.string())) { target=index; break; }
        }
        if (!target) return;
        const auto today = state_->today();
        draft_.date=today.advanced(7).value_or(today).string();
    } else if (edit==Edit::rename && !operation_) {
        draft_.sector=state_->sectorIndex(assignment()["sector"].string());
        draft_.date=due(assignment()).string();
        if (assignment()["codename"].isString()) draft_.codename=assignment()["codename"].string();
    }
    edit_=edit;
    rerender();
}

void OperationCanvas::save() {
    endEditing(true);
    auto c = command("rename");
    if (edit_!=Edit::duration) c["text"] = draft_.title;
    if (edit_==Edit::duration || (edit_==Edit::rename && operation_)) {
        const auto seconds=parseWorkModeDuration(draft_.duration);
        if (!seconds) { toast(Icon::warn,"Notice","提示",text("Enter minutes or mm:ss","请输入分钟数或 mm:ss")); return; }
        if (edit_==Edit::duration) c["verb"]="focus";
        c["seconds"]=int(*seconds);
    }
    if (edit_==Edit::create || (edit_==Edit::rename && !operation_)) {
        const auto date = CalendarDay::parse(draft_.date);
        if (!date) { toast(Icon::warn,"Notice","提示",text("Invalid date","日期无效")); return; }
        c["deadline"] = Json::Object{{"year",date->year},{"month",date->month},{"day",date->day}};
        c["codename"]=draft_.codename;
    }
    if (edit_==Edit::create) {
        if (!draft_.sector) return;
        c["verb"]="create"; c["sector"]=state_->sectorID(*draft_.sector);
        c["assignment"]=ehud::data::makeUUID(); c["operation"]=ehud::data::makeUUID();
        Json::Array operations;
        for (const auto& title:draft_.operations) if (!title.empty())
            operations.emplace_back(Json::Object{{"id",ehud::data::makeUUID()},{"title",title}});
        c["operations"]=std::move(operations);
    }
    if (!apply(std::move(c))) return;
    if (edit_==Edit::create) {
        country_=draft_.sector; assignment_=state_->assignments().size()-1; operation_.reset();
        toast(Icon::plus,"ASSIGNMENT ESTABLISHED","委托已建立",assignment()["code"].string());
    }
    edit_=Edit::none; draft_={};
    frame(); rerender();
}

void OperationCanvas::remove(std::optional<std::size_t> fromList) {
    const auto& target = fromList ? state_->assignments().at(*fromList) : assignment();
    const bool whole = !operation_ || target["operations"].array().size()==1;
    d::ConfirmRequest request;
    request.id = whole ? "map.deleteAssignment" : "map.deleteOperation";
    request.title = whole ? text("Delete this assignment?","删除这个委托？") : text("Delete this operation?","删除这个作战？");
    request.message = env().recordingMode ? "" : (whole ? target : operation())["title"].string();
    request.confirmTitle = text("Delete","删除");
    request.danger = true;
    confirm(std::move(request),[this,whole,id=target["id"]] {
        auto change = command("delete");
        change["assignment"] = id;
        if (!apply(std::move(change))) return;
        operation_.reset();
        if (whole) assignment_.reset();
        frame(); rerender();
    });
}

void OperationCanvas::reorder(const d::Control& anchor) {
    const auto& ops=assignment()["operations"].array();
    const auto& scores=state_->score(*assignment_)["rows"].array();
    const auto id=operation()["id"].string();
    std::vector<d::Menu::Item> positions;
    for (std::size_t i=0;i<ops.size();++i) {
        if (i==*operation_ || ops[i]["under"]==operation()["id"]) continue;
        const auto target=ops[i]["id"].string();
        const auto code=scores[i]["label"].string();
        const auto position=[&](std::string mode,std::string name,bool separate=false) {
            d::Menu::Item item;
            item.id=mode+":"+target;
            item.title=name+"   "+code;
            item.separatorBefore=separate && !positions.empty();
            positions.push_back(std::move(item));
        };
        position("before",text("Before","移至之前"),true);
        position("after",text("After","移至之后"));
        if (ops[i]["under"].isNull()) position("branch",text("Branch","设为分支"));
    }
    if (positions.empty()) return;
    openMenu("map.moveTo",std::move(positions),anchor,std::nullopt,[this,id](const d::Menu::Item& choice) {
        const auto separator=choice.id.find(':');
        auto c=command(choice.id.substr(0,separator));
        c["target"]=choice.id.substr(separator+1);
        if (!apply(std::move(c))) return;
        const auto& ordered=assignment()["operations"].array();
        for (std::size_t i=0; i<ordered.size(); ++i)
            if (ordered[i]["id"].string()==id) { operation_=i; break; }
        rerender();
    });
}

WorkModeController* OperationCanvas::ownedTimer() const {
    auto* work=focus_ ? timer() : nullptr;
    return work && work->sessionRevision()==focus_->session ? work : nullptr;
}

bool OperationCanvas::ownsFocus() const { return ownedTimer()!=nullptr; }

bool OperationCanvas::deployable() const {
    if (!assignment_ || !operation_ || edit_!=Edit::none) return false;
    const auto status=state_->score(*assignment_)["rows"].array().at(*operation_)["status"].integer();
    return status==HUD_OPERATION_ACTIVE || status==HUD_OPERATION_OVERDUE;
}

void OperationCanvas::endFocus() {
    auto* work=ownedTimer();
    focus_.reset();
    briefing_.reset();
    clock_=nullptr;
    if (work && work->snapshot(now()).active()) work->reset(now());
}

// Only a committed change can end or relabel a running session. The operation
// may have moved, or the edit may be in a completely different assignment.
void OperationCanvas::reconcileFocus() {
    if (!focus_) return;
    if (ownsFocus()) {
        const auto& assignments=state_->assignments();
        for (std::size_t a=0; a<assignments.size(); ++a) {
            const auto& ops=assignments[a]["operations"].array();
            for (std::size_t i=0; i<ops.size(); ++i) {
                if (ops[i]["id"].string()!=focus_->id) continue;
                const auto& row=state_->score(a)["rows"].array()[i];
                if (row["status"].integer()==HUD_OPERATION_CLEARED) endFocus();
                else {
                    focus_->label=row["label"].string();
                    ownedTimer()->relabelOperation(focus_->label,assignments[a]["sector"].string());
                }
                return;
            }
        }
    }
    endFocus();
}

void OperationCanvas::toggleFocus() {
    auto* work=timer();
    if (!work || !operation_ || !assignment_) return;
    const auto id=operation()["id"].string();
    if (focus_ && focus_->id==id) {
        endFocus();
        rerender();
        return;
    }
    if (!deployable()) return;
    const auto start=[this,id] {
        auto* controller=timer();
        if (!controller || !deployable() || operation()["id"].string()!=id) return;
        if (!controller->chooseCountdown(operation()["focusSeconds"].number(),now())) return;
        const auto& row=state_->score(*assignment_)["rows"].array().at(*operation_);
        controller->start(now(),row["label"].string(),assignment()["sector"].string());
        focus_=Focus{id,row["label"].string(),controller->sessionRevision()};
        beginBriefing();
        rerender();
    };
    if (!work->snapshot(now()).active()) { start(); return; }
    d::ConfirmRequest request;
    request.id="map.replaceFocus";
    request.title=text("Start focus","开始专注");
    request.message=text("The current Work Mode session ends and this operation's focus block starts","当前工作模式将结束，开始此作战的专注时段");
    request.confirmTitle=text("Start","开始");
    confirm(std::move(request),start);
}

std::optional<double> OperationCanvas::focusDeadline(double time) const {
    if (!focus_) return {};
    auto* work=ownedTimer();
    if (!work) return time;
    if (work->suspended()) return {};
    const auto current=work->snapshot(time);
    if (!current.active()) return time;
    if (current.phase==WorkModePhase::paused) return {};
    if (clock_ && isActive() && (!options_.hudVisible || options_.hudVisible()))
        return time+std::max(.001,current.remaining()-std::max(0.,std::ceil(current.remaining())-1));
    return work->completionDeadline();
}

bool OperationCanvas::wakeFocus(double time) {
    if (!focus_) return false;
    bool completed=false;
    if (auto* work=ownedTimer()) {
        if (work->suspended()) return false;
        work->wake(time);
        const auto value=work->snapshot(time);
        if (value.active()) {
            if (!clock_ || !isActive() || transitioning() || d::textOf(*clock_).text()==value.timeText()) return false;
            d::editText(*clock_,[&](d::TextBlock& b){ b.setText(value.timeText()); });
            return true;
        }
        completed=value.phase==WorkModePhase::completed;
    }
    const auto label=focus_->label;
    focus_.reset();
    briefing_.reset();
    clock_=nullptr;
    // Work Mode already emits the in-HUD toast. Only a hidden session
    // needs an additional Windows notification with the operation code.
    if (completed && options_.countdownCompletion &&
        (!options_.hudVisible || !options_.hudVisible()))
        options_.countdownCompletion(label);
    if (isActive() && !transitioning()) rerender();
    else deferRerender();
    return true;
}
} // namespace endfield::modules
