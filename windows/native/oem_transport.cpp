#include "native/oem_transport.hpp"
#include <algorithm>
#include <array>
#include <chrono>
#include <memory>
#ifdef _WIN32
#include <windows.h>
#include <winhttp.h>
#endif

namespace endfield::native::oem {
namespace {
bool identifier(std::string_view text) {
    return !text.empty() && text.size() <= 64 && text.find_first_not_of(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-") == text.npos;
}
bool coordinate(std::string_view text) {
    if (text.starts_with('-')) text.remove_prefix(1);
    return !text.empty() && text.size() <= 10 && text.find_first_not_of("0123456789") == text.npos;
}
std::string_view part(std::string_view& rest, char separator) {
    auto pos = rest.find(separator);
    auto result = rest.substr(0, pos);
    rest.remove_prefix(pos == rest.npos ? rest.size() : pos + 1);
    return result;
}
}

bool allowed(std::string_view url) {
    if (url.size() > 2048 || url.find("..") != url.npos) return false;
    if (url == homepage) return true;
    if (url.starts_with(entryPrefix) && url.ends_with(".js"))
        return identifier(url.substr(entryPrefix.size(), url.size() - entryPrefix.size() - 3));
    if (url.starts_with(overviewPrefix)) {
        auto file=url.substr(overviewPrefix.size());
        if (file=="atlos-valley.json" || file=="atlos-wuling.json" || file=="atlos-dijiang.json") return true;
        constexpr std::string_view hex="0123456789abcdef";
        if (file.starts_with("textures/") && file.ends_with(".webp") && file.size()==9+64+5)
            return file.substr(9,64).find_first_not_of(hex)==file.npos;
        const auto stem=part(file,'-');
        return (stem=="region01" || stem=="region02" || stem=="dijiang") && file.size()==16 &&
               file.ends_with(".bin") && file.substr(0,12).find_first_not_of(hex)==file.npos;
    }
    if (url.starts_with(satellitePrefix)) {
        auto path = url.substr(satellitePrefix.size());
        if (!identifier(part(path, '/'))) return false;
        auto layer = part(path, '/');
        if (layer != "night" && layer != "light") return false;
        if (!coordinate(part(path, '/')) || !coordinate(part(path, '_'))) return false;
        auto file = part(path, '?');
        return file.ends_with(".webp") && coordinate(file.substr(0, file.size()-5))
            && path.starts_with("v=") && identifier(path.substr(2));
    }
    if (!url.starts_with(dataHost)) return false;
    auto path = url.substr(dataHost.size());
    auto name = part(path, '?');
    if (name.empty() || name.front()=='/' || name.find("//")!=name.npos || name.find_first_not_of(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-./")!=name.npos) return false;
    if (path.empty()) return true;
    if (!path.starts_with("v=")) return false;
    // Tile versions in SDK requests are percent encoded by hud_oem_tiles.
    path.remove_prefix(2);
    return !path.empty() && path.find_first_not_of(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_%-.") == path.npos;
}

#ifdef _WIN32
namespace {
using Handle = std::unique_ptr<void, decltype(&WinHttpCloseHandle)>;
Handle openSession() {
    Handle value(WinHttpOpen(L"EndfieldHUD", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
                              WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0), WinHttpCloseHandle);
    if (value && !WinHttpSetTimeouts(value.get(), 3000, 3000, 3000, 3000)) value.reset();
    return value;
}
}
std::string get(std::string_view url, std::size_t limit, std::stop_token stop) {
    using namespace std::chrono;
    if (!allowed(url) || stop.stop_requested()) return {};
    thread_local auto session = openSession();
    if (!session) return {};
    const bool layer = url.starts_with(overviewPrefix) || url.find("/layers/")!=url.npos;
    const auto deadline = steady_clock::now() + seconds(layer ? 120 : 15);
    const auto slash = url.find('/', 8);
    std::wstring host(url.begin() + 8, url.begin() + slash);
    std::wstring path(url.begin() + slash, url.end());
    Handle connection(WinHttpConnect(session.get(), host.c_str(), INTERNET_DEFAULT_HTTPS_PORT, 0), WinHttpCloseHandle);
    if (!connection) return {};
    Handle request(WinHttpOpenRequest(connection.get(), L"GET", path.c_str(), nullptr, WINHTTP_NO_REFERER,
                                       WINHTTP_DEFAULT_ACCEPT_TYPES, WINHTTP_FLAG_SECURE), WinHttpCloseHandle);
    if (!request) return {};
    auto handle = request.get();
    DWORD disabled = WINHTTP_DISABLE_COOKIES | WINHTTP_DISABLE_REDIRECTS | WINHTTP_DISABLE_AUTHENTICATION;
    DWORD logon = WINHTTP_AUTOLOGON_SECURITY_LEVEL_HIGH;
    DWORD decompression = WINHTTP_DECOMPRESSION_FLAG_ALL;
    if (!WinHttpSetOption(handle, WINHTTP_OPTION_DISABLE_FEATURE, &disabled, sizeof disabled)
        || !WinHttpSetOption(handle, WINHTTP_OPTION_AUTOLOGON_POLICY, &logon, sizeof logon)
        || !WinHttpSetOption(handle, WINHTTP_OPTION_DECOMPRESSION, &decompression, sizeof decompression)
        || stop.stop_requested()
        || !WinHttpSendRequest(handle, WINHTTP_NO_ADDITIONAL_HEADERS, 0, WINHTTP_NO_REQUEST_DATA, 0, 0, 0)
        || stop.stop_requested() || !WinHttpReceiveResponse(handle, nullptr)) return {};
    DWORD code{}, length = sizeof code;
    if (!WinHttpQueryHeaders(handle, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                             WINHTTP_HEADER_NAME_BY_INDEX, &code, &length, WINHTTP_NO_HEADER_INDEX) || code != 200) return {};
    std::array<char, 32768> buffer;
    std::string body;
    while (!stop.stop_requested() && steady_clock::now() < deadline) {
        DWORD count{};
        if (!WinHttpReadData(handle, buffer.data(), static_cast<DWORD>(buffer.size()), &count)
            || count > limit - body.size()) return {};
        if (!count) return body;
        body.append(buffer.data(), count);
    }
    return {};
}
#endif
}
