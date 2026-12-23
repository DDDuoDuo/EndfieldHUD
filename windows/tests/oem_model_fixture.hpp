#pragma once
#include "modules/oem_model_internal.hpp"

namespace endfield::tests {
// Resolve only the Mac SDK and diorama fixtures. There is no network fallback.
inline modules::oem_detail::Store::Download modelFixture(std::filesystem::path directory) {
    return [root=std::filesystem::absolute(directory).lexically_normal()]
        (std::string_view url,std::size_t limit,std::stop_token stop) -> std::string {
        namespace site=native::oem;
        if (stop.stop_requested() || !site::allowed(url)) return {};
        auto file=url.substr(url.rfind('/')+1);
        if (url.starts_with(site::overviewPrefix))
            return modules::oem_detail::read(root/"dial"/url.substr(site::overviewPrefix.size()),limit);
        if (url.starts_with(site::dataHost) && url.find("/layers/")!=url.npos) {
            auto layer=root/"layer";
            if (file.ends_with(".json")) layer/="sdk";
            return modules::oem_detail::read(layer/file,limit);
        }
        return {};
    };
}

// Exercise the production offline loader with exactly the files used by
// the Mac reference and never substitute live downloads during comparisons.
inline void cacheValleyModel(const std::filesystem::path& resources,const std::filesystem::path& cache,
                             const std::filesystem::path& fixture) {
    std::filesystem::create_directories(cache);
    modules::oem_detail::Store store(resources,cache,true,modelFixture(fixture));
    const auto release=store.open();
    if(!release || !modules::oem_detail::loadModel(store,*release,release->source.default_region,"VL_1",{}))
        throw std::runtime_error("No Valley 1 model in the supplied fixture");
}
}
