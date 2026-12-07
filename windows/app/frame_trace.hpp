#pragma once
#include "core/data/json.hpp"
#include <array>
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <string_view>
#include <vector>

// Opt-in per-frame timing trace (ENDFIELDHUD_FRAME_TRACE=1 ->
// Diagnostics/frame-trace.json at quit). Records only numbers and stable
// module/activity/stage names, with bounded in-memory sample reservoirs per
// activity and a bounded list of the 50 slowest frames.
namespace endfield::app {

class FrameTrace final {
public:
    enum Stage : std::size_t {
        total = 0,
        frame,
        backdrop,
        sourcePose,
        materials,
        nativeLabels,
        notesPose,
        publication,
        draw,
        pointer,
        key,
        message,
        editTransition,
        prepare,
        stageCount
    };

    enum Activity : std::size_t {
        idle = 0,
        pointerInput,
        wheelInput,
        sliderDrag,
        moduleSwitch,
        floatingBarEditing,
        activityCount
    };

    struct Flags {
        bool pointer{};
        bool wheel{};
        bool sliderDrag{};
        bool moduleSwitch{};
        bool floatingBarEditing{};
        std::uint8_t bits() const noexcept {
            return static_cast<std::uint8_t>((pointer ? 1u : 0u) | (wheel ? 2u : 0u) |
                (sliderDrag ? 4u : 0u) | (moduleSwitch ? 8u : 0u) | (floatingBarEditing ? 16u : 0u));
        }
    };

    struct Sample {
        double elapsedSeconds{};
        std::string_view module{"none"};
        Flags flags{};
        std::array<double, stageCount> stagesMS{};
    };

    static constexpr std::size_t sampleCapacity = 2048;
    static constexpr std::size_t slowestLimit = 50;
    static constexpr std::size_t fileByteLimit = 2 * 1024 * 1024;

    explicit FrameTrace(std::filesystem::path outputPath);

    static std::string_view stageName(Stage) noexcept;
    static std::string_view activityName(Activity) noexcept;
    static Activity classify(const Flags&) noexcept;

    void record(const Sample&);
    std::uint64_t totalFrames() const noexcept { return totalFrames_; }
    std::size_t sampledCount(Activity) const noexcept;
    std::size_t slowestCount() const noexcept { return slowest_.size(); }
    const std::filesystem::path& path() const noexcept { return path_; }

    ehud::data::Json report() const;
    // Writes report() atomically to path(); returns false when path is empty.
    bool write() const;

private:
    struct Bucket {
        std::uint64_t frames{};
        std::array<double, stageCount> maximumMS{};
        std::vector<std::array<float, stageCount>> samples;
        void add(const std::array<double, stageCount>& stages, std::uint64_t& rng);
        ehud::data::Json toJson() const;
    };
    struct SlowFrame {
        std::uint64_t index{};
        double elapsedSeconds{};
        std::string_view module;
        Activity activity{Activity::idle};
        std::uint8_t flagBits{};
        std::array<double, stageCount> stagesMS{};
    };

    std::filesystem::path path_;
    std::uint64_t totalFrames_{};
    std::uint64_t rng_{0x9E3779B97F4A7C15ULL};
    Bucket all_;
    std::array<Bucket, activityCount> activities_;
    std::vector<SlowFrame> slowest_;
};

} // namespace endfield::app
