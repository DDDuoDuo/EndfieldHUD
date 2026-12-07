#pragma once
// Host cut for the source shell's Storage and Activity Monitor plates
// (SystemHUDView.applySourceMapOcclusion / updateMapOcclusionPresentation,
// HUDSourceWatchView.desktopMapOcclusionEnabled, Mac 94716dfe).
// Shared by the Map and Personal ID (while its page shows background art):
// projects the plates' sprite-mesh contours into client points, unprojects
// them onto the static content-box plane, and keeps one updatable A8 alpha
// mask texture covering the 860 px centre backdrop square.
#include "core/map_source_cutout.hpp"
#include "core/motion.hpp"
#include "core/source_desktop_chrome.hpp"
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <vector>
#ifdef _WIN32
#include "native/renderer.hpp"
#endif

namespace endfield::native {

inline constexpr double hostPlateCutScale = 2 * core::DesignBox::baseUnit; // texels per box px
std::uint32_t hostPlateCutSide() noexcept;                                 // texels per side (1146)
core::Rect hostPlateCutBounds() noexcept;                                  // box px (-135, -126, side, side)

#ifdef _WIN32
struct HostPlateCutStats {
    std::uint64_t uploads{};
    std::size_t bytes{};
    std::size_t stagingBytes{};
};

class HostPlateCut final {
public:
    explicit HostPlateCut(std::string textureID = {});
    // Unprojects client-space plate polygons onto the static content-box plane.
    // Polygons whose vertices fail to invert are skipped. Allocation-free.
    static void unproject(const modules::MapCutouts& clientPlates, const core::Matrix4& staticBox,
                          const core::Matrix4& camera, std::uint32_t pixelWidth, std::uint32_t pixelHeight,
                          double scale, modules::MapCutouts& out);
    // Sets the plates directly in static box coordinates (box px).
    bool setBoxPlates(const modules::MapCutouts& boxPlates, bool wanted);
    // Projects the presented source shell's Storage and Activity Monitor plates
    // into client points and unprojects them onto the static box plane.
    void update(const std::optional<modules::MapSourceView>& view, const core::Matrix4& staticBox,
                const core::Matrix4& camera, std::uint32_t pixelWidth, std::uint32_t pixelHeight,
                double scale, core::Rect viewport, bool enabled);
    // Uploads or updates the updatable A8 alpha texture in place.
    void upload(Renderer& renderer, const std::shared_ptr<const WorkerTexture>& preparedWhite = {});
    // Releases the GPU texture once no published draw references it.
    bool release(Renderer& renderer);
    const std::string* texture() const noexcept;
    const PlaneAlphaMask* mask() const noexcept;
    const modules::MapCutouts& clientCutouts() const noexcept { return plan_.cutouts(); }
    bool contains(core::Point clientPoint) const noexcept { return plan_.contains(clientPoint); }
    bool wanted() const noexcept { return wanted_; }
    bool resident() const noexcept { return resident_; }
    HostPlateCutStats stats() const noexcept { return stats_; }

private:
    std::string textureID_;
    std::uint32_t side_{};
    Renderer* owner_{};
    modules::MapSourceCutoutPlan plan_;
    modules::MapCutouts boxPlates_;
    core::Matrix4 staticBox_;
    modules::MapCutouts wantedPlates_, appliedPlates_;
    std::uint64_t revision_{};
    bool wanted_{}, resident_{}, current_{};
    std::vector<std::uint8_t> maskRegion_;
    std::vector<float> maskRow_;
    PlaneAlphaMask mask_;
    HostPlateCutStats stats_;
};
#endif

} // namespace endfield::native
