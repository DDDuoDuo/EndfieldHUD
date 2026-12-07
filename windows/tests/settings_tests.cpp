#include "modules/settings.hpp"
#include "tests/interface_text_rules.hpp"
#include <fstream>
#include <iostream>
#include <limits>
#include <stdexcept>
#include <vector>
namespace {
using namespace endfield;using namespace modules;using ehud::data::Json;using ehud::data::Settings;using ehud::data::SettingsScope;
unsigned checks{};void check(bool value,const char*why){++checks;if(!value)throw std::runtime_error(why);}
template<class F>void rejects(F f,const char*why){bool failed{};try{f();}catch(const std::exception&){failed=true;}check(failed,why);}
// Numbers compare by value (the oracle's JSON spells a double in its shortest form).
bool sameValue(const Json&a,const Json&b){if(a.isNumber()&&b.isNumber())return a.number()==b.number();if(a.isObject()&&b.isObject()){if(a.object().size()!=b.object().size())return false;for(const auto&[k,v]:a.object())if(!b.contains(k)||!sameValue(v,b[k]))return false;return true;}return a==b;}
Json view(const Settings&s){Json result{Json::Object{}};for(const auto*key:{"hudScale","hudOffsetX","hudOffsetY","theme","accentHex","launchAtLogin","ambientAnimation"})result[key]=s.fields[key];return result;}
void run(const Json&oracle){
    auto initial=Settings::defaults();initial.set("language","english");initial.set("theme","dark");initial.set("launchAtLogin",false);initial.set("reduceMotion",true);
    std::vector<Settings>saved;std::vector<bool>capture;unsigned registered{},notifications{},configurations{};bool rejectShortcut{};
    SettingsCallbacks callbacks;callbacks.persist=[&](const auto&v){saved.push_back(v);};callbacks.launchAtLogin=[](bool)->std::optional<std::string>{return "Synthetic login failure";};callbacks.registerShortcut=[&](auto)->std::optional<std::string>{++registered;return rejectShortcut?std::optional<std::string>("Synthetic conflict"):std::nullopt;};callbacks.shortcutCapture=[&](bool b){capture.push_back(b);};callbacks.changed=[&]{++notifications;};callbacks.configurationChanged=[&](const auto&){++configurations;};
    SettingsController controller(initial,callbacks);double now{};std::size_t index{};
    const auto record=[&](const char*name){const auto&expected=oracle["controller"].array().at(index++);check(expected["name"].string()==name&&expected["time"].number()==now,"Original checkpoint name/time");check(sameValue(view(controller.configuration()),expected["current"]),"Effective configuration equals original controller");check(sameValue(view(controller.committed()),expected["committed"]),"Committed configuration equals original controller");const auto remaining=controller.confirmationRemaining(now);check(remaining?(expected["remaining"].isNumber()&&expected["remaining"].integer()==*remaining):expected["remaining"].isNull(),"Exact source preview remaining seconds");check(controller.scalePending()==expected["scalePending"].boolean()&&controller.positionPending()==expected["positionPending"].boolean(),"Source pending layout components");check(controller.status()==(expected["status"].isNull()?"":expected["status"].string())&&controller.capturingShortcut()==expected["capturing"].boolean(),"Original source status and capture lifecycle");};
    record("initial");controller.previewScale(1.35,now);record("scale");check(saved.empty()&&controller.nextWakeTime(now)==1,"Preview never saves unconfirmed geometry and uses caller deadline");auto config=controller.configuration();config.set("theme","light");controller.update(config,now);record("themeDuringPreview");check(saved.size()==1&&saved.back().number("hudScale")==1&&saved.back().string("theme")=="light","Unrelated preference saves with confirmed geometry only");
    now=1;controller.previewPosition(-.17,.1,now);record("position");now=2.1;controller.wake(now);record("tick");check(controller.nextWakeTime(now)==3,"Finite shared deadline follows source remaining-label boundary");now=12.9;check(controller.confirmLayout(now),"Unexpired preview accepts");record("confirm");controller.previewScale(9,now);record("clamped");now=24.9;check(!controller.confirmLayout(now),"Expired click cannot commit unsafe layout");record("expiredConfirm");
    now=30;controller.previewPosition(.3,-.2,now);controller.close();record("closed");config=controller.configuration();config.set("launchAtLogin",true);config.set("ambientAnimation",false);controller.update(config,now);record("platformFailure");controller.beginShortcutCapture();record("capture");controller.close();record("captureClosed");check(index==oracle["controller"].array().size(),"All actual original controller checkpoints consumed");
    check(capture==std::vector<bool>({true,false})&&!controller.nextWakeTime(now),"Capture closes once and settled controller has no wake");const auto before=notifications;controller.wake(now+1000);check(notifications==before,"Idle wake publishes nothing");
    const auto macShortcut=controller.committed().fields["summonShortcut"];check(settingsShortcutTitle({})=="Ctrl + `","Native default is explicit Windows chord equivalent");check(!controller.setShortcut({0x77,3})&&registered==1,"Two-modifier chord registers once");check(settingsShortcut(controller.committed())==SettingsShortcut{0x77,3}&&controller.committed().fields["summonShortcut"]==macShortcut,"Windows chord uses additive identity and preserves imported Mac key code");
    rejectShortcut=true;const auto prior=controller.committed();check(controller.setShortcut({0x78,2})==std::optional<std::string>("Synthetic conflict")&&controller.committed()==prior,"Registration failure preserves prior binding/preferences");const auto registrations=registered;check(controller.setShortcut({'C',2}).has_value()&&registered==registrations,"Reserved common Windows editor chord rejects before platform mutation");
    check(validateSettingsShortcut({'A',0},core::Language::english).has_value()&&validateSettingsShortcut({'A',7},core::Language::english).has_value()&&validateSettingsShortcut({0x10,2},core::Language::english).has_value(),"Capture requires one ordinary key plus one/two supported modifiers");
    // Windows' reserved Control editing chords: the Windows-only sentence in the five languages.
    check(validateSettingsShortcut({'C',2},core::Language::english)=="That combination is reserved for common editing commands"&&
          validateSettingsShortcut({'V',6},core::Language::japanese)=="この組み合わせは編集操作で使われます。別のショートカットを選択してください"&&
          validateSettingsShortcut({'Z',2},core::Language::korean)=="일반적인 편집 명령에 예약된 조합입니다"&&
          validateSettingsShortcut({'X',2},core::Language::traditionalChinese)=="該組合用於常見編輯命令，請選擇其他快速鍵","Reserved editing chords are refused in every language");
    for(unsigned n=0;n<6;++n)check(validateSettingsShortcut({'C',2},static_cast<core::Language>(n)).has_value()&&
        endfield::tests::followsInterfaceTextRules(*validateSettingsShortcut({'C',2},static_cast<core::Language>(n))),"The reserved chord refusal has no final full stop and no dot separator");
    // Scoped Restore (restoreDefaults(_:), Mac 6591116): no Restore touches the hotkey or its capture; System leaves the
    // pending scale preview to Keep or Revert; Display writes the default scale at once and drops the countdown.
    rejectShortcut=false;controller.previewScale(.2,100);controller.beginShortcutCapture();const auto shortcut=settingsShortcut(controller.committed());const auto captures=capture.size();
    check(!controller.isDefault(SettingsScope::system)&&!controller.isDefault(SettingsScope::display)&&controller.isDefault(SettingsScope::hudElements),"isDefault reports the scopes with changes");
    auto saves=saved.size();controller.restoreDefaults(SettingsScope::system);
    check(controller.committed().string("language")=="system"&&!controller.committed().boolean("launchAtLogin")&&controller.status()=="Synthetic login failure"&&saved.size()==saves+1,"System Restore saves its defaults through the login transaction");
    check(controller.confirmationRemaining(100)&&controller.configuration().number("hudScale")==.2&&controller.committed().number("hudScale")==1.35,"System Restore leaves the scale preview pending");
    check(controller.capturingShortcut()&&capture.size()==captures&&registered==registrations&&settingsShortcut(controller.committed())==shortcut,"Restore leaves the hotkey and its capture alone");
    saves=saved.size();controller.restoreDefaults(SettingsScope::display);
    check(!controller.confirmationRemaining(100)&&!controller.nextWakeTime(100)&&controller.configuration().number("hudScale")==1&&controller.committed().number("hudOffsetX")==0,"Display Restore drops the preview with no countdown");
    check(saved.size()==saves+1&&saved.back().number("hudScale")==1&&saved.back().string("theme")=="dark"&&!saved.back().boolean("reduceMotion"),"Display Restore writes the default scale and the Display defaults at once");
    check(controller.isDefault(SettingsScope::display)&&controller.capturingShortcut()&&registered==registrations&&settingsShortcut(controller.committed())==shortcut,"Display is at its defaults and the hotkey is untouched");
    // The same for a position preview: System leaves it to Keep or Revert; Display drops it, both when the committed
    // position differs from the default and when only the preview does.
    controller.previewPosition(.3,-.2,200);check(controller.confirmLayout(201),"Position preview kept");controller.previewPosition(-.1,.1,202);
    controller.restoreDefaults(SettingsScope::system);
    check(controller.positionPending()&&controller.confirmationRemaining(202)&&controller.configuration().number("hudOffsetX")==-.1&&controller.committed().number("hudOffsetX")==.3,"System Restore leaves the position preview pending");
    saves=saved.size();controller.restoreDefaults(SettingsScope::display);
    check(!controller.positionPending()&&!controller.confirmationRemaining(202)&&!controller.nextWakeTime(202)&&controller.committed().number("hudOffsetX")==0&&controller.committed().number("hudOffsetY")==0
        &&controller.configuration().number("hudOffsetX")==0&&saved.size()==saves+1&&saved.back().number("hudOffsetX")==0&&saved.back().number("hudOffsetY")==0,"Display Restore drops the position preview and writes the default position at once");
    controller.previewPosition(.2,.2,210);saves=saved.size();controller.restoreDefaults(SettingsScope::display);
    check(!controller.positionPending()&&!controller.confirmationRemaining(210)&&controller.configuration().number("hudOffsetY")==0&&saved.size()==saves,"Display Restore at its defaults drops a pending position preview and writes nothing");
    controller.endShortcutCapture();
    SettingsCallbacks absent;SettingsController unsupported(initial,absent);check(unsupported.setShortcut({0x77,2}).has_value()&&settingsShortcut(unsupported.configuration())==SettingsShortcut{},"Absent platform registration reports unavailable rather than pretending success");
    const auto unchanged=unsupported.configuration();rejects([&]{unsupported.previewScale(1.2,std::numeric_limits<double>::infinity());},"Nonfinite caller time rejects");check(unsupported.configuration()==unchanged&&!unsupported.confirmationRemaining(0),"Malformed time leaves preview untouched");
    // P5: settingsSliderDragDelta classifies live slider-drag keys vs full-apply keys.
    {
        const Settings base=Settings::defaults();
        const auto same=settingsSliderDragDelta(base,base);
        check(same.has_value()&&!same->any(),"Unchanged settings yield an empty slider-drag delta");
        {Settings s=base;s.set("parallaxIntensity",1.5);const auto d=settingsSliderDragDelta(base,s);check(d&&d->parallax&&!d->perspective&&!d->backgroundDarkness&&!d->blurAmount&&!d->displayDuration,"parallaxIntensity maps to parallax delta only");}
        {Settings s=base;s.set("perspectiveIntensity",0.4);const auto d=settingsSliderDragDelta(base,s);check(d&&d->perspective&&!d->parallax&&!d->backgroundDarkness&&!d->blurAmount&&!d->displayDuration,"perspectiveIntensity maps to perspective delta only");}
        {Settings s=base;s.set("backgroundDarkness",0.2);const auto d=settingsSliderDragDelta(base,s);check(d&&d->backgroundDarkness&&!d->parallax&&!d->perspective&&!d->blurAmount&&!d->displayDuration,"backgroundDarkness maps to backgroundDarkness delta only");}
        {Settings s=base;s.set("blurAmount",0.3);const auto d=settingsSliderDragDelta(base,s);check(d&&d->blurAmount&&!d->parallax&&!d->perspective&&!d->backgroundDarkness&&!d->displayDuration,"blurAmount maps to blurAmount delta only");}
        {Settings s=base;s.set("displayDuration",15.);const auto d=settingsSliderDragDelta(base,s);check(d&&d->displayDuration&&!d->parallax&&!d->perspective&&!d->backgroundDarkness&&!d->blurAmount,"displayDuration maps to displayDuration delta only");}
        {Settings s=base;s.set("blurAmount",0.2);s.set("parallaxIntensity",0.8);const auto d=settingsSliderDragDelta(base,s);check(d&&d->blurAmount&&d->parallax&&!d->perspective&&!d->backgroundDarkness&&!d->displayDuration,"Multiple live slider keys combine in one delta");}
        for(const auto&[key,val]:std::vector<std::pair<std::string,Json>>{
                {"hudScale",1.2},{"hudOffsetX",0.1},{"hudOffsetY",-0.1},{"levelHUD",true},{"theme","light"},
                {"accentHex","6EDFE8"},{"language","english"},{"clockStyle","dial"},{"reduceMotion",true}}){
            Settings s=base;s.set(key,val);
            check(!settingsSliderDragDelta(base,s).has_value(),"Non-slider-drag key requires a full apply");
            s.set("blurAmount",0.2);
            check(!settingsSliderDragDelta(base,s).has_value(),"Mixed slider and non-slider change requires a full apply");
        }
        {Settings s=base;s.fields.erase("theme");check(!settingsSliderDragDelta(base,s).has_value(),"Removed non-slider key requires a full apply");}
    }
    std::cout<<"Settings controller: "<<checks<<" source and transaction checks passed\n";
}
}
int main(int argc,char**argv){try{check(argc==2,"Pass actual original Settings oracle JSON");std::ifstream input(argv[1],std::ios::binary);check(input.good(),"Open explicit oracle");std::string text{std::istreambuf_iterator<char>(input),{}};run(Json::parse(text,32*1024*1024));return 0;}catch(const std::exception&e){std::cerr<<"Settings after "<<checks<<": "<<e.what()<<'\n';return 1;}}
