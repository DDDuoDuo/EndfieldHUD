#include "app/application_impl.hpp"

namespace endfield::app {
namespace {
ModuleRouting mapRouting(){
    ModuleRouting r;
    r.pointerCapture=5;r.pointer=6;r.wheel=11;r.key=12;
    r.pointerPolicy={true,true,true};
    r.wheelRefreshesPointerLock=r.deadlineRefreshesPointerLock=true;
    return r;
}
}

void Application::Impl::constructOperation(modules::OperationOptions cfg){
    auto routing=mapRouting();
    routing.keyCapture=3;routing.filterKey=2;routing.message=3;
    routing.messageRetriesPendingClose=true;routing.finishEditing=4;
    auto options=designOwnerOptions("map",routing);
    operationImages=std::make_unique<gpu::LayerImageSource>(gpu::LayerImageSourceLimits{32,40,24*1024*1024,1024});
    options.raster.memoryImages=operationImages.get();

    cfg.resources=args.mapGeography;cfg.dataRoot=args.dataRoot;cfg.images=operationImages.get();
    cfg.lowPower=[this]{return settings.lowPower;};
    cfg.hudVisible=[this]{return session&&hudShowing();};
    cfg.archive=[this]{return archiveService ? &archiveService->state() : nullptr;};
    cfg.workMode=[this]{return workMode.get();};
    cfg.zone=[this]{return calendarCivil?calendarCivil->timeZone():modules::calendarUTC();};
    if(production()&&!diagnosticRun()&&!args.isolatedDataRoot&&calendarNotifications)
        cfg.countdownCompletion=[this](std::optional<std::string> code){
            if(!stopping&&calendarNotifications)calendarNotifications->setCountdownCompletion(std::move(code),true);
        };
    auto& context=designOverlay->context();
    auto canvas=std::make_unique<modules::OperationCanvas>(context,std::move(cfg));
    auto* page=canvas.get();
    options.nextWakeTime=[page](double t){return page->focusDeadline(t);};
    options.deadline=[page](double t){return page->wakeFocus(t);};
    auto owner=std::make_unique<tools::DesignOwnerCore>(rasterizer,context,std::move(options));
    owner->add(std::move(canvas));
    mapModuleOwner=std::make_unique<tools::DesignModuleOwner>(std::move(owner));
    mapModuleOwner->setOverlayVisible(session->phase()!=core::VisibilityPhase::concealed,visibleMode()?now():hostTime(args.benchmarkEpoch));
    registerModule(mapModuleOwner);operation=page;
}

void Application::Impl::constructOEM(){
    const bool online=production()&&!diagnosticRun()&&!args.isolatedDataRoot;
    const auto folder=args.dataRoot.empty()?fs::path{}:args.dataRoot/"OEM";
    oemData=std::make_unique<modules::OEMData>(args.oemAssets,
        online&&!folder.empty()?folder/"cache":fs::path{},online);
    auto& context=designOverlay->context();
    auto canvas=std::make_unique<modules::OEMCanvas>(context,*oemData,rasterizer,
        folder.empty()?fs::path{}:folder/"progress.json",
        [this](std::string_view url){openAfterClose(std::string(url),areaClock());});
    auto* page=canvas.get();
    using Account=modules::hypergryph::HypergryphAccountController;
    auto account=[this]() -> Account* {
        return areaHost ? areaHost->find<Account>(Account::serviceKey) : nullptr;
    };
    canvas->setLive({account,oemData.get(),[this]{return settings.lowPower;}});
    auto revision=[account]() -> std::uint64_t {
        const auto* service=account();
        return service ? service->mapRevision() : 0;
    };
    auto seen=std::make_shared<std::uint64_t>(0);
    auto options=designOwnerOptions("oem",mapRouting());
    options.raster.memoryImages=&oemData->images();
    options.nextWakeTime=[this,revision,seen](double t)->std::optional<double>{
        if(*seen!=revision())return t;
        if(oemData->busy())return t+.05;
        return {};
    };
    options.deadline=[this,page,revision,seen](double){
        const bool data=oemData->poll();
        if(data)page->dataChanged();
        if(*seen==revision())return data;
        *seen=revision();
        page->liveChanged();
        return true;
    };
    auto owner=std::make_unique<tools::DesignOwnerCore>(rasterizer,context,std::move(options));
    owner->add(std::move(canvas));
    oemModuleOwner=std::make_unique<tools::DesignModuleOwner>(std::move(owner));
    oemModuleOwner->setOverlayVisible(session->phase()!=core::VisibilityPhase::concealed,visibleMode()?now():hostTime(args.benchmarkEpoch));
    registerModule(oemModuleOwner);oem=page;
}
} // namespace endfield::app
