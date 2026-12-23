#include "native/shelf_file_picker.hpp"
#include <algorithm>
#include <limits>
#include <stdexcept>
#include <utility>

namespace endfield::native {
namespace {
bool hasExtension(std::string_view path,std::string_view extension)noexcept{
    if(path.size()<=extension.size())return false;
    const auto tail=path.substr(path.size()-extension.size());
    for(std::size_t n=0;n<extension.size();++n){
        const char c=tail[n];
        const char lower=c>='A'&&c<='Z'?char(c+32):c;
        if(lower!=extension[n])return false;
    }
    return true;
}
bool validApplicationFilePath(std::string_view path)noexcept{
    return ehud::data::validWindowsFilePath(path)&&(hasExtension(path,".exe")||hasExtension(path,".lnk"));
}
}
bool validShelfPickerSelection(std::span<const std::string>paths)noexcept{
    if(paths.empty()||paths.size()>shelfPickerMaximumItems)return false;
    std::size_t bytes{};for(const auto&path:paths){
        if(!ehud::data::validWindowsFilePath(path)||path.size()>shelfPickerMaximumSelectionBytes-bytes)return false;
        bytes+=path.size();
    }return true;
}
bool validReaderPickerSelection(std::span<const std::string>paths)noexcept{
    if(paths.size()!=1||!validShelfPickerSelection(paths))return false;
    const auto&path=paths.front();const auto dot=path.find_last_of('.');
    if(dot==std::string::npos||path.size()-dot>5)return false;
    char extension[5]{};const auto count=path.size()-dot;
    for(std::size_t n=0;n<count;++n){const auto c=path[dot+n];extension[n]=c>='A'&&c<='Z'?char(c+32):c;}
    const std::string_view value(extension,count);return value==".pdf"||value==".epub"||value==".txt";
}
bool validAppsFolderSelection(std::string_view value)noexcept{
    if(!value.starts_with(shelfPickerAppsFolderPrefix))return false;const auto id=value.substr(shelfPickerAppsFolderPrefix.size());
    if(id.empty()||id.size()>512||!ehud::data::Json::validUtf8(id))return false;
    const auto bang=id.find('!');if(bang==std::string_view::npos||bang==0||bang+1==id.size()||id.find('!',bang+1)!=std::string_view::npos)return false;
    for(const char c:id)if(c=='\\'||c=='/'||c==':'||static_cast<unsigned char>(c)<0x20)return false;
    return true;
}
bool validApplicationPickerSelection(std::span<const std::string>paths)noexcept{
    if(paths.size()!=1)return false;
    return validAppsFolderSelection(paths.front())||(validShelfPickerSelection(paths)&&validApplicationFilePath(paths.front()));
}
}
#ifdef _WIN32
#include "native/file_shelf_files.hpp"
#include <atomic>
#include <cstring>
#include <propidl.h>
#include <shobjidl.h>
#include <shlobj.h>
#include <shellapi.h>
#include <knownfolders.h>
#include <wrl/client.h>

