#include "modules/operation_canvas.hpp"
#include "modules/archive_state.hpp"
#include "modules/hud_design_format.hpp"
#include "core/data/data_store.hpp"

namespace endfield::modules {
namespace d=design;
void OperationCanvas::requestCycle() {
    if (archiving_ || state_->readOnly() || ownsFocus()) return;
    d::ConfirmRequest request;
    request.id="map.newCycle";
    request.title=text("Start a new cycle?","开始新周期？");
    request.message=text("Cleared assignments go to Archive, the rest to your new start. Points and sectors reset and the start is free",
                         "已完成的委托存入档案库，其余移至新起点。勘测点与区域重置，新起点免费");
    request.confirmTitle=text("Start","开始");
    confirm(std::move(request),[this] {
        // Rust retains this document ID across retries. Persist it before
        // starting the FIFO write, and freeze edits until it lands.
        if (!apply({{"verb","prepareCycle"},{"document",ehud::data::makeUUID()}})) return;
        const auto& progress=state_->progress();
        const auto document=progress["archiveDocumentID"].string();
        const auto zone=options_.zone ? options_.zone() : calendarUTC();
        std::string body;
        for (std::size_t i=0;i<state_->assignments().size();++i) {
            const auto& score=state_->score(i);
            if (score["status"].integer()!=HUD_OPERATION_CLEARED) continue;
            const auto& entry=state_->assignments()[i];
            const auto& day=entry["deadline"];
            const CalendarDay deadline{int(day["year"].integer()),int(day["month"].integer()),int(day["day"].integer())};
            if (!body.empty()) body+="\n\n";
            body+=entry["code"].string()+"    "+entry["title"].string();
            if (entry["codename"].isString() && !entry["codename"].string().empty())
                body+="\n"+text("CODENAME","行动名")+"    "+entry["codename"].string();
            const auto sector=state_->sectorIndex(entry["sector"].string());
            body+="\n"+text("SECTOR","区域")+"    "+(sector ? sectorName(*sector) : entry["sector"].string());
            body+="\n"+text("DEADLINE","截止时间")+"    "+deadline.string();
            if (!entry["cleared"].isNull()) {
                const auto date=zone.day(entry["cleared"].number());
                body+="\n"+text("CLEARED","已完成")+"    "+date.string()+" / "+
                    (date<=deadline ? text("ON SCHEDULE","按时完成") : text("LATE","逾期"));
            }
            const auto& items=entry["operations"].array();
            for (std::size_t j=0;j<items.size();++j) {
                const auto& op=items[j];
                body+="\n"+score["rows"].array()[j]["label"].string()+"    "+op["title"].string();
                if (!op["clearedAt"].isNull()) body+="    "+text("CLEARED","已完成")+" "+zone.day(op["clearedAt"].number()).string();
                for (const auto& item:op["checklist"].array())
                    body+=(item["done"].boolean() ? "\n    [x] " : "\n    [ ] ")+item["text"].string();
            }
        }
        if (body.empty()) { finishCycle(document,{},false); return; }
        auto* archive=options_.archive ? options_.archive() : nullptr;
        if (!archive) { finishCycle(document,{},true); return; }
        ArchiveEntry entry;
        entry.id=document;
        entry.title=text("OPERATIONS","作战")+" / "+text("CYCLE","周期")+" "+d::format::pad2(progress["cycle"].integer());
        entry.body=std::move(body);
        entry.date=entry.modified=ehud::data::foundationNow();
        if (progress["archiveCategoryID"].isString()) entry.categoryID=progress["archiveCategoryID"].string();
        archiving_=true;
        rerender();
        const std::weak_ptr<int> lifetime=lifetime_;
        try {
            archive->saveDocument(std::move(entry),text("Operations","作战"),[this,lifetime,document](auto category) {
                if (!lifetime.expired()) finishCycle(document,std::move(category),true);
            });
        } catch (const std::exception&) {
            // Submission can fail synchronously during shutdown. Never
            // leave the module waiting for a callback that cannot arrive.
            if (!archiving_) throw;
            finishCycle(document,{},true);
        }
    });
}

void OperationCanvas::finishCycle(std::string document,std::optional<std::string> category,bool needsArchive) {
    archiving_=false;
    const auto cycle=state_->progress()["cycle"].integer();
    Json::Object change{{"verb","commitCycle"},{"document",document}};
    if (category) change["category"]=*category;
    const bool success=(!needsArchive || category) && state_->apply(std::move(change));
    if (success) {
        operation_.reset(); assignment_.reset(); country_.reset();
        edit_=Edit::none; unlocking_=folded_=cleared_=false;
        frame(1.3);
    }
    if (!isActive() || transitioning()) { deferRerender(); return; }
    rerender();
    if (!success) toast(d::Icon::warn,"NEW CYCLE NOT STARTED","新周期未开始",text("Could not save changes","无法保存更改"));
    else if (category) toast(d::Icon::check,"STORED IN ARCHIVE","已存入档案库",
        text("OPERATIONS","作战")+" / "+text("CYCLE","周期")+" "+d::format::pad2(cycle));
    else toast(d::Icon::check,"CYCLE","周期",d::format::pad2(cycle+1));
}
} // namespace endfield::modules
