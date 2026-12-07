#include "app/frame_trace.hpp"
#include "core/data/file_io.hpp"
#include <cmath>
#include <filesystem>
#include <iostream>
#include <limits>
#include <stdexcept>
#include <string>

namespace {
namespace fs = std::filesystem;
using endfield::app::FrameTrace;
using Json = ehud::data::Json;

unsigned checks{};
void check(bool value, const std::string& message) {
    ++checks;
    if (!value) throw std::runtime_error(message);
}
bool near(double a, double b, double tol = 1e-3) { return std::abs(a - b) <= tol; }

struct TempDir {
    fs::path path;
    TempDir() {
        path = fs::temp_directory_path() / ("endfield-frame-trace-" + ehud::data::makeUUID());
        fs::create_directories(path);
    }
    ~TempDir() {
        std::error_code ignored;
        fs::remove_all(path, ignored);
    }
};

void classificationAndDisabled() {
    FrameTrace::Flags flags;
    check(FrameTrace::classify(flags) == FrameTrace::Activity::idle, "Empty flags classify as idle");
    flags.pointer = true;
    check(FrameTrace::classify(flags) == FrameTrace::Activity::pointerInput, "Pointer classifies as pointer");
    flags.wheel = true;
    check(FrameTrace::classify(flags) == FrameTrace::Activity::wheelInput, "Wheel takes priority over pointer");
    flags.moduleSwitch = true;
    check(FrameTrace::classify(flags) == FrameTrace::Activity::moduleSwitch, "Module switch takes priority over wheel");
    flags.sliderDrag = true;
    check(FrameTrace::classify(flags) == FrameTrace::Activity::sliderDrag, "Slider drag takes priority over module switch");
    flags.floatingBarEditing = true;
    check(FrameTrace::classify(flags) == FrameTrace::Activity::floatingBarEditing, "Floating bar editing takes top priority");

    FrameTrace disabled({});
    FrameTrace::Sample s;
    s.module = "notes";
    s.stagesMS[FrameTrace::total] = 4.0;
    disabled.record(s);
    check(!disabled.write(), "Empty output path writes no trace file");
}

void exactPercentiles() {
    FrameTrace trace({});
    for (int n = 1; n <= 100; ++n) {
        FrameTrace::Sample s;
        s.elapsedSeconds = n * 0.016;
        s.module = "display";
        s.flags.sliderDrag = true;
        s.flags.pointer = true;
        s.stagesMS[FrameTrace::total] = static_cast<double>(n);
        s.stagesMS[FrameTrace::draw] = static_cast<double>(n) * 0.5;
        s.stagesMS[FrameTrace::prepare] = static_cast<double>(n) * 0.25;
        trace.record(s);
    }
    const auto report = trace.report();
    check(report["totalFrames"].integer() == 100, "Records exact frame count");
    const auto& slider = report["activities"]["sliderDrag"];
    check(slider["frames"].integer() == 100 && slider["sampled"].integer() == 100, "Exact sampling below reservoir capacity");
    const auto& total = slider["stages"]["total"];
    check(near(total["p50"].number(), 51.0) && near(total["p95"].number(), 96.0) &&
          near(total["p99"].number(), 100.0) && near(total["max"].number(), 100.0),
          "Exact p50/p95/p99/max percentiles for 1..100 ms");
    const auto& draw = slider["stages"]["draw"];
    check(near(draw["p50"].number(), 25.5) && near(draw["max"].number(), 50.0), "Per-stage percentiles match draw times");
}

void boundedMemoryAndFileOutput() {
    TempDir temp;
    const auto output = temp.path / "Diagnostics" / "frame-trace.json";
    FrameTrace trace(output);

    // Feed 10,000 frames (> 2048 sample capacity and >> 50 slowest limit).
    for (int n = 0; n < 10000; ++n) {
        FrameTrace::Sample s;
        s.elapsedSeconds = n * 0.01;
        if (n % 5 == 0) {
            s.module = "notes";
        } else if (n % 5 == 1) {
            s.module = "display";
            s.flags.pointer = true;
            s.flags.sliderDrag = true;
        } else if (n % 5 == 2) {
            s.module = "map";
            s.flags.wheel = true;
        } else if (n % 5 == 3) {
            s.module = "power";
            s.flags.moduleSwitch = true;
        } else {
            s.module = "power";
            s.flags.floatingBarEditing = true;
        }
        const double base = 1.0 + static_cast<double>(n % 20) * 0.25;
        s.stagesMS[FrameTrace::total] = base;
        s.stagesMS[FrameTrace::frame] = base * 0.8;
        s.stagesMS[FrameTrace::draw] = base * 0.4;
        s.stagesMS[FrameTrace::notesPose] = base * 0.2;
        if (n == 9998) {
            // Non-finite input must sanitize cleanly to 0.
            s.stagesMS[FrameTrace::prepare] = std::numeric_limits<double>::quiet_NaN();
            s.stagesMS[FrameTrace::backdrop] = -5.0;
        }
        if (n == 9999) {
            // Late spike well past reservoir capacity must remain exact in max and slowestFrames[0].
            s.module = "display";
            s.flags = {};
            s.flags.pointer = true;
            s.flags.sliderDrag = true;
            s.stagesMS[FrameTrace::total] = 123.5;
            s.stagesMS[FrameTrace::frame] = 110.0;
            s.stagesMS[FrameTrace::draw] = 72.25;
            s.stagesMS[FrameTrace::prepare] = 18.75;
        }
        trace.record(s);
    }

    check(trace.totalFrames() == 10000, "Tracks full frame count past reservoir cap");
    for (std::size_t a = 0; a < FrameTrace::activityCount; ++a) {
        check(trace.sampledCount(static_cast<FrameTrace::Activity>(a)) <= FrameTrace::sampleCapacity,
              "In-memory samples per activity stay strictly within sampleCapacity");
    }
    check(trace.slowestCount() == FrameTrace::slowestLimit, "Slowest frame list stays capped at 50");

    check(trace.write(), "Writes Diagnostics/frame-trace.json");
    check(fs::exists(output), "Trace file exists on disk");
    const auto bytes = ehud::data::detail::readFile(output, FrameTrace::fileByteLimit);
    check(bytes.has_value() && !bytes->empty() && bytes->size() <= FrameTrace::fileByteLimit,
          "Written trace file is readable and bounded");

    const auto parsed = Json::parse(*bytes, FrameTrace::fileByteLimit);
    check(parsed["schema"].integer() == 1 && parsed["numericAndModuleNamesOnly"].boolean(), "Schema header present");
    check(parsed["totalFrames"].integer() == 10000, "Persisted total frame count matches");
    check(parsed["activities"]["all"]["sampled"].integer() == static_cast<std::int64_t>(FrameTrace::sampleCapacity),
          "Overall reservoir stays bounded at sampleCapacity");
    check(near(parsed["activities"]["sliderDrag"]["stages"]["total"]["max"].number(), 123.5),
          "Exact maximum survives reservoir sampling");

    const auto& slowest = parsed["slowestFrames"].array();
    check(slowest.size() == FrameTrace::slowestLimit, "Persisted slowestFrames has exactly 50 rows");
    check(slowest[0]["frame"].integer() == 10000 && slowest[0]["module"].string() == "display" &&
          slowest[0]["activity"].string() == "sliderDrag" && near(slowest[0]["totalMS"].number(), 123.5) &&
          near(slowest[0]["stages"]["draw"].number(), 72.25) && near(slowest[0]["stages"]["prepare"].number(), 18.75),
          "Slowest frame keeps its exact index, module, activity, total and stage durations");
    check(slowest[0]["flags"].array().size() == 2 && slowest[0]["flags"].array()[0].string() == "pointer" &&
          slowest[0]["flags"].array()[1].string() == "sliderDrag",
          "Slowest frame keeps its activity flags");
    for (std::size_t i = 1; i < slowest.size(); ++i) {
        check(slowest[i - 1]["totalMS"].number() >= slowest[i]["totalMS"].number(),
              "Slowest frames are sorted descending");
    }
}
} // namespace

int main() {
    try {
        classificationAndDisabled();
        exactPercentiles();
        boundedMemoryAndFileOutput();
        std::cout << "PASS " << checks << " FrameTrace checks\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "FAIL after " << checks << ": " << error.what() << '\n';
        return 1;
    }
}
