#include "modules/operation_canvas.hpp"
#include "modules/hud_design_format.hpp"
#include <algorithm>
#include <array>

namespace endfield::modules {
namespace d=design;

void OperationCanvas::pickSector(const d::Control& anchor) {
    std::vector<d::Menu::Item> choices;
    for (const auto& value:state_->progress()["unlocked"].array()) {
        const auto sector=state_->sectorIndex(value.string());
        if (!sector) continue;
        d::Menu::Item item;
        item.id=value.string(); item.title=sectorName(*sector); item.selected=sector==draft_.sector;
        choices.push_back(std::move(item));
    }
    openMenu("map.form.sectors",std::move(choices),anchor,std::nullopt,[this](const d::Menu::Item& item) {
        if (edit_!=Edit::create) return;
        draft_.sector=state_->sectorIndex(item.id);
        rerender();
    });
}

void OperationCanvas::nextDraftField(std::size_t index) {
    if (edit_!=Edit::create) return;
    endEditing(true);
    auto& titles=draft_.operations;
    const auto end=std::remove_if(titles.begin(),titles.end(),[](const auto& title) {
        return title.find_first_not_of(" \t\n\r")==std::string::npos;
    });
    std::fill(end,titles.end(),std::string{});
    rerender();
    if (draftFields_.empty() || !list_) return;
    auto& next=*draftFields_[std::min(index+1,draftFields_.size()-1)];
    const auto r=next.layer().frame();
    list_->setOffset(std::max(0.,std::clamp(list_->offset(),r.y+r.height-list_->layer().bounds().height,r.y)));
    next.beginEditing();
}

// Calendar's popover layout and civil-day arithmetic. Keep the editable
// YYYY-MM-DD field available for keyboard input and large date jumps.
void OperationCanvas::pickDeadline(const d::Control& anchor) {
    endEditing(true);
    const auto selected=CalendarDay::parse(draft_.date).value_or(state_->today());
    auto month=std::make_shared<CalendarDay>(CalendarDay{selected.year,selected.month,1});
    const auto lines=title("DEADLINE","截止日期").lines(env().language);
    constexpr double cell=50.,inner=7*cell;
    auto popup=std::make_unique<d::Popover>(env(),lines.title,lines.subtitle.empty() ? std::nullopt : std::optional(lines.subtitle),
                                            inner+24,244.);
    auto& b=popup->builder();
    auto& content=popup->content();
    auto& previous=b.make<d::IconButton>("map.date.prev",text("Previous month","上个月"),d::Icon::left);
    auto& next=b.make<d::IconButton>("map.date.next",text("Next month","下个月"),d::Icon::right);
    previous.layer().setOrigin({0,0}); next.layer().setOrigin({inner-30,0});
    auto& heading=d::makeText(b,"map.date.month","",d::type::chip().sized(16).colored(d::fixed::onDarkTag),
                              {32,5,inner-64,20},d::TextAlignment::center);
    content.add(previous.layer()); content.add(next.layer()); content.add(heading);
    constexpr std::array en{"SUN","MON","TUE","WED","THU","FRI","SAT"};
    constexpr std::array zh{"日","一","二","三","四","五","六"};
    for (std::size_t i=0;i<7;++i)
        content.add(d::makeText(b,"map.date.name."+std::to_string(i),text(en[i],zh[i]),
                    d::type::chip().sized(11).colored(env().palette.yellow()),{double(i)*cell,36,cell,15},d::TextAlignment::center));
    std::vector<d::Control*> controls{&previous,&next};
    std::vector<d::Button*> dates;
    for (int i=1;i<=31;++i) {
        auto& day=b.make<d::Button>("map.date:"+std::to_string(i),d::format::pad2(i),std::nullopt,
                                    d::Button::Kind::secondary,d::Button::Height::compact);
        day.onActivate=[this,month,i]{
            const CalendarDay choice{month->year,month->month,i};
            if (!choice.valid()) return;
            draft_.date=choice.string();
            closePopover();
            rerender();
        };
        content.add(day.layer()); controls.push_back(&day); dates.push_back(&day);
    }
    const auto display=[month,selected,&previous,&next,&heading,dates]{
        d::editText(heading,[&](d::TextBlock& b0){b0.setText(month->string().substr(0,7));});
        previous.setEnabled(month->year>1900 || month->month>1);
        next.setEnabled(month->year<9999 || month->month<12);
        const auto size=month->daysInMonth();
        const auto first=month->weekday()-1;
        for (unsigned n=0;n<31;++n) {
            auto& button=*dates[n];
            button.layer().setHidden(n>=size);
            button.setEnabled(n<size);
            const auto slot=n+first;
            button.place({cell*(slot%7)+2,55.+31.*(slot/7)},cell-4);
            const auto current=*month==CalendarDay{selected.year,selected.month,1} && int(n)+1==selected.day;
            button.layer().setValue(d::Channel::opacity,current ? 1 : .76);
            button.label=CalendarDay{month->year,month->month,int(n)+1}.string();
        }
    };
    previous.onActivate=[month,display]{if(const auto target=month->advancedMonth(-1)){*month=*target;display();}};
    next.onActivate=[month,display]{if(const auto target=month->advancedMonth(1)){*month=*target;display();}};
    display();
    auto* raw=popup.get();
    openPopover(std::move(popup),&anchor,std::nullopt,std::move(controls));
    // A six-week month can be taller than the space below the form.
    const auto frame=raw->layer().frame();
    raw->layer().setOrigin({frame.x,std::min(frame.y,d::metric::boxHeight-frame.height)});
}

void OperationCanvas::dragRow(std::size_t index,d::DragGrip::Phase phase,d::Point point) {
    if (!list_ || index>=rows_.size() || !assignment_) return;
    const auto& ops=assignment()["operations"].array();
    const auto& id=ops[index]["id"].string();
    const auto local=d::convert(point,root(),list_->content());
    const auto order=[&]{
        std::vector<std::string> ids;
        for (const auto& op:ops) ids.push_back(op["id"].string());
        return ids;
    };
    const auto rows=[&](const std::string& key)->d::Layer* {
        for (std::size_t i=0;i<ops.size();++i) if (ops[i]["id"].string()==key) return rows_[i];
        return nullptr;
    };
    const double pitch=rows_.front()->frame().height+d::metric::rowGap;
    if (phase==d::DragGrip::Phase::began) {
        if (!local || rowDrag_) return;
        rowGrab_=*local;
        drop_={};
        rowDrag_=d::ListReorder::lift(id,order(),*rows_[index],local->y,rows_.front()->frame().y,pitch,clock());
        if (rowDrag_) rows_[index]->setValue(d::Channel::opacity,.84);
        if (rowDrag_ && context().onLockParallax) context().onLockParallax();
        return;
    }
    if (!rowDrag_ || rowDrag_->id()!=id) return;
    auto& row=*rows_[index];
    if (phase==d::DragGrip::Phase::moved && local) {
        const auto priorSlot=rowDrag_->index();
        rowDrag_->move(point,*list_,root(),rows,clock());
        const auto shift=local->x-rowGrab_.x;
        row.setValue(d::Channel::translateX,std::clamp(shift,-18.,24.));
        const auto slot=rowDrag_->index();
        const double fraction=.5+(local->y-rowGrab_.y+(double(index)-slot)*pitch)/row.frame().height;
        const auto previous=drop_;
        if (hud_operation_preview_drag(rowParents_.data(),ops.size(),index,std::size_t(slot),shift,fraction,&drop_)!=HUD_STATUS_OK) {
            drop_={};
            for (std::size_t i=0;i<ops.size();++i) drop_.slots[i]=std::uint8_t(i);
        }
        if (priorSlot==slot && previous.mode==drop_.mode && previous.target==drop_.target) return;
        // A branch host takes its children with it. The shared model
        // supplies each row's real landing slot, including the whole group.
        for (std::size_t i=0;i<rows_.size();++i) {
            dropRings_[i]->setHidden(drop_.mode!=HUD_DROP_BRANCH || drop_.target!=i);
            if (i==index) continue;
            const auto dy=rowDrag_->slotY(drop_.slots[i])-rows_[i]->frame().y;
            d::motion::animate(*rows_[i],d::Channel::translateY,dy,d::ListReorder::glide,clock(),d::easing::listSlide);
        }
        dropCorners_[index]->setHidden(!drop_.branch);
        return;
    }
    if (phase!=d::DragGrip::Phase::ended) return;
    auto drag=std::move(*rowDrag_);
    rowDrag_.reset();
    row.setValue(d::Channel::translateX,0);
    row.setValue(d::Channel::opacity,1);
    for (auto* ring:dropRings_) ring->setHidden(true);
    dropCorners_[index]->setHidden(rowParents_[index]==UINT8_MAX);
    if (cancellingGestures() || !local || archiving_ || drop_.mode==HUD_DROP_NONE) {
        drag.cancel(order(),rows);
        return;
    }
    auto c=command(drop_.mode==HUD_DROP_BRANCH ? "branch" : drop_.mode==HUD_DROP_BEFORE ? "before" : "after");
    c["operation"]=id;
    c["target"]=ops[drop_.target]["id"];
    drag.drop(&row,clock());
    if (!state_->apply(std::move(c))) {
        drag.cancel(order(),rows);
        if (state_->readOnly()) toast(d::Icon::warn,"Notice","提示",text("Could not save changes","无法保存更改"));
        return;
    }
    reconcileFocus();
    rerender();
}
} // namespace endfield::modules
