#pragma once
// App shortcut artwork shared by the redesigned + Add App screen and the
// right-hand navigation: the port of Sources/AppShortcutArtwork.swift
// (placedImage / trimmedImage) and of HUDSourceDesktopIconLayout
// (Sources/HUDSourceDesktopNavigationLayout.swift:9-58). SHELL-41/46/106/108.
//
// The tile artwork of every preset (the near-black glyph on the accent tile,
// and the App icon fallback glyph in white .93 when an application has no
// icon) is the Mac's own trimmed raster: tools/app_shortcut_reference.sh
// renders AppShortcutArtwork.placedImage from the unchanged sources and
// writes it to resources/app-shortcut/presets/<preset>.png; artwork.json
// lists each file with its SHA-256, pixel size and the frame the Mac places
// it in (the 40 x 40 tile's 30-point box at (5, 5)). The redesigned glyphs
// (Music, Play, Brush, Camera, the fallback grid) are therefore drawn exactly
// as the Mac draws them, cut-outs included; nothing re-implements them here.
// The side list keeps its own exported templates
// (resources/watch-appearance, NativeWatchAppearance); only an application's
// own icon is trimmed at run time (trimDesktopIcon, below).
//
// Content events only: parsing once, trimming and averaging once per
// extracted icon on the owner's worker. No platform call.
#include "core/data/json.hpp"
#include "core/localization.hpp"
#include "core/scene.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <vector>

namespace endfield::modules {
// HUDSourceDesktopIconLayout.box / glyphFrame: every desktop button icon is
// drawn in a 32-point box, centred and sized by its visible ink. The bounding
// area is that of a 23 x 23 square scaled by (0.56 / coverage)^(1/4), where
// coverage is the painted share of the bounds (0.56, the module artwork's
// median, when nothing is painted), and no side passes 28. A non-positive or
// non-finite size is 26 x 26.
// Inline (header only): the native side list (native/watch_appearance.cpp)
// places a trimmed application icon with it without linking this library.
inline constexpr double desktopIconBox = 32;
inline constexpr double desktopIconMaximumSide = 28;
inline constexpr double desktopIconSquareSide = 23;
inline constexpr double desktopIconReferenceCoverage = 0.56;
inline core::Rect desktopIconGlyphFrame(double width, double height, double coverage) noexcept {
    double w = 26, h = 26;
    if (width > 0 && height > 0 && std::isfinite(width) && std::isfinite(height)) {
        const double painted = coverage > 0 && std::isfinite(coverage) ? std::min(1.0, coverage) : desktopIconReferenceCoverage;
        const double optical = desktopIconSquareSide * std::sqrt(std::sqrt(desktopIconReferenceCoverage / painted));
        const double scale = std::min(desktopIconMaximumSide / std::max(width, height), optical / std::sqrt(width * height));
        w = width * scale; h = height * scale;
    }
    return {(desktopIconBox - w) / 2, (desktopIconBox - h) / 2, w, h};
}
// HUDSourceDesktopIconLayout.coverage of a raster: the mean alpha (0...1) of
// its pixels, `stride` bytes apart with alpha at `alphaOffset`. The Mac draws
// the image stretched into a 64 x 64 alpha grid with high-quality
// interpolation and averages that; the exact mean differs from it only by the
// grid's resampling and rounding.
inline double desktopIconCoverage(std::span<const std::uint8_t> pixels, std::size_t stride, std::size_t alphaOffset) noexcept {
    if (stride == 0 || alphaOffset >= stride || pixels.size() < stride) return 0;
    const std::size_t count = pixels.size() / stride;
    std::uint64_t painted = 0;
    for (std::size_t i = 0; i < count; ++i) painted += pixels[i * stride + alphaOffset];
    return double(painted) / (double(count) * 255);
}

// HUDSourceDesktopIconLayout.image: a 96 x 96 straight-RGBA icon cropped to
// its pixels with alpha above 8 (the Mac draws the source aspect-fit into a
// 96-pixel square first; Windows icons are already that square,
// native::appShortcutIconPixels). Nothing visible: nullopt (the Mac keeps the
// source). Throws std::invalid_argument for another size or a short buffer.
struct TrimmedShortcutIcon {
    unsigned width{}, height{};
    std::vector<std::uint8_t> straightRGBA;
};
inline constexpr unsigned trimmedIconSide = 96;
std::optional<TrimmedShortcutIcon> trimDesktopIcon(unsigned width, unsigned height, std::span<const std::uint8_t> straightRGBA);

// AppShortcutCanvas.averageColor (:302-319): the icon drawn into an 8 x 8
// premultiplied sRGB context (one byte a channel), the premultiplied colour
// sums of its 64 cells over their coverage, x .72, then scaled down to a
// Rec. 709 luminance of at most .55; nullopt without coverage (the canvas then
// uses #2A2A2A). Each cell is the rounded area average of the pixels it
// covers. CoreGraphics' medium-quality filter rounds a cell differently in
// some cases (at most 1 of 255 per cell, measured on synthetic 96-pixel icons;
// its fixed-point resampler is not documented), so the colour can differ from
// the Mac's by under 1/255.
std::optional<std::array<double, 3>> shortcutTileColor(unsigned width, unsigned height, std::span<const std::uint8_t> straightRGBA);

// resources/app-shortcut/artwork.json (version 2).
struct ShortcutPresetArtwork {
    std::string id, english, simplifiedChinese; // AppShortcutIcon raw value and title pair
    std::string file, sha256;                   // presets/<id>.png under the asset root
    unsigned width{}, height{};                 // the trimmed raster's pixels
    core::Rect frame;                           // its frame in the 40 x 40 tile (placedImage in (5, 5, 30, 30))
    bool operator==(const ShortcutPresetArtwork&) const = default;
};
class AppShortcutArtwork final {
public:
    explicit AppShortcutArtwork(const ehud::data::Json&); // throws std::invalid_argument
    // AppShortcutIcon.allCases order; validShortcutIcon names exactly these.
    std::span<const ShortcutPresetArtwork> presets() const noexcept { return presets_; }
    const ShortcutPresetArtwork* preset(std::string_view id) const noexcept;
    std::string title(std::string_view id, core::Language) const; // AppShortcutIcon.title
private:
    std::vector<ShortcutPresetArtwork> presets_;
};
} // namespace endfield::modules
