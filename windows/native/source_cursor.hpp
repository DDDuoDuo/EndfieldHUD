#pragma once
#include <cstdint>
#include <filesystem>
#include <span>
#include <string_view>

namespace endfield::native {
// The Endfield pointer (Resources/WatchSource/Cursor/player-default-icon_mouse.png):
// its pinned bytes and its 58 x 58 pixels, clicking at (0, 0). Display >
// Pointer fits a custom picture into this box (modules/display_pointer.hpp).
inline constexpr std::string_view originalCursorSHA256 = "d479751c9298b9ec582dcaddb393e4f4e92c7e66511a6db19ed2e666ac9b8789";
inline constexpr unsigned originalCursorSide = 58;
// Owns an application-local cursor handle. Creation never installs, hides or
// changes the system cursor. OverlayHost borrows handle() while this is alive.
class SourceCursor final {
public:
    SourceCursor()=default;
    ~SourceCursor();
    SourceCursor(SourceCursor&&)noexcept;
    SourceCursor& operator=(SourceCursor&&)noexcept;
    SourceCursor(const SourceCursor&)=delete;
    SourceCursor& operator=(const SourceCursor&)=delete;
    // Exact current Mac artwork and hotspot: 58 backing pixels, (0,0).
    // PNG bytes are hash-checked before WIC decoding; requires caller COM.
    static SourceCursor fromOriginalPNG(const std::filesystem::path&);
    // Premultiplied, top-left BGRA. Used by isolated synthetic native tests.
    static SourceCursor fromPixels(unsigned width,unsigned height,
        unsigned hotspotX,unsigned hotspotY,std::span<const std::uint8_t> bgra);
    void* handle()const noexcept{return handle_;}
private:
    explicit SourceCursor(void* handle):handle_(handle){}
    void* handle_{};
};
} // namespace endfield::native