namespace endfield::native {
namespace {
using Microsoft::WRL::ComPtr;
void need(bool value,const char*message){if(!value)throw std::invalid_argument(message);}
struct Failure {HRESULT result;};
void checked(HRESULT result){if(FAILED(result))throw Failure{result};}
template<class F>HRESULT protect(F&&body)noexcept{try{return body();}catch(const Failure&e){return e.result;}catch(const std::bad_alloc&){return E_OUTOFMEMORY;}catch(const std::invalid_argument&){return E_INVALIDARG;}catch(...){return E_FAIL;}}
std::wstring wide(std::string_view value){
    need(!value.empty()&&value.size()<=32768&&ehud::data::Json::validUtf8(value)&&value.find('\0')==std::string_view::npos,"Invalid native Shelf dialog text");
    const auto size=MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,value.data(),static_cast<int>(value.size()),nullptr,0);
    if(size<=0)throw Failure{HRESULT_FROM_WIN32(GetLastError())};std::wstring out(static_cast<std::size_t>(size),L'\0');
    if(MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,value.data(),static_cast<int>(value.size()),out.data(),size)!=size)throw Failure{HRESULT_FROM_WIN32(GetLastError())};return out;
}
std::string pathText(PCWSTR value){
    need(value!=nullptr,"Shell returned no filesystem path");std::size_t units{};while(units<=32768&&value[units])++units;need(units>0&&units<=32768,"Shell filesystem path exceeds its explicit bound");
    const auto size=WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,value,static_cast<int>(units),nullptr,0,nullptr,nullptr);
    if(size<=0)throw Failure{HRESULT_FROM_WIN32(GetLastError())};std::string out(static_cast<std::size_t>(size),'\0');
    if(WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,value,static_cast<int>(units),out.data(),size,nullptr,nullptr)!=size)throw Failure{HRESULT_FROM_WIN32(GetLastError())};
    need(ehud::data::validWindowsFilePath(out),"Picker returned an unsupported filesystem path");return out;
}
void labels(const ShelfPickerLabels&value){for(const auto*token:{&value.title,&value.addReferences,&value.addSelection})need((!token->empty()||value.mode==ShelfPickerMode::media)&&token->size()<=4096&&ehud::data::Json::validUtf8(*token)&&token->find('\0')==std::string::npos,"Invalid Shelf picker localization");need(value.mode==ShelfPickerMode::mixedReferences||value.mode==ShelfPickerMode::singleReaderFile||value.mode==ShelfPickerMode::singleFile||value.mode==ShelfPickerMode::applications||value.mode==ShelfPickerMode::media||value.mode==ShelfPickerMode::folder,"Invalid native picker mode");
    for(const auto*token:{&value.filterName,&value.filterSpec})need(token->size()<=4096&&ehud::data::Json::validUtf8(*token)&&token->find('\0')==std::string::npos,"Invalid native picker filter");
    need(value.mode==ShelfPickerMode::singleFile||value.mode==ShelfPickerMode::applications||(value.filterName.empty()&&value.filterSpec.empty()),"Picker filters belong to the single-file and applications modes");}
