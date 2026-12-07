#pragma once
#include "core/data/data_store.hpp"
#include "core/localization.hpp"
#include <array>
#include <functional>
#include <optional>
#include <vector>

namespace endfield::modules {
// Windows identity is additive; the imported Mac summonShortcut is untouched.
// Modifiers use documented RegisterHotKey bits (Alt1/Ctrl2/Shift4/Win8).
struct SettingsShortcut {
    std::uint32_t key{0xc0},modifiers{2};
    bool operator==(const SettingsShortcut&)const=default;
};
std::optional<std::string> validateSettingsShortcut(SettingsShortcut,core::Language);
std::string settingsShortcutTitle(SettingsShortcut);
SettingsShortcut settingsShortcut(const ehud::data::Settings&);
// HUDUpdateState.Phase (Sources/HUDUpdateState.swift), the order of
// packaging/updater.hpp Phase: the About page's update strip reads it.
enum class SettingsUpdatePhase:std::uint8_t{idle,checking,current,available,downloading,ready,installing,failed};
struct SettingsUpdateStatus {
    SettingsUpdatePhase phase{SettingsUpdatePhase::idle};
    std::string title,detail,latestVersion,releaseURL;
    bool automaticallyInstalls{},canCheck{},canSetAutomatic{};
    // The toggle's label (Windows: "Check for updates daily", supplied by the
    // windowsUpdates area); empty keeps the Mac "Install updates automatically".
    std::string automaticTitle;
    bool operator==(const SettingsUpdateStatus&)const=default;
};
// HUDAboutInformation (Sources/HUDSettingsController.swift): the version is
// "<version> (<build>)"; the repository is an https github.com page or empty.
struct SettingsCredit {std::string name,role,url;};
struct SettingsAbout {std::string name="EndfieldHUD",version="Development",author="DDDuoDuo",license="MIT",repository;};
// HUDAboutInformation.current's credits in `language` (roles localized).
std::vector<SettingsCredit> settingsCredits(core::Language);
// HUDSettingsCanvas.feedbackURL: the Tencent questionnaire in Simplified Chinese, the Google form otherwise.
std::string settingsFeedbackURL(core::Language);
// HUDSettingsController.presetAccentHexes.
inline constexpr std::array<std::string_view,5> settingsPresetAccents{"FAD41F","6EDFE8","A8E58B","C9A2FF","FF8F78"};
// Keys a Settings slider drag updates live on each drag frame without running
// the full configuration apply (theme/registry, module appearances, tray).
// Returns nullopt if any other key changed so the host runs a full apply.
struct SettingsSliderDragDelta {
    bool parallax{};
    bool perspective{};
    bool backgroundDarkness{};
    bool blurAmount{};
    bool displayDuration{};
    bool any()const noexcept{return parallax||perspective||backgroundDarkness||blurAmount||displayDuration;}
    bool operator==(const SettingsSliderDragDelta&)const=default;
};
std::optional<SettingsSliderDragDelta> settingsSliderDragDelta(const ehud::data::Settings& previous,const ehud::data::Settings& current);
struct SettingsCallbacks {
    // Callbacks do not synchronously reenter/destroy this controller. persist
    // queues the immutable record in the host executor; report later storage
    // errors with setStatus rather than throwing from a UI transaction.
    // Return an error before changing the committed preference. Platform
    // registration itself must be transactional (TrayController already is).
    std::function<std::optional<std::string>(SettingsShortcut)> registerShortcut;
    std::function<std::optional<std::string>(bool)> launchAtLogin;
    std::function<void(bool)> shortcutCapture;
    std::function<void(const ehud::data::Settings&)> persist;
    std::function<void(const ehud::data::Settings&)> configurationChanged;
    std::function<void()> changed,editBatteryPosition,checkUpdates;
    std::function<void(bool)> automaticUpdates;
    std::function<void(std::string_view)> openLink;
};
// Original HUDSettingsController transactions, supplied time and side effects.
// No file/service/timer/window. The one host deadline drives the finite 12s
// preview; confirmed scale/position remain in persistence until acceptance.
class SettingsController final {
public:
    static constexpr double confirmationDuration=12;
    explicit SettingsController(ehud::data::Settings,SettingsCallbacks={},core::Language=core::Language::english);
    const ehud::data::Settings&configuration()const noexcept{return effective_;}
    const ehud::data::Settings&committed()const noexcept{return committed_;}
    void update(ehud::data::Settings,double time);
    void previewScale(double,double time);void previewPosition(double x,double y,double time);
    bool confirmLayout(double time);void revertLayout();void wake(double time);
    std::optional<int> confirmationRemaining(double time)const;
    std::optional<double> nextWakeTime(double time)const;
    bool scalePending()const noexcept;bool positionPending()const noexcept;
    // restoreDefaults(_:) / isDefault(_:) (HUDSettingsController.swift): one
    // scope's keys from the defaults, starting from the committed record and
    // saved through applyPersistent; no hotkey or capture is touched. A scope
    // that resets the UI scale or position (Display) drops a pending preview
    // and writes them at once; another scope leaves it to Keep or Revert.
    void restoreDefaults(ehud::data::SettingsScope);
    bool isDefault(ehud::data::SettingsScope)const;
    void close();
    std::optional<std::string>setShortcut(SettingsShortcut);
    void beginShortcutCapture();void endShortcutCapture();
    bool capturingShortcut()const noexcept{return capturing_;}
    void setLanguage(core::Language);
    core::Language language()const noexcept{return language_;}
    void setExternalStatus(std::string login,std::string shortcut);
    void setStatus(std::string);void setUpdateStatus(SettingsUpdateStatus);
    const std::string&status()const noexcept{return status_;}
    const std::string&loginStatus()const noexcept{return login_;}
    const std::string&shortcutStatus()const noexcept{return shortcutError_.empty()?shortcutRegistration_:shortcutError_;}
    const SettingsUpdateStatus&updateStatus()const noexcept{return updates_;}
    void editBatteryPosition();void openLink(std::string_view);void checkUpdates();void toggleAutomaticUpdates();
    std::uint64_t revision()const noexcept{return revision_;}
    // HUDSettingsController.addObserver / removeObserver: every publish (after
    // SettingsCallbacks::changed) notifies the observers registered then; an
    // observer may remove itself or another from inside the notification.
    std::uint64_t addObserver(std::function<void()>);
    void removeObserver(std::uint64_t)noexcept;
private:
    struct Layout {double scale,x,y;bool operator==(const Layout&)const=default;};
    ehud::data::Settings committed_,effective_;SettingsCallbacks callbacks_;core::Language language_;
    std::optional<Layout>preview_;std::optional<double>deadline_;std::optional<int>lastRemaining_;
    std::string status_,shortcutError_,shortcutRegistration_,login_;SettingsUpdateStatus updates_;
    bool capturing_{};std::uint64_t revision_{1},observerSerial_{};std::vector<std::pair<std::uint64_t,std::function<void()>>>observers_;
    static Layout layout(const ehud::data::Settings&);static void applyLayout(ehud::data::Settings&,Layout);
    static ehud::data::Settings normalize(ehud::data::Settings);
    void preview(Layout,double);void clearPreview();void applyPersistent(ehud::data::Settings,bool shortcutApplied=false);void publish();
};
}
