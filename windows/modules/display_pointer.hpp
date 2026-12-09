#pragma once
// Settings > Display > Pointer (Mac HUDPointerStyle and HUDPointerArt,
// Sources/HUDPointer.swift, 59413264 and cbdc64c0): the picture the HUD's
// cursor shows, its click point, and the PRTS manifest check. Portable, pure
// artwork like modules/display_center_logo: no file, decoder or cursor. The
// Windows decode lives in native/display_center_logo.hpp, the cursor in
// native/source_cursor.hpp and the binding in app/application_display.cpp.
#include "modules/display_center_logo.hpp"
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace endfield::modules {
// HUDPointerStyle raw values in the preference ("pointerStyle").
enum class PointerStyle : std::uint8_t { endfield, prts, custom };
std::optional<PointerStyle> pointerStyle(std::string_view) noexcept;
std::string_view pointerIdentifier(PointerStyle) noexcept;

// The PRTS pointer: HYPERGRYPH's PRTS cursor artwork, resources/pointers/prts.png
// with prts.json, pinned here as well as by its manifest.
inline constexpr std::string_view prtsPointerSHA256 = "b7314e455cea460922ecb2e8907e75ad51802bb66ae495a50b0d665a73a4ff7c";

// HUDPointerArt: a picture (straight RGBA8, top-left rows) and its click point
// in its pixels from the top-left corner. The cursor shows it at its own size.
struct PointerArt {
    CenterLogoBitmap image;
    unsigned hotspotX{}, hotspotY{};
    bool operator==(const PointerArt&) const = default;
};
// HUDPointerArt.init(image:clickPoint:): `fraction` of `size` pixels (clamped
// to 0...1, rounded down), and 1 lands on the last pixel.
unsigned pointerClickPixel(double fraction, unsigned size) noexcept;

// prts.json: the picture's size, its click point, the draw scale and the
// PNG's SHA-256. nullopt when the manifest does not read.
struct PointerManifest {
    unsigned width{}, height{}, hotspotX{}, hotspotY{};
    double drawScale{};
    std::string pngSHA256;
};
std::optional<PointerManifest> pointerManifest(std::string_view json);
// HUDPointerArt.prts(in:): the decoded prts.png checked against its manifest
// (its size, a click point inside it, a draw scale above 0), then scaled once
// by the draw scale with its click point rounded to a whole pixel. nullopt
// when the check fails.
std::optional<PointerArt> prtsPointerArt(const CenterLogoBitmap& decoded, const PointerManifest&);
// HUDPointerArt.fitted and init(image:clickPoint:): a custom picture with its
// see-through margins trimmed (centerLogoVisibleBounds), fitted into the
// Endfield pointer's box (native::originalCursorSide) with its ratio kept, clicking at the fractions
// `clickX`, `clickY`. nullopt when nothing in it shows.
std::optional<PointerArt> customPointerArt(const CenterLogoBitmap& source, double clickX, double clickY);
// The picture as premultiplied BGRA (native::SourceCursor::fromPixels).
std::vector<std::uint8_t> pointerCursorPixels(const CenterLogoBitmap&);
} // namespace endfield::modules
