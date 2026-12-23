#pragma once
// Settings on the redesign: the port of Sources/HUDSettingsCanvas.swift
// (HUDSettingsCanvas, HUDIconTile) over the shared design library
// (modules/hud_design_page.hpp). Three canvases (System with Hotkeys, Display with its
// Modules, HUD elements, Battery alert and App icon pages, About
// with its Credits page) share one SettingsController (modules/settings.hpp), which
// keeps the preference transactions; this canvas presents and edits them.
//
// What stays on the host side (tools/settings_preview.hpp): the platform
// panels the Mac's HUDSettingsInteraction opens (the colour wheel, the logo
// import file picker) and their results, the display list, the decoded logo
// artwork and the right-hand list glyphs (resources/watch-appearance), the
// app icon roster (resources/application-icons) and fanning the controller's
// change notification out to the four canvases.
//
// Windows additions, restyled in the library's rows (no Mac counterpart):
// the Display menu lists Windows monitors by their persistent id
// (windowsDisplayID / windowsDisplayName instead of the Mac's hudDisplayUUID /
// hudDisplayName); the About update row and toggle are the windowsUpdates
// area's (SettingsUpdateStatus: its toggle title, whether a check or the
// toggle is available). Shortcut keycaps name the Windows
// modifiers (CTRL, ALT, SHIFT, WIN) in that order.
//
// Deliberately not here (Mac 1.3.0 removed them): the System "Battery alerts"
// switch (Display > Battery alert > Display method "Don't display" is the off
// switch), the in-page restore card and the separate "Keep this UI scale?"
// card (both confirm requests now), the language / display / logo / reading
// sub-pages (menus now), the status line under the pages (Notice toasts),
// arrow-key slider nudging and keyboard page scrolling.
#include "modules/hud_design_badges.hpp"
#include "modules/hud_design_page.hpp"
#include "modules/settings.hpp"
#include <array>
#include <map>

