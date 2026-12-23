// Exercise the actual Rust archive and camera through Windows' design canvas.
// CTest runs in the build directory. Each test uses a fresh subdirectory.
#include "modules/operation_canvas.hpp"
#include "native/layer_image_source.hpp"
#include "core/data/data_store.hpp"
#include "core/data/file_io.hpp"
#include <cmath>
#include <iostream>

namespace {
namespace d = endfield::modules::design;
namespace m = endfield::modules;
namespace fs = std::filesystem;
using Json = ehud::data::Json;

void check(bool ok, const char* what) {
    if (!ok) throw std::runtime_error(what);
}
struct Scratch {
    fs::path root = fs::current_path() / ("operation-test-"+ehud::data::makeUUID());
    Scratch() {
        check(fs::create_directory(root),"New isolated Operation root");
    }
    ~Scratch() { std::error_code ignored; fs::remove_all(root,ignored); }
};

struct Metrics final : d::TextMeasurer {
    double width(std::span<const d::TextRun> runs,d::TextRegion) override {
        double w{};
        for (const auto& run : runs) w+=double(d::portableCharacterRules().count(run.text))*run.style.size*.6;
        return std::ceil(w);
    }
    d::LineMetrics metrics(const d::TextStyle& s,d::TextRegion,double) override {
        return {s.size*s.lineHeight,s.size*.8,s.size*.2};
    }
};

void exercise(m::OperationOptions options) {
    Metrics metrics;
    d::Context context(metrics,d::asciiUppercase);
    auto appearance = context.appearance();
    appearance.reduceMotion=true;
    context.apply(appearance,1);
    endfield::native::LayerImageSource images({3,6,24*1024*1024,1024});
    m::WorkModeController work;
    std::vector<std::string> finished;
    options.images=&images;
    options.workMode=[&]{return &work;};
    options.countdownCompletion=[&](std::optional<std::string> label){finished.push_back(label.value_or(""));};
    m::OperationCanvas canvas(context,options);
    canvas.show(1); canvas.setActive(true,1);
    check(canvas.ready() && !canvas.heldMask(),"Fresh Terra");
    check(bool(images.acquire("operation.terra",1)),"Published relief");
    double time=2;
    const auto click=[&](const char* id){check(canvas.performAccessibilityAction(id,time),id);};
    const double zoom=canvas.camera().zoom;
    click("operation.zoomIn");
    check(canvas.camera().zoom>zoom,"Zoom through Rust");
    click("operation.reset");
    check(std::abs(canvas.camera().zoom-zoom)<1.e-9,"Overview reset");
    click("operation.sector:0");
    check(context.overlay().isConfirming() && !canvas.heldMask(),"First sector asks before committing");
    context.overlay().decide(d::ConfirmState::Decision::confirm);
    check(canvas.heldMask()==1,"First sector committed");
    click("map.new");
    check(canvas.setAccessibilityText("map.title","集成测试",2),"Assignment input");
    click("map.save");
    check(canvas.camera().is_flat,"Country view");
    click("map.op:0");
    click("map.addItem");
    check(canvas.setAccessibilityText("map.item","Read notes",2),"Checklist input");
    click("map.save");
    click("map.focus");
    check(canvas.ownsFocus() && work.snapshot(2).active(),"Shared focus starts");
    check(canvas.focusDeadline(2).has_value(),"Focus has a deadline");
    work.pause(2.1);
    check(canvas.ownsFocus() && !canvas.focusDeadline(2.1),"Paused focus keeps ownership");
    work.resume(2.2);
    work.setSuspended(true,2.3);
    work.setSuspended(false,2.4);
    check(canvas.ownsFocus(),"Resuming the same session keeps ownership");

    // Work Mode can reset and restart the very same preset between two
    // map wakes. Even a click on the stale Stop button cannot end that timer.
    const auto duration=work.snapshot(2.4).duration;
    work.reset(2.5);
    work.start(2.6);
    check(!canvas.ownsFocus() && work.snapshot(2.6).duration==duration,"New owner, same duration");
    time=2.7;
    click("map.focus");
    check(work.snapshot(time).active() && !canvas.ownsFocus() && !context.overlay().isConfirming(),
          "Stale Stop leaves the replacement session running");
    work.reset(2.8);
    time=3;
    click("map.focus");
    canvas.setActive(false,4);
    work.wake(1503); // The Work Mode owner may wake first.
    check(canvas.ownsFocus() && canvas.wakeFocus(1503) && !canvas.ownsFocus(),"Hidden focus completes");
    check(!canvas.wakeFocus(1504) && finished.size()==1 && !finished.front().empty(),"One completion");
    canvas.setActive(true,1504);
    time=1505;
    click("map.focus");
    work.pause(time);
    click("map.toggle:0");
    check(!canvas.ownsFocus() && work.snapshot(time).phase==m::WorkModePhase::idle,
          "Clearing a focused operation ends its paused timer");
    check(!canvas.performAccessibilityAction("map.focus",time),"Cleared operation cannot deploy");

    d::KeyInput back;
    back.virtualKey=d::key::escape;
    check(canvas.keyDown(back,time),"Return to the assignment");
    click("map.addOperation");
    check(canvas.setAccessibilityText("map.title","Next step",time),"Second operation input");
    click("map.save");
    click("map.op:1");
    click("map.focus");
    check(canvas.ownsFocus(),"Second operation owns focus");
    click("map.delete");
    check(context.overlay().decide(d::ConfirmState::Decision::confirm),"Confirm removing the focused operation");
    check(!canvas.ownsFocus() && !work.snapshot(time).active() && finished.size()==1,
          "Deleting the owner ends its timer without a spurious completion");
    canvas.setActive(false,1506);
}

void reopen(const m::OperationOptions& options) {
    auto resources=std::make_shared<m::TerraResources>(options.resources);
    m::OperationState state(options,resources);
    check(state.heldMask()==1 && state.assignments().size()==1,"Reopen held sector and assignment");
    const auto& a=state.assignments()[0];
    check(a["title"].string()=="集成测试","Preserve UTF-8");
    check(state.score(0)["status"].integer()==HUD_OPERATION_CLEARED,"Cleared checklist persisted");
    const auto op=a["operations"].array()[0]["id"].string();
    Json::Object toggle{{"verb","toggle"},{"assignment",a["id"]},{"operation",op},{"item",0}};
    m::OperationState concurrent(options,resources);
    check(state.apply(toggle) && state.score(0)["progress"].number()==0,"Reopen checklist");
    check(!concurrent.apply(toggle) && concurrent.readOnly(),"Stale compare-and-replace refused");
    const auto path=options.dataRoot/"WorldMap"/"operations.json";
    const auto saved=ehud::data::detail::readFile(path,state.maximumBytes);
    ehud::data::detail::replaceFile(path,saved,"{",state.maximumBytes);
    bool rejected{};
    try { m::OperationState bad(options,resources); }
    catch (const std::exception&) { rejected=true; }
    check(rejected && ehud::data::detail::readFile(path,state.maximumBytes)=="{","Corrupt input untouched");
}
} // namespace

int main(int argc,char** argv) try {
    check(argc==2,"Expected WorldMap resource folder");
    Scratch scratch;
    m::OperationOptions options;
    options.resources=argv[1]; options.dataRoot=scratch.root;
    exercise(options);
    reopen(options);
    std::cout<<"Operation integration passed\n";
    return 0;
} catch (const std::exception& error) {
    std::cerr<<"Operation: "<<error.what()<<'\n';
    return 1;
}
