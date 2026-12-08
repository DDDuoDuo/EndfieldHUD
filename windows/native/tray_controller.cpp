#include "native/tray_controller.hpp"
#ifdef _WIN32
#include <algorithm>
#include <stdexcept>
#include <utility>
#include <windowsx.h>
namespace endfield::native {
namespace {
constexpr UINT iconID=1;constexpr int firstHotkey=0x4548,secondHotkey=0x4549;
void need(bool value,const char*message){if(!value)throw std::invalid_argument(message);}
// The tray menu's owner: a never-shown 1x1 tool window (no taskbar button)
// that takes the foreground while the menu is open, so the menu never makes
// the HUD window the foreground window. OBS Studio's Game Capture, in its
// "Capture any full-screen application" mode, hooks a foreground window
// whose rectangle matches its monitor, hidden or not, and keeps it until the
// window is destroyed; the HUD window covers its monitor and lives until
// Quit. Not WS_EX_NOACTIVATE: the menu needs its owner in the foreground to
// close on an outside click.
constexpr wchar_t menuOwnerClass[]=L"EndfieldHUD.TrayMenuOwner";
// Ignores WM_CLOSE (Alt+F4 while it holds the foreground after a menu), which
// DefWindowProc would answer by destroying it and leaving the tray without
// its menu until restart. It lives as long as its tray.
LRESULT CALLBACK menuOwnerProcedure(HWND window,UINT message,WPARAM w,LPARAM l){return message==WM_CLOSE?0:DefWindowProcW(window,message,w,l);}
HWND createMenuOwner(){
    WNDCLASSEXW type{};type.cbSize=sizeof(type);type.lpfnWndProc=menuOwnerProcedure;type.hInstance=GetModuleHandleW(nullptr);type.lpszClassName=menuOwnerClass;
    if(!RegisterClassExW(&type)&&GetLastError()!=ERROR_CLASS_ALREADY_EXISTS)return nullptr;
    return CreateWindowExW(WS_EX_TOOLWINDOW,menuOwnerClass,L"",WS_POPUP,0,0,1,1,nullptr,nullptr,type.hInstance,nullptr);
}
bool validText(std::wstring_view text,std::size_t limit){if(text.empty()||text.size()>limit)return false;for(std::size_t n=0;n<text.size();++n){const auto c=static_cast<unsigned>(text[n]);if(c==0)return false;if(c>=0xd800&&c<=0xdbff){if(++n>=text.size()||text[n]<0xdc00||text[n]>0xdfff)return false;}else if(c>=0xdc00&&c<=0xdfff)return false;}return true;}
}
bool validTrayHotkey(TrayHotkey key)noexcept{return !(key.modifiers&~(MOD_ALT|MOD_CONTROL|MOD_SHIFT|MOD_WIN))&&key.key>=VK_BACK&&key.key<=0xfe&&key.key!=VK_F12&&key.key!=VK_SHIFT&&key.key!=VK_CONTROL&&key.key!=VK_MENU&&key.key!=VK_LWIN&&key.key!=VK_RWIN&&key.key!=VK_PROCESSKEY&&key.key!=VK_PACKET;}
TrayPlatform nativeTrayPlatform(){return {
    [](DWORD kind,NOTIFYICONDATAW&value){return Shell_NotifyIconW(kind,&value)!=FALSE;},
    [](HWND owner,int id,UINT modifiers,UINT key){return RegisterHotKey(owner,id,modifiers,key)!=FALSE;},
    [](HWND owner,int id){UnregisterHotKey(owner,id);},
    [](HWND owner,POINT point,const std::vector<TrayMenuItem>&items){
        const auto menu=CreatePopupMenu();if(!menu)return TrayAction::none;
        struct Release{HMENU value;~Release(){DestroyMenu(value);}}release{menu};
        for(const auto&item:items){const UINT flags=item.separator?MF_SEPARATOR:MF_STRING|(item.enabled?MF_ENABLED:MF_GRAYED)|(item.checked?MF_CHECKED:MF_UNCHECKED);
            if(!AppendMenuW(menu,flags,static_cast<UINT_PTR>(item.action),item.separator?nullptr:item.label.c_str()))return TrayAction::none;}
        // Required for dismissal on an outside click. The benign followup is
        // the documented notification-area menu focus handoff. owner is the
        // tray's never-shown menu owner, not the HUD window.
        SetForegroundWindow(owner);
        const auto result=TrackPopupMenuEx(menu,TPM_RETURNCMD|TPM_NONOTIFY|TPM_RIGHTBUTTON,point.x,point.y,owner,nullptr);
        PostMessageW(owner,WM_NULL,0,0);return static_cast<TrayAction>(result);
    },[]{return GetLastError();},
    // The menu's owner holds the foreground: an open HUD takes it back, as
    // when the menu took the foreground for the HUD window itself.
    [](HWND owner){return IsWindowVisible(owner)&&SetForegroundWindow(owner)!=FALSE;},
    // The taskbar's process holds the foreground (a press anywhere on the
    // taskbar, the notification area included) and the cursor is on our
    // icon. The icon's rectangle is asked only then, while Explorer runs.
    [](HWND owner){
        DWORD front{},shell{};const auto foreground=GetForegroundWindow();const auto taskbar=FindWindowW(L"Shell_TrayWnd",nullptr);
        if(!foreground||!taskbar||!GetWindowThreadProcessId(foreground,&front)||!GetWindowThreadProcessId(taskbar,&shell)||front!=shell)return false;
        NOTIFYICONIDENTIFIER id{};id.cbSize=sizeof(id);id.hWnd=owner;id.uID=iconID;RECT icon{};POINT cursor{};
        return SUCCEEDED(Shell_NotifyIconGetRect(&id,&icon))&&GetCursorPos(&cursor)&&PtInRect(&icon,cursor);},
    []{return GetTickCount64();}};}
TrayController::TrayController(HWND owner,UINT callback,UINT taskbarCreated,TrayPlatform platform):owner_(owner),thread_(GetCurrentThreadId()),callback_(callback),taskbarCreated_(taskbarCreated),platform_(std::move(platform)){
    need(owner&&IsWindow(owner)&&GetWindowThreadProcessId(owner,nullptr)==thread_,"Tray needs its existing owner-thread window");
    need(callback>=WM_APP&&callback<=0xbfff&&taskbarCreated>=0xc000&&taskbarCreated<=0xffff,"Tray needs dedicated native message IDs");
    need(platform_.notify&&platform_.registerHotkey&&platform_.unregisterHotkey&&platform_.menu&&platform_.lastError&&platform_.returnFocus&&platform_.iconPressed,"Tray platform is incomplete");
    // Without it (Windows out of window resources) the menu falls back to
    // the icon's own window rather than losing the tray.
    menuOwner_=createMenuOwner();
}
TrayController::~TrayController(){stop();if(menuOwner_)DestroyWindow(menuOwner_);}
void TrayController::onThread()const{need(thread_==GetCurrentThreadId(),"Tray is owner-thread only");}
NOTIFYICONDATAW TrayController::data()const{NOTIFYICONDATAW value{};value.cbSize=sizeof(value);value.hWnd=owner_;value.uID=iconID;return value;}
bool TrayController::install(){auto value=data();value.uFlags=NIF_ICON|NIF_MESSAGE|NIF_TIP|NIF_SHOWTIP;value.hIcon=icon_;value.uCallbackMessage=callback_;std::copy(tooltip_.begin(),tooltip_.end(),value.szTip);
    installed_=platform_.notify(NIM_ADD,value);if(!installed_){error_=platform_.lastError();return false;}iconDirty_=false;value.uVersion=NOTIFYICON_VERSION_4;version4_=platform_.notify(NIM_SETVERSION,value);error_=0;return true;}
bool TrayController::start(HICON icon,std::wstring tooltip){onThread();need(!running_&&icon&&validText(tooltip,127),"Invalid tray start");icon_=icon;tooltip_=std::move(tooltip);running_=true;return install();}
bool TrayController::updateIcon(HICON icon,std::wstring tooltip){onThread();need(running_&&icon&&validText(tooltip,127),"Invalid tray icon update");if(icon_==icon&&tooltip_==tooltip&&installed_&&!iconDirty_)return false;
    icon_=icon;tooltip_=std::move(tooltip);iconDirty_=true;if(!installed_)return install();auto value=data();value.uFlags=NIF_ICON|NIF_TIP|NIF_SHOWTIP;value.hIcon=icon_;std::copy(tooltip_.begin(),tooltip_.end(),value.szTip);if(!platform_.notify(NIM_MODIFY,value)){error_=platform_.lastError();return false;}iconDirty_=false;error_=0;return true;}
void TrayController::setMenu(std::vector<TrayMenuItem>items){onThread();need(items.size()<=32,"Unbounded tray menu");unsigned seen{};for(const auto&i:items){if(i.separator)continue;need(validText(i.label,1024),"Invalid tray menu label");const auto action=static_cast<unsigned>(i.action);need(action<=static_cast<unsigned>(TrayAction::quit),"Unknown tray action");if(i.action==TrayAction::none){need(!i.enabled,"Status row cannot be clickable");continue;}need(!(seen&(1u<<action)),"Duplicate tray action");seen|=1u<<action;}menu_=std::move(items);}
bool TrayController::setHotkey(std::optional<TrayHotkey>key){onThread();need(running_&&(!key||validTrayHotkey(*key)),"Invalid tray hotkey");if(key==hotkey_)return true;if(!key){if(hotkey_)platform_.unregisterHotkey(owner_,hotkeyID_);hotkey_.reset();hotkeyID_=0;error_=0;return true;}
    const int id=hotkeyID_==firstHotkey?secondHotkey:firstHotkey;
    if(!platform_.registerHotkey(owner_,id,key->modifiers|MOD_NOREPEAT,key->key)){error_=platform_.lastError();return false;}
    if(hotkey_)platform_.unregisterHotkey(owner_,hotkeyID_);hotkey_=key;hotkeyID_=id;error_=0;return true;}
bool TrayController::opensMenu(UINT message,WPARAM w,LPARAM l)const noexcept{
    if(!running_||!installed_||menuOpen_||action_||menu_.empty()||message!=callback_)return false;
    const auto event=version4_?LOWORD(l):static_cast<UINT>(l);
    const auto id=version4_?HIWORD(l):static_cast<UINT>(w);
    if(id!=iconID)return false;
    return version4_?(event==WM_CONTEXTMENU||event==NIN_KEYSELECT):event==WM_RBUTTONUP;
}
bool TrayController::message(UINT message,WPARAM w,LPARAM l){onThread();if(!running_)return false;
    if(message==taskbarCreated_){installed_=false;version4_=false;install();return true;}
    if(message==WM_HOTKEY){if(!hotkey_||static_cast<int>(w)!=hotkeyID_||LOWORD(l)!=hotkey_->modifiers||HIWORD(l)!=hotkey_->key)return false;action_=TrayAction::openOverlay;actionFromMenu_=false;actionToggles_=true;return true;}
    if(message!=callback_)return false;const auto event=version4_?LOWORD(l):static_cast<UINT>(l);const auto id=version4_?HIWORD(l):static_cast<UINT>(w);if(id!=iconID||!installed_)return true;
    if(menuOpen_||action_)return true;
    // Left click toggles the HUD directly without opening the menu (takes the
    // foreground grant from NIN_SELECT); right click and keyboard select keep
    // the menu.
    if(version4_?event==NIN_SELECT:event==WM_LBUTTONUP){
        // Windows reports both clicks of a double click: the second opens
        // instead of toggling, so it never closes the HUD the first opened.
        bool second{};
        if(platform_.clickTime){const auto at=platform_.clickTime();second=lastClick_&&at-*lastClick_<=GetDoubleClickTime();lastClick_=second?std::nullopt:std::optional<ULONGLONG>(at);}
        action_=TrayAction::openOverlay;actionFromMenu_=false;actionToggles_=!second;return true;}
    if(menu_.empty())return true;
    if(version4_?(event!=WM_CONTEXTMENU&&event!=NIN_KEYSELECT):event!=WM_RBUTTONUP)return true;
    POINT point{GET_X_LPARAM(w),GET_Y_LPARAM(w)};if(!version4_||(point.x==-1&&point.y==-1))GetCursorPos(&point);
    menuOpen_=true;TrayAction choice{};try{const auto items=menu_;choice=platform_.menu(menuOwner_?menuOwner_:owner_,point,items);}catch(...){menuOpen_=false;throw;}menuOpen_=false;
    if(!running_)return true;
    const auto found=std::find_if(menu_.begin(),menu_.end(),[&](const auto&i){return i.action==choice&&!i.separator&&i.enabled;});const bool chosen=choice!=TrayAction::none&&found!=menu_.end();
    // A chosen action runs after the menu (Application::Impl::trayAction)
    // and nothing takes the foreground after it, as on the Mac, where the
    // menu item's action runs once the menu has closed: NIM_SETFOCUS here
    // would hand the foreground to the notification area as the action
    // shows the HUD, and Close when focus lost would close it.
    if(chosen){action_=choice;actionFromMenu_=true;actionToggles_=false;return true;}
    returnFocus();return true;}
void TrayController::returnFocus(){onThread();if(!running_)return;
    if(platform_.returnFocus(owner_)||!running_)return;
    auto value=data();platform_.notify(NIM_SETFOCUS,value);}
std::optional<TrayAction>TrayController::takeAction()noexcept{return std::exchange(action_,{});}
void TrayController::stop()noexcept{if(!running_)return;running_=false;try{if(hotkey_)platform_.unregisterHotkey(owner_,hotkeyID_);if(installed_){auto value=data();platform_.notify(NIM_DELETE,value);}}catch(...){}installed_=false;version4_=false;hotkey_.reset();hotkeyID_=0;action_.reset();actionFromMenu_=false;actionToggles_=false;lastClick_.reset();icon_=nullptr;}
}
#endif