namespace endfield::modules {
// A connected monitor (HUDDisplayDescriptor): id = the persistent display id.
struct SettingsDisplay {std::string id,name;bool operator==(const SettingsDisplay&)const=default;};
// An offered application icon (HUDApplicationIcon.pickerCases): its English
// title (the canvas localizes the ones the Mac localizes) and the image the
// App / menu bar icon page shows.
struct SettingsIcon {std::string id,title;design::ImageSource image;};
// A logo raster aspect-fit into a box (HUDMenu.Icon.raster): `pixels` is the
// image's pixel size (its proportions place the Center logo field's artwork).
struct SettingsLogoImage {design::ImageSource image;design::Size pixels;};
struct SettingsCanvasHooks {
    // HUDDisplayPolicy.connectedDisplays (re-read when the Display menu opens).
    std::function<std::vector<SettingsDisplay>()> displays;
    // HUDSettingsInteraction: the colour wheel (seeded with the current
    // accent), the logo import panel, and a preset pick that cancels an import.
    std::function<void()> chooseColor,chooseLogo,logoSelection;
    // Display > Pointer: the custom pointer's import panel, and a preset pick
    // that cancels an import (onChoosePointer, onPointerSelection).
    std::function<void()> choosePointer,pointerSelection;
    // onEditOverlay: Display > HUD elements > Edit position and size places
    // the HUD's title, Sanity gauge and alert tags on the HUD itself (the
    // host's app/hud_elements_editor). Unset, the row does nothing.
    std::function<void()> editOverlay;
    // onArrangeModules: Display > Modules > Arrange on HUD turned on or off
    // (only real changes): the HUD's right-hand module buttons are dragged to
    // reorder while it is on.
    std::function<void(bool)> arrangeModules;
    // The logo as the centre shows it, fitted into `fitting` (logoArtwork:
    // presets by id, "custom" with its revision); nullopt while it is not
    // decoded yet or unreadable (the tile stays empty, the field shows the
    // title). The host calls SettingsCanvas::artworkChanged when one arrives.
    std::function<std::optional<SettingsLogoImage>(std::string_view logo,std::string_view revision,design::Size fitting)> logoArtwork;
    // The pointer's picture as the cursor shows it (pointerArtwork: endfield
    // and prts by id, "custom" with its revision), fitted the same way; the
    // host calls artworkChanged when one arrives.
    std::function<std::optional<SettingsLogoImage>(std::string_view style,std::string_view revision,design::Size fitting)> pointerArtwork;
    // The language the host applies with a record (its next appearance, the
    // overlay's Context first): a change of it re-renders the shown page once,
    // in that language, when it arrives, instead of first in the old one.
    std::function<core::Language(const ehud::data::Settings&)> language;
    // The closed HUD reopens on this module (the host's selected one): a
    // change while closed re-renders its page at once, as before, so the
    // opening frame does not build it; the other hidden pages defer.
    std::function<bool(core::Module)> reopensOn;
    // HUDNavigationEntry.glyphLayer: the right-hand list's glyph of each module
    // as its 32 px source tree (resources/watch-appearance "module:<id>"),
    // asset paths relative to the owner's raster asset root.
    std::map<std::string,design::Json,std::less<>> moduleGlyphs;
    std::vector<SettingsIcon> icons;
    SettingsAbout about;
};
class SettingsCanvas final : public design::Canvas {
public:
    SettingsCanvas(core::Module,design::Context&,SettingsController&,SettingsCanvasHooks);
    ~SettingsCanvas() override;
    // The controller published (the canvas observes it like the Mac's): a
    // structural change re-renders, anything else updates the controls in
    // place; the layout prompt and the Notice toast follow (controllerChanged).
    void controllerChanged();
    // NSApplication.didChangeScreenParametersNotification (System only).
    void displaysChanged();
    // Decoded logo artwork arrived: the Center logo field shows it.
    void artworkChanged();
    // Opened from the Power screen's battery link.
    void showBatterySettings();
    // A battery reading has come in this session (Mac HUDSettingsCanvas.macHasBattery),
    // so a laptop whose reading drops out is never told it has no battery.
    void setHasBattery(bool value) noexcept { hasBattery_ = value; }
    bool hasBattery() const noexcept { return hasBattery_; }
    // HUDSettingsInteraction results: the colour wheel (sRGB 0...1), an
    // imported logo revision, an import failure (toast).
    void setCustomColor(std::array<double,3>);
    void setCustomLogo(std::string revision);
    void setCustomPointer(std::string revision);
    void showImportError(std::string);
    bool capturingShortcut()const noexcept;
    void cancelCapture();
    std::string_view section()const noexcept;  // "main", "overlay", "battery", "icons", "credits", "modules" (tests)
    // Display > Modules > Arrange on HUD (isArrangingModules): never saved;
    // it turns off on Back, on leaving the page or the HUD, and in buildPage
    // whenever the section is not Modules.
    bool arrangingModules()const noexcept{return arranging_;}
    // previewModuleOrder: the rows follow a drag on the HUD (`order`) and
    // return to the saved order with nullopt, when it drops or is cancelled.
    void setModuleShortcuts(const ehud::data::ModuleLayout::Shortcuts&);
    void previewModuleOrder(std::optional<std::vector<std::string>> order);
    // Keycap labels: CTRL, ALT, SHIFT, WIN, then the key (HUDSettingsCanvas.keycaps).
    static std::vector<std::string> keycaps(SettingsShortcut);

