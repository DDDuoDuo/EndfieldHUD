// WorldMapCanvas's assignment column and MapOperationPanel. The Mac metrics
// are in 850 px demo coordinates; HUD controls keep their own box-pixel sizes.
#include "modules/operation_canvas.hpp"
#include "core/data/data_store.hpp"
#include "modules/hud_design_cards.hpp"
#include "modules/hud_design_format.hpp"
#include "modules/hud_design_redaction.hpp"
#include "modules/work_mode_canvas.hpp"
#include "native/layer_image_source.hpp"
#include <algorithm>
#include <chrono>
#include <cmath>

namespace endfield::modules {
namespace d = design;
namespace {
using Json = OperationState::Json;
using Button = d::Button;
using Icon = d::Icon;
using Weight = d::FontWeight;
using Token = d::ThemeToken;
using Align = d::TextAlignment;
using Kind = Button::Kind;

std::string percent(double progress) { return d::formatValue(d::ValueFormat::percent,progress*100); }
std::string dotted(CalendarDay day) {
    auto date = day.string();
    std::replace(date.begin(),date.end(),'-','.');
    return date;
}
std::chrono::sys_days ordinal(CalendarDay date) {
    using namespace std::chrono;
    return year(date.year)/month(unsigned(date.month))/day(unsigned(date.day));
}
std::string remaining(const OperationCanvas& owner, CalendarDay deadline, CalendarDay today, bool strip) {
    const auto distance = (ordinal(deadline)-ordinal(today)).count();
    if (!distance) return owner.text("TODAY","今日");
    const auto count = strip && std::abs(distance)>99 ? "99+" : std::to_string(std::abs(distance));
    const auto days = owner.text("{0}D","{0}日",std::array<std::string_view,1>{count});
    const std::array<std::string_view,1> args{days};
    if (distance<0) return owner.text("LATE {0}","逾期{0}",args);
    return strip ? owner.text("DUE {0}","剩余{0}",args) : owner.text("{0} LEFT","剩余{0}",args);
}
d::Color statusTone(const d::Palette& p,const Json& score) {
    switch (score["status"].integer()) {
    case HUD_OPERATION_LOCKED: return p.token(Token::steel);
    case HUD_OPERATION_CLEARED: return d::fixed::green;
    case HUD_OPERATION_OVERDUE: return d::fixed::red;
    default: return p.yellow();
    }
}
std::int64_t clearedCount(const Json::Array& rows) {
    return std::count_if(rows.begin(),rows.end(),[](const Json& row){ return row["status"].integer()==HUD_OPERATION_CLEARED; });
}
}

// TerraEmblems.bin stores a trimmed alpha mask. Reuse the map's already
// decoded masks and publish each full aspect-fit thumbnail only once.
std::optional<d::ImageSource> OperationCanvas::emblem(std::string_view sector,bool dark) const {
    if (!options_.images) return {};
    const auto key=(dark ? "operation.emblem.dark." : "operation.emblem.")+std::string(sector);
    const d::ImageSource source{d::ImageSource::Kind::memory,key,{},1};
    if (options_.images->acquire(key,1)) return source;
    const auto& atlas=state_->resources().surface.emblems;
    for (const auto& entry:std::span(atlas.emblems,atlas.emblems_len)) {
        if (sector!=std::string_view(reinterpret_cast<const char*>(entry.id.data),entry.id.len)) continue;
        const unsigned sourceSide=entry.side;
        if (!sourceSide || unsigned(entry.x)+entry.width>sourceSide || unsigned(entry.y)+entry.height>sourceSide ||
            entry.mask_len<std::size_t(entry.width)*entry.height) return {};
        // TerraLabelEmblem crops to the union of the mask and its hard
        // silhouette, shifted down-left 18 parts in a 192-part art frame.
        // Keep that aspect in a square thumbnail, averaging before upload.
        const unsigned side=std::min({102u,sourceSide,options_.images->limits().dimension});
        if (!side) return {};
        const unsigned shift=(18*sourceSide+96)/192;
        const unsigned extent=std::max(entry.width,entry.height)+shift;
        const unsigned left=(extent-entry.width-shift)/2,top=(extent-entry.height-shift)/2;
        const auto mask=[&](unsigned x,unsigned y)->unsigned {
            return x<entry.width && y<entry.height ? entry.mask[y*entry.width+x] : 0u;
        };
        std::vector<std::uint8_t> pixels(side*side*4);
        for (unsigned y=0;y<side;++y) for (unsigned x=0;x<side;++x) {
            const unsigned x0=x*extent/side,x1=std::max(x0+1,(x+1)*extent/side);
            const unsigned y0=y*extent/side,y1=std::max(y0+1,(y+1)*extent/side);
            unsigned coverage=0;
            std::uint64_t white=0;
            for (unsigned row=y0;row<y1;++row) for (unsigned col=x0;col<x1;++col) {
                const auto ink=mask(col-left-shift,row-top);
                const auto shadow=mask(col-left,row-top-shift)*(255-ink)/255;
                coverage+=ink+shadow;
                white+=dark ? shadow : ink;
            }
            auto* out=pixels.data()+(y*side+x)*4;
            out[0]=out[1]=out[2]=coverage ? std::uint8_t(255*white/coverage) : 0;
            out[3]=std::uint8_t(coverage/((x1-x0)*(y1-y0)));
        }
        if (options_.images->publish(key,1,side,side,pixels)) return source;
        break;
    }
    return {};
}

void OperationCanvas::buildList(d::Page& page) {
    const double row=18*demoScale;
    const double top=d::metric::headerHeight+d::metric::rowGap;
    const double left=d::centreBackdropCentre.x-d::centreBackdropRadius+96*demoScale;
    auto& fold=page.make<d::IconButton>("map.list.fold",text("Hide or show the list","隐藏或显示列表"),
        folded_ ? Icon::right : Icon::left,d::IconButton::Style::dark,false,false,row,9*demoScale);
    fold.layer().setOrigin({left,top});
    fold.onActivate=[this]{toggleList();};
    page.layer().add(fold.layer()); page.add(fold); page.stagger(fold.layer());
    if (folded_) return;

    const auto& assignments=state_->assignments();
    std::vector<std::size_t> picked;
    for (std::size_t i=0;i<assignments.size();++i) {
        const auto sector=state_->sectorIndex(assignments[i]["sector"].string());
        if (!sector || (country_ && country_!=sector) || (!cleared_ && !state_->progress(*sector).held)) continue;
        if ((state_->score(i)["status"].integer()==HUD_OPERATION_CLEARED)==cleared_) picked.push_back(i);
    }
    // Stable ties preserve archive order. Within each group the earliest deadline is first.
    std::stable_sort(picked.begin(),picked.end(),[&](auto a,auto b) {
        const auto key=[&](auto i) {
            return std::pair{state_->score(i)["status"].integer()!=HUD_OPERATION_OVERDUE,due(assignments[i])};
        };
        return key(a)<key(b);
    });
    auto& column=page.makeLayer("map.list");
    panelLayer_=&column;
    column.setFrame(panel_);
    column.setAnimatable();
    page.layer().add(column);
    const auto& p=env().palette;
    const double width=panel_.width;
    const d::TextStyle style{9*demoScale,Weight::bold,d::fixed::microTagText,1,.16,true};
    const auto title=text("ASSIGNMENTS","作战委托");
    const auto titleWidth=std::ceil(env().text.width(title,style));
    auto& heading=page.makeLayer("map.list.header");
    heading.setFrame({0,0,width,row});
    column.add(heading);
    page.stagger(heading);
    heading.add(d::makeText(page.builder(),"map.list.title",title,style,{24*demoScale,(row-style.size)/2,titleWidth+1,style.size}));
    const double countX=30*demoScale+titleWidth;
    heading.add(d::makeText(page.builder(),"map.list.count",d::format::pad2(std::int64_t(picked.size())),
        {8.5*demoScale,Weight::bold,p.yellow(),1,0,false,true},{countX,(row-8.5*demoScale)/2,width-countX,8.5*demoScale}));
    auto& tabs=page.makeTabs("map.list.tab",{{text("ACTIVE","进行中"),{}},{text("CLEARED","已完成"),{}}},
                              cleared_ ? 1 : 0,width,true,true);
    tabs.layer().setOrigin({0,row+8*demoScale});
    tabs.onSelect=[this](int i,double){cleared_=i==1;rerender();};
    page.tabs=&tabs; page.add(tabs.controls()); column.add(tabs.layer());
    page.stagger(tabs.layer());
    auto& area=page.scrollArea(cleared_ ? "map.list.completed" : "map.list.assignments",
        {0,row+16*demoScale+34,width,214*demoScale},&column);
    if (picked.empty()) {
        auto& empty=d::makeText(page.builder(),"map.empty",text("NO ASSIGNMENTS","暂无委托"),
            {8.5*demoScale,Weight::bold,d::white(.78),1,.2,true},{0,16*demoScale,width,12});
        area.content().add(empty);
        page.stagger(empty);
    }
    double y=12*demoScale;
    const auto today=state_->today();
    for (const auto i:picked) {
        const auto& a=assignments[i];
        const auto& score=state_->score(i);
        const auto& rows=score["rows"].array();
        const int done=int(clearedCount(rows));
        const auto counts=d::format::pad2(done)+"-"+d::format::pad2(std::int64_t(rows.size()));
        const auto meta=a["code"].string()+" / "+text("{0} OPS","{0}作战",std::array<std::string_view,1>{counts});
        const auto strip=cleared_ ? text("CLEARED","已完成") : remaining(*this,due(a),today,true);
        const auto id="map.assignment:"+std::to_string(i);
        const auto spoken=env().recordingMode ? text("Redacted","已隐藏") : a["title"].string();
        auto& removeButton=page.make<d::IconButton>(id+".delete",text("Delete: ","删除：")+spoken,Icon::x,
            d::IconButton::Style::light,false,false,row,10*demoScale);
        removeButton.setEnabled(!state_->readOnly() && !archiving_);
        removeButton.onActivate=[this,i]{remove(i);};
        const d::ListCard::Progress progress{strip,statusTone(p,score),int(rows.size()),done,11*demoScale};
        auto& card=page.make<d::ListCard>(id,d::ListCard::Kind::text,a["title"].string(),meta,percent(score["progress"].number()),
            false,228*demoScale,emblem(a["sector"].string()),"",env().recordingMode,std::vector<d::Control*>{&removeButton},progress);
        card.label=spoken;
        card.layer().setOrigin({2*demoScale,y});
        card.onActivate=[this,i] {
            country_=state_->sectorIndex(state_->assignments()[i]["sector"].string());
            select(i);
        };
        area.content().add(card.layer()); page.add(card.controls());
        page.stagger(card.layer());
        y+=d::ListCard::height+7*demoScale;
    }
    area.setContentHeight(y+11*demoScale);
    page.restoreOffset(area);
}

// The content scrolls independently of the bottom action row. Nothing in
// this layout object survives a page build; all callbacks retain canvas state.
struct OperationCanvas::Panel {
    d::Page& page;
    d::ScrollArea& area;
    d::Layer& column;
    double width, y{};
    const d::Palette& palette;

