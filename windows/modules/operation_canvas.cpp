#include "modules/operation_canvas.hpp"
#include "core/data/data_store.hpp"
#include "modules/hud_design_format.hpp"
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
    if (env().recordingMode && edit_!=Edit::none) {
        endEditing(false);
        draft_.clear(); codename_.clear();
        edit_=Edit::none;
    }
    Canvas::recordingModeChanged();
}

std::string OperationCanvas::sectorName(std::size_t index) const {
    const auto id = state_->sectorID(index);
    if (id == "victoria") return text("Victoria", "维多利亚");
    if (id == "laterano") return text("Laterano", "拉特兰");
    if (id == "kazdel") return text("Kazdel", "卡兹戴尔");
    if (id == "siracusa") return text("Siracusa", "叙拉古");
    if (id == "leithanien") return text("Leithanien", "莱塔尼亚");
    if (id == "kazimierz") return text("Kazimierz", "卡西米尔");
    if (id == "ursus") return text("Ursus", "乌萨斯");
    if (id == "yan") return text("Yan", "炎国");
    if (id == "higashi") return text("Higashi", "东国");
    if (id == "sami") return text("Sami", "萨米");
    if (id == "columbia") return text("Columbia", "哥伦比亚");
    if (id == "bolivar") return text("Bolívar", "玻利瓦尔");
    if (id == "kjerag") return text("Kjerag", "谢拉格");
    if (id == "minos") return text("Minos", "米诺斯");
    if (id == "siesta") return text("Siesta", "汐斯塔");
    if (id == "sargon") return text("Sargon", "萨尔贡");
    if (id == "iberia") return text("Iberia", "伊比利亚");
    if (id == "rim") return text("Rim Billiton", "雷姆必拓");
    if (id == "aegir") return text("Aegir", "阿戈尔");
    return id;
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
    if (state_->apply(std::move(change))) {
        reconcileFocus();
        return true;
    }
    toast(Icon::warn, "Notice", "提示", state_->readOnly()
        ? text("Could not save changes", "无法保存更改") : text("Check your entry and try again", "请检查输入并重试"));
    return false;
}