    void buildPage(design::Page&)override;
    void didActivate()override;
    void didDeactivate()override;
    void willLeave()override{didDeactivate();}
    // makeContent (:108-112): a page left on a sub-page shows the page it
    // returned to with the entrance (built before it plays).
    void show(double now)override;
    // A new HUD session (the Mac's new HUDSettingsCanvas, :19): the main
    // page, also after Display > Battery alert (kept across module switches).
    void resetSession()override;
    bool interceptKey(const design::KeyInput&)override;
    std::optional<design::Cursor> cursor(std::optional<design::Point>)const override;
    bool inputLocked()const override;
    bool capturesKeys()const override{return capturingShortcut();}
    // The layout preview's 12 s deadline (the controller's seconds); the
    // update strip's 650 ms steps are context deadlines.
    std::optional<double> nextWakeTime(double)const override;
    void wake(double)override;
private:
    enum class Section:std::uint8_t{main,overlay,battery,icons,credits,modules};
    struct Structure {
        Section section;core::Language language;std::string languageSetting;std::vector<SettingsDisplay> displays;
        // About's update phase and latest version bind in place (the Mac keys
        // them here; Windows checks as the HUD opens, so a result that lands
        // during the entrance would rebuild the page): only whether the latest
        // release has a link changes the page.
        bool capturing;std::string icon,accent;bool releaseLink;
        bool operator==(const Structure&)const=default;
    };
    struct ModuleRow {design::RowPlate* plate;design::DragGrip* grip;design::Layer* glyph;design::Toggle* toggle;design::IconButton* up;design::IconButton* down;double top;};
    struct Drag {std::string module;double grab;int slot;};
    SettingsController* controller_;SettingsCanvasHooks hooks_;std::uint64_t observer_{};
    std::vector<SettingsDisplay> displays_;
    Section section_{Section::main};
    std::optional<Structure> renderedStructure_;
    std::vector<std::function<void()>> binders_;
    std::optional<double> stagedScale_,stagedX_,stagedY_;
    bool layoutPromptOpen_{};
    std::optional<std::string> revertedScaleText_,lastStatus_;
    std::optional<core::Language> lastStatusLanguage_;
    std::optional<int> checkProgress_;design::Deadlines::Token checkTimer_{};
    design::Cells* updateCells_{};design::Layer* updateText_{};design::Readout* updateSpoken_{};design::Layer* updateStamp_{};
    design::Layer* updateStrip_{};design::Page* aboutPage_{};std::uint64_t stampSerial_{};
    design::KeycapGroup* keycaps_{};
    std::map<std::string,ModuleRow,std::less<>> moduleRows_;
    design::ScrollArea* modulesScroll_{};
    std::optional<Drag> moduleDrag_;
    bool arranging_{};design::Toggle* arrangeToggle_{};
    bool hasBattery_{};
    // The order a drag on the HUD previews; the rows follow it until the drop.
    std::optional<std::vector<std::string>> previewedModuleOrder_;
    const ehud::data::Settings& config()const noexcept{return controller_->configuration();}
    template<class F> void update(F&& mutation);
    Structure structure()const;
    std::optional<std::string> currentStatus()const;
    void updateLayoutPrompt();
    void go(Section,bool forward);
    void buildSystem(design::Page&);void openDisplayMenu(const design::Control&);
    // restoreCopy / restoreRow / confirmRestore (:243-291): what a scoped
    // Restore row is called, what its confirm says it resets and keeps, and
    // the toast after it (the English / Simplified pair the toast localizes).
    struct RestoreCopy {std::string id,title,question,message;std::string_view toastEnglish,toastChinese;};
    RestoreCopy restoreCopy(ehud::data::SettingsScope)const;
    design::RowPlate& restoreRow(ehud::data::SettingsScope,design::Page&);
    void confirmRestore(ehud::data::SettingsScope);
    ehud::data::ModuleLayout::Shortcuts moduleShortcuts_;
    ehud::data::ModuleLayout currentLayout() const;
    std::string modulesCount()const;
    design::RowPlate& modulesRow(design::Page&);
    void setArrangingModules(bool);
    void buildModules(design::Page&);void renderModuleStates(const ehud::data::ModuleLayout&);void layoutModuleRows(const std::vector<std::string>&order,bool animated);
    void commitMove(const std::string&, std::ptrdiff_t slot);
    void moveModule(const std::string&,int offset);void dragModule(const std::string&,design::DragGrip::Phase,design::Point);void confirmModulesReset();
    design::RowPlate& openModuleRow(design::Page&);std::string openModuleTitle(const std::optional<std::string>&)const;void openModuleMenu(const design::Control&);
    void buildDisplay(design::Page&);
    void buildOverlay(design::Page&);
    design::RowPlate& overlayTextRow(const std::string& id,const std::string& title,std::string_view placeholder,std::string ehud::data::OverlayLayout::* member,design::Page&);
    void confirmFacilityOff(std::function<void()> commit);void stagePosition(std::optional<double>x,std::optional<double>y,bool final);
    design::RowPlate& paletteRow(design::Page&);
    void buildBattery(design::Page&);std::string shownDisplayMode()const;void hintNoBattery();
    design::RowPlate& logoRow(design::Page&);void openLogoMenu(const design::Dropdown&);void refreshLogoMenu();
    design::RowPlate& pointerRow(design::Page&);void openPointerMenu(const design::Dropdown&);void refreshPointerMenu();
    std::string pointerTitle(std::string_view style)const;
    void buildIcons(design::Page&);
    void appendHotkeys(std::vector<design::RowPlate*>&, design::Page&);
    void buildAbout(design::Page&);void buildCredits(design::Page&);design::Layer& aboutHero(design::Page&);
    void checkForUpdates();void scheduleCheckStep();void renderUpdateStrip(bool animated);
    double stack(const std::vector<design::RowPlate*>&,design::Layer& parent,design::Page&,double top,double width=design::metric::boxWidth);
    design::RowPlate& row(const std::string& id,const std::string& title,std::vector<design::Layer*> cluster,design::Page&,
        std::optional<std::string> sublabel={},std::vector<design::Control*> controls={});
    design::RowPlate& row(const std::string& id,const std::string& title,design::Dropdown&,design::Page&);
    double rowWidth()const;
    design::RowPlate& navRow(const std::string& id,const std::string& title,design::Page&,std::function<void()> action,std::string chevron="›",std::vector<design::Layer*> cluster={});
    design::RowPlate& toggleRow(const std::string& id,const std::string& title,std::string key,design::Page&,
        std::function<void(std::function<void()>)> confirmOff={},std::function<void(bool)> changed={});
    design::RowPlate& sliderRow(const std::string& id,const std::string& title,double value,design::Slider::Range,design::ValueFormat,design::Page&,
        std::function<double(const ehud::data::Settings&)> read,std::function<void(double,bool)> change,
        std::function<bool(const ehud::data::Settings&)> enabled={});
    design::RowPlate& choiceRow(const std::string& id,const std::string& title,std::vector<std::string> options,
        std::function<int(const ehud::data::Settings&)> selected,std::function<void(ehud::data::Settings&,int)> choose,design::Page&,std::vector<std::string> labels={});
    design::RowPlate& percentRow(const std::string& id,const std::string& title,double maximum,std::string key,design::Page&,bool inverted=false,
        std::function<bool(const ehud::data::Settings&)> enabled={});
    design::Dropdown& dropdown(design::Page&,const std::string& id,const std::string& label,std::string value,std::optional<design::TextRegion> language,
        std::function<void(const design::Dropdown&)> open);
    design::RowPlate& valueRow(const std::string& id,const std::string& title,const std::string& value,design::Page&);
    design::Readout& spokenValue(const std::string& id,design::RowPlate&,const std::string& value,design::Page&);
    design::Layer& readout(design::Page&,const std::string& id,const std::string& value);
    void setReadout(design::Layer&,const std::string& value);
    design::IconButton& linkButton(design::Page&,const std::string& id,const std::string& label,const std::string& url);
    void setLink(design::IconButton&,const std::string& url);
    std::string languageTitle(std::string_view)const;std::string themeTitle(std::string_view)const;std::string methodTitle(std::string_view)const;
    std::string placementTitle(std::string_view)const;std::string clockStyleTitle(std::string_view)const;std::string metricTitle(std::string_view)const;
    std::string lowPowerTitle(ehud::data::LowPowerMode)const;std::string bootLogTitle(ehud::data::BootLogMode)const;
    std::string logoTitle(std::string_view)const;std::string displaySelectionTitle()const;std::string iconTitle(std::string_view id,const std::string& english)const;
};
}