    d::Layer& line(std::string id,std::string value,d::TextStyle style,d::Rect frame,Align alignment=Align::left) {
        auto& result=d::makeText(page.builder(),std::move(id),std::move(value),style,frame,alignment);
        column.add(result);
        return result;
    }

    void section(std::string id,std::string key,std::string value,double height=8.5*demoScale,double trailing=0) {
        const d::TextStyle style{8.5*demoScale,Weight::bold,palette.token(Token::segmentedText),1,.16,true};
        const auto w=std::ceil(page.builder().env.text.width(key,style));
        const double mid=y+(height-style.size)/2;
        line(id+".key",std::move(key),style,{0,mid,w+1,style.size});
        const double left=w+5*demoScale;
        const auto measure=page.builder().env.text.width(value,style);
        const double valueWidth=std::max(48.,std::ceil(measure)+2);
        line(id+".value",std::move(value),style.colored(palette.accentInk()),{left,mid,valueWidth,style.size});
        const double start=left+valueWidth+5*demoScale;
        if (width>start+trailing) {
            auto& rule=page.makeLayer(id+".rule");
            rule.setFrame({start,y+height/2,width-start-trailing,1});
            d::setBackground(rule,palette.foreground(.16));
            column.add(rule);
        }
        y+=height+5*demoScale;
    }

