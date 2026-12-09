#include "modules/display_center_logo.hpp"
#include "core/data/data_store.hpp"
#include "modules/artwork_scaling.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <stdexcept>

namespace endfield::modules {
namespace {
constexpr auto& identifiers = ehud::data::SettingsChoices::centerLogos; // CenterLogoChoice order
void need(bool value, const char* message) { if (!value) throw std::invalid_argument(message); }
} // namespace

std::optional<CenterLogoChoice> centerLogoChoice(std::string_view value) noexcept {
    for (std::size_t n = 0; n < identifiers.size(); ++n) if (identifiers[n] == value) return static_cast<CenterLogoChoice>(n);
    return std::nullopt;
}
std::string_view centerLogoIdentifier(CenterLogoChoice choice) noexcept { return identifiers[static_cast<std::size_t>(choice)]; }
std::string centerLogoTitle(CenterLogoChoice choice, core::Language language) {
    switch (choice) {
    case CenterLogoChoice::endfield: return "Endfield";
    case CenterLogoChoice::rhodesIsland: return core::localized("Rhodes Island", "罗德岛", language);
    case CenterLogoChoice::babel: return core::localized("Babel", "巴别塔", language);
    case CenterLogoChoice::rhineLab: return core::localized("Rhine Lab", "莱茵生命", language);
    case CenterLogoChoice::custom: return core::localized("Custom", "自定", language);
    }
    return {};
}
std::string_view centerLogoPresetFile(CenterLogoChoice choice) noexcept {
    switch (choice) {
    case CenterLogoChoice::rhodesIsland: return "rhodesIsland.png";
    case CenterLogoChoice::babel: return "babel.png";
    case CenterLogoChoice::rhineLab: return "rhineLab.png";
    default: return {};
    }
}
std::optional<std::string> centerLogoRevision(std::string_view value) noexcept {
    return ehud::data::canonicalUUID(value);
}

std::optional<CenterLogoBounds> centerLogoVisibleBounds(const CenterLogoBitmap& image) {
    need(image.width > 0 && image.height > 0 && image.rgba.size() == std::size_t(image.width) * image.height * 4, "Invalid center logo bitmap");
    unsigned left = image.width, top = image.height, right = 0, bottom = 0;
    bool any = false;
    for (unsigned y = 0; y < image.height; ++y)
        for (unsigned x = 0; x < image.width; ++x)
            if (image.rgba[(std::size_t(y) * image.width + x) * 4 + 3] > 8) {
                left = std::min(left, x); right = std::max(right, x);
                top = std::min(top, y); bottom = std::max(bottom, y); any = true;
            }
    if (!any) return std::nullopt;
    return CenterLogoBounds{left, top, right - left + 1, bottom - top + 1};
}
double centerLogoShadowBlur(unsigned croppedHeight) noexcept { return double(croppedHeight) * 3.5 / centerLogoDefaultHeight; }

std::optional<CenterLogoArtwork> centerLogoArtwork(const CenterLogoBitmap& image) {
    const auto bounds = centerLogoVisibleBounds(image);
    if (!bounds) return std::nullopt;
    const unsigned w = bounds->width, h = bounds->height;
    need(w <= 16384 && h <= 16384, "Center logo exceeds the source context limit");
    // The cropped content drawn into a premultipliedLast context.
    const std::size_t count = std::size_t(w) * h;
    std::vector<double> alpha(count);
    std::vector<std::array<double, 3>> premultiplied(count);
    for (unsigned y = 0; y < h; ++y)
        for (unsigned x = 0; x < w; ++x) {
            const auto* p = &image.rgba[(std::size_t(y + bounds->y) * image.width + (x + bounds->x)) * 4];
            const double a = p[3] / 255.0;
            const auto i = std::size_t(y) * w + x;
            alpha[i] = a;
            for (unsigned c = 0; c < 3; ++c) premultiplied[i][c] = std::round(p[c] * a) / 255.0;
        }
    // CGContext.setShadow(offset: .zero, blur: b, white .7): the content's
    // alpha blurred, clipped to the context, composited under the content
    // (source over). Core Graphics' kernel is matched by a Gaussian of
    // variance (b / 2)^2 + 1/2 (tests/display_center_logo_tests.cpp compares
    // the Mac oracle within a few premultiplied levels).
    const double blur = centerLogoShadowBlur(h);
    const auto kernel = artworkGaussian(std::sqrt(blur * blur / 4 + .5));
    const int radius = static_cast<int>(kernel.size() / 2);
    std::vector<double> horizontal(count), shadow(count);
    for (unsigned y = 0; y < h; ++y)
        for (unsigned x = 0; x < w; ++x) {
            double sum = 0;
            for (int k = -radius; k <= radius; ++k) {
                const int sx = int(x) + k;
                if (sx >= 0 && sx < int(w)) sum += kernel[std::size_t(k + radius)] * alpha[std::size_t(y) * w + std::size_t(sx)];
            }
            horizontal[std::size_t(y) * w + x] = sum;
        }
    for (unsigned y = 0; y < h; ++y)
        for (unsigned x = 0; x < w; ++x) {
            double sum = 0;
            for (int k = -radius; k <= radius; ++k) {
                const int sy = int(y) + k;
                if (sy >= 0 && sy < int(h)) sum += kernel[std::size_t(k + radius)] * horizontal[std::size_t(sy) * w + x];
            }
            shadow[std::size_t(y) * w + x] = .7 * sum;
        }
    CenterLogoArtwork out;
    out.width = w; out.height = h;
    out.texturePixels.resize(count * 4);
    for (unsigned y = 0; y < h; ++y)
        for (unsigned x = 0; x < w; ++x) {
            const auto i = std::size_t(y) * w + x;
            const double a = alpha[i], s = shadow[i] * (1 - a);
            // 8-bit premultiplied result of the shadowed draw.
            const auto quantize = [](double v) { return static_cast<unsigned>(std::lround(std::clamp(v, 0.0, 1.0) * 255)); };
            const unsigned outA = quantize(a + s);
            // texturePixels: unpremultiplied once, bottom-origin rows.
            auto* t = &out.texturePixels[(std::size_t(h - 1 - y) * w + x) * 4];
            for (unsigned c = 0; c < 3; ++c) {
                const unsigned premultipliedValue = std::min(quantize(premultiplied[i][c] + s), outA);
                t[c] = outA == 0 ? 0 : static_cast<std::uint8_t>(std::min(255u, (premultipliedValue * 255u + outA / 2) / outA));
            }
            t[3] = static_cast<std::uint8_t>(outA);
        }
    out.displayHeight = centerLogoDefaultHeight;
    out.displayWidth = double(w) * centerLogoDefaultHeight / double(h);
    return out;
}

namespace {
// HUDMenu.Icon.raster: `pixel(u, v)` is the straight RGBA of the source's
// top-left pixel (u, v); aspect-fit into width x height box px at max(1,
// min(8, ceil(scale))) pixels per box px, the longer side bounded by
// `maximumSide`, resampled with a box filter on premultiplied pixels.
template <class Pixel>
CenterLogoBitmap fitted(unsigned sourceWidth, unsigned sourceHeight, Pixel pixel, double width, double height, double scale, unsigned maximumSide) {
    need(std::isfinite(width) && std::isfinite(height) && width > 0 && height > 0 && maximumSide > 0, "Invalid center logo chooser size");
    const double ratio = std::min(width / sourceWidth, height / sourceHeight);
    const double pixels = std::max(1., std::min(8., std::isfinite(scale) ? std::ceil(scale) : 2.));
    double w = std::max(1., std::round(sourceWidth * ratio * pixels)), h = std::max(1., std::round(sourceHeight * ratio * pixels));
    if (const double over = std::max(w, h) / maximumSide; over > 1) { w = std::max(1., std::round(w / over)); h = std::max(1., std::round(h / over)); }
    CenterLogoBitmap out{unsigned(w), unsigned(h), std::vector<std::uint8_t>(std::size_t(w) * std::size_t(h) * 4)};
    const double sx = double(sourceWidth) / w, sy = double(sourceHeight) / h;
    for (unsigned y = 0; y < out.height; ++y)
        for (unsigned x = 0; x < out.width; ++x) {
            // The source area this pixel covers, weighted by coverage (box filter), premultiplied.
            const double x0 = x * sx, x1 = (x + 1) * sx, y0 = y * sy, y1 = (y + 1) * sy;
            std::array<double, 4> sum{};
            double area = 0;
            for (unsigned v = unsigned(y0); v < std::min<unsigned>(sourceHeight, unsigned(std::ceil(y1))); ++v)
                for (unsigned u = unsigned(x0); u < std::min<unsigned>(sourceWidth, unsigned(std::ceil(x1))); ++u) {
                    const double weight = (std::min(x1, u + 1.) - std::max(x0, double(u))) * (std::min(y1, v + 1.) - std::max(y0, double(v)));
                    if (weight <= 0) continue;
                    const std::uint8_t* p = pixel(u, v);
                    const double a = p[3] / 255.;
                    for (unsigned k = 0; k < 3; ++k) sum[k] += weight * a * p[k];
                    sum[3] += weight * p[3];
                    area += weight;
                }
            auto* o = &out.rgba[(std::size_t(y) * out.width + x) * 4];
            if (area <= 0 || sum[3] <= 0) { std::fill_n(o, 4, std::uint8_t{}); continue; }
            const double a = sum[3] / area;
            for (unsigned k = 0; k < 3; ++k) o[k] = std::uint8_t(std::clamp(std::lround(sum[k] / area * 255. / a), 0l, 255l));
            o[3] = std::uint8_t(std::clamp(std::lround(a), 0l, 255l));
        }
    return out;
}
} // namespace
CenterLogoBitmap centerLogoChooserImage(const CenterLogoArtwork& art, double width, double height, double scale, unsigned maximumSide) {
    need(art.width > 0 && art.height > 0 && art.texturePixels.size() == std::size_t(art.width) * art.height * 4, "Invalid center logo artwork");
    return fitted(art.width, art.height, [&](unsigned u, unsigned v) { return &art.texturePixels[(std::size_t(art.height - 1 - v) * art.width + u) * 4]; }, // bottom-origin rows
        width, height, scale, maximumSide);
}
CenterLogoBitmap centerLogoRaster(const CenterLogoBitmap& image, double width, double height, double scale, unsigned maximumSide) {
    need(image.width > 0 && image.height > 0 && image.rgba.size() == std::size_t(image.width) * image.height * 4, "Invalid center logo bitmap");
    return fitted(image.width, image.height, [&](unsigned u, unsigned v) { return &image.rgba[(std::size_t(v) * image.width + u) * 4]; },
        width, height, scale, maximumSide);
}
CenterLogoBitmap centerLogoWordmark(const CenterLogoBitmap& source) {
    need(source.width > 0 && source.height > 0 && source.rgba.size() == std::size_t(source.width) * source.height * 4, "Invalid center logo bitmap");
    const double unit = double(source.width) / 430;
    const auto top = unsigned(std::clamp(std::floor(142 * unit), 0., double(source.height)));
    const auto bottom = unsigned(std::clamp(std::ceil(225 * unit), double(top), double(source.height)));
    need(bottom > top, "The ENDFIELD INDUSTRIES source is too short");
    CenterLogoBitmap out{source.width, bottom - top, {}};
    out.rgba.assign(source.rgba.begin() + std::ptrdiff_t(std::size_t(top) * source.width * 4), source.rgba.begin() + std::ptrdiff_t(std::size_t(bottom) * source.width * 4));
    return out;
}
std::string centerLogoErrorText(CenterLogoError error, core::Language language, std::string_view detail, bool pointer) {
    if (error == CenterLogoError::persistence && pointer) return core::localized("The pointer could not be saved: ", "无法保存鼠标指针：", language) + std::string(detail);
    switch (error) {
    case CenterLogoError::invalidImage: return core::localized("Choose a readable image file", "请选择可读取的图片文件", language);
    case CenterLogoError::imageTooLarge: return core::localized("Choose an image no larger than 32 MB", "请选择不超过 32 MB 的图片", language);
    case CenterLogoError::imageDimensionsTooLarge:
        return core::localized("Choose an image no larger than 64 megapixels or 16,384 pixels on either side", "请选择不超过 6400 万像素、且单边不超过 16,384 像素的图片", language);
    case CenterLogoError::noVisiblePixels: return core::localized("Choose an image with visible pixels", "请选择有可见内容的图片", language);
    case CenterLogoError::persistence: return core::localized("The center logo could not be saved: ", "无法保存中心标志：", language) + std::string(detail);
    }
    return {};
}
} // namespace endfield::modules
