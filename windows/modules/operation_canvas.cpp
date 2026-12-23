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
CalendarDay due(const Json& a) {
    const auto& d = a["deadline"];
    return {int(d["year"].integer()),int(d["month"].integer()),int(d["day"].integer())};
}
std::string percent(double progress) { return d::formatValue(d::ValueFormat::percent,progress*100); }
} // namespace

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
    if (foldDeadline_) { folded_=true; foldDeadline_.reset(); }
    surface_ = clock_ = zoomText_ = panelLayer_ = nullptr;
    list_=nullptr;
    rowDrag_.reset();
    grips_.clear(); rows_.clear(); draftFields_.clear();
    dropRings_.clear(); dropCorners_.clear();
    drag_.reset();
    markDrag_.reset();
    if (!state_) {
        try {
            state_ = std::make_unique<OperationState>(options_,std::make_shared<TerraResources>(options_.resources));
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
        auto& points = page.make<Button>("map.points",all ? text("NEW CYCLE","新周期") :
                                         text("SURVEY","勘测点")+"  "+std::to_string(state_->progress()["surveyPoints"].integer()),
                                         all ? Icon::refresh : ready ? Icon::unlock : Icon::lock,Button::Kind::secondary,Button::Height::compact);
        points.place({});
        points.setEnabled(!archiving_ && !state_->readOnly() && !picking &&
                          (all ? state_->progress()["cycle"].integer()<999 && !focusing : ready));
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
                                       showFog_ ? Icon::eye : Icon::eyeoff);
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
    const bool panel = !picking && !(list && folded_);
    panel_ = panel ? d::Rect{list ? 0. : 332., d::metric::headerHeight+d::metric::rowGap,list ? 236. : 258.,416} : d::Rect{};
    buildSurface(page);
    if (list) {
        auto& fold = page.make<d::IconButton>("map.list.fold", text("ASSIGNMENTS","作战委托"), folded_ ? Icon::right : Icon::left);
        fold.layer().setPosition({folded_ ? 18. : 257., d::metric::headerHeight+25});
        fold.onActivate = [this]{ toggleList(); };
        page.layer().add(fold.layer()); page.add(fold);
    }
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
    } else if (panel) buildPanel(page);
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
    if (edit==Edit::duration) draft_.title=workModeDurationEditText(operation()["focusSeconds"].number());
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
    } else if (edit==Edit::deadline || (edit==Edit::rename && !operation_)) {
        draft_.date=due(assignment()).string();
        if (assignment()["codename"].isString()) draft_.codename=assignment()["codename"].string();
    }
    edit_=edit;
    rerender();
}

void OperationCanvas::save() {
    endEditing(true);
    auto c = command("rename");
    if (edit_==Edit::duration) {
        const auto seconds=parseWorkModeDuration(draft_.title);
        if (!seconds) { toast(Icon::warn,"Notice","提示",text("Enter minutes or mm:ss","请输入分钟数或 mm:ss")); return; }
        c["verb"]="focus";
        c["seconds"]=int(*seconds);
    } else c["text"] = draft_.title;
    if (edit_==Edit::create || edit_==Edit::deadline || (edit_==Edit::rename && !operation_)) {
        const auto date = CalendarDay::parse(draft_.date);
        if (!date) { toast(Icon::warn,"Notice","提示",text("Invalid date","日期无效")); return; }
        c["deadline"] = Json::Object{{"year",date->year},{"month",date->month},{"day",date->day}};
        if (edit_==Edit::deadline) c["verb"]="deadline";
        else c["codename"]=draft_.codename;
    }
    if (edit_==Edit::create) {
        if (!draft_.sector) return;
        c["verb"]="create"; c["sector"]=state_->sectorID(*draft_.sector);
        c["assignment"]=ehud::data::makeUUID(); c["operation"]=ehud::data::makeUUID();
        Json::Array operations;
        for (const auto& title:draft_.operations) if (!title.empty())
            operations.emplace_back(Json::Object{{"id",ehud::data::makeUUID()},{"title",title}});
        c["operations"]=std::move(operations);
    } else if (edit_==Edit::addOperation) {
        c["verb"]="addOperation"; c["operation"]=ehud::data::makeUUID();
    } else if (edit_==Edit::addItem) c["verb"]="addItem";
    if (!apply(std::move(c))) return;
    if (edit_==Edit::create) {
        country_=draft_.sector; assignment_=state_->assignments().size()-1; operation_.reset();
        toast(Icon::plus,"ASSIGNMENT ESTABLISHED","委托已建立",assignment()["code"].string());
    }
    edit_=Edit::none; draft_={};
    frame(); rerender();
}

