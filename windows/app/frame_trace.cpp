#include "app/frame_trace.hpp"
#include "core/data/file_io.hpp"
#include <algorithm>
#include <cmath>

namespace endfield::app {
namespace {
using Json = ehud::data::Json;

std::uint64_t nextRandom(std::uint64_t& state) noexcept {
    state ^= state >> 12;
    state ^= state << 25;
    state ^= state >> 27;
    return state * 0x2545F4914F6CDD1DULL;
}

double cleanMS(double value) noexcept {
    return std::isfinite(value) && value > 0.0 ? value : 0.0;
}

double percentile(const std::vector<double>& sorted, double fraction) noexcept {
    if (sorted.empty()) return 0.0;
    const double position = std::clamp(fraction, 0.0, 1.0) * static_cast<double>(sorted.size() - 1);
    const auto index = static_cast<std::size_t>(std::ceil(position));
    return sorted[std::min(index, sorted.size() - 1)];
}
} // namespace

FrameTrace::FrameTrace(std::filesystem::path outputPath) : path_(std::move(outputPath)) {
    slowest_.reserve(slowestLimit);
}

std::string_view FrameTrace::stageName(Stage stage) noexcept {
    static constexpr std::array<std::string_view, stageCount> names{
        "total", "frame", "backdrop", "sourcePose", "materials", "nativeLabels",
        "notesPose", "publication", "draw", "pointer", "key", "message", "editTransition", "prepare"};
    return stage < stageCount ? names[stage] : "unknown";
}

std::string_view FrameTrace::activityName(Activity activity) noexcept {
    static constexpr std::array<std::string_view, activityCount> names{
        "idle", "pointer", "wheel", "sliderDrag", "moduleSwitch", "floatingBarEditing"};
    return activity < activityCount ? names[activity] : "idle";
}

FrameTrace::Activity FrameTrace::classify(const Flags& flags) noexcept {
    if (flags.floatingBarEditing) return Activity::floatingBarEditing;
    if (flags.sliderDrag) return Activity::sliderDrag;
    if (flags.moduleSwitch) return Activity::moduleSwitch;
    if (flags.wheel) return Activity::wheelInput;
    if (flags.pointer) return Activity::pointerInput;
    return Activity::idle;
}

void FrameTrace::Bucket::add(const std::array<double, stageCount>& stages, std::uint64_t& rng) {
    ++frames;
    std::array<float, stageCount> compact{};
    for (std::size_t i = 0; i < stageCount; ++i) {
        const double value = cleanMS(stages[i]);
        if (value > maximumMS[i]) maximumMS[i] = value;
        compact[i] = static_cast<float>(value);
    }
    if (samples.size() < sampleCapacity) {
        if (samples.empty()) samples.reserve(sampleCapacity);
        samples.push_back(compact);
        return;
    }
    const std::uint64_t slot = nextRandom(rng) % frames;
    if (slot < sampleCapacity) samples[static_cast<std::size_t>(slot)] = compact;
}

Json FrameTrace::Bucket::toJson() const {
    Json::Object stages;
    std::vector<double> scratch;
    scratch.reserve(samples.size());
    for (std::size_t i = 0; i < stageCount; ++i) {
        scratch.clear();
        for (const auto& row : samples) scratch.push_back(static_cast<double>(row[i]));
        std::sort(scratch.begin(), scratch.end());
        stages[std::string(stageName(static_cast<Stage>(i)))] = Json::Object{
            {"p50", percentile(scratch, 0.50)},
            {"p95", percentile(scratch, 0.95)},
            {"p99", percentile(scratch, 0.99)},
            {"max", maximumMS[i]}};
    }
    return Json::Object{
        {"frames", static_cast<std::int64_t>(frames)},
        {"sampled", static_cast<std::int64_t>(samples.size())},
        {"stages", std::move(stages)}};
}

void FrameTrace::record(const Sample& sample) {
    std::array<double, stageCount> stages{};
    for (std::size_t i = 0; i < stageCount; ++i) stages[i] = cleanMS(sample.stagesMS[i]);
    const Activity activity = classify(sample.flags);
    ++totalFrames_;
    all_.add(stages, rng_);
    activities_[activity].add(stages, rng_);

    const double totalMS = stages[Stage::total];
    if (slowest_.size() < slowestLimit || totalMS > slowest_.back().stagesMS[Stage::total]) {
        SlowFrame row;
        row.index = totalFrames_;
        row.elapsedSeconds = std::isfinite(sample.elapsedSeconds) && sample.elapsedSeconds >= 0.0 ? sample.elapsedSeconds : 0.0;
        row.module = sample.module.empty() ? "none" : sample.module;
        row.activity = activity;
        row.flagBits = sample.flags.bits();
        row.stagesMS = stages;
        if (slowest_.size() < slowestLimit) slowest_.push_back(row);
        else slowest_.back() = row;
        std::size_t pos = slowest_.size() - 1;
        while (pos > 0 && slowest_[pos].stagesMS[Stage::total] > slowest_[pos - 1].stagesMS[Stage::total]) {
            std::swap(slowest_[pos], slowest_[pos - 1]);
            --pos;
        }
    }
}

std::size_t FrameTrace::sampledCount(Activity activity) const noexcept {
    return activity < activityCount ? activities_[activity].samples.size() : 0;
}

Json FrameTrace::report() const {
    Json::Object byActivity;
    if (all_.frames > 0) byActivity["all"] = all_.toJson();
    for (std::size_t i = 0; i < activityCount; ++i) {
        if (activities_[i].frames > 0) byActivity[std::string(activityName(static_cast<Activity>(i)))] = activities_[i].toJson();
    }
    Json::Array slowest;
    for (const auto& row : slowest_) {
        Json::Array flags;
        if (row.flagBits & 1u) flags.push_back("pointer");
        if (row.flagBits & 2u) flags.push_back("wheel");
        if (row.flagBits & 4u) flags.push_back("sliderDrag");
        if (row.flagBits & 8u) flags.push_back("moduleSwitch");
        if (row.flagBits & 16u) flags.push_back("floatingBarEditing");
        Json::Object stages;
        for (std::size_t i = 1; i < stageCount; ++i) {
            stages[std::string(stageName(static_cast<Stage>(i)))] = row.stagesMS[i];
        }
        slowest.push_back(Json::Object{
            {"frame", static_cast<std::int64_t>(row.index)},
            {"elapsedSeconds", row.elapsedSeconds},
            {"module", std::string(row.module)},
            {"activity", std::string(activityName(row.activity))},
            {"flags", std::move(flags)},
            {"totalMS", row.stagesMS[Stage::total]},
            {"stages", std::move(stages)}});
    }
    return Json::Object{
        {"schema", 1},
        {"numericAndModuleNamesOnly", true},
        {"scope", "EndfieldHUD per-frame stage timings by activity; numbers and module names only"},
        {"totalFrames", static_cast<std::int64_t>(totalFrames_)},
        {"sampleCapacityPerActivity", static_cast<std::int64_t>(sampleCapacity)},
        {"slowestLimit", static_cast<std::int64_t>(slowestLimit)},
        {"activities", std::move(byActivity)},
        {"slowestFrames", std::move(slowest)}};
}

bool FrameTrace::write() const {
    if (path_.empty()) return false;
    std::error_code ignored;
    if (path_.has_parent_path()) std::filesystem::create_directories(path_.parent_path(), ignored);
    const std::string encoded = report().encode(fileByteLimit);
    ehud::data::detail::replaceFile(path_, ehud::data::detail::readFile(path_, fileByteLimit), encoded, fileByteLimit);
    return true;
}

} // namespace endfield::app
