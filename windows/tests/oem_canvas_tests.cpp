#include "modules/oem_canvas.hpp"
#include "modules/oem_canvas_progress.hpp"
#include "tests/hud_design_oracle.hpp"

#include <chrono>
#include <iostream>
#include <thread>

namespace {
namespace m = endfield::modules;
namespace d = m::design;
using endfield::core::Language;
using namespace std::chrono_literals;

void check(bool ok,const std::string& what) {
    if (!ok) throw std::runtime_error(what);
}

const d::Layer* findLayer(const d::Layer& node,std::string_view suffix) {
    if (node.id().ends_with(suffix)) return &node;
    for (const auto* child : node.children())
        if (const auto* found = findLayer(*child,suffix)) return found;
    return nullptr;
}

struct Fixture {
    endfield::tests::design_oracle::FakeMeasurer text;
    d::Context context{text,d::asciiUppercase};
    m::OEMData data;
    std::string opened;
    m::OEMCanvas canvas;
    double now{1};
    Fixture(const std::filesystem::path& resources,const std::filesystem::path& file)
        : data(resources,{},false), canvas(context,data,file,[this](std::string_view url) { opened=url; }) {
        context.update(d::geometry::baseUnit,2/d::geometry::baseUnit,now);
        appearance(Language::english);
        canvas.setActive(true,now);
        const auto limit = std::chrono::steady_clock::now()+20s;
        while (data.busy()) {
            if (data.poll()) canvas.dataChanged();
            check(std::chrono::steady_clock::now()<limit,"Offline image jobs timed out");
            std::this_thread::sleep_for(2ms);
        }
        check(data.source() && !data.error(),"Open the packaged SDK without networking");
        check(layer("oem.tiles").children().size()>0,"Show real packaged map imagery");
    }
    void appearance(Language lang,bool reduced=true) {
        d::Context::Appearance a;
        a.language = lang;
        a.reduceMotion = reduced;
        context.apply(a,now);
        canvas.show(now);
    }
    void press(const std::string& id) {
        check(canvas.performAccessibilityAction(id,now),"Activate "+id);
    }
    void key(std::uint32_t code) {
        check(canvas.keyDown({code},now),"Map key "+std::to_string(code));
    }
    std::vector<d::AccessibilityItem> items() const {
        std::vector<d::AccessibilityItem> out;
        canvas.accessibilityItems(out);
        return out;
    }
    d::AccessibilityItem item(const std::string& id) const {
        for (const auto& entry : items()) if (entry.id==id) return entry;
        throw std::runtime_error("Missing item "+id);
    }
    const d::Layer& layer(std::string_view suffix) const {
        const auto* result = findLayer(canvas.root(),suffix);
        if (!result) throw std::runtime_error("Missing layer "+std::string(suffix));
        return *result;
    }
};

void exercise(Fixture& f) {
    check(f.item("oem.mapView:0").on,"Open to the main floor in 2D");
    f.press("oem.credit");
    check(f.opened=="https://opendfieldmap.org/","Use the international attribution link");
    f.press("oem.mapView:1");
    check(f.item("oem.mapView:1").on,"Switch to satellite");
    f.press("oem.filter");
    check(f.item("oem.filter.lighting").value=="Follow Theme","Default lighting follows appearance");
    for (auto lang : {Language::english,Language::simplifiedChinese,Language::traditionalChinese,
                       Language::japanese,Language::korean}) {
        f.appearance(lang);
        const auto stacks = f.item("oem.filter.stacks").rect;
        const auto borders = f.item("oem.filter.borders").rect;
        const auto names = f.item("oem.filter.names").rect;
        const auto hidden = f.item("oem.filter.hideCollected").rect;
        const auto lighting = f.item("oem.filter.lighting").rect;
        check(stacks.x+stacks.width<=borders.x && borders.x+borders.width<=names.x &&
              names.x+names.width<=lighting.x && lighting.x+lighting.width<=524.01,"Localized switches fit");
        check(std::abs(hidden.x-borders.x)<.01 && hidden.y>borders.y,"Bottom and border switches align");
        f.press("oem.filter.lighting");
        f.press("oem.lighting:day");
        check(std::abs(f.item("oem.filter.lighting").rect.x-lighting.x)<.01,"A shorter title keeps the column");
        f.press("oem.filter.lighting");
        f.press("oem.lighting:night");
    }
    f.appearance(Language::english);
    check(f.item("oem.filter.lighting").value=="Night","Night selection survives a language change");
    f.press("oem.filter.borders");
    check(f.item("oem.filter.borders").on && findLayer(f.canvas.root(),"oem.border:0"),"Draw SDK border shapes");
    f.press("oem.filter.names");
    check(!f.item("oem.filter.names").on && !findLayer(f.canvas.root(),"oem.name:0"),"Hide place names");
    f.press("oem.filter.hideCollected");
    f.key(d::key::escape);
    check(!findLayer(f.canvas.root(),"oem.panelMask"),"Escape removes the panel under Reduce Motion");

    auto centre = d::Point{295,304};
    check(f.canvas.scroll(centre,{0,-12},f.now) && f.canvas.inputLocked(),"Wheel locks the HUD camera");
    f.now += .3;
    f.canvas.wake(f.now);
    check(!f.canvas.inputLocked(),"Wheel lock expires");
    check(f.canvas.pointerDown(centre,{centre},f.now),"Begin a drag");
    f.canvas.pointerDragged({325,314},f.now);
    f.canvas.pointerUp({325,314},f.now);
    check(!f.canvas.inputLocked(),"Drag released");
    f.key(d::key::right);
    f.key(0xBD);

    bool selected = false;
    for (const auto& entry : f.items()) {
        if (!entry.id.starts_with("oem.point:") || entry.value.empty()) continue;
        f.press(entry.id);
        check(findLayer(f.canvas.root(),"oem.card")!=nullptr,"Inspect a real point");
        f.key(d::key::space);
        f.key(d::key::escape);
        selected = true;
        break;
    }
    check(selected,"The bundled map publishes individual point actions");
    f.press("oem.region:1");
    check(f.item("oem.region:1").on,"Switch region");
    f.appearance(Language::english,false);
    f.press("oem.filter");
    const auto& mask=f.layer("oem.panelMask");
    check(mask.masksToBounds() && mask.maskCornerRadius()==mask.bounds().width*.5 &&
          &mask==f.layer("oem.panel").parent(),"Live sliding filter has a fixed circular clip");
    f.press("oem.filter");
    f.now += .6;
    f.canvas.wake(f.now);
    check(!findLayer(f.canvas.root(),"oem.panelMask"),"Release the sliding panel when the exit ends");
    f.canvas.setActive(false,f.now);
    check(!f.data.busy(),"Leave cancels image work");
}
}

int main(int argc,char** argv) {
    try {
        check(argc>=2,"Expected Resources/OEM and an optional scratch directory");
        std::filesystem::path file;
        if (argc>=3) {
            const auto stamp = std::chrono::steady_clock::now().time_since_epoch().count();
            file = std::filesystem::path(argv[2])/("oem-test-"+std::to_string(stamp)+".json");
            check(!std::filesystem::exists(file),"Use an isolated archive");
        }
        {
            Fixture f(argv[1],file);
            exercise(f);
        }
        if (!file.empty()) {
            m::OEMProgress p(file);
            check(!p.readOnly && p.lighting=="night" && p.borders && !p.names && p.hidesCollected &&
                  p.views.at("Valley_4")=="satellite" && p.collected.size()==1 && p.goals.empty(),
                  "Round trip display choices and marker progress");
            std::ofstream(file) << R"({"version":42,"collected":[]})";
            m::OEMProgress future(file);
            check(future.readOnly && !future.save(),"Never replace a future-format archive");
            std::filesystem::remove(file);
        }
        std::cout << "OEM canvas checks passed\n";
    } catch (const std::exception& e) {
        std::cerr << "OEM canvas: " << e.what() << '\n';
        return 1;
    }
}
