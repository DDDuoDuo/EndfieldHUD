#include "native/app_shortcut_text.hpp"
#include "native/archive_text_rules.hpp"
#ifdef _WIN32
#include <icu.h>
#else
#include <unicode/ubrk.h>
#include <unicode/uchar.h>
#endif

namespace endfield::native {
namespace {
// The longest shortcut name, in characters (AppShortcutStore.nameLength).
constexpr std::size_t nameLength = 128;
bool control(std::uint32_t scalar) {
    const auto category = u_charType(static_cast<UChar32>(scalar));
    return category == U_CONTROL_CHAR || category == U_FORMAT_CHAR;
}
}
std::string shortcutFolderName(std::string_view shown) {
    if (shown.size() > modules::shortcutMaximumBytes || !ehud::data::Json::validUtf8(shown)) return {};
    const auto source = modules::archiveUTF16(shown);
    std::u16string visible;visible.reserve(source.size());
    for (std::size_t n = 0; n < source.size(); ++n) {
        std::uint32_t scalar = source[n];
        const bool pair = scalar >= 0xd800 && scalar <= 0xdbff && n + 1 < source.size();
        if (pair) scalar = 0x10000 + ((scalar - 0xd800) << 10) + (source[n + 1] - 0xdc00);
        if (!control(scalar)) { visible.push_back(source[n]); if (pair) visible.push_back(source[n + 1]); }
        if (pair) ++n;
    }
    const auto trimmed = modules::archiveUTF16(nativeArchiveTextRules().trimmed(modules::archiveUTF8(visible)));
    if (trimmed.empty()) return {};
    UErrorCode error = U_ZERO_ERROR;
    UBreakIterator* iterator = ubrk_open(UBRK_CHARACTER, "", reinterpret_cast<const UChar*>(trimmed.data()), static_cast<int32_t>(trimmed.size()), &error);
    if (U_FAILURE(error) || !iterator) { if (iterator) ubrk_close(iterator); return {}; }
    struct Close { UBreakIterator* value; ~Close() { ubrk_close(value); } } close{iterator};
    std::size_t count{};
    std::int32_t end = ubrk_first(iterator);
    while (count < nameLength) {
        const auto next = ubrk_next(iterator);
        if (next == UBRK_DONE) break;
        end = next;++count;
    }
    return modules::archiveUTF8(std::u16string_view(trimmed).substr(0, static_cast<std::size_t>(end)));
}
modules::ShortcutTextRules nativeShortcutTextRules() {
    auto source = nativeArchiveTextRules();
    return {[characters = std::move(source.characters)](std::string_view text) {
        if (text.empty() || text.size() > modules::shortcutMaximumBytes ||
            !ehud::data::Json::validUtf8(text)) return false;
        const auto value = modules::archiveUTF16(text);
        for (std::size_t n = 0; n < value.size(); ++n) {
            std::uint32_t scalar = value[n];
            if (scalar >= 0xd800 && scalar <= 0xdbff) {
                scalar = 0x10000 + ((scalar - 0xd800) << 10) + (value[++n] - 0xdc00);
            }
            if (control(scalar)) return false;
        }
        return characters(text) <= nameLength;
    }, std::move(source.trimmed)};
}
}