void OperationCanvas::buildPage(d::Page& page) {
    surface_ = clock_ = zoomText_ = nullptr;
    drag_.reset();
    if (!state_) {
        try {
            state_ = std::make_unique<OperationState>(options_,std::make_shared<TerraResources>(options_.resources));
            frame();
        } catch (const std::exception&) {
            header().configure({"OPERATION",text("TERRA","泰拉")}, "MOD-13", title("Operation","作战"), "", false);
            page.layer().add(d::makeText(page.builder(),"map.error", text("Unable to load the map or assignments","无法加载地图或委托"),
                                         d::type::label(env().palette),{0,244,590,22},d::TextAlignment::center));
            return;
        }
    }
    const bool picking = !heldMask() || unlocking_;
    const bool editing = edit_ != Edit::none;
    const bool goesUp = country_ || unlocking_ || editing;
    std::vector<d::Control*> actions;
    if (heldMask() && !editing) {
        bool ready = false;
        for (std::size_t i=0; i<state_->map().sectors_len; ++i) if (state_->progress(i).can_unlock) ready=true;
        auto& points = page.make<Button>("map.points",text("SURVEY","勘测点")+"  "+std::to_string(state_->progress()["surveyPoints"].integer()),
                                         ready ? Icon::unlock : Icon::lock,Button::Kind::secondary,Button::Height::compact);
        points.place({});
        points.setEnabled(ready && !picking);
        points.onActivate = [this] {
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
    fog.onActivate = [this] { showFog_=!showFog_; rerender(); };
    actions.push_back(&fog);
    std::vector<std::string> crumbs{"OPERATION",text("TERRA","泰拉")};
    if (country_) crumbs.push_back(sectorName(*country_));
    if (assignment_ && !env().recordingMode) crumbs.push_back(assignment()["code"].string());
    header().configure(std::move(crumbs), "MOD-13", title("Operation","作战"), std::to_string(state_->assignments().size()), goesUp, actions);
    if (goesUp) wireBack(page, [this] { back(); });
    const bool list = !picking && !assignment_ && !editing;
    const bool panel = !picking && !(list && folded_);
    panel_ = panel ? d::Rect{332, d::metric::headerHeight+d::metric::rowGap,258,416} : d::Rect{};
    buildSurface(page);
    if (list) {
        auto& fold = page.make<d::IconButton>("map.list.fold", text("ASSIGNMENTS","作战委托"), folded_ ? Icon::left : Icon::right);
        fold.layer().setPosition({folded_ ? 572. : 311., d::metric::headerHeight+25});
        fold.onActivate = [this]{ folded_=!folded_; rerender(); };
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
}

void OperationCanvas::select(std::size_t index) {
    if (country_) {
        if (assignment_) operation_=index;
        else assignment_=index;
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
        if (!apply({{"verb",first ? "start" : "unlock"},{"sector",sector}})) return;
        unlocking_ = false;
        frame(); rerender();
    });
}

void OperationCanvas::back() {
    endEditing(false);
    if (edit_ != Edit::none) { edit_=Edit::none; draft_.clear(); codename_.clear(); }
    else if (unlocking_) unlocking_=false;
    else if (operation_) operation_.reset();
    else if (assignment_) assignment_.reset();
    else country_.reset();
    frame(); rerender();
}

void OperationCanvas::begin(Edit edit) {
    draft_.clear(); codename_.clear();
    if (edit==Edit::rename) draft_=(operation_ ? operation() : assignment())["title"].string();
    if (edit==Edit::create) {
        const auto today = state_->today();
        date_=today.advanced(7).value_or(today).string();
    } else if (edit==Edit::deadline) date_=due(assignment()).string();
    edit_=edit;
    rerender();
}

void OperationCanvas::save() {
    endEditing(true);
    auto c = command("rename");
    c["text"] = draft_;
    if (edit_==Edit::create || edit_==Edit::deadline) {
        const auto date = CalendarDay::parse(date_);
        if (!date) { toast(Icon::warn,"Notice","提示",text("Invalid date","日期无效")); return; }
        c["deadline"] = Json::Object{{"year",date->year},{"month",date->month},{"day",date->day}};
        c["verb"] = "deadline";
    }
    auto target = country_;
    if (edit_==Edit::create) {
        if (!target && state_->progress()["home"].isString()) target=state_->sectorIndex(state_->progress()["home"].string());
        if (!target) for (std::size_t i=0; i<state_->map().sectors_len; ++i)
            if (state_->progress(i).held) { target=i; break; }
        if (!target) return;
        c["verb"]="create"; c["sector"]=state_->sectorID(*target); c["codename"]=codename_;
        c["assignment"]=ehud::data::makeUUID(); c["operation"]=ehud::data::makeUUID();
    } else if (edit_==Edit::addOperation) {
        c["verb"]="addOperation"; c["operation"]=ehud::data::makeUUID();
    } else if (edit_==Edit::addItem) c["verb"]="addItem";
    if (!apply(std::move(c))) return;
    if (edit_==Edit::create) {
        country_=target; assignment_=state_->assignments().size()-1; operation_.reset();
    }
    edit_=Edit::none; draft_.clear(); codename_.clear();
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
    const auto field = [&](std::string id,std::string prompt,std::string& value,std::size_t limit) {
        d::TextFieldOptions options;
        options.maximumLength=limit;
        auto& input=page.make<d::TextField>(std::move(id),prompt,value,prompt,d::Size{width,32},options);
        input.layer().setOrigin({0,y});
        input.onChange = input.onCommit = [&value](const std::string& s){ value=s; };
        registerField(input);
        column.add(input.layer());
        y+=38;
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
            if (edit_==Edit::addItem) field("map.item",text("Checklist item","清单项"),draft_,80);
            else field("map.title",text("Title","标题"),draft_,60);
        }
        if (edit_==Edit::create) field("map.codename",text("Codename","代号"),codename_,20);
        if (edit_==Edit::create || edit_==Edit::deadline) {
            label("map.deadline.label",text("Deadline","截止日期")+"   YYYY-MM-DD");
            field("map.deadline",text("Deadline","截止日期"),date_,10);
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
                row("map.op:"+std::to_string(i),item["label"].string()+"   "+safe(ops[i]["title"]),
                    status(item)+"   "+percent(item["progress"].number()),[this,i]{select(i);});
            }
            if (ops.size()<8 && !env().recordingMode)
                button("map.addOperation",text("Add operation","添加作战"),Icon::plus,[this]{begin(Edit::addOperation);},true);
            button("map.editDeadline",text("Deadline","截止日期"),Icon::timer,[this]{begin(Edit::deadline);});
        } else {
            const auto& op = operation();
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
                if (owner) clock_ = &label("map.time",work->snapshot(now()).timeText());
                else {
                    const auto seconds = op["focusSeconds"].integer();
                    const int current = seconds==900 ? 0 : seconds==3000 ? 2 : 1;
                    auto& duration=page.make<d::SegmentedControl>("map.preset",text("FOCUS TIME","专注时间"),
                        std::vector<std::string>{"15:00","25:00","50:00"},current,width,true);
                    duration.onChange=[this](int i) {
                        auto c=command("focus");
                        c["seconds"]=i==0 ? 900 : i==2 ? 3000 : 1500;
                        if (!apply(std::move(c))) rerender();
                    };
                    duration.layer().setOrigin({0,y});
                    column.add(duration.layer()); page.add(duration); page.add(duration.segments());
                    y += duration.layer().frame().height+d::metric::rowGap;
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
                else focus_->label=row["label"].string();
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
        controller->start(now());
        const auto& row=state_->score(*assignment_)["rows"].array().at(*operation_);
        focus_=Focus{id,row["label"].string(),controller->sessionRevision()};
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
