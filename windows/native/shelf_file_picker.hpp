#pragma once
#include "core/data/file_shelf_store.hpp"
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <vector>
#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
struct IShellItem;
#endif

namespace endfield::native {
// singleFile: exactly one existing file through the caller's filter (Mac
// NSOpenPanel with allowedContentTypes and no multiple selection).
// applications: one application (Mac: any installed .app) - an existing
// .exe/.lnk through the caller's filter, a packaged application chosen in
// AppsFolder returned as "shell:AppsFolder\<AppUserModelID>", or a
// non-packaged Start menu (AppsFolder) entry resolved to its .lnk shortcut
// (preserving arguments) or target .exe; links are not dereferenced. A choice
// that is not a Windows application completes with S_FALSE (invalidSelection)
// and empty paths rather than a generic dialog failure.
// media: several existing files, no folders and no extra action (the Mac
// NSOpenPanel of Archive, Projection and Notes media); an empty title or
// accept label keeps the dialog's own ("Open"), as a panel the Mac leaves
// untitled (Archive, Projection); addSelection is unused.
// folder: exactly one file-system folder, starting in the user's profile
// folder (App shortcuts' Add Folder: the Mac NSOpenPanel with
// canChooseDirectories only, starting in the home folder, aliases resolved).
enum class ShelfPickerMode {mixedReferences,singleReaderFile,singleFile,applications,media,folder};
struct ShelfPickerLabels {
    std::string title{"Add to Temporary File Shelf"};
    std::string addReferences{"Add references"};
    // Windows' standard folder mode excludes files. This native dialog action
    // accepts its current mixed file/folder selection without following links.
    std::string addSelection{"Add selected references"};
    ShelfPickerMode mode{ShelfPickerMode::mixedReferences};
    // singleFile/applications only: the listed filter ("Images",
    // "*.png;*.jpg"); an empty spec lists every file.
    std::string filterName,filterSpec;
};
// Pure validation: all selections are bounded ordinary absolute Windows paths.
// No filesystem, Shell namespace lookup or implicit deduplication takes place.
inline constexpr std::size_t shelfPickerMaximumItems=10000,
    shelfPickerMaximumSelectionBytes=ehud::data::FileShelfStore::maximumArchiveBytes;
bool validShelfPickerSelection(std::span<const std::string>)noexcept;
bool validReaderPickerSelection(std::span<const std::string>)noexcept;
// "shell:AppsFolder\<AUMID>": a packaged application's model id (one '!',
// no path separators or ':'), at most 512 bytes of UTF-8.
inline constexpr std::string_view shelfPickerAppsFolderPrefix="shell:AppsFolder\\";
bool validAppsFolderSelection(std::string_view)noexcept;
// Exactly one entry: an ordinary absolute .exe/.lnk path or an AppsFolder id.
bool validApplicationPickerSelection(std::span<const std::string>)noexcept;

#ifdef _WIN32
struct ShelfPickerRoute {HWND owner{};UINT message{};UINT_PTR generation{};};
enum class ShelfPickerNotice:LPARAM {showRequested=1,completed=2};
struct ShelfPickerCompletion {
    HRESULT result{E_FAIL};std::vector<std::string>paths;
    bool canceled()const noexcept{return result==HRESULT_FROM_WIN32(ERROR_CANCELLED);}
    bool invalidSelection()const noexcept{return result==S_FALSE;}
};
// Injectable dialog boundary for hidden synthetic tests. Production uses ONE
// native IFileOpenDialog and its documented custom selection action. The host
// already owns STA COM initialization; this class does not activate a service.
class ShelfPickerDialog {
public:
    virtual ~ShelfPickerDialog()=default;
    virtual HRESULT configure(const ShelfPickerLabels&)=0;
    virtual HRESULT show(HWND owner)=0;
    virtual HRESULT selection(std::vector<std::string>&)=0;
    virtual void cancel()noexcept=0;
};
struct ShelfPickerStats {
    bool queued{},presenting{},hasCompletion{};
    std::uint64_t requests{},shows{},notices{},cancellations{};
};
class NativeShelfFilePicker final {
public:
    using Factory=std::function<std::shared_ptr<ShelfPickerDialog>()>;
    explicit NativeShelfFilePicker(ShelfPickerRoute,ShelfPickerLabels={},Factory={});
    ~NativeShelfFilePicker(); // creating-thread lifetime; cancels its own dialog
    NativeShelfFilePicker(const NativeShelfFilePicker&)=delete;
    NativeShelfFilePicker&operator=(const NativeShelfFilePicker&)=delete;
    // Safe inside a canvas or store callback: queues only.
    // The owner calls handleMessage on the private showRequested notification,
    // after the state/store callback has returned, to enter the native modal UI.
    bool request();
    bool handleMessage(UINT_PTR routeGeneration,LPARAM notice);
    // completed notification carries only wParam=generation,lParam=completed.
    // Move tokens to FileShelfStore::add OUTSIDE any state/provider callback.
    std::optional<ShelfPickerCompletion>drain(UINT_PTR routeGeneration);
    void cancel(); // stale dialog completions are discarded, no import
    void setLabels(ShelfPickerLabels); // next request only; never interrupts an active dialog
    void setRoute(ShelfPickerRoute); // cancels before replacing/destroying HWND
    ShelfPickerStats stats()const;
private:
    struct State;std::shared_ptr<State>state_;
};
// Creates the native IFileOpenDialog wrapper without showing a window.
std::shared_ptr<ShelfPickerDialog>nativeShelfPickerDialog();
// Resolves one item from the applications picker: a file-system .exe/.lnk, a
// packaged AppsFolder item ("shell:AppsFolder\<AUMID>"), or a non-packaged
// Start menu (AppsFolder) item resolved to its .lnk shortcut (else its
// PKEY_Link_TargetParsingPath .exe). Returns S_OK with the path, S_FALSE when
// the item is not a Windows application, or a failing HRESULT on an OS error.
HRESULT resolveApplicationPickerItem(::IShellItem*,std::string&path)noexcept;

using ShelfRevealResolver=std::function<ehud::data::ShelfFileAccess(const ehud::data::ShelfRecord&)>;
using ShelfRevealOperation=std::function<HRESULT(const ehud::data::ShelfFileAccess&)>;
// Move a validated store.access() lease here AFTER the source HUD close/focus
// handoff. Revalidate identity under a second lease before Explorer selection;
// both remain open through Shell handoff. Never default-app-open, copy, move or
// delete the file. Injected operation is for synthetic tests (no Explorer UI).
// Like the provider, this cannot freeze an ancestor namespace or file contents.
HRESULT revealShelfReference(ehud::data::ShelfFileAccess,
    ShelfRevealResolver={},ShelfRevealOperation={})noexcept;
// The properties card's Open, after the HUD closed like reveal: the identity
// is revalidated the same way, then the Shell opens the item with its default
// verb (ShellExecuteEx on its ID list; a folder opens in File Explorer, an
// unassociated type shows the Shell's own "open with" choice). A choice the
// user cancels is S_FALSE. Explicit user action only; nothing is copied.
// Any STA thread (the Shelf calls it on a short-lived one of its own).
HRESULT openShelfReference(ehud::data::ShelfFileAccess,
    ShelfRevealResolver={},ShelfRevealOperation={})noexcept;
#endif
} // namespace endfield::native
