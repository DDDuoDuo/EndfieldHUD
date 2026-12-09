#include "modules/display_pointer.hpp"
#include "core/data/data_store.hpp"
#include "core/data/json.hpp"
#include "native/source_cursor.hpp" // the Endfield pointer's size (constants only)
#include <algorithm>
#include <cmath>

namespace endfield::modules {
namespace {
constexpr auto& identifiers = ehud::data::SettingsChoices::pointerStyles; // PointerStyle order
// The cursor's largest side (native::SourceCursor::fromPixels).
constexpr unsigned cursorMaximumSide = 256;
}

std::optional<PointerStyle> pointerStyle(std::string_view value) noexcept {
    for (std::size_t n = 0; n < identifiers.size(); ++n) if (identifiers[n] == value) return static_cast<PointerStyle>(n);
    return std::nullopt;
}
std::string_view pointerIdentifier(PointerStyle style) noexcept { return identifiers[static_cast<std::size_t>(style)]; }
unsigned pointerClickPixel(double fraction, unsigned size) noexcept {
    if (!size) return 0;
    const double clamped = std::isfinite(fraction) ? std::clamp(fraction, 0., 1.) : 0.;
    return std::min(size - 1, unsigned(std::floor(clamped * size)));
}
std::optional<PointerManifest> pointerManifest(std::string_view text) {
    try {
        const auto json = ehud::data::Json::parse(text, 64 * 1024);
        const auto whole = [](const ehud::data::Json& value) -> std::optional<unsigned> {
            if (!value.isNumber() || !std::isfinite(value.number()) || value.number() < 0 || value.number() > 65535 || std::floor(value.number()) != value.number()) return std::nullopt;
            return unsigned(value.number());
        };
        const auto width = whole(json["width"]), height = whole(json["height"]);
        const auto x = whole(json["hotspot"]["x"]), y = whole(json["hotspot"]["y"]);
        const auto& scale = json["draw_scale"];
        const auto& sha = json["png_sha256"];
        if (!width || !height || !x || !y || !scale.isNumber() || !std::isfinite(scale.number()) || !sha.isString()) return std::nullopt;
        return PointerManifest{*width, *height, *x, *y, scale.number(), sha.string()};
    } catch (...) { return std::nullopt; }
}
std::optional<PointerArt> prtsPointerArt(const CenterLogoBitmap& decoded, const PointerManifest& manifest) {
    if (decoded.width != manifest.width || decoded.height != manifest.height || decoded.rgba.size() != std::size_t(decoded.width) * decoded.height * 4 ||
        manifest.hotspotX >= decoded.width || manifest.hotspotY >= decoded.height || !(manifest.drawScale > 0)) return std::nullopt;
    auto drawn = centerLogoRaster(decoded, decoded.width * manifest.drawScale, decoded.height * manifest.drawScale, 1, cursorMaximumSide);
    // The click point stays on the tip, on a whole pixel as Endfield's and a custom picture's are.
    const auto x = unsigned(std::round(double(manifest.hotspotX * drawn.width) / decoded.width));
    const auto y = unsigned(std::round(double(manifest.hotspotY * drawn.height) / decoded.height));
    return PointerArt{std::move(drawn), std::min(x, drawn.width - 1), std::min(y, drawn.height - 1)};
}
std::optional<PointerArt> customPointerArt(const CenterLogoBitmap& source, double clickX, double clickY) {
    const auto bounds = centerLogoVisibleBounds(source);
    if (!bounds) return std::nullopt;
    CenterLogoBitmap visible{bounds->width, bounds->height, std::vector<std::uint8_t>(std::size_t(bounds->width) * bounds->height * 4)};
    for (unsigned y = 0; y < bounds->height; ++y)
        std::copy_n(&source.rgba[(std::size_t(bounds->y + y) * source.width + bounds->x) * 4], std::size_t(bounds->width) * 4,
                    &visible.rgba[std::size_t(y) * bounds->width * 4]);
    auto image = centerLogoRaster(visible, native::originalCursorSide, native::originalCursorSide, 1, cursorMaximumSide);
    const auto x = pointerClickPixel(clickX, image.width), y = pointerClickPixel(clickY, image.height);
    return PointerArt{std::move(image), x, y};
}
std::vector<std::uint8_t> pointerCursorPixels(const CenterLogoBitmap& image) {
    std::vector<std::uint8_t> out(image.rgba.size());
    for (std::size_t i = 0; i + 3 < image.rgba.size(); i += 4) {
        const unsigned a = image.rgba[i + 3];
        const auto premultiplied = [a](unsigned c) { return std::uint8_t((c * a + 127) / 255); };
        out[i] = premultiplied(image.rgba[i + 2]); out[i + 1] = premultiplied(image.rgba[i + 1]); out[i + 2] = premultiplied(image.rgba[i]);
        out[i + 3] = std::uint8_t(a);
    }
    return out;
}
} // namespace endfield::modules
