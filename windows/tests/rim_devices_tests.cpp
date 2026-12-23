#include "native/rim_devices.hpp"
#include <chrono>
#include <condition_variable>
#include <iostream>
#include <limits>
#include <mutex>
#include <stdexcept>
#include <thread>
#include <vector>
#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <setupapi.h>
#endif

namespace {
namespace n = endfield::native;
using namespace std::chrono_literals;
using endfield::core::source::RimReading;
unsigned checks{};
void check(bool condition, const char* reason) {
    ++checks;
    if (!condition) throw std::runtime_error(reason);
}

struct PanelState {
    std::mutex mutex;
    std::condition_variable cv;
    std::thread::id worker;
    std::optional<double> level = .60;
    bool refuse{}, block{}, differentThread{};
    unsigned notices{}, reads{}, closes{};
    std::vector<std::u16string> opened;
    std::vector<std::pair<std::u16string, double>> writes;
    n::BrightnessPanel::Signal event;

    void observeThread() {
        if (worker == std::thread::id{}) worker = std::this_thread::get_id();
        if (worker != std::this_thread::get_id()) differentThread = true;
    }
    template<class P> void wait(P predicate, const char* operation) {
        std::unique_lock lock(mutex);
        check(cv.wait_for(lock, 5s, predicate), operation);
    }
    void pause(bool pauseRead) {
        std::lock_guard lock(mutex);
        block = pauseRead;
        cv.notify_all();
    }
    void announce(std::optional<double> value) {
        n::BrightnessPanel::Signal wake;
        {std::lock_guard lock(mutex); level = value; wake = event;}
        check(bool(wake), "The followed panel registered its change notice");
        wake();
    }
};

struct Panel final : n::BrightnessPanel {
    PanelState& state;
    std::u16string display;
    Panel(PanelState& s, std::u16string_view id, Signal event) : state(s), display(id) {
        std::lock_guard lock(state.mutex);
        state.observeThread();
        state.opened.push_back(display);
        state.event = std::move(event);
    }
    ~Panel() override {
        std::lock_guard lock(state.mutex);
        state.observeThread();
        ++state.closes;
        state.event = {};
        state.cv.notify_all();
    }
    std::optional<double> read() override {
        std::unique_lock lock(state.mutex);
        state.observeThread();
        ++state.reads;
        const auto value = state.level;
        state.cv.notify_all();
        if (!state.cv.wait_for(lock, 5s, [&]{ return !state.block; })) return {};
        return value;
    }
    bool set(double value) override {
        std::lock_guard lock(state.mutex);
        state.observeThread();
        state.writes.emplace_back(display, value);
        state.cv.notify_all();
        if (state.refuse) return false;
        state.level = value;
        return true;
    }
};

void fixtures() {
    n::RimDevices devices;
    auto& volume = devices.volume();
    auto& brightness = devices.brightness();
    n::DisplayDescriptor display;
    display.persistentID = u"synthetic";
    devices.setBrightnessDisplay(&display);
    check(!volume.begin(.5) && !brightness.begin(.5), "Hidden and external controls stay inert");
    display.internal = true;
    check(devices.setVolumePresented(true) && devices.setBrightnessDisplay(&display), "Fixture controls appear");
    check(volume.reading() == RimReading{55, false} && brightness.reading() == RimReading{60, false}, "Mac state A");
    for (auto* control : {&volume, &brightness}) {
        check(control->begin(.284) && control->reading()->percent == 28, "Press rounds to a whole percent");
        control->adjust(90);
        control->drag(std::numeric_limits<double>::quiet_NaN());
        check(control->reading()->percent == 28, "A gesture ignores automation and nonfinite input");
        control->drag(1.2);
        control->cancel();
        check(!control->isDragging() && control->reading()->percent == 100, "Cancel leaves the live change in place");
        control->adjust(-1);
        check(control->reading()->percent == 0, "Automation clamps to the slider range");
    }
    devices.stop();
    check(!volume.reading() && !brightness.reading(), "Stopping removes the controls");
}

void hybridBrightness() {
    PanelState s;
    n::RimDevices devices(nullptr, [&]{
        std::lock_guard lock(s.mutex);
        ++s.notices;
        s.cv.notify_all();
    }, [&](auto display, auto event) -> std::unique_ptr<n::BrightnessPanel> {
        if (display != u"verified alias") return {};
        return std::make_unique<Panel>(s, display, std::move(event));
    });
    n::DisplayDescriptor route;
    route.hybridCandidate = true;
    route.persistentID = u"verified alias";
    devices.setBrightnessDisplay(&route);
    s.wait([&]{return s.notices == 1;}, "Read the verified alternate panel route");
    check(devices.drain() && devices.brightness().reading() == RimReading{60, false},
          "A verified hybrid route displays the built-in brightness");
    route.persistentID = u"unverified alias";
    devices.setBrightnessDisplay(&route);
    s.wait([&]{return s.notices == 2;}, "Reject the ambiguous panel route");
    devices.drain();
    check(!devices.brightness().reading() && !devices.brightness().begin(.4),
          "An unverified route neither shows stale brightness nor accepts a write");
    devices.stop();
    check(s.writes.empty(), "Discovery never changes panel brightness");
}

void brightness() {
    PanelState s;
    n::RimDevices devices(nullptr, [&]{
        std::lock_guard lock(s.mutex);
        ++s.notices;
        s.cv.notify_all();
    }, [&](auto display, auto event){ return std::make_unique<Panel>(s, display, std::move(event)); });
    auto& meter = devices.brightness();
    n::DisplayDescriptor a, b;
    a.persistentID = u"panel A";
    b.persistentID = u"panel B";
    b.internal = true;
    devices.setBrightnessDisplay(&a);
    check(!meter.reading(), "A real backend is never asked about an external monitor");
    a.internal = true;
    devices.setBrightnessDisplay(&a);
    s.wait([&]{return s.notices == 1;}, "Initial reading");
    check(devices.drain() && meter.reading() == RimReading{60, false}, "The internal panel supplies its level");
    devices.setBrightnessDisplay(&a);
    s.announce(.601);
    s.wait([&]{return s.notices == 2;}, "System change");
    check(!devices.drain(), "Sub-percent drift does not redraw a rail");
    s.pause(true);
    devices.setBrightnessDisplay(&a, true);
    s.wait([&]{return s.reads == 3;}, "A refresh while visible");
    check(meter.begin(.33), "Gesture starts on a known panel");
    meter.drag(.331);
    meter.drag(.75);
    meter.end();
    s.pause(false);
    s.wait([&]{return !s.writes.empty();}, "Coalesced write");
    check(!devices.drain() && meter.reading()->percent == 75, "A read begun before the write cannot restore the old thumb");
    {
        std::lock_guard lock(s.mutex);
        check(s.opened.size() == 1 && s.writes.size() == 1 && s.writes.front().second == .75, "Only the latest whole-percent change reached panel A");
        s.refuse = true;
    }
    meter.adjust(50);
    check(meter.reading()->percent == 50, "Adjust shows its target immediately");
    s.wait([&]{return s.notices == 3;}, "A refused write forces a read");
    check(devices.drain() && meter.reading()->percent == 75, "The refused write restores the panel's own level");
    n::BrightnessPanel::Signal stale;
    {
        std::lock_guard lock(s.mutex);
        s.refuse = false;
        stale = s.event;
    }
    s.pause(true);
    devices.setBrightnessDisplay(&a, true);
    s.wait([&]{return s.reads == 5;}, "Read in progress during a display move");
    meter.begin(.45);
    devices.setBrightnessDisplay(&b);
    check(!meter.isDragging() && !meter.reading(), "Changing screens cancels the gesture and clears the old value");
    stale();
    s.pause(false);
    s.wait([&]{return s.notices == 4;}, "The new display is read");
    check(devices.drain() && meter.reading()->percent == 75, "A late result from panel A cannot reach panel B");
    meter.begin(.75);
    s.announce(std::nullopt);
    s.wait([&]{return s.notices == 5;}, "Loss of adjustment");
    check(devices.drain() && !meter.reading() && !meter.isDragging(), "An undimmable panel loses the thumb");
    s.announce(.4);
    s.wait([&]{return s.notices == 6;}, "The panel becomes adjustable");
    devices.drain();
    meter.adjust(80);
    devices.setBrightnessDisplay(nullptr);
    s.wait([&]{return s.closes == 2;}, "Dismissal ends the second subscription");
    check(!meter.reading(), "No warm value is published while hidden");
    {
        std::lock_guard lock(s.mutex);
        check(s.writes.size() == 3 && s.writes.back().first == b.persistentID && s.writes.back().second == .8,
              "A move drops the queued write, dismissal finishes the new panel's write");
        check(s.reads == 8 && s.opened.size() == 2, "One connection per activation, no polling or late rereads");
    }
    s.pause(true);
    devices.setBrightnessDisplay(&b);
    check(meter.reading() == RimReading{80, false}, "Reopening the same panel can show its last reading");
    meter.adjust(20);
    s.pause(false);
    s.wait([&]{return s.writes.size() == 4;}, "An immediate adjustment on reopening reaches the panel");
    devices.stop();
    stale();
    check(s.writes.back().second == .2 && s.closes == 3, "Stop joins the worker and closes the final subscription");
    check(!s.differentThread && s.worker != std::this_thread::get_id(), "One non-owner thread handles every panel call");
}
}
int main(int argc, char** argv) {
    try {
#ifdef _WIN32
        // Explicit hardware diagnostic. Read only, never part of the synthetic suite.
        if (argc == 2 && std::string_view(argv[1]) == "--probe") {
            SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
            const auto displays = n::readConnectedDisplays();
            std::cout << "Displays " << displays.size() << '\n';
            for (const auto& display : displays) {
                auto panel = n::nativeBrightnessPanel()(display.persistentID, [] {});
                auto level = panel ? panel->read() : std::nullopt;
                std::cout << "Primary " << display.primary << " internal " << display.internal
                          << " hybrid candidate " << display.hybridCandidate
                          << " bound " << bool(panel) << " share " << level.value_or(-1) << '\n';
            }
            // Session 0 does not expose CCD paths. Also inspect the real
            // monitor interfaces directly, still without any writes.
            constexpr GUID monitor{0xe6f07b5f,0xee97,0x4a90,{0xb0,0x76,0x33,0xf5,0x7b,0xf4,0xea,0xa7}};
            const auto devices=SetupDiGetClassDevsW(&monitor,nullptr,nullptr,DIGCF_PRESENT|DIGCF_DEVICEINTERFACE);
            if (devices != INVALID_HANDLE_VALUE) {
                for (DWORD i=0;i<64;++i) {
                    SP_DEVICE_INTERFACE_DATA data{};
                    data.cbSize=sizeof(data);
                    if (!SetupDiEnumDeviceInterfaces(devices,nullptr,&monitor,i,&data)) break;
                    alignas(SP_DEVICE_INTERFACE_DETAIL_DATA_W) BYTE storage[4096]{};
                    auto* detail=reinterpret_cast<SP_DEVICE_INTERFACE_DETAIL_DATA_W*>(storage);
                    detail->cbSize=sizeof(*detail);
                    if (!SetupDiGetDeviceInterfaceDetailW(devices,&data,detail,sizeof(storage),nullptr,nullptr)) continue;
                    const std::wstring path=detail->DevicePath;
                    auto panel=n::nativeBrightnessPanel()(std::u16string(path.begin(),path.end()), [] {});
                    const auto level=panel ? panel->read() : std::nullopt;
                    std::cout << "Device " << i
                              << " bound " << bool(panel) << " share " << level.value_or(-1) << '\n';
                }
                SetupDiDestroyDeviceInfoList(devices);
            }
            return 0;
        }
#else
        (void)argc; (void)argv;
#endif
        fixtures();
        brightness();
        hybridBrightness();
        std::cout << "Rim devices: " << checks << " checks passed (synthetic audio and panels)\n";
        return 0;
    } catch (const std::exception& e) {
        std::cerr << "Rim devices failed after " << checks << ": " << e.what() << '\n';
        return 1;
    }
}
