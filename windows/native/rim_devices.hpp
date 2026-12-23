#pragma once

#include "core/source_rim_meters.hpp"
#include "native/display_service.hpp"
#include <functional>
#include <memory>
#include <optional>
#include <string_view>

namespace endfield::native {
class AudioRuntime;
class RimDevices;

// One connection to one built-in panel. The factory, all operations and
// destruction run on the same worker. A change signal may arrive on any thread.
class BrightnessPanel {
public:
    using Signal = std::function<void()>;
    using Factory = std::function<std::unique_ptr<BrightnessPanel>(std::u16string_view, Signal)>;
    virtual ~BrightnessPanel() = default;
    virtual std::optional<double> read() = 0; // share [0,1], unknown hides the control
    virtual bool set(double share) = 0;
};

#ifdef _WIN32
BrightnessPanel::Factory nativeBrightnessPanel();
#endif

// HUDRimControl / HUDRimGesture. The thumb holds its whole percent while
// dragged. Ending or cancelling reveals the latest device value.
class RimDeviceControl final {
public:
    std::optional<core::source::RimReading> reading() const noexcept;
    bool isDragging() const noexcept { return gesture_.has_value(); }
    bool begin(double fraction);
    void drag(double fraction);
    void end() noexcept;
    void cancel() noexcept { end(); }
    void adjust(double percent); // UI Automation, no gesture
private:
    friend class RimDevices;
    std::optional<core::source::RimReading> value_;
    std::optional<double> gesture_;
    bool unmuting_{};
    std::function<bool()> unmute_;
    std::function<void(double)> write_;
    bool publish(std::optional<core::source::RimReading>, bool changedTarget = false);
};

// Owner-thread facade. The production audio runtime outlives the controls.
// Its existing wake message may also deliver the panel's notice. Call drain
// after draining audio, even if there was no new audio snapshot.
class RimDevices final {
public:
    using Notice = std::function<void()>;
    RimDevices(); // diagnostic fixture, no hardware or native workers
    RimDevices(AudioRuntime*, Notice);
    RimDevices(AudioRuntime*, Notice, BrightnessPanel::Factory);
    ~RimDevices();
    RimDevices(const RimDevices&) = delete;
    RimDevices& operator=(const RimDevices&) = delete;
    RimDeviceControl& volume() noexcept { return volume_; }
    RimDeviceControl& brightness() noexcept { return brightness_; }
    const RimDeviceControl& volume() const noexcept { return volume_; }
    const RimDeviceControl& brightness() const noexcept { return brightness_; }
    bool setVolumePresented(bool);
    bool setBrightnessDisplay(const DisplayDescriptor*, bool refresh = false);
    bool drain();
    void stop() noexcept;
private:
    struct State;
    std::unique_ptr<State> state_;
    RimDeviceControl volume_, brightness_;
    bool updateVolume();
};
}
