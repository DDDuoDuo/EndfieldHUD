#include "native/rim_devices.hpp"
#include "native/audio_runtime.hpp"
#include <cmath>
#include <condition_variable>
#include <mutex>
#include <thread>
#include <utility>

namespace endfield::native {
namespace {
using core::source::RimMeters;
using core::source::RimReading;

// HUDBrightnessController. A single queued read and a latest-write mailbox.
// Idle panels wake only for a command or WmiMonitorBrightnessEvent.
class BrightnessWorker final {
    struct Mailbox {
        std::mutex mutex;
        std::condition_variable ready;
        bool active{}, stop{}, changed{}, read{}, posted{};
        std::u16string display;
        std::uint64_t generation{}, writes{};
        std::optional<double> write;
        struct Result { std::optional<double> level; };
        std::optional<Result> result;

        void signal(std::uint64_t subscription) {
            std::lock_guard lock(mutex);
            if (!active || stop || subscription != generation) return;
            read = true;
            ready.notify_one();
        }
    };
    std::shared_ptr<Mailbox> mail_ = std::make_shared<Mailbox>();
    BrightnessPanel::Factory open_;
    RimDevices::Notice notice_;
    std::thread worker_;

    void run() {
        auto& m = *mail_;
        std::unique_ptr<BrightnessPanel> panel;
        std::u16string bound;
        for (;;) {
            std::unique_lock lock(m.mutex);
            m.ready.wait(lock, [&] { return m.stop || m.changed || m.read || m.write; });
            const bool active = m.active && !m.stop;
            const auto display = m.display;
            const auto generation = m.generation, writes = m.writes;
            const auto write = std::exchange(m.write, std::nullopt);
            const bool changed = std::exchange(m.changed, false);
            bool read = std::exchange(m.read, false);
            const bool stop = m.stop;
            lock.unlock();

            // Dismissal leaves an accepted write addressed to its old panel.
            // A move to another display invalidates a pending write instead.
            std::optional<double> level;
            try {
                // A warm thumb can already be dragged as we reconnect.
                if ((active && changed) || display != bound) panel.reset();
                if (!panel && (write || (active && read))) {
                    bound = display;
                    panel = open_(display, [weak = std::weak_ptr<Mailbox>(mail_), generation] {
                        if (const auto pending = weak.lock()) pending->signal(generation);
                    });
                }
                if (write) {
                    // Rebinding can block. Recheck the address and whether
                    // another drag sample superseded this one while opening.
                    lock.lock();
                    const bool current = display == m.display && writes == m.writes;
                    lock.unlock();
                    if (current && (!panel || !panel->set(*write))) read = true;
                }
                if (!active) {
                    panel.reset();
                    if (stop) return;
                    continue;
                }
                if (!read) continue;
                if (panel) level = panel->read();
            } catch (...) {
                panel.reset();
                if (stop) return;
            }
            if (level && (!std::isfinite(*level) || *level < 0 || *level > 1)) level.reset();
            lock.lock();
            if (!m.active || m.stop || generation != m.generation || writes != m.writes) continue;
            m.result = Mailbox::Result{level};
            if (std::exchange(m.posted, true)) continue;
            lock.unlock();
            try { if (notice_) notice_(); }
            catch (...) { std::lock_guard reset(m.mutex); m.posted = false; }
        }
    }
public:
    BrightnessWorker(BrightnessPanel::Factory open, RimDevices::Notice notice)
        : open_(std::move(open)), notice_(std::move(notice)) {}
    ~BrightnessWorker() {
        if (!worker_.joinable()) return;
        { std::lock_guard lock(mail_->mutex); mail_->stop = true; }
        mail_->ready.notify_one();
        worker_.join();
    }
    void present(std::u16string_view display, bool active, bool refresh) {
        if (!open_) return;
        auto& m = *mail_;
        std::lock_guard lock(m.mutex);
        if (m.display != display || m.active != active) {
            if (m.display != display) {
                ++m.writes;
                m.write.reset();
            }
            m.display = display;
            m.active = active;
            ++m.generation;
            m.changed = true;
            m.result.reset();
        } else if (!active || !refresh) return;
        m.read = active;
        if (active && !worker_.joinable()) worker_ = std::thread([this]{ run(); });
        m.ready.notify_one();
    }
    void write(double share) {
        auto& m = *mail_;
        std::lock_guard lock(m.mutex);
        if (!m.active) return;
        ++m.writes;
        m.result.reset(); // includes a completed read still waiting for its owner message
        m.write = share;
        m.ready.notify_one();
    }
    bool drain(std::optional<double>& level) {
        auto& m = *mail_;
        std::lock_guard lock(m.mutex);
        m.posted = false;
        if (!m.result) return false;
        level = m.result->level;
        m.result.reset();
        return true;
    }
};
}

std::optional<RimReading> RimDeviceControl::reading() const noexcept {
    if (!value_ || !gesture_) return value_;
    return RimReading{*gesture_, value_->dimmed && !unmuting_};
}
bool RimDeviceControl::publish(std::optional<RimReading> next, bool changedTarget) {
    const auto old = reading();
    const bool held = isDragging();
    if (!next || changedTarget) end();
    value_ = next;
    return old != reading() || held != isDragging();
}
bool RimDeviceControl::begin(double fraction) {
    if (!value_ || isDragging() || !std::isfinite(fraction)) return false;
    gesture_ = value_->percent;
    unmuting_ = value_->dimmed && unmute_ && unmute_();
    drag(fraction);
    return true;
}
void RimDeviceControl::drag(double fraction) {
    if (!gesture_ || !std::isfinite(fraction)) return;
    const auto percent = RimMeters::percent(fraction);
    if (percent == *gesture_) return;
    gesture_ = percent;
    write_(RimMeters::share(percent));
}
void RimDeviceControl::end() noexcept {
    gesture_.reset();
    unmuting_ = false;
}
void RimDeviceControl::adjust(double percent) {
    if (!value_ || isDragging() || !std::isfinite(percent)) return;
    if (value_->dimmed && unmute_) unmute_();
    write_(RimMeters::share(core::SliderRange::percent().clamp(percent)));
}

struct RimDevices::State {
    VolumeProviderAccess audio;
    BrightnessWorker worker;
    bool fixture{}, volumeShown{}, brightnessShown{};
    std::wstring output;
    std::u16string display;
    std::optional<double> brightness;
    double fixtureVolume = .55; // RimHUDVerification, state A
    State(AudioRuntime* runtime, Notice notice, BrightnessPanel::Factory factory)
        : audio(runtime ? runtime->rimAccess() : VolumeProviderAccess{}),
          worker(std::move(factory), std::move(notice)) {}
};

RimDevices::RimDevices() : RimDevices(nullptr, {}, {}) { state_->fixture = true; }
RimDevices::RimDevices(AudioRuntime* audio, Notice notice)
#ifdef _WIN32
    : RimDevices(audio, std::move(notice), nativeBrightnessPanel()) {}
#else
    : RimDevices(audio, std::move(notice), {}) {}
#endif
RimDevices::RimDevices(AudioRuntime* audio, Notice notice, BrightnessPanel::Factory factory)
    : state_(std::make_unique<State>(audio, std::move(notice), std::move(factory))) {
    volume_.unmute_ = [this] {
        const auto& s = *state_;
        return s.audio.setMute && s.audio.readSnapshot().canSetMute && s.audio.setMute(s.output, false) >= 0;
    };
    volume_.write_ = [this](double share) {
        auto& s = *state_;
        if (s.fixture) {
            s.fixtureVolume = share;
            updateVolume();
        } else if (s.audio.setVolume) s.audio.setVolume(s.output, static_cast<float>(share));
    };
    brightness_.write_ = [this](double share) {
        state_->brightness = share;
        brightness_.publish(RimReading{RimMeters::percent(share), false});
        if (!state_->fixture) state_->worker.write(share);
    };
}
RimDevices::~RimDevices() { stop(); }
void RimDevices::stop() noexcept {
    if (!state_) return;
    try { setVolumePresented(false); } catch (...) { volume_.publish({}); }
    brightness_.publish({});
    state_.reset();
}
bool RimDevices::setVolumePresented(bool show) {
    if (!state_ || show == state_->volumeShown) return false;
    auto& s = *state_;
    if (s.audio.requestActive && s.audio.requestActive(show) < 0 && show) return false;
    s.volumeShown = show;
    return updateVolume();
}
bool RimDevices::updateVolume() {
    auto& s = *state_;
    if (!s.volumeShown) return volume_.publish({});
    if (s.fixture) return volume_.publish(RimReading{RimMeters::percent(s.fixtureVolume), false});
    if (!s.audio.readSnapshot) return false;
    const auto& snapshot = s.audio.readSnapshot();
    if (!snapshot.canSetVolume || !snapshot.volume || snapshot.defaultOutputID.empty()) return volume_.publish({});
    const bool switched = snapshot.defaultOutputID != s.output;
    if (switched) s.output = snapshot.defaultOutputID;
    return volume_.publish(RimReading{RimMeters::percent(*snapshot.volume), snapshot.muted.value_or(false)}, switched);
}
bool RimDevices::setBrightnessDisplay(const DisplayDescriptor* display, bool refresh) {
    if (!state_) return false;
    auto& s = *state_;
    const bool active = display && !display->persistentID.empty() &&
        (display->internal || (display->hybridCandidate && !s.fixture));
    // Preserve a warm reading on dismissal, but never transfer it to another panel.
    const bool moved = display && (!active || s.display != display->persistentID);
    if (moved) {
        s.display = active ? display->persistentID : std::u16string{};
        s.brightness.reset();
        if (s.fixture && active) s.brightness = .60;
    }
    s.brightnessShown = active;
    s.worker.present(s.display, active, refresh);
    if (!active || !s.brightness) return brightness_.publish({});
    return brightness_.publish(RimReading{RimMeters::percent(*s.brightness), false}, moved);
}
bool RimDevices::drain() {
    if (!state_) return false;
    auto& s = *state_;
    const bool changed = updateVolume();
    if (!s.worker.drain(s.brightness) || !s.brightnessShown) return changed;
    std::optional<RimReading> reading;
    if (s.brightness) reading = RimReading{RimMeters::percent(*s.brightness), false};
    return brightness_.publish(reading) || changed;
}
}