    // Return and + submit. Moving focus away merely commits the editor to
    // its field, so clicking elsewhere never creates an operation or item.
    void add(OperationCanvas& owner) {
        const bool item=owner.operation_.has_value();
        const auto title=item ? owner.text("Add a checklist item","添加检查项") : owner.text("ADD OPERATION","添加作战");
        const double side=24*demoScale;
        d::TextFieldOptions options;
        options.maximumLength=item ? 80 : 60;
        auto& input=page.make<d::TextField>(item ? "map.item" : "map.title",title,"",title,
            d::Size{width-side-rowGap,side},options);
        input.layer().setOrigin({0,y});
        owner.registerField(input);
        column.add(input.layer());
        auto& plus=page.make<d::IconButton>(item ? "map.addItem" : "map.addOperation",title,Icon::plus,
            d::IconButton::Style::dark,false,false,side,11*demoScale);
        plus.layer().setOrigin({width-side,y});
        plus.onActivate=input.onReturn=[&owner,&input,item]{
            input.endEditing(true);
            if (d::trimmedWhitespace(input.text()).empty()) { input.setInvalid(true,true);return; }
            auto change=owner.command(item ? "addItem" : "addOperation");
            if (!item) change["operation"]=ehud::data::makeUUID();
            change["text"]=input.text();
            if (owner.apply(std::move(change))) { owner.frame();owner.rerender(); }
        };
        column.add(plus.layer());page.add(plus);
        y+=side+rowGap;
    }
};

namespace {
void stars(d::Page& page,d::Layer& column,double x,double scale,const Json::Array& values) {
    const double unit=28*scale/60;
    const auto hex=[&](double w,double h) {
        d::PathBuilder path;
        const double cx=26*unit,cy=30*unit;
        path.move({cx,cy-h}).line({cx+w,cy-h/2}).line({cx+w,cy+h/2})
            .line({cx,cy+h}).line({cx-w,cy+h/2}).line({cx-w,cy-h/2}).close();
        return path;
    };
    const auto outline=hex(24*unit,28*unit);
    auto inside=hex(15*unit,18*unit);
    inside.move({26*unit,12*unit}).line({26*unit,48*unit})
          .move({11*unit,21*unit}).line({41*unit,39*unit})
          .move({41*unit,21*unit}).line({11*unit,39*unit});
    const auto& palette=page.builder().env.palette;
    const auto colors=palette.accent().primaryButton();
    d::StrokeStyle stroke; stroke.width=2*unit;
    const d::Rect bounds{0,0,52*unit,60*unit};
    for (std::size_t i=0;i<values.size();++i) {
        const auto id="map.stars."+std::to_string(i);
        auto& star=page.makeLayer(id);
        star.setFrame({x+double(i)*26*scale+(24*scale-bounds.width)/2,0,bounds.width,bounds.height});
        const bool lit=values[i].boolean();
        const auto ink=lit ? d::fixed::nearBlack : palette.token(Token::ringField);
        if (lit) {
            auto fill=d::gradient(id+".lit",bounds,colors,{},{.5,0},{.5,1});
            d::addShapeMask(fill,outline);
            star.setContent(std::move(fill));
        } else star.setContent(d::shape(id+".off",bounds,outline,palette.token(Token::control),ink,stroke));
        auto& lines=page.makeLayer(id+".lines");
        lines.setFrame(bounds);
        lines.setContent(d::shape(id+".frame",bounds,inside,{},ink,stroke));
        star.add(lines);
        column.add(star);
    }
}
}

void OperationCanvas::buildPanel(d::Page& page,bool opening) {
    // Match MapOperationPanel.clipSlides: only the moving panel is clipped,
    // with its host fixed to the same disc as the terrain.
    auto& mask=page.makeLayer("map.panel.host");
    const auto center=d::centreBackdropCentre;
    const double r=d::centreBackdropRadius;
    mask.setFrame({center.x-r,center.y-r,2*r,2*r});
    mask.setMasksToBounds(true,r);
    page.layer().add(mask);
    auto& body=page.makeLayer("map.panel");
    panelLayer_=&body;
    body.setAnimatable();
    body.setGroupsParts(true); // Fade the moving plate and its rows as one image.
    body.setFrame({panel_.x-mask.frame().x,panel_.y-mask.frame().y,panel_.width,panel_.height});
    mask.add(body); page.stagger(body);
    const auto& p=env().palette;
    const double inset=30*demoScale,top=4*demoScale;
    const auto background=p.token(Token::panel);
    const std::array colors{d::withAlpha(background,0),d::withAlpha(background,.88),d::withAlpha(background,.95)};
    const std::array stops{0.,inset/panel_.width,1.};
    body.setContent(d::gradient("map.panel.fill",d::localBounds(body),colors,stops,{0,.5},{1,.5}));
    if (opening && !env().reduceMotion && isActive()) {
        body.setValue(d::Channel::translateX,1.1*panel_.width);
        body.setValue(d::Channel::opacity,0);
        d::motion::animate(body,d::Channel::translateX,0,.5,clock());
        d::motion::animate(body,d::Channel::opacity,1,.3,clock(),d::easing::ease);
    }
    auto& close=page.make<d::IconButton>("map.panel.close",text("Close","关闭"),Icon::x,
        d::IconButton::Style::back,false,false,20*demoScale,8*demoScale);
    close.layer().setOrigin({inset-26*demoScale,top+2*demoScale});
    close.onActivate=[this]{back();};
    body.add(close.layer());page.add(close);

    const bool form=edit_!=Edit::none;
    const bool create=edit_==Edit::create;
    const bool op=operation_.has_value() && !create;
    const bool writable=!state_->readOnly() && !archiving_;
    const double actionY=panel_.height-40;
    const double width=panel_.width-inset-8*demoScale;
    const auto level=form ? "editor" : op ? "checklist" : "operations";
    const Json empty;
    const auto& a=create ? empty : assignment();
    const auto& score=create ? empty : state_->score(*assignment_);
    const auto& selected=op ? score["rows"].array()[*operation_] : score;
    const double trailing=form ? 0. : (op ? 110. : 42.)*demoScale;
    const auto key=op ? text("OPERATION","OPERATION") : text("ASSIGNMENT","作战委托");
    const auto code=create ? std::string() : op ? selected["label"].string() : a["code"].string();
    // Like MapOperationPanel.buildHeader, keep the heading on the panel.
    // The large code can extend above its line box into the top inset.
    const d::Rect titleFrame{0,25*demoScale,width-trailing,18*demoScale};
    const double headerHeight=titleFrame.y+titleFrame.height;
    auto& header=page.makeLayer("map.panel.header");
    header.setFrame({inset,top,width,headerHeight});
    body.add(header);
    auto& heading=d::makeText(page.builder(),"map.name.key","",d::type::label(p),{0,0,width-trailing,20*demoScale});
    header.add(heading);
    d::editText(heading,[&](d::TextBlock& b){
        b.runs={{key+" ",{8.5*demoScale,Weight::regular,p.token(Token::menuText),1,.12,true}},
                {" "+code,{20*demoScale,Weight::medium,p.token(Token::titleText),1,.02}}};
    });
    const auto name=form ? (create ? text("NEW","新建") : text("EDIT","编辑")) : (op ? operation() : a)["title"].string();
    const d::TextStyle titleStyle{15*demoScale,Weight::bold,p.token(Token::titleText),1.2};
    if (env().recordingMode) header.add(d::redaction::bar(page.builder(),"map.name",titleFrame,titleStyle,
        d::redaction::width(name,env().characters)));
    else header.add(d::makeText(page.builder(),"map.name",name,titleStyle,titleFrame));

    const double listTop=top+headerHeight;
    auto& area=page.scrollArea(std::string("map.list.")+level,{inset,listTop,width,actionY-listTop-4},&body);
    Panel layout{page,area,area.content(),width,0,p};
    if (form) buildForm(layout);
    else {
        if (op) stars(page,header,width-102*demoScale,demoScale,selected["stars"].array());
        else if (const auto picture=emblem(a["sector"].string(),p.isLight())) {
            auto& mark=page.makeLayer("map.panel.emblem");
            const double side=34*demoScale;
            mark.setFrame({width-side,0,side,side});
            mark.setContent(d::image("map.panel.emblem.art",d::localBounds(mark),*picture,"resizeAspect"));
            header.add(mark);
        }
        const auto deadline=due(a),today=state_->today();
        const auto& completed=op ? operation()["clearedAt"] : a["cleared"];
        const bool cleared=selected["status"].integer()==HUD_OPERATION_CLEARED && !completed.isNull();
        const bool late=cleared ? (options_.zone ? options_.zone() : calendarUTC()).day(completed.number())>deadline : today>deadline;
        const auto note=!cleared ? remaining(*this,deadline,today,false)
            : late ? text("LATE","逾期") : text("ON SCHEDULE","按时完成");
        const auto tone=late ? d::fixed::red : cleared ? d::fixed::green : d::fixed::orange;
        const auto label=text("DEADLINE","截止时间");
        const d::TextStyle labelStyle{8.5*demoScale,Weight::bold,cleared && !late ? d::fixed::nearBlack : d::white(1),1,.08,true};
        const double pad=7*demoScale,height=18*demoScale;
        const double labelWidth=std::ceil(env().text.width(label,labelStyle))+2*pad;
        layout.y+=8*demoScale;
        auto& bar=page.makeLayer("map.panel.deadline");
        bar.setFrame({0,layout.y,width,height});
        d::setBorder(bar,std::nullopt,tone,1.5*demoScale);
        auto& block=page.makeLayer("map.panel.deadline.block");
        block.setFrame({0,0,labelWidth,height});
        d::setBackground(block,tone); bar.add(block);layout.column.add(bar);
        layout.line("map.panel.deadline.label",label,labelStyle,{pad,layout.y+(height-labelStyle.size)/2,labelWidth-pad,labelStyle.size});
        const d::TextStyle value{9*demoScale,Weight::medium,p.token(Token::titleText),1,0,false,true};
        const double half=(width-labelWidth-2*pad)/2;
        const double y=layout.y+(height-value.size)/2;
        layout.line("map.panel.deadline.date",dotted(deadline),value,{labelWidth+pad,y,half,value.size});
        layout.line("map.panel.deadline.note",note,value.colored(p.legible(tone)),{labelWidth+pad+half,y,half,value.size},Align::right);
        layout.y+=height+10*demoScale;
        if (op) buildChecklist(layout);
        else buildRows(layout);
    }
    area.setContentHeight(layout.y);
    page.restoreOffset(area);

    // These remain pinned while a long checklist or a form scrolls.
    double x=0;
    const auto action=[&](const char* id,std::string title,Kind kind,double w,std::function<void()> callback,bool enabled,std::string detail={}) {
        auto& button=page.make<Button>(id,std::move(title),std::nullopt,kind,Button::Height::large,false,std::move(detail));
        button.place({x,actionY},w);
        button.onActivate=std::move(callback);
        button.setEnabled(enabled);
        body.add(button.layer());page.add(button);
        x+=button.layer().bounds().width+rowGap;
    };
    if (form) {
        action("map.cancel",text("CANCEL","取消"),Kind::light,84*demoScale,[this]{back();},true);
        action("map.save",create ? text("ESTABLISH","建立委托") : text("SAVE","保存"),Kind::primary,panel_.width-x,[this]{save();},writable);
        return;
    }
    action("map.delete",text("DELETE","删除"),Kind::danger,74*demoScale,[this]{remove();},writable);
    action("map.rename",text("EDIT","编辑"),Kind::light,84*demoScale,[this]{begin(Edit::rename);},writable && !env().recordingMode);
    if (op && selected["status"].integer()!=HUD_OPERATION_CLEARED) {
        action("map.focus",text("DEPLOY","开始行动"),Kind::primary,panel_.width-x,[this]{toggleFocus();},
            timer() && deployable() && !(ownsFocus() && focus_->id==operation()["id"].string()),
            WorkModeCanvas::durationTitle(operation()["focusSeconds"].number(),env().language));
    } else {
        // NEXT starts at the first open row, or after the cleared operation,
        // wrapping to the beginning. Locked rows never become the target.
        const auto& rows=score["rows"].array();
        std::optional<std::size_t> next;
        for (std::size_t i=0;i<rows.size();++i) {
            const auto at=(i+(operation_ ? *operation_+1 : 0))%rows.size();
            const auto status=rows[at]["status"].integer();
            if (status==HUD_OPERATION_ACTIVE || status==HUD_OPERATION_OVERDUE) { next=at;break; }
        }
        action("map.next",text("NEXT","下一项"),Kind::primary,panel_.width-x,[this,next]{if (next) select(*next);},bool(next),
            next ? rows[*next]["label"].string() : std::string{});
    }
}

void OperationCanvas::buildRows(Panel& layout) {
    auto& page=layout.page;
    auto& column=layout.column;
    const auto& p=layout.palette;
    const auto& ops=assignment()["operations"].array();
    const auto& score=state_->score(*assignment_);
    const auto& rows=score["rows"].array();
    const auto count=d::format::pad2(std::int64_t(rows.size()));
    const double width=layout.width;
    auto& y=layout.y;
    const double size=20*demoScale;
    const d::TextStyle style{size,Weight::light,p.token(Token::titleText),1,0,false,true};
    const double valueWidth=std::ceil(env().text.width("100%",style))+2;
    const auto progress=score["progress"].number();
    layout.line("map.progress.percent",percent(progress),style,{width-valueWidth,y,valueWidth,size},Align::right);
    layout.section("map.progress",text("PROGRESS","进度"),d::format::pad2(clearedCount(rows))+"/"+count,size,valueWidth+5*demoScale);
    auto& track=page.makeLayer("map.progress.track");
    track.setFrame({0,y-demoScale,width,4*demoScale});
    d::setBackground(track,p.token(Token::separator));column.add(track);
    if (progress>0) {
        auto& fill=page.makeLayer("map.progress.fill");
        fill.setFrame({0,0,width*progress,4*demoScale});
        d::setBackground(fill,p.yellow());track.add(fill);
    }
    y+=13*demoScale;
    layout.section("map.operations",text("OPERATIONS","作战"),count+"/08");
    const bool editable=!state_->readOnly() && !archiving_;
    const bool movable=ops.size()>1 && editable;
    const auto codeStyle=d::type::denseRowCode();
    const d::TextStyle valueStyle{11*demoScale,Weight::light,d::fixed::steel2,1,0,false,true};
    const double percentWidth=std::ceil(env().text.width("100%",valueStyle))+1;
    for (std::size_t i=0;i<ops.size();++i) {
        const bool branch=!ops[i]["under"].isNull();
        const double indent=branch ? 12*demoScale : 0.;
        const auto id="map.op:"+std::to_string(i);
        const auto title=ops[i]["title"].string();
        auto& plate=page.make<d::RowPlate>(id+".plate",env().recordingMode ? "" : title,std::nullopt,
            d::RowPlate::Variant::dense,"",width-indent);
        auto& layer=plate.layer();
        layer.setOrigin({indent,y});
        column.add(layer);page.add(plate);
        plate.setNotchTone(statusTone(p,rows[i]));
        const auto bounds=layer.bounds();
        const auto code=rows[i]["label"].string();
        const double codeWidth=std::ceil(env().text.width(code,codeStyle));
        layer.add(d::makeText(page.builder(),id+".code",code,codeStyle,
            {d::metric::denseRowInset,(bounds.height-codeStyle.size)/2,codeWidth+1,codeStyle.size}));
        plate.setTitleInset(std::max(34*demoScale,codeWidth+7*demoScale));
        auto& value=d::makeText(page.builder(),id+".percent",percent(rows[i]["progress"].number()),valueStyle,
            {0,0,percentWidth,valueStyle.size},Align::right);
        plate.setCluster({&value});
        if (env().recordingMode) layer.add(d::redaction::bar(page.builder(),id,plate.titleFrame(),d::type::denseRowLabel(),
            d::redaction::width(title,env().characters)));
        auto& grip=page.make<d::DragGrip>(id,env().recordingMode ? text("Redacted","已隐藏") : title,
            bounds,d::Point{3,(bounds.height-10)/2});
        grip.layer().setOrigin({0,0});
        grip.onActivate=[this,i]{select(i);};
        layer.add(grip.layer());page.add(grip);
        if (movable) {
            rows_.push_back(&layer);list_=&layout.area;
            rowParents_[i]=UINT8_MAX;
            for (std::size_t j=0;j<i;++j) if (ops[i]["under"]==ops[j]["id"]) rowParents_[i]=std::uint8_t(j);
            auto& ring=page.makeLayer(id+".drop");
            ring.setFrame(d::localBounds(layer));
            d::setBorder(ring,std::nullopt,p.yellow(),2);
            ring.setHidden(true);layer.add(ring);dropRings_.push_back(&ring);
            auto& corner=page.makeLayer(id+".corner");
            const double height=bounds.height;
            const bool more=branch && i+1<ops.size() && ops[i+1]["under"]==ops[i]["under"];
            corner.setFrame({-9*demoScale,-4*demoScale,9*demoScale,height+8*demoScale});
            const double mid=height/2+4*demoScale;
            d::PathBuilder path;
            path.move({demoScale,0}).line({demoScale,mid}).line({8*demoScale,mid});
            if (more) path.move({demoScale,mid}).line({demoScale,height+8*demoScale});
            d::StrokeStyle stroke;stroke.width=1;
            corner.setContent(d::shape(id+".path",d::localBounds(corner),path,{},p.token(Token::steel),stroke));
            corner.setHidden(!branch);layer.add(corner);dropCorners_.push_back(&corner);
            grip.onDrag=[this,i,&grip](d::DragGrip::Phase phase,d::Point local) {
                if (const auto point=d::convert(local,grip.layer(),root())) dragRow(i,phase,*point);
            };
            grips_.push_back(&grip);
        }
        y+=bounds.height+rowGap;
    }
    if (ops.size()>=8) {
        const d::TextStyle limitStyle{8.5*demoScale,Weight::bold,p.token(Token::caption),1,.16,true};
        layout.line("map.limit",text("{0} OPERATIONS MAX","最多{0}个作战",std::array<std::string_view,1>{"8"}),
            limitStyle,{0,y+(24*demoScale-limitStyle.size)/2,width,limitStyle.size});
        y+=24*demoScale;
    } else if (editable && !env().recordingMode) layout.add(*this);
}

void OperationCanvas::buildChecklist(Panel& layout) {
    const auto& op=operation();
    const auto& selected=state_->score(*assignment_)["rows"].array()[*operation_];
    const auto status=selected["status"].integer();
    const bool editable=!state_->readOnly() && !archiving_;
    const bool locked=status==HUD_OPERATION_LOCKED;
    if (locked && !selected["predecessor"].isNull()) {
        const auto& previous=state_->score(*assignment_)["rows"].array().at(std::size_t(selected["predecessor"].integer()));
        auto& lock=layout.page.own<d::Chip>("map.locked",text("CLEAR FIRST","需先完成")+" "+previous["label"].string(),
            d::Chip::Variant::outline,Icon::lock);
        lock.layer().setOrigin({0,layout.y+(18*demoScale-lock.layer().bounds().height)/2});
        layout.column.add(lock.layer());
        layout.y+=30*demoScale;
    }
    layout.section("map.checklist",text("CHECKLIST","检查项"),percent(selected["progress"].number()));
    const auto& items=op["checklist"].array();
    const auto change=[this](std::string verb,std::optional<std::size_t> index) {
        auto c=command(std::move(verb));
        if (index) c["item"]=int(*index);
        const auto before=state_->score(*assignment_)["status"].integer();
        if (apply(std::move(c)) && before!=HUD_OPERATION_CLEARED && state_->score(*assignment_)["status"].integer()==HUD_OPERATION_CLEARED)
            toast(Icon::check,"ASSIGNMENT CLEARED","委托完成",text("SURVEY","勘测点")+"  "+std::to_string(state_->progress()["surveyPoints"].integer()));
        rerender();
    };
    for (std::size_t i=0;i<std::max<std::size_t>(1,items.size());++i) {
        const bool implicit=items.empty();
        const auto title=implicit ? text("Mark as cleared","标记为完成") : items[i]["text"].string();
        const bool done=implicit ? op["markedCleared"].boolean() : items[i]["done"].boolean();
        auto& task=layout.page.make<d::TaskCard>("map.item:"+std::to_string(i),title,done,false,
            !implicit && env().recordingMode,layout.width,140.,!implicit && !locked && editable);
        task.layer().setOrigin({0,layout.y});
        const auto index=implicit ? std::nullopt : std::optional(i);
        task.onToggle=[change,index](bool){change("toggle",index);};
        task.onDelete=[change,i]{change("removeItem",i);};
        const auto controls=task.controls();
        for (auto* control:controls) if (control!=&task) control->setEnabled(editable && !locked);
        layout.column.add(task.layer());layout.page.add(controls);
        layout.y+=d::TaskCard::height+d::metric::rowGap;
    }
    if (editable && !locked && items.size()<3 && !env().recordingMode) {
        layout.add(*this);
        layout.y-=rowGap;
    } else layout.y-=d::metric::rowGap;
    layout.y+=10*demoScale;
    buildPicker(layout,editable && status!=HUD_OPERATION_CLEARED);
}

void OperationCanvas::buildPicker(Panel& layout,bool enabled) {
    const bool form=edit_==Edit::rename;
    const auto seconds=form ? parseWorkModeDuration(draft_.duration).value_or(0) : operation()["focusSeconds"].number();
    const auto name=text("FOCUS BLOCK","专注时长");
    if (!form) layout.section("map.focus.block",name,WorkModeCanvas::durationTitle(seconds,env().language));
    static constexpr std::array presets{900,1500,3000};
    int selected=int(presets.size());
    std::vector<std::string> choices;
    for (auto preset:presets) {
        if (preset==seconds) selected=int(choices.size());
        choices.push_back(WorkModeCanvas::durationTitle(preset,env().language));
    }
    choices.push_back(text("Custom","自定"));
    auto& duration=layout.page.make<d::SegmentedControl>("map.preset",name,std::move(choices),selected,
        layout.width,true,std::vector<std::string>{},false,std::vector<std::optional<Icon>>{},true);
    const auto pick=[this,form](double value) {
        if (form) draft_.duration=workModeDurationEditText(value);
        else {
            auto c=command("focus");c["seconds"]=int(value);
            apply(std::move(c));
        }
        rerender();
    };
    // HUDDurationPicker swaps the same row between presets and the field.
    // A failed parse stays in the field, while Escape restores the old choice.
    d::TextFieldOptions options;
    options.maximumLength=7;
    options.selectsAllOnBegin=true;
    auto& input=layout.page.make<d::TextField>("map.duration",text("Custom focus length: minutes and seconds","自定义专注时长：分和秒"),
        "",text("Minutes","分钟"),d::Size{layout.width,duration.layer().bounds().height},options);
    registerField(input);
    input.layer().setOrigin({0,layout.y});
    input.layer().setHidden(true);
    input.setEnabled(false);
    layout.column.add(input.layer());
    input.onCommit=[&input,pick](const std::string& value) {
        const auto parsed=parseWorkModeDuration(value);
        if (!parsed) { input.setInvalid(true,true);return; }
        pick(*parsed);
    };
    input.onCancel=[&input,&duration,selected]{
        input.setInvalid(false);
        input.setEnabled(false);
        input.layer().setHidden(true);
        duration.select(selected,false);
        duration.layer().setHidden(false);
    };
    duration.onChange=[&duration,&input,seconds,pick](int index) {
        if (index<int(presets.size())) { pick(presets[std::size_t(index)]);return; }
        duration.layer().setHidden(true);
        input.setText(workModeDurationEditText(seconds));
        input.setEnabled(true);
        input.layer().setHidden(false);
        input.beginEditing();
    };
    duration.onReselect=[&duration](int index){ if (index==int(presets.size())) duration.onChange(index); };
    duration.layer().setOrigin({0,layout.y});
    for (auto* segment:duration.segments()) segment->setEnabled(enabled);
    layout.column.add(duration.layer());layout.page.add(duration);layout.page.add(duration.segments());
    layout.y+=duration.layer().bounds().height+rowGap;
}

void OperationCanvas::buildForm(Panel& layout) {
    auto& page=layout.page;
    auto& column=layout.column;
    const bool writable=!state_->readOnly() && !archiving_;
    const double width=layout.width;
    auto& y=layout.y;
    constexpr double height=26,gap=7*demoScale,labelStep=(7.5+4)*demoScale;
    y+=gap;
    const auto label=[&](std::string id,std::string title,double left,double w) {
        layout.line(id+".label",std::move(title),{7.5*demoScale,Weight::bold,layout.palette.token(Token::caption),1,.14,true},
            {left,y,w,7.5*demoScale});
    };
    const auto field=[&](d::Layer& parent,std::string id,std::string prompt,std::string& value,std::size_t limit,d::Rect frame) -> d::TextField& {
        d::TextFieldOptions options;
        options.maximumLength=limit;
        auto& input=page.make<d::TextField>(std::move(id),prompt,value,"",d::Size{frame.width,frame.height},options);
        input.layer().setOrigin({frame.x,frame.y});
        input.setEnabled(writable);
        input.onChange=input.onCommit=[&value](const std::string& s){value=s;};
        input.onCancel=[&value,&input]{value=input.text();};
        input.onReturn=[this]{save();};
        registerField(input);
        parent.add(input.layer());
        return input;
    };
    const auto full=[&](std::string id,const std::string& prompt,std::string& value,std::size_t limit) {
        label(id,prompt,0,width);
        field(column,std::move(id),prompt,value,limit,{0,y+labelStep,width,height});
        y+=labelStep+height+gap;
    };
    full("map.title",text("TITLE","标题"),draft_.title,60);
    if (operation_ && edit_==Edit::rename) {
        label("map.form.focus",text("FOCUS BLOCK","专注时长"),0,width);
        y+=labelStep;
        buildPicker(layout,writable);
        return;
    }
    const auto dropdown=[&](std::string id,std::string title,std::string value,double w) -> d::Dropdown& {
        label(id,title,0,w);
        auto& picker=page.make<d::Dropdown>(std::move(id),title,value,std::nullopt,d::Dropdown::Height::compact,w);
        picker.layer().setOrigin({0,y+labelStep});
        picker.setEnabled(writable);
        column.add(picker.layer());page.add(picker);
        return picker;
    };
    const double half=(width-6*demoScale)/2;
    auto& sector=dropdown("map.form.sector",text("SECTOR","区域"),draft_.sector ? sectorName(*draft_.sector) : "",half);
    sector.setEnabled(writable && edit_==Edit::create);
    sector.onActivate=[this,&sector]{pickSector(sector);};
    const auto alias=text("CODENAME","行动名");
    label("map.codename",alias,width-half,half);
    field(column,"map.codename",alias,draft_.codename,20,{width-half,y+labelStep,half,height});
    y+=labelStep+height+gap;
    auto& date=dropdown("map.pickDate",text("DEADLINE","截止时间"),
        dotted(CalendarDay::parse(draft_.date).value_or(state_->today())),width);
    date.onActivate=[this,&date]{pickDeadline(date);};
    y+=labelStep+height+gap;
    if (edit_!=Edit::create) return;
    label("map.form.operations",text("OPERATIONS (ONE PER LINE, UP TO {0})","作战（每行一项，最多{0}项）",
        std::array<std::string_view,1>{"8"}),0,width);
    y+=labelStep;
    auto& scroll=page.scrollArea("map.form.operations",{0,y,width,layout.area.layer().bounds().height-y-gap},&column);
    list_=&scroll;
    auto& titles=draft_.operations;
    std::size_t count=1;
    for (std::size_t i=0;i<titles.size();++i) if (!titles[i].empty()) count=std::min(i+2,titles.size());
    for (std::size_t i=0;i<count;++i) {
        const bool last=i+1==count && count<titles.size();
        const double top=double(i)*(height+rowGap);
        auto& entry=field(scroll.content(),"map.form.operation:"+std::to_string(i),
            text("OPERATIONS","作战")+" "+d::format::pad2(std::int64_t(i+1)),titles[i],60,
            {0,top,width-(last ? height+rowGap : 0),height});
        draftFields_.push_back(&entry);
        entry.onReturn=[this,i]{nextDraftField(i);};
        if (!last) continue;
        auto& add=page.make<d::IconButton>("map.form.addOperation",text("Add operation","添加作战"),Icon::plus,
            d::IconButton::Style::dark,false,false,height);
        add.layer().setOrigin({width-height,top});
        add.onActivate=entry.onReturn;
        add.setEnabled(writable);
        scroll.content().add(add.layer());page.add(add);
    }
    scroll.setContentHeight(double(count)*(height+rowGap)-rowGap);
    page.restoreOffset(scroll);
    y+=scroll.layer().bounds().height;
}
} // namespace endfield::modules
