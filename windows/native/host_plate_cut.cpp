#include "native/host_plate_cut.hpp"
#include "core/source_camera.hpp"
#include "modules/hud_design_nodes.hpp"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <stdexcept>
#include <utility>

namespace endfield::native {

namespace {
void requireCut(bool value, const char* why) {
    if (!value) throw std::invalid_argument(why);
}
std::string defaultTextureID() {
    static std::atomic<std::uint64_t> serial{};
    return "host.plate.cut:" + std::to_string(serial.fetch_add(1, std::memory_order_relaxed));
}
} // namespace

std::uint32_t hostPlateCutSide() noexcept {
    return static_cast<std::uint32_t>(std::ceil(2 * modules::design::centreBackdropRadius * hostPlateCutScale));
}

core::Rect hostPlateCutBounds() noexcept {
    const double side = hostPlateCutSide() / hostPlateCutScale;
    const auto centre = modules::design::centreBackdropCentre;
    const double radius = modules::design::centreBackdropRadius;
    return {centre.x - radius, centre.y - radius, side, side};
}

#ifdef _WIN32
HostPlateCut::HostPlateCut(std::string textureID)
    : textureID_(textureID.empty() ? defaultTextureID() : std::move(textureID)),
      side_(hostPlateCutSide()),
      mask_{{}, hostPlateCutBounds(), textureID_} {}

bool HostPlateCut::setBoxPlates(const modules::MapCutouts& boxPlates, bool wanted) {
    requireCut(boxPlates.count <= modules::MapCutouts::capacity, "Invalid host plate cut");
    const auto origin = hostPlateCutBounds();
    modules::MapCutouts local;
    for (std::size_t k = 0; k < boxPlates.count; ++k) {
        requireCut(boxPlates.polygons[k].count <= modules::MapCutoutPolygon::capacity, "Invalid host plate cut");
        auto& polygon = local.polygons[local.count++];
        polygon.count = 0;
        for (const auto p : boxPlates.polygons[k].view()) {
            requireCut(std::isfinite(p.x) && std::isfinite(p.y), "Invalid host plate cut point");
            polygon.points[polygon.count++] = {p.x - origin.x, p.y - origin.y};
        }
    }
    const bool changed = wanted_ != wanted || !(local == wantedPlates_);
    wanted_ = wanted;
    if (wanted) wantedPlates_ = local;
    if (changed) current_ = false;
    return changed;
}

void HostPlateCut::unproject(const modules::MapCutouts& clientPlates, const core::Matrix4& staticBox,
                             const core::Matrix4& camera, std::uint32_t pixelWidth, std::uint32_t pixelHeight,
                             double scale, modules::MapCutouts& out) {
    const auto plane = core::Projection::viewport(camera * staticBox, pixelWidth, pixelHeight);
    out.count = 0;
    for (std::size_t k = 0; k < clientPlates.count; ++k) {
        auto& polygon = out.polygons[out.count];
        polygon.count = 0;
        bool inverted = true;
        for (const auto p : clientPlates.polygons[k].view()) {
            const auto q = plane.unproject({p.x * scale, p.y * scale});
            if (!q || !std::isfinite(q->x) || !std::isfinite(q->y)) { inverted = false; break; }
            polygon.points[polygon.count++] = *q;
        }
        if (inverted) ++out.count;
    }
}

void HostPlateCut::update(const std::optional<modules::MapSourceView>& view, const core::Matrix4& staticBox,
                          const core::Matrix4& camera, std::uint32_t pixelWidth, std::uint32_t pixelHeight,
                          double scale, core::Rect viewport, bool enabled) {
    if (!enabled || !view) {
        (void)plan_.clear();
        boxPlates_.count = 0;
        (void)setBoxPlates(boxPlates_, false);
        return;
    }
    (void)plan_.update(*view, viewport);
    unproject(plan_.cutouts(), staticBox, camera, pixelWidth, pixelHeight, scale, boxPlates_);
    staticBox_ = staticBox;
    (void)setBoxPlates(boxPlates_, boxPlates_.count > 0);
}

void HostPlateCut::upload(Renderer& renderer, const std::shared_ptr<const WorkerTexture>& preparedWhite) {
    if (!wanted_) return;
    requireCut(!owner_ || owner_ == &renderer, "Host plate cut renderer mismatch");
    owner_ = &renderer;
    if (resident_ && !renderer.textureRevision(textureID_)) {
        resident_ = false;
        appliedPlates_.count = 0;
        stats_.bytes = 0;
    }
    if (!resident_ && preparedWhite && renderer.preparedOnDevice(*preparedWhite)) {
        renderer.setWorkerTexture(textureID_, ++revision_, preparedWhite);
        resident_ = true;
        appliedPlates_ = {};
        ++stats_.uploads;
        stats_.bytes = std::size_t(side_) * side_;
    }
    if (!resident_) {
        std::vector<std::uint8_t> pixels(std::size_t(side_) * side_ * 4, 255);
        if (const auto region = modules::mapCutoutTexels(wantedPlates_, hostPlateCutScale, side_, side_); !region.empty()) {
            const auto bytes = std::size_t(region.width) * region.height * 4;
            if (maskRegion_.size() < bytes) maskRegion_.resize(bytes + bytes / 2);
            if (maskRow_.size() < region.width) maskRow_.resize(region.width + region.width / 2);
            modules::mapCutoutMask(wantedPlates_, hostPlateCutScale, region,
                                   std::span<std::uint8_t>(maskRegion_.data(), bytes),
                                   std::span<float>(maskRow_.data(), maskRow_.size()));
            for (std::uint32_t y = 0; y < region.height; ++y)
                std::copy_n(maskRegion_.data() + std::size_t(y) * region.width * 4, std::size_t(region.width) * 4,
                            pixels.data() + ((std::size_t(region.y) + y) * side_ + region.x) * 4);
            stats_.stagingBytes = maskRegion_.capacity() + maskRow_.capacity() * sizeof(float);
        }
        renderer.setTexture(textureID_, ++revision_, {side_, side_, pixels, TextureColorSpace::sRGB, TextureFilter::linear, true});
        resident_ = true;
        appliedPlates_ = wantedPlates_;
        ++stats_.uploads;
        stats_.bytes = std::size_t(side_) * side_;
    } else if (!(wantedPlates_ == appliedPlates_)) {
        const auto region = modules::mapCutoutUnion(
            modules::mapCutoutTexels(appliedPlates_, hostPlateCutScale, side_, side_),
            modules::mapCutoutTexels(wantedPlates_, hostPlateCutScale, side_, side_));
        if (!region.empty()) {
            const auto bytes = std::size_t(region.width) * region.height * 4;
            if (maskRegion_.size() < bytes) maskRegion_.resize(bytes + bytes / 2);
            if (maskRow_.size() < region.width) maskRow_.resize(region.width + region.width / 2);
            const std::span<std::uint8_t> pixels(maskRegion_.data(), bytes);
            modules::mapCutoutMask(wantedPlates_, hostPlateCutScale, region, pixels,
                                   std::span<float>(maskRow_.data(), maskRow_.size()));
            renderer.updateTexture(textureID_, ++revision_, region.x, region.y, {region.width, region.height, pixels});
            ++stats_.uploads;
            stats_.stagingBytes = maskRegion_.capacity() + maskRow_.capacity() * sizeof(float);
        }
        appliedPlates_ = wantedPlates_;
    }
    mask_.worldToLocal = core::source::inverseSourceMatrix(staticBox_);
    current_ = true;
}

bool HostPlateCut::release(Renderer& renderer) {
    wanted_ = current_ = false;
    if (!resident_) { owner_ = nullptr; return true; }
    requireCut(!owner_ || owner_ == &renderer, "Host plate cut renderer mismatch");
    if (!renderer.stats().initialized || !renderer.textureRevision(textureID_)) {
        resident_ = false;
        owner_ = nullptr;
        appliedPlates_.count = 0;
        stats_.bytes = 0;
        return true;
    }
    if (!renderer.removeTexture(textureID_)) return false;
    resident_ = false;
    owner_ = nullptr;
    appliedPlates_.count = 0;
    stats_.bytes = 0;
    return true;
}

const std::string* HostPlateCut::texture() const noexcept {
    return wanted_ && resident_ && current_ ? &textureID_ : nullptr;
}

const PlaneAlphaMask* HostPlateCut::mask() const noexcept {
    return wanted_ && resident_ && current_ ? &mask_ : nullptr;
}
#endif

} // namespace endfield::native