void route(const ShelfPickerRoute&value){
    if(!value.owner){need(!value.message&&!value.generation,"Empty Shelf picker route must have no message or generation");return;}
    DWORD process{};const auto thread=GetWindowThreadProcessId(value.owner,&process);
    need(IsWindow(value.owner)&&thread==GetCurrentThreadId()&&process==GetCurrentProcessId()&&value.message>=WM_APP&&value.message<=0xbfff&&value.generation,"Shelf picker requires a live owner-thread window/private generation route");
}
struct TaskString {PWSTR value{};~TaskString(){CoTaskMemFree(value);}};
HRESULT collect(IShellItemArray*array,std::vector<std::string>&out)noexcept{return protect([&]{
    need(array!=nullptr,"Picker returned no selection");DWORD count{};checked(array->GetCount(&count));need(count>0&&count<=shelfPickerMaximumItems,"Picker selection exceeds the item bound");
    std::vector<std::string>next;next.reserve(count);std::size_t bytes{};
    for(DWORD index=0;index<count;++index){ComPtr<IShellItem>item;checked(array->GetItemAt(index,&item));SFGAOF attributes{};checked(item->GetAttributes(SFGAO_FILESYSTEM,&attributes));need((attributes&SFGAO_FILESYSTEM)!=0,"Shelf accepts filesystem references only");
        TaskString path;checked(item->GetDisplayName(SIGDN_FILESYSPATH,&path.value));auto token=pathText(path.value);
        need(token.size()<=shelfPickerMaximumSelectionBytes-bytes,"Picker selection exceeds its aggregate path bound");bytes+=token.size();next.push_back(std::move(token));}
    out.swap(next);return S_OK;
});}
// System.AppUserModel.ID (propkey.h PKEY_AppUserModel_ID).
const PROPERTYKEY appUserModelIDKey{{0x9F4C2855,0x9F79,0x4B39,{0xA8,0xD0,0xE1,0xD4,0x2D,0xE1,0xD5,0xF3}},5};
// System.AppUserModel.BestShortcut (serialized absolute ITEMIDLIST of the
// Start menu shortcut behind a non-packaged AppsFolder desktop entry).
const PROPERTYKEY appUserModelBestShortcutKey{{0x9F4C2855,0x9F79,0x4B39,{0xA8,0xD0,0xE1,0xD4,0x2D,0xE1,0xD5,0xF3}},10};
// System.AppUserModel.HostEnvironment (0: Win32 desktop; 1/2: packaged app).
const PROPERTYKEY appUserModelHostEnvironmentKey{{0x9F4C2855,0x9F79,0x4B39,{0xA8,0xD0,0xE1,0xD4,0x2D,0xE1,0xD5,0xF3}},14};
// System.Link.TargetParsingPath (propkey.h PKEY_Link_TargetParsingPath).
const PROPERTYKEY linkTargetParsingPathKey{{0xB9B4B3FC,0x2B51,0x4A42,{0xB5,0xD8,0x32,0x41,0x46,0xAF,0xCF,0x25}},2};
std::optional<std::string>wideTextOptional(PCWSTR value,std::size_t maxUnits){
    if(!value)return std::nullopt;
    std::size_t units{};while(units<=maxUnits&&value[units])++units;
    if(!units||units>maxUnits)return std::nullopt;
    const auto size=WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,value,static_cast<int>(units),nullptr,0,nullptr,nullptr);
    if(size<=0)return std::nullopt;
    std::string out(static_cast<std::size_t>(size),'\0');
    if(WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,value,static_cast<int>(units),out.data(),size,nullptr,nullptr)!=size)return std::nullopt;
    return out;
}
struct PropertyValue {
    PROPVARIANT value{};
    PropertyValue(){PropVariantInit(&value);}
    ~PropertyValue(){PropVariantClear(&value);}
    PropertyValue(const PropertyValue&)=delete;
    PropertyValue&operator=(const PropertyValue&)=delete;
};
bool validItemIDList(std::span<const std::uint8_t>bytes)noexcept{
    std::size_t offset{};bool hasItem{};
    while(bytes.size()-offset>=sizeof(USHORT)){
        USHORT cb{};std::memcpy(&cb,bytes.data()+offset,sizeof(cb));
        if(cb==0)return hasItem;
        if(cb<sizeof(USHORT)||cb>bytes.size()-offset)return false;
        offset+=cb;hasItem=true;
    }
    return false;
}
std::optional<std::string>bestShortcutPath(IShellItem2*store){
    PropertyValue property;
    if(FAILED(store->GetProperty(appUserModelBestShortcutKey,&property.value)))return std::nullopt;
    if(property.value.vt==VT_LPWSTR)return wideTextOptional(property.value.pwszVal,32768);
    std::span<const std::uint8_t>bytes;
    if(property.value.vt==(VT_VECTOR|VT_UI1)&&property.value.caub.pElems)
        bytes={property.value.caub.pElems,property.value.caub.cElems};
    else if(property.value.vt==VT_BLOB&&property.value.blob.pBlobData)
        bytes={property.value.blob.pBlobData,property.value.blob.cbSize};
    else return std::nullopt;
    if(bytes.size()>131072||!validItemIDList(bytes))return std::nullopt;
    std::vector<wchar_t>buffer(32768,L'\0');
    if(!SHGetPathFromIDListEx(reinterpret_cast<PCIDLIST_ABSOLUTE>(bytes.data()),
            buffer.data(),static_cast<DWORD>(buffer.size()),GPFIDL_DEFAULT))return std::nullopt;
    buffer.back()=L'\0';
    return wideTextOptional(buffer.data(),buffer.size()-1);
}
// Applications mode: a file-system .exe/.lnk is its path; a packaged AppsFolder
// entry keeps "shell:AppsFolder\<AUMID>"; a non-packaged Start menu entry
// resolves to its .lnk shortcut (preserving arguments) or target .exe;
// anything else returns S_FALSE (not a Windows application).
HRESULT collectApplication(IShellItem*item,std::vector<std::string>&out)noexcept{
    std::string selected;
    const auto hr=resolveApplicationPickerItem(item,selected);
    if(hr!=S_OK){out.clear();return hr;}
    std::vector<std::string>next{std::move(selected)};
    if(!validApplicationPickerSelection(next)){out.clear();return S_FALSE;}
    out.swap(next);return S_OK;
}
constexpr DWORD addSelectionControl=0x4568;
struct NativeDialogState {ComPtr<IFileOpenDialog>dialog;std::vector<std::string>picked;bool custom{},canceled{},applications{};};
class DialogEvents final:public IFileDialogEvents,public IFileDialogControlEvents {
    std::atomic<ULONG>references_{1};std::weak_ptr<NativeDialogState>state_;
public:
    explicit DialogEvents(const std::shared_ptr<NativeDialogState>&state):state_(state){}
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid,void**out)override{if(!out)return E_POINTER;*out=nullptr;if(iid==IID_IUnknown||iid==IID_IFileDialogEvents)*out=static_cast<IFileDialogEvents*>(this);else if(iid==IID_IFileDialogControlEvents)*out=static_cast<IFileDialogControlEvents*>(this);else return E_NOINTERFACE;AddRef();return S_OK;}
    ULONG STDMETHODCALLTYPE AddRef()override{return ++references_;}
    ULONG STDMETHODCALLTYPE Release()override{const auto remaining=--references_;if(!remaining)delete this;return remaining;}
    HRESULT STDMETHODCALLTYPE OnFileOk(IFileDialog*)override{const auto state=state_.lock();return state&&!state->canceled?S_OK:S_FALSE;}
    HRESULT STDMETHODCALLTYPE OnFolderChanging(IFileDialog*,IShellItem*)override{return S_OK;}
    HRESULT STDMETHODCALLTYPE OnFolderChange(IFileDialog*)override{return S_OK;}
    HRESULT STDMETHODCALLTYPE OnSelectionChange(IFileDialog*)override{return S_OK;}
    HRESULT STDMETHODCALLTYPE OnShareViolation(IFileDialog*,IShellItem*,FDE_SHAREVIOLATION_RESPONSE*out)override{if(!out)return E_POINTER;*out=FDESVR_DEFAULT;return S_OK;}
    HRESULT STDMETHODCALLTYPE OnTypeChange(IFileDialog*)override{return S_OK;}
    HRESULT STDMETHODCALLTYPE OnOverwrite(IFileDialog*,IShellItem*,FDE_OVERWRITE_RESPONSE*out)override{if(!out)return E_POINTER;*out=FDEOR_DEFAULT;return S_OK;}
    HRESULT STDMETHODCALLTYPE OnItemSelected(IFileDialogCustomize*,DWORD,DWORD)override{return S_OK;}
    HRESULT STDMETHODCALLTYPE OnButtonClicked(IFileDialogCustomize*,DWORD id)override{
        return protect([&]{if(id!=addSelectionControl)return S_OK;auto state=state_.lock();if(!state||state->canceled)return E_ABORT;auto dialog=state->dialog;if(!dialog)return E_ABORT;
        ComPtr<IShellItemArray>items;const auto hr=dialog->GetSelectedItems(&items);if(FAILED(hr))return hr;if(state->canceled)return E_ABORT;
        std::vector<std::string>picked;const auto converted=collect(items.Get(),picked);if(FAILED(converted))return converted;if(state->canceled)return E_ABORT;
        state->picked.swap(picked);state->custom=true;return dialog->Close(S_OK);});
    }
    HRESULT STDMETHODCALLTYPE OnCheckButtonToggled(IFileDialogCustomize*,DWORD,BOOL)override{return S_OK;}
    HRESULT STDMETHODCALLTYPE OnControlActivating(IFileDialogCustomize*,DWORD)override{return S_OK;}
};
class NativeDialog final:public ShelfPickerDialog {
    std::shared_ptr<NativeDialogState>state_{std::make_shared<NativeDialogState>()};ComPtr<DialogEvents>events_;DWORD advice_{};bool advised_{};
public:
    ~NativeDialog()override{state_->canceled=true;if(advised_&&state_->dialog)state_->dialog->Unadvise(advice_);events_.Reset();state_->dialog.Reset();}
    HRESULT configure(const ShelfPickerLabels&text)override{return protect([&]{
        labels(text);APTTYPE apartment{};APTTYPEQUALIFIER qualifier{};checked(CoGetApartmentType(&apartment,&qualifier));need(apartment==APTTYPE_STA||apartment==APTTYPE_MAINSTA,"Native Shelf picker must use the owner's existing STA apartment");
        checked(CoCreateInstance(CLSID_FileOpenDialog,nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(&state_->dialog)));state_->applications=text.mode==ShelfPickerMode::applications;
        FILEOPENDIALOGOPTIONS options{};checked(state_->dialog->GetOptions(&options));
        options|=FOS_FORCEFILESYSTEM|FOS_ALLOWMULTISELECT|FOS_PATHMUSTEXIST|FOS_FILEMUSTEXIST|FOS_NODEREFERENCELINKS|FOS_DONTADDTORECENT;
        options&=~(FOS_PICKFOLDERS|FOS_ALLNONSTORAGEITEMS|FOS_STRICTFILETYPES);
        if(text.mode==ShelfPickerMode::singleReaderFile){options&=~FOS_ALLOWMULTISELECT;options|=FOS_STRICTFILETYPES;}
        if(text.mode==ShelfPickerMode::singleFile){options&=~FOS_ALLOWMULTISELECT;if(!text.filterSpec.empty())options|=FOS_STRICTFILETYPES;}
        if(text.mode==ShelfPickerMode::applications){options&=~(FOS_ALLOWMULTISELECT|FOS_PICKFOLDERS|FOS_FORCEFILESYSTEM);options|=FOS_ALLNONSTORAGEITEMS|FOS_NODEREFERENCELINKS|FOS_DONTADDTORECENT|FOS_NOCHANGEDIR;}
        // A folder shortcut's chooser: one folder; a shortcut to a folder is followed (resolvesAliases).
        if(text.mode==ShelfPickerMode::folder){options&=~(FOS_ALLOWMULTISELECT|FOS_FILEMUSTEXIST|FOS_NODEREFERENCELINKS);options|=FOS_PICKFOLDERS|FOS_FORCEFILESYSTEM|FOS_PATHMUSTEXIST|FOS_NOCHANGEDIR;}
        checked(state_->dialog->SetOptions(options));
        if(!text.title.empty()){const auto title=wide(text.title);checked(state_->dialog->SetTitle(title.c_str()));}
        if(!text.addReferences.empty()){const auto prompt=wide(text.addReferences);checked(state_->dialog->SetOkButtonLabel(prompt.c_str()));}
        if(text.mode==ShelfPickerMode::singleReaderFile){
            const COMDLG_FILTERSPEC filters[]={{L"PDF / EPUB / TXT",L"*.pdf;*.epub;*.txt"}};
            checked(state_->dialog->SetFileTypes(1,filters));
        }else if(text.mode==ShelfPickerMode::singleFile||text.mode==ShelfPickerMode::applications){
            if(!text.filterSpec.empty()){const auto name=wide(text.filterName.empty()?text.filterSpec:text.filterName),spec=wide(text.filterSpec);
                const COMDLG_FILTERSPEC filters[]={{name.c_str(),spec.c_str()}};checked(state_->dialog->SetFileTypes(1,filters));}
            // Packaged applications are listed in AppsFolder; the dialog starts there.
            if(text.mode==ShelfPickerMode::applications){ComPtr<IShellItem>apps;if(SUCCEEDED(SHGetKnownFolderItem(FOLDERID_AppsFolder,KF_FLAG_DEFAULT,nullptr,IID_PPV_ARGS(&apps)))&&apps)(void)state_->dialog->SetDefaultFolder(apps.Get());}
        }else if(text.mode==ShelfPickerMode::folder){
            // directoryURL = the home folder: the dialog always starts in the user's profile folder.
            ComPtr<IShellItem>home;if(SUCCEEDED(SHGetKnownFolderItem(FOLDERID_Profile,KF_FLAG_DEFAULT,nullptr,IID_PPV_ARGS(&home)))&&home)(void)state_->dialog->SetFolder(home.Get());
        }else if(text.mode==ShelfPickerMode::mixedReferences){const auto selection=wide(text.addSelection);ComPtr<IFileDialogCustomize>custom;checked(state_->dialog.As(&custom));checked(custom->AddPushButton(addSelectionControl,selection.c_str()));}
        events_.Attach(new DialogEvents(state_));checked(state_->dialog->Advise(events_.Get(),&advice_));advised_=true;return S_OK;
    });}
    HRESULT show(HWND owner)override{return state_->dialog?state_->dialog->Show(owner):E_UNEXPECTED;}
    HRESULT selection(std::vector<std::string>&out)override{
        if(state_->canceled)return HRESULT_FROM_WIN32(ERROR_CANCELLED);if(state_->custom){out=std::move(state_->picked);return S_OK;}
        if(!state_->dialog)return E_UNEXPECTED;
        if(state_->applications){ComPtr<IShellItem>item;const auto result=state_->dialog->GetResult(&item);if(FAILED(result))return result;return collectApplication(item.Get(),out);}
        ComPtr<IShellItemArray>items;const auto result=state_->dialog->GetResults(&items);if(FAILED(result))return result;return collect(items.Get(),out);
    }
    void cancel()noexcept override{state_->canceled=true;auto dialog=state_->dialog;if(dialog)dialog->Close(HRESULT_FROM_WIN32(ERROR_CANCELLED));}
};
HRESULT shellReveal(const ehud::data::ShelfFileAccess&lease)noexcept{return protect([&]{
    const auto name=wide(lease.metadata().windowsPath);PIDLIST_ABSOLUTE raw{};checked(SHParseDisplayName(name.c_str(),nullptr,&raw,0,nullptr));
    struct PIDL {PIDLIST_ABSOLUTE value;~PIDL(){CoTaskMemFree(value);}}pidl{raw};need(pidl.value!=nullptr,"Cannot resolve a Shelf Explorer selection");return SHOpenFolderAndSelectItems(pidl.value,0,nullptr,0);
});}
// NOASYNC: the Shelf's Open calls this on a thread that ends right after.
HRESULT shellOpen(const ehud::data::ShelfFileAccess&lease)noexcept{return protect([&]{
    const auto name=wide(lease.metadata().windowsPath);PIDLIST_ABSOLUTE raw{};checked(SHParseDisplayName(name.c_str(),nullptr,&raw,0,nullptr));
    struct PIDL {PIDLIST_ABSOLUTE value;~PIDL(){CoTaskMemFree(value);}}pidl{raw};need(pidl.value!=nullptr,"Cannot resolve a Shelf item to open");
    SHELLEXECUTEINFOW info{};info.cbSize=sizeof(info);info.fMask=SEE_MASK_IDLIST|SEE_MASK_INVOKEIDLIST|SEE_MASK_NOASYNC;info.lpIDList=pidl.value;info.nShow=SW_SHOWNORMAL;
    if(ShellExecuteExW(&info))return S_OK;const auto error=GetLastError();return error==ERROR_CANCELLED?S_FALSE:HRESULT_FROM_WIN32(error);
});}
}
std::shared_ptr<ShelfPickerDialog>nativeShelfPickerDialog(){return std::make_shared<NativeDialog>();}
HRESULT resolveApplicationPickerItem(IShellItem*item,std::string&out)noexcept{return protect([&]{
    out.clear();
    if(!item)return E_INVALIDARG;
    SFGAOF attributes{};
    checked(item->GetAttributes(SFGAO_FILESYSTEM|SFGAO_FOLDER|SFGAO_LINK,&attributes));
    // The Desktop namespace may expose a shortcut as a link without
    // SFGAO_FILESYSTEM. Preserve its path before trying virtual-app metadata:
    // replacing it with the launcher's executable loses the game arguments.
    if(attributes&(SFGAO_FILESYSTEM|SFGAO_LINK)){
        if((attributes&SFGAO_FOLDER)&&!(attributes&SFGAO_LINK))return S_FALSE;
        TaskString path;
        const auto hr=item->GetDisplayName(SIGDN_FILESYSPATH,&path.value);
        if(hr==E_OUTOFMEMORY)return hr;
        if(SUCCEEDED(hr)){
            const auto text=wideTextOptional(path.value,32768);
            if(text && validApplicationFilePath(*text)){out=*text;return S_OK;}
        }
        if(attributes&SFGAO_FILESYSTEM)return S_FALSE;
    }
    ComPtr<IShellItem2>store;
    if(FAILED(item->QueryInterface(IID_PPV_ARGS(&store)))||!store)return S_FALSE;
    ULONG hostEnvironment{};
    const bool desktopHost=SUCCEEDED(store->GetUInt32(appUserModelHostEnvironmentKey,&hostEnvironment))&&hostEnvironment==0;
    if(!desktopHost){
        TaskString id;
        if(SUCCEEDED(store->GetString(appUserModelIDKey,&id.value))){
            if(const auto text=wideTextOptional(id.value,512)){
                const auto packaged=std::string(shelfPickerAppsFolderPrefix)+*text;
                if(validAppsFolderSelection(packaged)){out=packaged;return S_OK;}
            }
        }
    }
    if(const auto shortcut=bestShortcutPath(store.Get());shortcut&&validApplicationFilePath(*shortcut)){
        out=*shortcut;
        return S_OK;
    }
    TaskString target;
    if(SUCCEEDED(store->GetString(linkTargetParsingPathKey,&target.value))){
        if(const auto text=wideTextOptional(target.value,32768);text&&validApplicationFilePath(*text)){
            out=*text;
            return S_OK;
        }
    }
    return S_FALSE;
});}
struct NativeShelfFilePicker::State {
    const DWORD thread{GetCurrentThreadId()};ShelfPickerRoute route;ShelfPickerLabels labels;Factory factory;
    std::shared_ptr<ShelfPickerDialog>dialog;std::optional<ShelfPickerCompletion>completion;
    std::uint64_t token{1};bool alive{true},queued{},presenting{};ShelfPickerStats counts;
    State(ShelfPickerRoute r,ShelfPickerLabels l,Factory f):route(r),labels(std::move(l)),factory(std::move(f)){}
    void onThread()const{need(thread==GetCurrentThreadId(),"Shelf picker belongs to its creating UI thread");}
    bool current(std::uint64_t value)const noexcept{return alive&&presenting&&token==value;}
    bool post(ShelfPickerNotice value)noexcept{if(!alive||!route.owner)return false;if(!PostMessageW(route.owner,route.message,route.generation,static_cast<LPARAM>(value)))return false;++counts.notices;return true;}
    void cancel()noexcept{if(token<std::numeric_limits<std::uint64_t>::max())++token;queued=false;presenting=false;completion.reset();auto owned=std::exchange(dialog,{});if(owned)owned->cancel();++counts.cancellations;}
};
NativeShelfFilePicker::NativeShelfFilePicker(ShelfPickerRoute value,ShelfPickerLabels text,Factory factory){route(value);labels(text);if(!factory)factory=nativeShelfPickerDialog;state_=std::make_shared<State>(value,std::move(text),std::move(factory));}
NativeShelfFilePicker::~NativeShelfFilePicker(){auto state=state_;if(GetCurrentThreadId()!=state->thread)std::terminate();state->alive=false;state->route={};state->cancel();}
bool NativeShelfFilePicker::request(){auto state=state_;state->onThread();need(state->alive&&state->route.owner,"Shelf picker needs an active owner route");if(state->queued||state->presenting||state->completion)return false;
    route(state->route);need(state->token<std::numeric_limits<std::uint64_t>::max(),"Shelf picker generation exhausted");++state->token;state->queued=true;
    if(!state->post(ShelfPickerNotice::showRequested)){state->queued=false;throw std::runtime_error("Cannot queue the native Shelf picker");}++state->counts.requests;return true;
}
bool NativeShelfFilePicker::handleMessage(UINT_PTR generation,LPARAM notice){auto state=state_;state->onThread();if(!state->alive||generation!=state->route.generation||!state->route.owner)return false;
    if(notice==static_cast<LPARAM>(ShelfPickerNotice::completed))return true;
    if(notice!=static_cast<LPARAM>(ShelfPickerNotice::showRequested)||!state->queued||state->presenting)return false;
    state->queued=false;state->presenting=true;const auto token=state->token;ShelfPickerCompletion result;
    result.result=protect([&]{auto dialog=state->factory();if(!state->current(token))return E_ABORT;need(bool(dialog),"Shelf picker factory returned no dialog");state->dialog=dialog;
        const auto labels=state->labels;auto hr=dialog->configure(labels);if(!state->current(token))return E_ABORT;if(FAILED(hr))return hr;
        ++state->counts.shows;hr=dialog->show(state->route.owner);if(!state->current(token))return E_ABORT;if(FAILED(hr))return hr;
        hr=dialog->selection(result.paths);if(!state->current(token))return E_ABORT;if(FAILED(hr))return hr;
        if(labels.mode==ShelfPickerMode::applications&&hr==S_FALSE){result.paths.clear();return S_FALSE;}
        bool valid{};
        switch(labels.mode){
        case ShelfPickerMode::singleReaderFile: valid=validReaderPickerSelection(result.paths);break;
        case ShelfPickerMode::applications: valid=validApplicationPickerSelection(result.paths);break;
        case ShelfPickerMode::singleFile:
        case ShelfPickerMode::folder: valid=result.paths.size()==1&&validShelfPickerSelection(result.paths);break;
        case ShelfPickerMode::mixedReferences:
        case ShelfPickerMode::media: valid=validShelfPickerSelection(result.paths);break;
        }
        need(valid,"Native picker returned an invalid complete path selection");return S_OK;});
    if(!state->current(token))return true;
    if(FAILED(result.result)||result.result==S_FALSE)result.paths.clear();state->presenting=false;auto dialog=std::exchange(state->dialog,{});dialog.reset();
    if(!state->alive||state->token!=token)return true;state->completion=std::move(result);state->post(ShelfPickerNotice::completed);return true;
}
std::optional<ShelfPickerCompletion>NativeShelfFilePicker::drain(UINT_PTR generation){auto state=state_;state->onThread();if(!state->alive||generation!=state->route.generation)return {};return std::exchange(state->completion,{});}
void NativeShelfFilePicker::cancel(){auto state=state_;state->onThread();state->cancel();}
void NativeShelfFilePicker::setLabels(ShelfPickerLabels value){labels(value);auto state=state_;state->onThread();need(state->alive,"Shelf picker is stopped");state->labels=std::move(value);}
void NativeShelfFilePicker::setRoute(ShelfPickerRoute value){route(value);auto state=state_;state->onThread();state->cancel();if(state->alive)state->route=value;}
ShelfPickerStats NativeShelfFilePicker::stats()const{auto state=state_;state->onThread();auto stats=state->counts;stats.queued=state->queued;stats.presenting=state->presenting;stats.hasCompletion=bool(state->completion);return stats;}
HRESULT revealShelfReference(ehud::data::ShelfFileAccess lease,ShelfRevealResolver resolver,ShelfRevealOperation operation)noexcept{return protect([&]{
    need(lease.open()&&ehud::data::validWindowsFilePath(lease.metadata().windowsPath),"Explorer handoff needs a validated Shelf reference lease");
    ehud::data::ShelfRecord record;record.windowsPath=lease.metadata().windowsPath;record.identity=lease.metadata().identity;
    if(!resolver)resolver=NativeFileShelfFiles{}.platform().resolve;auto current=resolver(record);need(current.open()&&record.identity.matches(current.metadata().identity)&&ehud::data::validWindowsFilePath(current.metadata().windowsPath),"Shelf Explorer reference identity changed");
    if(!operation)operation=shellReveal;return operation(current);
});}
HRESULT openShelfReference(ehud::data::ShelfFileAccess lease,ShelfRevealResolver resolver,ShelfRevealOperation operation)noexcept{
    if(!operation)operation=shellOpen;return revealShelfReference(std::move(lease),std::move(resolver),std::move(operation));
}
} // namespace endfield::native
#endif
