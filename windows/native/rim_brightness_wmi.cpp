#include "native/rim_devices.hpp"
#ifdef _WIN32

#include <windows.h>
#include <oleauto.h>
#include <cfgmgr32.h>
#include <setupapi.h>
#include <wbemidl.h>
#include <wrl.h>
#include <algorithm>
#include <vector>
#include <cmath>
#include <new>
#include <string>
#include <utility>

namespace endfield::native {
namespace {
using Microsoft::WRL::ComPtr;
using Object = ComPtr<IWbemClassObject>;

struct Apartment {
    HRESULT status = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    ~Apartment() { if (SUCCEEDED(status)) CoUninitialize(); }
};
struct BString {
    BSTR value;
    explicit BString(const wchar_t* text) : value(SysAllocString(text)) {
        if (!value) throw std::bad_alloc();
    }
    BString(const BString&) = delete;
    ~BString() { SysFreeString(value); }
    operator BSTR() const { return value; }
};
struct Property {
    VARIANT value{};
    Property(IWbemClassObject* item, const wchar_t* name) {
        if (item) item->Get(name, 0, &value, nullptr, nullptr);
    }
    Property(const Property&) = delete;
    ~Property() { VariantClear(&value); }
    std::wstring text() const {
        return value.vt == VT_BSTR && value.bstrVal ? value.bstrVal : L"";
    }
    bool active() const { return value.vt == VT_BOOL && value.boolVal == VARIANT_TRUE; }
};

struct Devices {
    HDEVINFO set = SetupDiCreateDeviceInfoList(nullptr, nullptr);
    ~Devices() { if (set != INVALID_HANDLE_VALUE) SetupDiDestroyDeviceInfoList(set); }
};

// DisplayConfig supplies an opaque interface path. Ask SetupAPI for the
// device instance instead of guessing from a friendly name or screen index.
std::wstring monitorInstance(std::u16string_view path) {
    Devices devices;
    SP_DEVINFO_DATA device{};
    device.cbSize = sizeof(device);
    wchar_t instance[MAX_DEVICE_ID_LEN]{};
    if (devices.set == INVALID_HANDLE_VALUE ||
        !SetupDiOpenDeviceInterfaceW(devices.set, std::wstring(path.begin(), path.end()).c_str(), 0, nullptr) ||
        !SetupDiEnumDeviceInfo(devices.set, 0, &device) ||
        !SetupDiGetDeviceInstanceIdW(devices.set, &device, instance, MAX_DEVICE_ID_LEN, nullptr)) return {};
    return instance;
}

// WMI may append an instance number (_0 etc.) to the PnP identity.
bool samePanel(std::wstring_view name, std::wstring_view instance) {
    const auto length = static_cast<int>(instance.size());
    if (!length || name.size() < instance.size() ||
        CompareStringOrdinal(name.data(), length, instance.data(), length, TRUE) != CSTR_EQUAL) return false;
    const auto suffix = name.substr(instance.size());
    return suffix.empty() || (suffix.size() > 1 && suffix.front() == L'_' &&
        std::all_of(suffix.begin() + 1, suffix.end(), [](wchar_t c){ return c >= L'0' && c <= L'9'; }));
}

// Only one active match is safe to control. Use WMI's own relative path
// for GetObject and ExecMethod. Never form a query from a device identifier.
Object activeMonitor(IWbemServices* service, const wchar_t* query, std::wstring_view instance) {
    ComPtr<IEnumWbemClassObject> cursor;
    if (FAILED(service->ExecQuery(BString(L"WQL"), BString(query),
        WBEM_FLAG_FORWARD_ONLY | WBEM_FLAG_RETURN_IMMEDIATELY | WBEM_FLAG_ENSURE_LOCATABLE,
        nullptr, &cursor))) return {};
    Object selected;
    for (;;) {
        Object row;
        ULONG count{};
        const auto hr = cursor->Next(1500, 1, &row, &count);
        if (hr == WBEM_S_FALSE && !count) return selected;
        if (hr != WBEM_S_NO_ERROR || count != 1 || !row) return {};
        if (!Property(row.Get(), L"Active").active() ||
            (!instance.empty() && !samePanel(Property(row.Get(), L"InstanceName").text(), instance))) continue;
        if (selected) return {};
        selected = row;
    }
}

// Read the full EDID, including extension blocks. A friendly name, model
// number or zero serial number alone cannot distinguish two displays.
std::vector<BYTE> monitorEDID(const std::wstring& instance) {
    Devices devices;
    SP_DEVINFO_DATA device{};
    device.cbSize = sizeof(device);
    if (devices.set == INVALID_HANDLE_VALUE ||
        !SetupDiOpenDeviceInfoW(devices.set, instance.c_str(), nullptr, 0, &device)) return {};
    std::vector<BYTE> bytes(4096);
    DWORD type{}, size = static_cast<DWORD>(bytes.size());
    auto key = SetupDiOpenDevRegKey(devices.set, &device, DICS_FLAG_GLOBAL, 0, DIREG_DEV, KEY_QUERY_VALUE);
    if (key == INVALID_HANDLE_VALUE) return {};
    const auto result = RegQueryValueExW(key, L"EDID", nullptr, &type, bytes.data(), &size);
    RegCloseKey(key);
    if (result != ERROR_SUCCESS || type != REG_BINARY || size < 128 || size % 128 ||
        size != 128u * (1u + bytes[126])) return {};
    bytes.resize(size);
    return bytes;
}

// Hybrid GPU laptops can expose one built-in panel under two PnP paths.
// Only accept a unique active WMI brightness provider for a built-in panel,
// with the very same EDID as the selected display on the other adapter.
bool matchesHybridPanel(IWbemServices* service, const std::wstring& display, std::wstring panel) {
    constexpr auto query = L"SELECT * FROM WmiMonitorConnectionParams";
    const auto route = activeMonitor(service, query, display);
    const auto connection = activeMonitor(service, query, panel);
    if (!route || !connection) return false;
    const Property pathType(route.Get(), L"VideoOutputTechnology");
    const Property panelType(connection.Get(), L"VideoOutputTechnology");
    if (pathType.value.vt != VT_I4 || pathType.value.lVal != DISPLAYCONFIG_OUTPUT_TECHNOLOGY_DISPLAYPORT_EXTERNAL ||
        panelType.value.vt != VT_I4 || !isInternalPanel(static_cast<std::uint32_t>(panelType.value.lVal))) return false;
    const auto suffix = panel.rfind(L'_');
    if (suffix != std::wstring::npos && samePanel(panel, std::wstring_view(panel).substr(0, suffix))) panel.resize(suffix);
    const auto edid = monitorEDID(display);
    return !edid.empty() && edid == monitorEDID(panel);
}

// A callback is only a wake signal. No callback data, WMI operation or owner
// reference crosses into the worker, even if a notification arrives late.
class ChangeSink final : public Microsoft::WRL::RuntimeClass<
        Microsoft::WRL::RuntimeClassFlags<Microsoft::WRL::ClassicCom>, IWbemObjectSink> {
    BrightnessPanel::Signal signal_;
public:
    explicit ChangeSink(BrightnessPanel::Signal signal) : signal_(std::move(signal)) {}
    HRESULT STDMETHODCALLTYPE Indicate(LONG count, IWbemClassObject**) override {
        if (count > 0) signal_();
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE SetStatus(LONG, HRESULT, BSTR, IWbemClassObject*) override { return S_OK; }
};

class WmiPanel final : public BrightnessPanel {
    Apartment apartment_;
    ComPtr<IWbemServices> service_;
    ComPtr<ChangeSink> sink_;
    Object arguments_;
    std::wstring readPath_, writePath_;
    std::vector<unsigned char> levels_;
public:
    ~WmiPanel() override {
        if (sink_) service_->CancelAsyncCall(sink_.Get());
    }
    bool open(std::u16string_view display, Signal signal) {
        if (FAILED(apartment_.status)) return false;
        const auto instance = monitorInstance(display);
        if (instance.empty()) return false;
        ComPtr<IWbemLocator> locator;
        if (FAILED(CoCreateInstance(CLSID_WbemLocator, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&locator))) ||
            FAILED(locator->ConnectServer(BString(L"ROOT\\WMI"), nullptr, nullptr, nullptr,
                WBEM_FLAG_CONNECT_USE_MAX_WAIT, nullptr, nullptr, &service_)) ||
            FAILED(CoSetProxyBlanket(service_.Get(), RPC_C_AUTHN_WINNT, RPC_C_AUTHZ_NONE, nullptr,
                RPC_C_AUTHN_LEVEL_CALL, RPC_C_IMP_LEVEL_IMPERSONATE, nullptr, EOAC_NONE))) return false;
        constexpr auto query = L"SELECT * FROM WmiMonitorBrightness";
        auto current = activeMonitor(service_.Get(), query, instance);
        if (!current) {
            current = activeMonitor(service_.Get(), query, {});
            if (!current || !matchesHybridPanel(service_.Get(), instance, Property(current.Get(), L"InstanceName").text())) return false;
        }
        const auto address = Property(current.Get(), L"InstanceName").text();
        if (address.empty()) return false;
        const auto methods = activeMonitor(service_.Get(), L"SELECT * FROM WmiMonitorBrightnessMethods", address);
        if (!methods || CompareStringOrdinal(
                Property(current.Get(), L"InstanceName").text().c_str(), -1,
                Property(methods.Get(), L"InstanceName").text().c_str(), -1, TRUE) != CSTR_EQUAL) return false;
        readPath_ = Property(current.Get(), L"__RELPATH").text();
        writePath_ = Property(methods.Get(), L"__RELPATH").text();
        Object type, signature;
        if (readPath_.empty() || writePath_.empty() ||
            FAILED(service_->GetObject(BString(L"WmiMonitorBrightnessMethods"), 0, nullptr, &type, nullptr)) ||
            FAILED(type->GetMethod(L"WmiSetBrightness", 0, &signature, nullptr)) ||
            !signature || FAILED(signature->SpawnInstance(0, &arguments_))) return false;
        const Property levels(current.Get(), L"Level");
        auto* array = levels.value.vt == (VT_ARRAY | VT_UI1) ? levels.value.parray : nullptr;
        LONG first{}, last{};
        if (!array || SafeArrayGetDim(array) != 1 || FAILED(SafeArrayGetLBound(array, 1, &first)) ||
            FAILED(SafeArrayGetUBound(array, 1, &last)) || first != 0 || last < 1 || last > 100) return false;
        for (LONG i = first; i <= last; ++i) {
            BYTE level{};
            if (FAILED(SafeArrayGetElement(array, &i, &level)) || level > 100) return false;
            levels_.push_back(level);
        }
        auto sink = Microsoft::WRL::Make<ChangeSink>(std::move(signal));
        // As on Mac, registration is optional. A driver may support level
        // reads and writes without implementing the change event.
        if (sink && SUCCEEDED(service_->ExecNotificationQueryAsync(BString(L"WQL"),
                BString(L"SELECT * FROM WmiMonitorBrightnessEvent"), 0, nullptr, sink.Get()))) {
            sink_ = std::move(sink);
        }
        return true;
    }
    std::optional<double> read() override {
        Object current;
        if (FAILED(service_->GetObject(BString(readPath_.c_str()), 0, nullptr, &current, nullptr)) ||
            !Property(current.Get(), L"Active").active()) return {};
        const Property level(current.Get(), L"CurrentBrightness");
        if (level.value.vt != VT_UI1 || level.value.bVal > 100) return {};
        return core::source::RimMeters::share(level.value.bVal);
    }
    bool set(double share) override {
        const auto percent = core::source::RimMeters::percent(share);
        const auto nearest = std::min_element(levels_.begin(), levels_.end(), [percent](BYTE a, BYTE b) {
            return std::abs(a - percent) < std::abs(b - percent);
        });
        VARIANT timeout{}, level{};
        timeout.vt = VT_I4; // CIM_UINT32, immediate
        level.vt = VT_UI1;
        level.bVal = *nearest;
        Object result;
        if (FAILED(arguments_->Put(L"Timeout", 0, &timeout, 0)) ||
            FAILED(arguments_->Put(L"Brightness", 0, &level, 0)) ||
            FAILED(service_->ExecMethod(BString(writePath_.c_str()), BString(L"WmiSetBrightness"),
                0, nullptr, arguments_.Get(), &result, nullptr))) return false;
        const Property code(result.Get(), L"ReturnValue");
        // A stepped panel can round to its previous value and send no event.
        // Request the same readback as for a refused write in that case.
        return sink_ && code.value.vt == VT_I4 && code.value.lVal == 0 && *nearest == percent;
    }
};
}

BrightnessPanel::Factory nativeBrightnessPanel() {
    return [](std::u16string_view display, BrightnessPanel::Signal signal) -> std::unique_ptr<BrightnessPanel> {
        auto panel = std::make_unique<WmiPanel>();
        if (!panel->open(display, std::move(signal))) return {};
        return panel;
    };
}
}
#endif