void OperationCanvas::remove() {
    const bool whole = !operation_ || assignment()["operations"].array().size()==1;
    d::ConfirmRequest request;
    request.id = whole ? "map.deleteAssignment" : "map.deleteOperation";
    request.title = whole ? text("Delete this assignment?","删除这个委托？") : text("Delete this operation?","删除这个作战？");
    request.message = env().recordingMode ? "" : (whole ? assignment() : operation())["title"].string();
    request.confirmTitle = text("Delete","删除");
    request.danger = true;
    confirm(std::move(request),[this,whole] {
        if (!apply(command("delete"))) return;
        operation_.reset();
        if (whole) assignment_.reset();
        frame(); rerender();
    });
}

void OperationCanvas::buildPanel(d::Page& page) {
    auto& card = page.makeLayer("map.panel");
    card.setFrame(panel_);
    card.setAnimatable();
    panelLayer_=&card;
    if (!env().reduceMotion && isActive())
        d::motion::enter(card,{panel_.x==0 ? -38. : 38.,0},clock(),panel_.x==0 ? .4 : .5);
    card.setContent(d::solid("map.panel.fill", {0,0,panel_.width,panel_.height},env().palette.token(d::ThemeToken::panel)));
    page.layer().add(card);
    const double width = panel_.width-24;
    const std::string level = edit_!=Edit::none ? "editor" : operation_ ? "checklist" : assignment_ ? "operations" :
        cleared_ ? "completed" : "assignments";
    auto& area = page.scrollArea("map.list."+level,{12,10,width,panel_.height-20},&card);
    auto& column = area.content();
    double y = 0;
    const auto label = [&](std::string id,std::string value) -> d::Layer& {
        auto& line = d::makeText(page.builder(),std::move(id),std::move(value),
            d::type::label(env().palette).sized(12).colored(env().palette.foreground(.95)),{0,y,width,19});
        column.add(line); y+=25; return line;
    };
    const auto button = [&](std::string id,std::string value,Icon glyph,std::function<void()> action,bool primary=false) -> Button& {
        auto& control = page.make<Button>(std::move(id),std::move(value),glyph,
            primary ? Button::Kind::primary : Button::Kind::secondary,Button::Height::compact);
        control.place({0,y},width);
        control.onActivate = std::move(action);
        column.add(control.layer()); page.add(control);
        y += control.layer().frame().height+d::metric::rowGap;
        return control;
    };
    const auto row = [&](std::string id,std::string name,std::string detail,std::function<void()> action,std::string mark="›",double inset=0.) -> d::RowPlate& {
        auto& item = page.make<d::RowPlate>(std::move(id),std::move(name),std::move(detail),d::RowPlate::Variant::nav,mark,width-inset);
        item.layer().setOrigin({0,y}); item.onActivate=std::move(action);
        column.add(item.layer()); page.add(item);
        y += item.layer().frame().height+d::metric::rowGap;
        return item;
    };
    const auto field = [&](std::string id,std::string prompt,std::string& value,std::size_t limit,double inset=0.) -> d::TextField& {
        d::TextFieldOptions options;
        options.maximumLength=limit;
        auto& input=page.make<d::TextField>(std::move(id),prompt,value,prompt,d::Size{width-inset,32},options);
        input.layer().setOrigin({0,y});
        input.onChange = input.onCommit = [&value](const std::string& s){ value=s; };
        input.onCancel=[&value,&input]{value=input.text();};
        registerField(input);
        column.add(input.layer());
        y+=38;
        return input;
    };
    const auto safe = [this](const Json& value) { return env().recordingMode ? std::string("••••") : value.string(); };
    const auto status = [this](const Json& score) {
        switch (score["status"].integer()) {
        case HUD_OPERATION_LOCKED: return text("Locked","未解锁");
        case HUD_OPERATION_CLEARED: return text("Cleared","已完成");
        case HUD_OPERATION_OVERDUE: return text("Overdue","已逾期");
        default: return text("Active","进行中");
        }
    };
    if (edit_!=Edit::none) {
        if (edit_==Edit::create) label("map.prompt",text("New assignment","新建委托"));
        if (edit_!=Edit::deadline) {
            if (edit_==Edit::duration) field("map.duration",text("Minutes or mm:ss","分钟或 mm:ss"),draft_.title,12);
            else if (edit_==Edit::addItem) field("map.item",text("Checklist item","清单项"),draft_.title,80);
            else field("map.title",text("Title","标题"),draft_.title,60);
        }
        if (edit_==Edit::create || (edit_==Edit::rename && !operation_))
            field("map.codename",text("Codename","代号"),draft_.codename,20);
        if (edit_==Edit::create && draft_.sector) {
            auto& sector=button("map.form.sector",sectorName(*draft_.sector),Icon::pin,{});
            sector.onActivate=[this,&sector]{pickSector(sector);};
        }
        if (edit_==Edit::create || edit_==Edit::deadline || (edit_==Edit::rename && !operation_)) {
            auto& picker=button("map.pickDate",text("Deadline","截止日期"),Icon::grid,{});
            picker.onActivate=[this,&picker]{pickDeadline(picker);};
            field("map.deadline",text("Deadline","截止日期"),draft_.date,10);
        }
        if (edit_==Edit::create) {
            list_=&area;
            auto& titles=draft_.operations;
            std::size_t count=1;
            for (std::size_t i=0;i<titles.size();++i) if (!titles[i].empty()) count=std::min(i+2,titles.size());
            for (std::size_t i=0;i<count;++i) {
                const bool last=i+1==count && count<titles.size();
                auto& entry=field("map.form.operation:"+std::to_string(i),
                    text("OPERATIONS","作战")+" "+d::format::pad2(std::int64_t(i+1)),titles[i],60,last ? 36. : 0.);
                draftFields_.push_back(&entry);
                entry.onReturn=[this,i]{nextDraftField(i);};
                if (!last) continue;
                auto& add=page.make<d::IconButton>("map.form.addOperation",text("Add operation","添加作战"),Icon::plus);
                add.layer().setPosition({width-15,y-22});
                add.onActivate=entry.onReturn;
                column.add(add.layer()); page.add(add);
            }
        }
        button("map.save",text("Save","保存"),Icon::check,[this]{save();},true);
        button("map.cancel",text("Cancel","取消"),Icon::x,[this]{back();});
    } else if (!assignment_) {
        label("map.country",country_ ? sectorName(*country_)+"   /   "+percent(state_->progress(*country_).surveyed)
                                     : text("ASSIGNMENTS","作战委托"));
        auto& tabs = page.makeTabs("map.list.tab", {{text("ACTIVE","进行中"),{}},{text("CLEARED","已完成"),{}}},
                                   cleared_ ? 1 : 0,width,false,true);
        tabs.layer().setOrigin({0,y});
        tabs.onSelect = [this](int i,double){ cleared_=i==1; rerender(); };
        page.tabs=&tabs;
        page.add(tabs.controls()); column.add(tabs.layer());
        y+=tabs.layer().frame().height+d::metric::rowGap;
        const auto& assignments = state_->assignments();
        std::size_t count{};
        for (std::size_t i=0; i<assignments.size(); ++i) {
            const auto& a = assignments[i];
            const auto sector=state_->sectorIndex(a["sector"].string());
            if (!sector || !state_->progress(*sector).held || (country_ && country_!=sector)) continue;
            const auto& score=state_->score(i);
            if ((score["status"].integer()==HUD_OPERATION_CLEARED)!=cleared_) continue;
            ++count;
            const auto place=country_ ? status(score) : sectorName(*sector);
            row("map.assignment:"+std::to_string(i),safe(a["title"]),place+"  "+percent(score["progress"].number())+
                "   "+due(a).string(),[this,i,sector]{country_=sector; select(i);});
        }
        if (!count) label("map.empty",text("No assignments","暂无委托"));
        button("map.create",text("New assignment","新建委托"),Icon::plus,[this]{begin(Edit::create);},true)
            .setEnabled(assignments.size()<64 && !env().recordingMode);
    } else {
        const auto& a = assignment();
        const auto& score = state_->score(*assignment_);
        const auto& rows = score["rows"].array();
        const auto& ops = a["operations"].array();
        const auto& selected = operation_ ? rows[*operation_] : score;
        label("map.name",safe(operation_ ? operation()["title"] : a["title"]));
        label("map.status",status(selected)+"   "+percent(selected["progress"].number())+"   /   "+due(a).string());
        if (!operation_) {
            if (a["codename"].isString() && !a["codename"].string().empty()) label("map.code",safe(a["codename"]));
            for (std::size_t i=0; i<ops.size(); ++i) {
                const auto& item=rows[i];
                const bool movable=ops.size()>1 && !state_->readOnly() && !archiving_;
                const double indent=ops[i]["under"].isNull() ? 0. : 18.;
                auto& plate=row("map.op:"+std::to_string(i),item["label"].string()+"   "+safe(ops[i]["title"]),
                    status(item)+"   "+percent(item["progress"].number()),[this,i]{select(i);},"›",indent+(movable ? 20 : 0));
                auto& layer=plate.layer();
                const auto frame=layer.frame();
                layer.setOrigin({width-frame.width,frame.y});
                if (movable) {
                    rows_.push_back(&layer);
                    list_=&area;
                    rowParents_[i]=UINT8_MAX;
                    for (std::size_t j=0;j<i;++j) if (ops[i]["under"]==ops[j]["id"]) rowParents_[i]=std::uint8_t(j);
                    auto& ring=page.makeLayer("map.drop.ring."+std::to_string(i));
                    ring.setFrame({0,0,frame.width,frame.height});
                    ring.setContent(d::bordered(ring.id()+".stroke",{0,0,frame.width,frame.height},{},env().palette.yellow(),2));
                    ring.setHidden(true); layer.add(ring); dropRings_.push_back(&ring);
                    auto& corner=page.makeLayer("map.drop.corner."+std::to_string(i));
                    corner.setFrame({-15,0,15,frame.height/2});
                    d::PathBuilder line;
                    line.move({2,0}).line({2,frame.height/2-2}).line({15,frame.height/2-2});
                    d::StrokeStyle stroke;
                    stroke.width=2;
                    corner.setContent(d::shape(corner.id()+".path",{0,0,15,frame.height/2},line,{},env().palette.yellow(),stroke));
                    corner.setHidden(ops[i]["under"].isNull()); layer.add(corner); dropCorners_.push_back(&corner);
                    auto& grip=page.make<d::DragGrip>("map.grip:"+std::to_string(i),text("Move","移动"),
                                                     d::Size{20,frame.height},d::Point{7,frame.height/2-5});
                    grip.layer().setOrigin({-20,0});
                    grip.onDrag=[this,i,&grip](d::DragGrip::Phase phase,d::Point local) {
                        if (const auto p=d::convert(local,grip.layer(),root())) dragRow(i,phase,*p);
                    };
                    grip.onActivate=[this,i]{select(i);};
                    layer.add(grip.layer()); page.add(grip); grips_.push_back(&grip);
                }
            }
            if (ops.size()<8 && !env().recordingMode)
                button("map.addOperation",text("Add operation","添加作战"),Icon::plus,[this]{begin(Edit::addOperation);},true);
            button("map.editDeadline",text("Deadline","截止日期"),Icon::timer,[this]{begin(Edit::deadline);});
        } else {
            const auto& op = operation();
            const auto& stars=selected["stars"].array();
            for (std::size_t i=0; i<stars.size(); ++i) {
                auto& diamond=d::badge::diamond(page.builder(),"map.stars."+std::to_string(i),8);
                d::setBackground(diamond,stars[i].boolean() ? env().palette.yellow() : env().palette.foreground(.25));
                diamond.setPosition({8+double(i)*16,y+8});
                column.add(diamond);
            }
            y+=24;
            const auto& items = op["checklist"].array();
            const bool editable = selected["status"].integer()!=HUD_OPERATION_LOCKED;
            const auto toggle = [this](std::string verb,std::optional<std::size_t> index) {
                auto c=command(std::move(verb));
                if (index) c["item"]=int(*index);
                const auto before=state_->score(*assignment_)["status"].integer();
                if (!apply(std::move(c))) return;
                if (before!=HUD_OPERATION_CLEARED && state_->score(*assignment_)["status"].integer()==HUD_OPERATION_CLEARED)
                    toast(Icon::check,"ASSIGNMENT CLEARED","委托完成",text("SURVEY","勘测点")+"  "+std::to_string(state_->progress()["surveyPoints"].integer()));
                rerender();
            };
            if (items.empty()) {
                const bool done=op["markedCleared"].boolean();
                button("map.toggle",done ? text("Reopen","重新打开") : text("Mark as cleared","标记完成"),
                       done ? Icon::reset : Icon::check,[toggle]{ toggle("toggle",{}); },!done).setEnabled(editable);
            }
            for (std::size_t i=0; i<items.size(); ++i) {
                const auto id=std::to_string(i);
                const auto top=y;
                row("map.toggle:"+id,safe(items[i]["text"]),"",[toggle,i]{toggle("toggle",i);},
                    items[i]["done"].boolean() ? "✓" : "○",36).setEnabled(editable);
                auto& remove=page.make<d::IconButton>("map.removeItem:"+id,text("Delete","删除"),Icon::trash);
                remove.layer().setPosition({width-15,(y+top-d::metric::rowGap)/2});
                remove.onActivate=[toggle,i]{ toggle("removeItem",i); };
                remove.setEnabled(editable);
                column.add(remove.layer()); page.add(remove);
            }
            if (editable && items.size()<3 && !env().recordingMode)
                button("map.addItem",text("Add item","添加清单项"),Icon::plus,[this]{begin(Edit::addItem);});
            const bool owner = ownsFocus() && focus_->id==op["id"].string();
            if (auto* work=timer(); work && (owner || deployable())) {
                if (!owner) {
                    const auto seconds = op["focusSeconds"].integer();
                    const int current = seconds==900 ? 0 : seconds==1500 ? 1 : seconds==3000 ? 2 : -1;
                    auto& duration=page.make<d::SegmentedControl>("map.preset",text("FOCUS TIME","专注时间"),
                        std::vector<std::string>{"15:00","25:00","50:00"},current,width,true);
                    duration.onChange=[this](int i) {
                        auto c=command("focus");
                        c["seconds"]=i==0 ? 900 : i==2 ? 3000 : 1500;
                        apply(std::move(c));
                        rerender();
                    };
                    duration.layer().setOrigin({0,y});
                    column.add(duration.layer()); page.add(duration); page.add(duration.segments());
                    y += duration.layer().frame().height+d::metric::rowGap;
                    button("map.focus.custom",text("Custom","自定义")+"   "+workModeDurationEditText(double(seconds)),
                           Icon::timer,[this]{begin(Edit::duration);});
                }
                button("map.focus",owner ? text("Stop","停止") : text("Start focus","开始专注"),
                    owner ? Icon::x : Icon::play,[this]{toggleFocus();},true);
            }
        }
        if (operation_ && ops.size()>1) {
            auto& move=button("map.move",text("Move","移动"),Icon::grid,{});
            move.onActivate=[this,&move]{reorder(move);};
        }
        if (!env().recordingMode) button("map.rename",text("Rename","重命名"),Icon::pen,[this]{begin(Edit::rename);});
        button("map.delete",text("Delete","删除"),Icon::trash,[this]{remove();});
    }
    area.setContentHeight(y);
    page.restoreOffset(area);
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
