#pragma once
#include <cstddef>
#include <stop_token>
#include <string>
#include <string_view>

namespace endfield::native::oem {
inline constexpr std::string_view dataHost = "https://data.opendfieldmap.org/";
inline constexpr std::string_view homepage = "https://opendfieldmap.org/";
inline constexpr std::string_view entryPrefix = "https://cdn.opendfieldmap.org/_dev/endfield/atlos/assets/index-";
inline constexpr std::string_view overviewPrefix = "https://cdn.opendfieldmap.org/_dev/endfield/atlos/layer/dial/3ca8d583158d1af0/assets/";
inline constexpr std::string_view satellitePrefix = "https://cdn.opendfieldmap.org/_dev/endfield/atlos/satellite/";

// The only requests OEM makes are anonymous reads. The caller is a loader worker.
bool allowed(std::string_view url);
std::string get(std::string_view url, std::size_t limit, std::stop_token stop);
}
