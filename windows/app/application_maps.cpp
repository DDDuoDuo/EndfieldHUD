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

void Application::Impl::constructOperation(){
    auto routing=mapRouting();
    routing.keyCapture=3;routing.filterKey=2;routing.message=3;
    routing.messageRetriesPendingClose=true;routing.finishEditing=4;
    auto options=designOwnerOptions("map",routing);
    operationImages=std::make_unique<gpu::LayerImageSource>(gpu::LayerImageSourceLimits{3,6,24*1024*1024,1024});
    options.raster.memoryImages=operationImages.get();

    modules::OperationOptions cfg;
    cfg.resources=args.mapGeography;cfg.dataRoot=args.dataRoot;cfg.images=operationImages.get();
    cfg.hudVisible=[this]{return session&&hudShowing();};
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
    registerModule(mapModuleOwner);operation=page;
}

void Application::Impl::constructOEM(){
    const bool online=production()&&!diagnosticRun()&&!args.isolatedDataRoot;
    const auto folder=args.dataRoot.empty()?fs::path{}:args.dataRoot/"OEM";
    oemData=std::make_unique<modules::OEMData>(args.oemAssets,
        online&&!folder.empty()?folder/"cache":fs::path{},online);
    auto& context=designOverlay->context();
    auto canvas=std::make_unique<modules::OEMCanvas>(context,*oemData,
        folder.empty()?fs::path{}:folder/"progress.json",
        [this](std::string_view url){openAfterClose(std::string(url),areaClock());});
    auto* page=canvas.get();
    auto options=designOwnerOptions("oem",mapRouting());
    options.raster.memoryImages=&oemData->images();
    options.nextWakeTime=[this](double t)->std::optional<double>{
        if(oemData->busy())return t+.05;
        return {};
    };
    options.deadline=[this,page](double){
        if(!oemData->poll())return false;
        page->dataChanged();return true;
    };
    auto owner=std::make_unique<tools::DesignOwnerCore>(rasterizer,context,std::move(options));
    owner->add(std::move(canvas));
    oemModuleOwner=std::make_unique<tools::DesignModuleOwner>(std::move(owner));
    registerModule(oemModuleOwner);oem=page;
}
} // namespace endfield::app
