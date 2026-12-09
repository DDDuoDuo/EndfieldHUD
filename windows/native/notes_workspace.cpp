#include "native/notes_workspace.hpp"
#ifdef _WIN32
#include "core/source_camera.hpp"
#include <algorithm>
#include <atomic>
#include <climits>
#include <cmath>
#include <limits>
#include <map>
#include <stdexcept>

namespace endfield::native {
namespace {
namespace mod=modules;namespace text=core::text;using Note=ehud::data::Note;
void need(bool v,const char*m){if(!v)throw std::invalid_argument(m);}
bool inside(core::Rect r,core::Point p){return p.x>=r.x&&p.y>=r.y&&p.x<r.x+r.width&&p.y<r.y+r.height;}
bool validRect(core::Rect r){return std::isfinite(r.x)&&std::isfinite(r.y)&&std::isfinite(r.width)&&std::isfinite(r.height)&&r.width>0&&r.height>0&&std::isfinite(r.x+r.width)&&std::isfinite(r.y+r.height);}
bool mediaRecord(const Note&n){return n.kind==ehud::data::NoteKind::image&&!n.drawing;}
void presentationRecord(const Note&n){need((n.kind==ehud::data::NoteKind::drawing&&!n.media&&!n.imageName)||( !n.drawing&&(mediaRecord(n)||((n.kind==ehud::data::NoteKind::text||n.kind==ehud::data::NoteKind::todo)&&!n.imageName&&!n.media))),"Unsupported Notes payload combination; stored record is untouched");}
void textRecord(const Note&n){need((n.kind==ehud::data::NoteKind::text||n.kind==ehud::data::NoteKind::todo)&&!n.imageName&&!n.media&&!n.drawing&&(n.kind==ehud::data::NoteKind::todo||n.items.empty()),"Notes workspace supports attachment-free text and checklist records only; other payloads remain untouched");}
core::Rect constrainedRect(const Note&n,core::Rect bounds){
    // Reuse the source geometry algorithm without copying the record's text,
    // media or rich payload. Identity/content are not read by constrained().
    Note geometry{.id="",.kind=n.kind,.x=n.x,.y=n.y,.width=n.width,.height=n.height,.createdAt=0};
    geometry=mod::NotesState::constrained(std::move(geometry),bounds);return {geometry.x,geometry.y,geometry.width,geometry.height};
}
std::u16string utf16(std::string_view s,std::uint32_t maximum){
    need(s.size()<=static_cast<std::size_t>(INT_MAX),"Notes editor UTF-8 input exceeds native length");if(s.empty())return{};
    const auto n=MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,s.data(),static_cast<int>(s.size()),nullptr,0);
    need(n>0,"Notes editor text is not valid UTF-8");if(static_cast<std::uint32_t>(n)>maximum)throw NativeNotesEditorCapacityError{};
    std::u16string out(static_cast<std::size_t>(n),u'\0');need(MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,s.data(),static_cast<int>(s.size()),reinterpret_cast<wchar_t*>(out.data()),n)==n,"Incomplete Notes UTF-16 conversion");return out;
}
std::string utf8(std::u16string_view s){
    if(s.empty())return{};need(s.size()<=static_cast<std::size_t>(INT_MAX),"Notes draft exceeds native length");
    const auto n=WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,reinterpret_cast<const wchar_t*>(s.data()),static_cast<int>(s.size()),nullptr,0,nullptr,nullptr);need(n>0,"Notes draft is not valid UTF-16");
    std::string out(static_cast<std::size_t>(n),'\0');need(WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,reinterpret_cast<const wchar_t*>(s.data()),static_cast<int>(s.size()),out.data(),n,nullptr,nullptr)==n,"Incomplete Notes UTF-8 conversion");return out;
}
void validateStyle(const NativeNotesWorkspaceStyle&s){
    for(const auto*c:{&s.palette.primary,&s.palette.muted,&s.palette.border,&s.palette.card,&s.palette.header,&s.palette.accent,&s.palette.rail,&s.editor.background,&s.editor.border,&s.selectionColor,&s.compositionColor,&s.caretColor,&s.editorTextColor,&s.eraserColor})for(double v:*c)need(std::isfinite(v)&&v>=0&&v<=1,"Invalid Notes workspace color");
    need(s.editor.background[3]==1,"Source Notes editor backing must be opaque");
    need(std::isfinite(s.checklistTextSize)&&s.checklistTextSize>=6&&s.checklistTextSize<=64,"Invalid TODO note text size");
    for(const auto*t:{&s.strings.textTitle,&s.strings.placeholder,&s.strings.pin,&s.strings.unpin,&s.strings.remove,&s.strings.edit,&s.strings.select,&s.strings.grow,&s.strings.shrink,&s.strings.todoTitle,&s.strings.itemPlaceholder,&s.strings.addItem,&s.strings.checkItem,&s.strings.uncheckItem,&s.strings.editItem,&s.strings.moveUp,&s.strings.moveDown,&s.strings.removeItem,&s.strings.addItemAction,&s.strings.imageTitle,&s.strings.drawingTitle,&s.strings.drawingColor})need(ehud::data::Json::validUtf8(*t),"Invalid Notes localized text");
    for(const auto&t:s.strings.format)need(ehud::data::Json::validUtf8(t),"Invalid Notes format label");
    for(const auto*t:{&s.media.loading,&s.media.playAction,&s.media.pauseAction,&s.media.unavailable})need(ehud::data::Json::validUtf8(*t),"Invalid localized media text");
    for(const auto&t:s.mediaErrors)need(!t.empty()&&ehud::data::Json::validUtf8(t),"Invalid localized media error");
}
bool sameStyle(const NativeNotesWorkspaceStyle&a,const NativeNotesWorkspaceStyle&b){return a.palette==b.palette&&a.strings==b.strings&&a.editor.background==b.editor.background&&a.editor.border==b.editor.border&&a.selectionColor==b.selectionColor&&a.compositionColor==b.compositionColor&&a.caretColor==b.caretColor&&a.editorTextColor==b.editorTextColor&&a.eraserColor==b.eraserColor&&a.media==b.media&&a.mediaErrors==b.mediaErrors&&a.checklistTextSize==b.checklistTextSize;}
void validMotion(const mod::NotesMotionSample&s){need(std::isfinite(s.x)&&std::isfinite(s.y)&&std::abs(s.x)<=1'000'000&&std::abs(s.y)<=1'000'000&&std::isfinite(s.scale)&&s.scale>0&&s.scale<=1024&&std::isfinite(s.opacity)&&s.opacity>=0&&s.opacity<=1,"Invalid Notes card motion sample");}
}
struct NativeNotesWorkspace::Impl {
    static constexpr std::size_t tokenCapacity=1024;
    struct Media {
        std::optional<std::string>payload,legacyName;std::string key;
        std::optional<mod::NotesMediaError>failure; // source error shown in the footer and card status
        bool macReference{}; // imported Mac bookmark: no Windows locator until the user chooses the file again
        std::shared_ptr<void>accessLease;
        std::optional<NotesImagePlaybackRequest>request;std::optional<NotesVideoRequest>videoRequest;std::string videoTexture;unsigned videoWidth{},videoHeight{};
        std::shared_ptr<const mod::NotesMediaCardContent>content;
        std::shared_ptr<const NotesImageFrame>frame;
        std::uint64_t observedContent{},observedFrame{},observedProgress{},uploadedFrame{},observedPosterContent{},observedPosterFrame{},posterSerial{};bool uploaded{};
    };
    struct Slot {
        mod::NotesCardPresentation presentation;std::unique_ptr<NativeNotesCardScene> native;std::shared_ptr<Media>media;std::shared_ptr<const mod::NotesMediaCardContent>paintedMedia;
        std::shared_ptr<const NativeNotesTextMeasurement> measurement;
        struct Row {std::shared_ptr<const NativeNotesTextMeasurement>text,display;};
        std::map<std::string,Row,std::less<>>rowMeasurements;std::shared_ptr<const mod::NotesChecklistLayout>checklist;
        std::optional<mod::NotesMediaProgress>mediaProgress;
        std::unique_ptr<NativeNotesDrawingScene>drawingScene;std::shared_ptr<mod::NotesDrawing>drawing;std::optional<std::string>drawingPayload;std::uint64_t drawingRevision{};
        core::Rect rect;bool selected{},pinned{},editing{},visible{},outgoing{},deleted{};
        NativeNotesCardToken token{};std::size_t tokenIndex{tokenCapacity};mod::NotesMotionSample motion;
        core::Matrix4 effectiveWorkspace;core::Projection hitProjection;
        std::size_t ordinal{};bool initialized{};double scrollOffset{};std::optional<mod::NotesColor> editingColor;
        std::uint64_t key{}; // NativeNotesCardObserver identity (unique for the workspace's lifetime)
        explicit Slot(std::string id,std::uint64_t serial):presentation(std::move(id)),key(serial){}
    };
    struct Field {
        std::string id;std::optional<std::string>itemID;double initialScrollOffset{};
        std::shared_ptr<core::notes::RichDocument>ownedDocument; text::Document&document;core::notes::RichDocument*history{};core::notes::RichDocument*rich{};LayerScene scene;std::unique_ptr<NativeNotesEditor> native;
        std::uint64_t initialDocumentRevision{};bool focused{};
        UINT_PTR generation{}; // scene/document outlive the adapter on destruction
        Field(std::string name,std::u16string value,std::optional<core::notes::RichText> formatting,std::uint32_t capacity,LayerRasterizer&r,std::optional<std::string>row={})
            :id(std::move(name)),itemID(std::move(row)),ownedDocument(std::make_shared<core::notes::RichDocument>(std::move(value),std::move(formatting),capacity)),document(*ownedDocument),history(ownedDocument.get()),rich(itemID?nullptr:history),scene(r){initialDocumentRevision=document.revision();}
        // A promoted text field continues the draft's own document (shared
        // with the retired field, whose stopped editor still references it).
        Field(std::string name,std::shared_ptr<core::notes::RichDocument> retained,std::uint64_t initialRevision,LayerRasterizer&r)
            :id(std::move(name)),ownedDocument(std::move(retained)),document(*ownedDocument),history(ownedDocument.get()),rich(history),scene(r){initialDocumentRevision=initialRevision;}
    };
    struct Drag {std::string id;core::Rect original;core::Point start;mod::NotesState::Gesture kind;};
    HWND hwnd;DWORD thread{GetCurrentThreadId()};mod::NotesState&state;LayerRasterizer&raster;
    NativeNotesWorkspaceStyle style;NativeNotesWorkspaceOptions options;NativeNotesTextMeasurer measurer;
    std::map<std::string,std::unique_ptr<Slot>,std::less<>> slots;
    std::vector<std::unique_ptr<Slot>>retiredCards,deletingCards;std::vector<std::unique_ptr<Field>>retiredFields;
    std::array<Slot*,tokenCapacity>tokenSlots{};
    std::vector<Slot*> active;std::vector<LayerCompositionEntry>entries;
    std::unique_ptr<Field>field;std::optional<Drag>drag;std::optional<NativeNotesWorkspacePose>pose;
    core::Projection projection;std::optional<double>lastTime;std::uint64_t synchronized{},fontRevision{},compositionRevision{},measureRevision{},motionSerial{},presentationGeneration{1},slotSerial{};UINT_PTR generation{};
    NativeNotesWorkspaceStats stats;
    std::vector<std::shared_ptr<Media>>mediaAssets;std::vector<Slot*>mediaSlots;
    std::vector<NotesImagePlaybackRequest>mediaRequests;std::vector<NotesVideoRequest>videoRequests;
    struct MediaSeek {std::string id;double seconds{};};std::optional<MediaSeek>mediaSeek;
    bool mediaActive{true},mediaUploadPending{};Renderer*mediaRenderer{};
    std::uint64_t mediaSerial{},mediaOwnerID{};double mediaTime{};
    std::optional<std::pair<std::string,std::shared_ptr<void>>>newMediaLease;
    struct DrawingGesture {std::string id;mod::NotesDrawing drawing;mod::DrawingStroke stroke;bool erased{};};
    std::optional<DrawingGesture>drawingGesture;Slot*brushSlot{};std::optional<core::Point>brushPhysical;
    mod::NotesColor drawingColor{.98,.83,.12,1};double drawingWidth{8};bool erasing{};std::uint64_t drawingSerial{};NativeNotesDrawingIssue drawingIssue{};
    Impl(HWND h,mod::NotesState&s,LayerRasterizer&r,NativeNotesWorkspaceStyle st,NativeNotesWorkspaceOptions o):hwnd(h),state(s),raster(r),style(std::move(st)),options(std::move(o)),measurer(r){
        static std::atomic<std::uint64_t>nextMediaOwner{1};mediaOwnerID=nextMediaOwner.fetch_add(1);
        mediaRequests.reserve(8);videoRequests.reserve(8);mediaSlots.reserve(options.maximumRetainedCards);mediaAssets.reserve(options.maximumRetainedCards);
        need(IsWindow(hwnd)!=FALSE,"Notes workspace requires an owned live HWND");need(!state.editing(),"Attach Notes workspace before entering an editor");validateStyle(style);
        need(options.maximumRetainedCards>0&&options.maximumRetainedCards<=1024&&options.maximumEditorUnits>0&&options.maximumEditorUnits<=65536&&options.maximumDocumentUnits>=options.maximumEditorUnits&&options.maximumDocumentUnits<=core::text::Buffer::safetyMaximumUnits,"Invalid explicit Notes workspace capacities");
        need(options.ownerMessage>=WM_APP&&options.ownerMessage<=0xBFFF,"Notes workspace requires a private owner message");
        need((options.activatedTextManager==nullptr)==(options.textClient==TF_CLIENTID_NULL),"Notes TSF manager/client must be supplied together");
        need((options.mediaBroker==nullptr)==(options.mediaClient==0)&&(!options.mediaBroker||(!options.imagePlayback&&!options.videoPlayback)),"Notes shared media requires one borrowed broker/client without exclusive provider ownership");
        need(std::isfinite(options.raster.pixelsPerPoint)&&options.raster.pixelsPerPoint>0&&options.raster.pixelsPerPoint<=4&&std::isfinite(options.raster.paddingPoints)&&options.raster.paddingPoints>=0&&options.raster.paddingPoints<=64,"Invalid Notes raster geometry");
    }
    void check()const{if(GetCurrentThreadId()!=thread)throw std::logic_error("Notes workspace belongs to its creating UI thread");}
    void action(std::string_view name)const{if(options.noteAction)options.noteAction(name);}
    void editorOwnership()const{need(state.editing().has_value()==bool(field)&&(!field||(state.editing()->noteID==field->id&&state.editing()->itemID==field->itemID)),"Notes editor was replaced outside its workspace owner");}
    void geometry(core::Rect r,bool edit=false)const{
        // The source header title is width-56. The native leaf adapter rejects
        // negative layer bounds rather than silently painting an approximation.
        // Any source size: large cards raster at a bounded density (notesRasterOptions).
        need(validRect(r)&&r.width>=56&&r.width<=32768&&r.height<=32768,"Notes card exceeds the supported native local bounds");
        if(edit)need(r.width>=24&&r.height>=64,"Notes card is too small for the source external editor and final border");
    }
    Slot*find(std::string_view id)const{const auto it=slots.find(id);return it==slots.end()?nullptr:it->second.get();}
    Slot*findToken(NativeNotesCardToken token)const noexcept{if(!token)return nullptr;auto*s=tokenSlots[static_cast<std::size_t>(token&1023)];return s&&s->token==token?s:nullptr;}
    void issueToken(Slot&s){
        need(motionSerial<(std::numeric_limits<NativeNotesCardToken>::max()>>10),"Notes motion generation exhausted");
        if(s.tokenIndex==tokenCapacity){const auto found=std::find(tokenSlots.begin(),tokenSlots.end(),nullptr);need(found!=tokenSlots.end(),"Notes motion identity capacity exhausted");s.tokenIndex=static_cast<std::size_t>(found-tokenSlots.begin());}
        s.token=(++motionSerial<<10)|s.tokenIndex;tokenSlots[s.tokenIndex]=&s;
    }
    void unregister(Slot&s){if(s.tokenIndex<tokenCapacity&&tokenSlots[s.tokenIndex]==&s)tokenSlots[s.tokenIndex]=nullptr;}
    // Shown notes that keep artwork: all of them within the budget (minus
    // hidden-but-retained cards of the other section); beyond it the top ones
    // by source layer order (zIndex, then record order), the open field's note
    // always included. Retiring and deleting cards are transient: they leave
    // after publication within retainedCeiling(). One flag per record.
    std::vector<char> admission(bool notesSelected)const{
        const auto&notes=state.notes();std::vector<char> admit(notes.size(),0);std::vector<std::size_t> shown;shown.reserve(notes.size());
        for(std::size_t n=0;n<notes.size();++n)if(notesSelected||notes[n].isPinned)shown.push_back(n);
        std::size_t hidden{};for(const auto&[id,s]:slots)if(const auto*n=state.note(id);n&&!(notesSelected||n->isPinned))++hidden;
        const auto capacity=options.maximumRetainedCards>hidden?options.maximumRetainedCards-hidden:0;
        if(shown.size()<=capacity){for(const auto n:shown)admit[n]=1;return admit;}
        std::stable_sort(shown.begin(),shown.end(),[&](std::size_t a,std::size_t b){return notes[a].zIndex!=notes[b].zIndex?notes[a].zIndex>notes[b].zIndex:a>b;});
        for(std::size_t k=0;k<shown.size()&&k<capacity;++k)admit[shown[k]]=1;
        if(field)for(const auto n:shown)if(notes[n].id==field->id&&!admit[n]){admit[n]=1;for(auto it=shown.rbegin();it!=shown.rend();++it)if(*it!=n&&admit[*it]){admit[*it]=0;break;}break;}
        return admit;
    }
    // Transient ceiling: retiring replacements and a theme's staged copies.
    std::size_t retainedCeiling()const noexcept{return options.maximumRetainedCards*3;}
    void preflight(core::Rect bounds,bool notesSelected)const{
        std::size_t newSlots{};const auto admit=admission(notesSelected);std::size_t index{};
        for(const auto&n:state.notes())if(admit[index++]){presentationRecord(n);geometry(constrainedRect(n,bounds),field&&field->id==n.id);const auto*existing=find(n.id);if(n.kind==ehud::data::NoteKind::text&&n.richText&&(!existing||!existing->measurement||existing->measurement->measured.sourceRichPayload!=n.richText||existing->measurement->measured.text!=(n.text.empty()?style.strings.placeholder:n.text)))(void)mod::decodeNotesRichText(n.text,n.richText);if(n.kind==ehud::data::NoteKind::drawing&&n.drawing&&(!existing||existing->drawingPayload!=n.drawing))(void)mod::NotesDrawing(*n.drawing);if(!existing)++newSlots;}
        need(slots.size()+deletingCards.size()+retiredCards.size()+newSlots<=retainedCeiling(),"Notes retained-card capacity reached; retire detached cards before adding more");
    }
    std::shared_ptr<Media>mediaFor(Slot&s,const Note&n){
        if(!mediaRecord(n))return{};
        if(s.media&&s.media->payload==n.media&&s.media->legacyName==n.imageName)return s.media;
        need(mediaAssets.size()<retainedCeiling(),"Retire detached media resources before replacing more references");
        auto asset=std::make_shared<Media>();asset->payload=n.media;asset->legacyName=n.imageName;
        if(newMediaLease&&newMediaLease->first==n.id)asset->accessLease=newMediaLease->second;
        asset->key="notes.media."+std::to_string(mediaOwnerID)+"."+std::to_string(++mediaSerial);
        auto content=std::make_shared<mod::NotesMediaCardContent>();content->strings=style.media;
        std::optional<std::string>path;
        if(n.media){
            // A damaged or foreign payload is a visible source invalidReference
            // card, never a workspace failure; the stored record is untouched.
            try{const auto value=ehud::data::Json::parse(*n.media,2*1024*1024);const auto kind=value["kind"].isString()?value["kind"].string():std::string{};
                if(kind=="image"||kind=="gif"||kind=="video"){content->kind=kind=="video"?mod::NotesMediaKind::video:kind=="gif"?mod::NotesMediaKind::gif:mod::NotesMediaKind::image;
                    if(value["duration"].isNumber()&&std::isfinite(value["duration"].number())&&value["duration"].number()>=0)content->duration=value["duration"].number();
                    if(value["referencePlatform"].isString()&&value["referencePlatform"].string()=="windows"){if(value["windowsPath"].isString()&&ehud::data::validWindowsFilePath(value["windowsPath"].string()))path=value["windowsPath"].string();else asset->failure=mod::NotesMediaError::invalidReference;}
                    // Mac bookmarks/security scopes cannot authorize a Windows file:
                    // the source "choose it again" unavailable state, never a path guess.
                    else{asset->failure=mod::NotesMediaError::unavailable;asset->macReference=true;}}
                else asset->failure=mod::NotesMediaError::invalidReference;}
            catch(const std::exception&){asset->failure=mod::NotesMediaError::invalidReference;}
        }else{need(n.imageName.has_value(),"Image card has no source reference");content->legacyManagedImage=true;if(options.legacyImagePath)path=options.legacyImagePath(*n.imageName);}
        if(!asset->failure&&path&&hasImages()&&content->kind!=mod::NotesMediaKind::video){
            asset->request=NotesImagePlaybackRequest{{asset->key,*path,1,512,false,asset->accessLease},content->kind};content->status.state=mod::NotesMediaState::loading;
        }else if(!asset->failure&&path&&hasVideos()&&content->kind==mod::NotesMediaKind::video){asset->videoRequest=NotesVideoRequest{asset->key,*path,1,512,content->duration,asset->accessLease,hasImages()};
            if(hasImages())asset->request=NotesImagePlaybackRequest{{asset->key,*path,1,512,true,asset->accessLease,false,true},mod::NotesMediaKind::image};
            content->status.state=mod::NotesMediaState::loading;}
        else{content->status.state=mod::NotesMediaState::failed;
            // No playback engine for a valid video (Windows N without the Media
            // Feature Pack) is reported like the source unsupported movie.
            if(!asset->failure)asset->failure=content->kind==mod::NotesMediaKind::video&&path?mod::NotesMediaError::unsupportedFormat:mod::NotesMediaError::unavailable;
            content->status.localizedError=errorText(*asset->failure);content->legacyUnavailable=content->legacyManagedImage;content->relinkable=n.media.has_value()&&*asset->failure==mod::NotesMediaError::unavailable;}
        asset->content=std::move(content);mediaAssets.push_back(asset);mediaUploadPending=true;return asset;
    }
    const std::string& errorText(mod::NotesMediaError e)const{return style.mediaErrors[static_cast<std::size_t>(e)];}
    // A language/theme event relabels every retained media card without
    // touching its decode state or playback.
    void relabelMedia(){for(auto&asset:mediaAssets){auto content=std::make_shared<mod::NotesMediaCardContent>(*asset->content);content->strings=style.media;content->status.localizedError=asset->failure&&content->status.state==mod::NotesMediaState::failed?std::optional(errorText(*asset->failure)):std::nullopt;asset->content=std::move(content);}}
    bool hasImages()const{return options.mediaBroker||options.imagePlayback;}
    bool hasVideos()const{return options.mediaBroker?options.mediaBroker->hasVideoPlayback():options.videoPlayback!=nullptr;}
    const NotesImagePlaybackRecord*image(std::string_view key)const{return options.mediaBroker?options.mediaBroker->findImage(options.mediaClient,key):options.imagePlayback?options.imagePlayback->find(key):nullptr;}
    const NotesVideoRecord*video(std::string_view key)const{return options.mediaBroker?options.mediaBroker->findVideo(options.mediaClient,key):options.videoPlayback?options.videoPlayback->find(key):nullptr;}
    bool poster(const Media&a,std::uint64_t revision,const NotesImageFrame*f,HRESULT error){return options.mediaBroker?options.mediaBroker->setVideoPoster(options.mediaClient,a.key,a.videoRequest->revision,revision,f,error):options.videoPlayback->setPoster(a.key,a.videoRequest->revision,revision,f,error);}
    bool toggleImage(std::string_view key,double time){return options.mediaBroker?options.mediaBroker->toggleImage(options.mediaClient,key,time):options.imagePlayback->toggle(key,time);}
    bool toggleVideo(std::string_view key,double time){return options.mediaBroker?options.mediaBroker->toggleVideo(options.mediaClient,key,time):options.videoPlayback->toggle(key,time);}
    bool seekVideo(std::string_view key,double seconds){return options.mediaBroker?options.mediaBroker->seekVideo(options.mediaClient,key,seconds):options.videoPlayback->seek(key,seconds);}
    bool retireImage(std::string_view key){if(!image(key))return true;return options.mediaBroker?options.mediaBroker->retireImage(options.mediaClient,key):options.imagePlayback->retire(key);}
    bool retireVideo(std::string_view key){if(!video(key))return true;return options.mediaBroker?options.mediaBroker->retireVideo(options.mediaClient,key):options.videoPlayback->retire(key);}
    void hideMedia(){if(options.mediaBroker){options.mediaBroker->hideImages(options.mediaClient,mediaTime);options.mediaBroker->hideVideos(options.mediaClient,mediaTime);}else{if(options.imagePlayback)options.imagePlayback->hide(mediaTime);if(options.videoPlayback)options.videoPlayback->hide(mediaTime);}}
    // Media owner time never runs backwards: an earlier time (a host sample
    // taken before a nested callback handed a later one) is the latest time.
    double mediaClock(double time){need(std::isfinite(time),"Invalid Notes media owner clock");mediaTime=std::max(mediaTime,time);return mediaTime;}
    void progress(Slot&s,bool animated){
        if(!s.media||!s.media->videoRequest||!hasVideos()||!s.mediaProgress)return;
        const auto*r=video(s.media->key);if(!r)return;
        const auto preview=mediaSeek&&mediaSeek->id==s.presentation.noteID()?std::optional<double>(mediaSeek->seconds):std::nullopt;
        s.mediaProgress->update(r->pendingSeek.value_or(r->currentTime),preview,animated,r->state==mod::NotesMediaState::playing,s.visible&&mediaActive,false,mediaTime);
    }
    bool readMedia(){
        bool changed{},contentChanged{};
        for(auto&asset:mediaAssets){
            if(asset->request&&!asset->videoRequest&&hasImages()){const auto*record=image(asset->key);if(!record)continue;
                if(record->contentRevision!=asset->observedContent){auto content=std::make_shared<mod::NotesMediaCardContent>(*asset->content);content->status.state=record->state;asset->failure=FAILED(record->error)?std::optional(notesMediaError(record->error)):std::nullopt;content->status.localizedError=asset->failure?std::optional(errorText(*asset->failure)):std::nullopt;content->legacyUnavailable=content->legacyManagedImage&&record->state==mod::NotesMediaState::failed;content->relinkable=!content->legacyManagedImage&&asset->failure==mod::NotesMediaError::unavailable;asset->content=std::move(content);asset->observedContent=record->contentRevision;changed=true;contentChanged=true;}
                if(record->frameRevision!=asset->observedFrame){asset->frame=record->frame;asset->observedFrame=record->frameRevision;mediaUploadPending=true;changed=true;}
            }else if(asset->videoRequest&&hasVideos()){
                if(asset->request&&hasImages()){const auto*poster=image(asset->key);
                    if(poster&&((poster->state==mod::NotesMediaState::ready&&poster->frame&&poster->frameRevision!=asset->observedPosterFrame)||(poster->state==mod::NotesMediaState::failed&&poster->contentRevision!=asset->observedPosterContent))){
                        need(asset->posterSerial<std::numeric_limits<std::uint64_t>::max(),"Video poster completion generation exhausted");
                        this->poster(*asset,++asset->posterSerial,poster->frame.get(),poster->error);
                        asset->observedPosterFrame=poster->frameRevision;asset->observedPosterContent=poster->contentRevision;
                    }
                }
                const auto*record=video(asset->key);if(!record)continue;
                if(record->contentRevision!=asset->observedContent){auto content=std::make_shared<mod::NotesMediaCardContent>(*asset->content);content->status.state=record->state;asset->failure=FAILED(record->error)?std::optional(notesMediaError(record->error)):std::nullopt;content->status.localizedError=asset->failure?std::optional(errorText(*asset->failure)):std::nullopt;content->relinkable=asset->failure==mod::NotesMediaError::unavailable;content->duration=record->duration;asset->content=std::move(content);asset->observedContent=record->contentRevision;changed=true;contentChanged=true;}
                if(record->frameRevision!=asset->observedFrame){asset->videoTexture=record->textureID;asset->videoWidth=record->width;asset->videoHeight=record->height;asset->observedFrame=record->frameRevision;mediaUploadPending=true;changed=true;}
            }
        }
        if(contentChanged){for(auto*s:mediaSlots){if(s->deleted)continue;const auto*n=state.note(s->presentation.noteID());if(n)refresh(*s,*n,s->ordinal);}rebuildEntries();}
        for(auto*s:mediaSlots)if(s->media->videoRequest&&hasVideos()){const auto*r=video(s->media->key);if(r&&r->progressRevision!=s->media->observedProgress){s->media->observedProgress=r->progressRevision;progress(*s,true);changed=true;}}
        if(changed&&pose)applyPose(*pose);return changed;
    }
    bool syncMediaVisibility(bool preserve=false){
        mediaRequests.clear();videoRequests.clear();if(mediaActive)for(auto*s:mediaSlots)if(s->visible&&!s->deleted){if(s->media->request)mediaRequests.push_back(*s->media->request);if(s->media->videoRequest)videoRequests.push_back(*s->media->videoRequest);}
        bool changed{};if(options.mediaBroker){changed=options.mediaBroker->setImages(options.mediaClient,1,mediaRequests,mediaTime,preserve);changed=options.mediaBroker->setVideos(options.mediaClient,1,videoRequests,mediaTime,preserve)||changed;}else{if(options.imagePlayback)changed=options.imagePlayback->setVisible(mediaRequests,mediaTime,preserve)||changed;if(options.videoPlayback)changed=options.videoPlayback->setVisible(videoRequests,mediaTime,preserve)||changed;}if(changed)readMedia();return changed;
    }
    std::shared_ptr<const NativeNotesTextMeasurement>measure(std::string_view id,const Note&n,core::Rect r,const std::shared_ptr<const NativeNotesTextMeasurement>&old={}){
        const std::string_view value=n.text.empty()?std::string_view(style.strings.placeholder):std::string_view(n.text);
        if(old&&old->fontRevision==raster.fontRevision()&&old->measured.text==value&&old->measured.width==r.width-18&&old->measured.sourceRichPayload==n.richText)return old;
        return measurer.measure(id,++measureRevision,value,r.width-18,12,options.raster,n.richText);
    }
    std::shared_ptr<const mod::NotesChecklistLayout>measureChecklist(Slot&s,const Note&n,core::Rect r,bool force=false){
        const auto width=std::max(20.,r.width-89),size=style.checklistTextSize;bool unchanged=!force&&s.checklist&&s.checklist->viewport()==core::Rect{5,27,r.width-10,std::max(1.,r.height-55)}&&s.checklist->rows().size()==n.items.size()&&s.checklist->fontSize()==size;
        if(unchanged)for(std::size_t index=0;index<n.items.size();++index){const auto&a=n.items[index];const auto&b=s.checklist->rows()[index];if(a.id!=b.itemID||a.text!=b.text->text||a.isChecked!=b.checked||b.display->text!=(a.text.empty()?style.strings.itemPlaceholder:a.text)){unchanged=false;break;}}
        if(unchanged)return s.checklist;
        need(n.items.size()<=mod::NotesChecklistLayout::maximumRows,"Checklist row capacity exceeded");decltype(s.rowMeasurements)next;std::vector<mod::NotesChecklistMeasurement>inputs;inputs.reserve(n.items.size());
        for(const auto&item:n.items){need(ehud::data::validUUID(item.id)&&!next.contains(item.id),"Invalid checklist row identity");const auto old=s.rowMeasurements.find(item.id);Slot::Row row;
            if(!force&&old!=s.rowMeasurements.end()&&old->second.text->fontRevision==raster.fontRevision()&&old->second.text->measured.text==item.text&&old->second.text->measured.width==width&&old->second.text->measured.fontSize==size)row.text=old->second.text;
            else row.text=measurer.measure(n.id+"/item/"+item.id,++measureRevision,item.text,width,size,options.raster);
            if(!item.text.empty())row.display=row.text;
            else if(!force&&old!=s.rowMeasurements.end()&&old->second.display->fontRevision==raster.fontRevision()&&old->second.display->measured.text==style.strings.itemPlaceholder&&old->second.display->measured.width==width&&old->second.display->measured.fontSize==size)row.display=old->second.display;
            else row.display=measurer.measure(n.id+"/placeholder/"+item.id,++measureRevision,style.strings.itemPlaceholder,width,size,options.raster);
            inputs.push_back({item.id,row.text->presentationText(row.text),row.display->presentationText(row.display),item.isChecked});next.emplace(item.id,std::move(row));
        }
        auto layout=std::make_shared<mod::NotesChecklistLayout>(n.id,r.width,r.height,inputs,size,checklistControlDrop());s.rowMeasurements=std::move(next);return layout;
    }
    // checklistControlRect: the check box and the row buttons move down by half
    // of what the first line grew over the default 11 pt, rounded down (0 at 11).
    double checklistControlDrop(){
        const double size=style.checklistTextSize;if(size==11)return 0;
        const auto line=[&](double points){return measurer.measure("notes/todo/line@"+std::to_string(points),raster.fontRevision(),"",100,points,options.raster)->font.lineHeight;};
        return std::floor((line(size)-line(11))/2);
    }
    mod::NotesPresentationInput presentationInput(const Slot&s)const{mod::NotesPresentationInput input;input.palette=style.palette;input.strings=style.strings;if(s.measurement)input.measured=s.measurement->presentationText(s.measurement);input.checklist=s.checklist;input.scrollOffset=s.scrollOffset;input.editingColor=s.editingColor;input.drawingColor=drawingColor;if(s.media)input.media=s.media->content;return input;}
    // NotesWorkspace.editingColor while a field is open: the editor's typing
    // colour on every selection change (HUDNotesInteraction
    // .textViewDidChangeSelection), the run's explicit colour else the editor
    // text colour (white / black), never primary (DOCS-206).
    std::optional<mod::NotesColor> openEditingColor()const{if(!field)return {};if(field->rich)if(const auto c=field->rich->selectionStyle().color)return mod::NotesColor{c->red,c->green,c->blue,c->alpha};return style.editorTextColor;}
    bool refresh(Slot&s,const Note&n,std::size_t ordinal,bool force=false){
        const auto c=state.card(n.id);need(c.has_value(),"Notes card disappeared during content synchronization");presentationRecord(n);geometry(c->rect,field&&field->id==n.id);
        if(s.initialized&&s.visible!=c->visible){s.motion={};issueToken(s);}
        const auto media=mediaFor(s,n);const bool edit=field&&field->id==n.id;const bool todo=n.kind==ehud::data::NoteKind::todo;const bool drawing=n.kind==ehud::data::NoteKind::drawing;const auto measurement=(todo||media||drawing)?std::shared_ptr<const NativeNotesTextMeasurement>{}:measure(n.id,n,c->rect,force?nullptr:s.measurement);
        const auto checklist=todo?measureChecklist(s,n,c->rect,force):std::shared_ptr<const mod::NotesChecklistLayout>{};
        if(drawing&&(!s.drawing||s.drawingPayload!=n.drawing)){auto value=std::make_shared<mod::NotesDrawing>(n.drawing?mod::NotesDrawing(*n.drawing):mod::NotesDrawing{});s.drawing=std::move(value);s.drawingPayload=n.drawing;s.drawingRevision=++drawingSerial;}
        if(drawing){if(!s.drawingScene)s.drawingScene=std::make_unique<NativeNotesDrawingScene>(raster,options.raster);(void)s.drawingScene->setCompleted(*s.drawing,s.drawingRevision,{c->rect.width,c->rect.height});}
        const auto editingColor=edit?openEditingColor():std::nullopt;
        const bool content=force||(media&&s.paintedMedia!=media->content)||s.media!=media||s.editingColor!=editingColor||!s.initialized||s.measurement!=measurement||s.checklist!=checklist||s.rect.width!=c->rect.width||s.rect.height!=c->rect.height||s.selected!=c->selected||s.pinned!=c->pinned||s.editing!=edit;
        bool moved{};if(content){mod::NotesPresentationInput input;input.palette=style.palette;input.strings=style.strings;if(measurement)input.measured=measurement->presentationText(measurement);input.checklist=checklist;input.scrollOffset=s.scrollOffset;input.editingColor=editingColor;input.drawingColor=drawingColor;if(media)input.media=media->content;s.presentation.updateContent(state,input);
            if(!s.native)s.native=std::make_unique<NativeNotesCardScene>(s.presentation,raster,options.raster,style.editor);
            s.native->syncContent();if(options.cards.content)options.cards.content(s.key,s.presentation);if(media&&media->videoRequest){s.mediaProgress.emplace(mod::NotesMediaLayout(c->rect.width,c->rect.height,mod::NotesMediaKind::video,media->content->duration));}else s.mediaProgress.reset();s.measurement=measurement;s.checklist=checklist;s.media=media;s.paintedMedia=media?media->content:nullptr;if(media){mediaUploadPending=true;progress(s,false);}++stats.cardContentUpdates;++compositionRevision;
            if(!edit)s.scrollOffset=s.presentation.scrollOffset();
        }else if(s.presentation.updatePlacement(state)){moved=true;++stats.cardPlacementUpdates;}
        s.rect=c->rect;s.selected=c->selected;s.pinned=c->pinned;s.visible=c->visible;s.editing=edit;s.ordinal=ordinal;s.editingColor=editingColor;s.initialized=true;return content||moved;
    }
    void rebuildEntries(){
        std::vector<Slot*>next;next.reserve(slots.size()+deletingCards.size());for(auto&[id,s]:slots)if(s->visible||s->outgoing)next.push_back(s.get());for(auto&s:deletingCards)next.push_back(s.get());
        std::sort(next.begin(),next.end(),[](const auto*a,const auto*b){const auto x=a->presentation.placement().layerOrder,y=b->presentation.placement().layerOrder;return x!=y?x<y:a->ordinal!=b->ordinal?a->ordinal<b->ordinal:a->token<b->token;});
        std::vector<LayerCompositionEntry> list;list.reserve(next.size()*4+(field?1:0));for(auto*s:next){if(auto*plate=s->native->plateScene())list.push_back({plate,s->native->plateAfterDraws()});if(auto*frame=s->native->frameScene())list.push_back({frame,s->native->frameAfterDraws()});if(auto*lines=s->native->linesScene())list.push_back({lines,{}});list.push_back({&s->native->scene(),s->media?s->native->mediaDraws():std::span<const DrawObject>{}});if(s->drawingScene)for(const auto&e:s->drawingScene->entries())list.push_back(e);if(!s->deleted&&field&&field->id==s->presentation.noteID())list.push_back({&field->scene,s->native->externalEditorAfterDraws()});}
        bool changed=list.size()!=entries.size();for(std::size_t n=0;!changed&&n<list.size();++n)changed=list[n].scene!=entries[n].scene||list[n].after.data()!=entries[n].after.data()||list[n].after.size()!=entries[n].after.size();
        active=std::move(next);mediaSlots.clear();for(auto*s:active)if(s->media)mediaSlots.push_back(s);if(changed){entries=std::move(list);++compositionRevision;}
    }
    bool sync(bool force=false){
        check();editorOwnership();force|=fontRevision!=raster.fontRevision();if(!force&&synchronized==state.revision())return false;preflight(state.workspaceBounds(),state.notesSelected());const auto priorComposition=compositionRevision;
        bool changed{};std::size_t ordinal{};const auto admit=admission(state.notesSelected());std::size_t culled{};
        for(const auto&n:state.notes()){
            auto*s=find(n.id);const bool shown=state.notesSelected()||n.isPinned;const bool visible=shown&&admit[ordinal];
            // A shown note beneath the budget gives its artwork up (retired after publication).
            if(shown&&!visible){++culled;if(s){if(brushSlot==s){brushSlot->drawingScene->setBrush({},drawingWidth,style.palette.primary);brushSlot=nullptr;brushPhysical.reset();}const auto it=slots.find(n.id);unregister(*it->second);retiredCards.push_back(std::move(it->second));slots.erase(it);s=nullptr;changed=true;}++ordinal;continue;}
            if(!s&&visible){auto fresh=std::make_unique<Slot>(n.id,++slotSerial);s=fresh.get();slots.emplace(n.id,std::move(fresh));issueToken(*s);changed=true;}
            if(s)changed=refresh(*s,n,ordinal,force)||changed;++ordinal;
        }
        for(auto it=slots.begin();it!=slots.end();)if(!state.note(it->first)){if(brushSlot==it->second.get()){brushSlot->drawingScene->setBrush({},drawingWidth,style.palette.primary);brushSlot=nullptr;brushPhysical.reset();}measurer.remove(it->first);if(it->second->deleted)deletingCards.push_back(std::move(it->second));else{unregister(*it->second);retiredCards.push_back(std::move(it->second));}it=slots.erase(it);changed=true;}else ++it;
        stats.culledCards=culled;rebuildEntries();synchronized=state.revision();fontRevision=raster.fontRevision();++stats.stateSynchronizations;
        syncMediaVisibility(!deletingCards.empty()||std::any_of(active.begin(),active.end(),[](const auto*s){return s->outgoing;}));if(pose)applyPose(*pose);return changed||compositionRevision!=priorComposition;
    }
    // Source HUDProjectedTextEditor scroll indicator: 3 pt wide at the
    // viewport's right edge minus 4, max(16, h*h/document height) tall, moved
    // over the overflow; hidden without overflow. Card-local coordinates.
    std::optional<core::Rect> indicatorThumb(const Slot& s)const{
        const auto& editorSlot=s.native->externalEditorSlot();if(!field||!editorSlot)return std::nullopt;const auto viewport=editorSlot->localRect;
        const auto overflow=field->native->maximumScrollOffset();if(!(overflow>0)||!(viewport.width>0)||!(viewport.height>0))return std::nullopt;
        const auto height=viewport.height,document=height+overflow;const auto thumb=std::max(16.,height*height/std::max(1.,document));
        const auto y=(height-thumb)*std::clamp(field->native->scrollOffset(),0.,overflow)/overflow;
        return core::Rect{viewport.x+std::max(0.,viewport.width-4),viewport.y+y,3,thumb};
    }
    bool applyPose(const NativeNotesWorkspacePose&p){
        check();need(synchronized==state.revision(),"Synchronize Notes content before a frame pose");need(p.workspaceToScreen.finite()&&p.screenToClip.finite()&&p.pixelWidth>0&&p.pixelHeight>0&&std::isfinite(p.opacity)&&p.opacity>=0&&p.opacity<=1&&std::isfinite(p.time)&&(!lastTime||p.time>=*lastTime)&&std::isfinite(p.caretOpacity)&&p.caretOpacity>=0&&p.caretOpacity<=1&&std::isfinite(p.indicatorOpacity)&&p.indicatorOpacity>=0&&p.indicatorOpacity<=1,"Invalid Notes workspace frame pose"); // updatePose clamps earlier frame times
        (void)core::source::inverseSourceMatrix(p.workspaceToScreen);const auto nextProjection=core::Projection::viewport(p.screenToClip*p.workspaceToScreen,p.pixelWidth,p.pixelHeight);
        bool changed{};for(auto*s:active){++stats.poseCardVisits;const auto&m=s->motion;const auto cx=s->rect.x+s->rect.width*.5,cy=s->rect.y+s->rect.height*.5;
            // Source CALayer card anchor is its center. Cancellation of the
            // saved workspace origin happens only around this card's motion;
            // its sibling cards and the source workspace tilt remain intact.
            s->effectiveWorkspace=m.x==0&&m.y==0&&m.scale==1?p.workspaceToScreen:p.workspaceToScreen*core::Matrix4::translation(cx+m.x,cy+m.y)*core::Matrix4::scale(m.scale,m.scale,m.scale)*core::Matrix4::translation(-cx,-cy);
            s->hitProjection=core::Projection::viewport(p.screenToClip*s->effectiveWorkspace,p.pixelWidth,p.pixelHeight);
            if(s->mediaProgress)s->native->setMediaProgress(s->mediaProgress->sample(p.time));
            if(field&&field->id==s->presentation.noteID())s->native->setEditorScrollIndicator(indicatorThumb(*s),p.indicatorOpacity);
            changed=s->native->updatePose(s->effectiveWorkspace,p.opacity*static_cast<float>(m.opacity),p.time,(s->outgoing||s->deleted)?std::optional<bool>(true):std::nullopt)||changed;
            if(options.cards.posed){const bool shown=s->outgoing||s->deleted||s->presentation.placement().visible;options.cards.posed(s->key,s->effectiveWorkspace*core::Matrix4::translation(s->rect.x,s->rect.y),shown?p.opacity*static_cast<float>(m.opacity):0.f,p.time);}if(s->drawingScene)changed=s->drawingScene->updatePose(s->effectiveWorkspace*core::Matrix4::translation(s->rect.x,s->rect.y),p.opacity*static_cast<float>(m.opacity))||changed;}
        if(field){auto*s=find(field->id);need(s&&s->native->externalEditorSlot(),"Notes field has no matching card slot");const auto r=s->native->externalEditorSlot()->localRect;
            ProjectedEditorPose e;e.localToScreen=s->effectiveWorkspace*core::Matrix4::translation(s->rect.x+r.x,s->rect.y+r.y);e.screenToClip=p.screenToClip;e.pixelWidth=p.pixelWidth;e.pixelHeight=p.pixelHeight;e.opacity=p.opacity*static_cast<float>(s->motion.opacity);e.visible=s->visible&&!s->outgoing&&!s->deleted&&e.opacity>0;e.ownerFocused=p.ownerFocused&&e.visible;e.caretVisible=p.caretVisible;e.caretOpacity=p.caretOpacity;changed=field->native->setPose(e)||changed;
        }
        pose=p;lastTime=p.time;mediaTime=std::max(mediaTime,p.time);projection=nextProjection;return changed;
    }
    // A text note's current draft reopened in the chunked editor (promotion).
    struct Draft {std::shared_ptr<core::notes::RichDocument>document;std::uint64_t initialRevision{};double scrollOffset{};};
    std::unique_ptr<Field>prepareField(const Note&n,core::Rect r,std::optional<std::string>itemID={},const mod::NotesChecklistEdit*itemEdit=nullptr,std::optional<Draft>draft={}){
        textRecord(n);geometry(r,true);need(retiredFields.size()<retainedCeiling(),"Retire detached Notes editors before opening another field");need(generation!=std::numeric_limits<UINT_PTR>::max(),"Notes editor generation exhausted");
        std::shared_ptr<const NativeNotesTextMeasurement>measured;std::u16string value;std::optional<core::notes::RichText>rich;
        double width=r.width-18,height=std::max(1.,r.height-58),fontSize=12,offset=find(n.id)?find(n.id)->scrollOffset:0;
        if(itemID){need(itemEdit&&n.kind==ehud::data::NoteKind::todo,"Checklist edit requires measured source viewport");const auto child=std::find_if(n.items.begin(),n.items.end(),[&](const auto&v){return v.id==*itemID;});need(child!=n.items.end(),"Missing checklist editor row");
            value=utf16(child->text,options.maximumEditorUnits);auto*slot=find(n.id);need(slot&&slot->rowMeasurements.contains(*itemID),"Checklist editor has no retained measurement");measured=slot->rowMeasurements.at(*itemID).text;
            width=itemEdit->localRect.width;height=itemEdit->localRect.height;fontSize=itemEdit->fontSize;offset=itemEdit->editorScrollOffset;
        }else{need(n.kind==ehud::data::NoteKind::text,"Checklist must choose an item editor");measured=measure(n.id,n,r,find(n.id)?find(n.id)->measurement:nullptr);
            if(draft)offset=draft->scrollOffset;else{value=utf16(n.text,options.maximumDocumentUnits);rich=mod::decodeNotesRichText(n.text,n.richText);}}
        // Long text notes use the paragraph-chunked editor: an edit lays out only
        // its own chunk. Checklist rows and short notes keep the single layout.
        const bool chunked=!itemID&&(draft||value.size()>options.chunkedEditorUnits);if(!chunked&&value.size()>options.maximumEditorUnits)throw NativeNotesEditorCapacityError{};
        const auto capacity=chunked?options.maximumDocumentUnits:options.maximumEditorUnits;
        // A promoted draft keeps its document: text, runs, selection, typing
        // style and the whole undo history continue in the chunked editor.
        auto next=draft?std::make_unique<Field>(n.id,draft->document,draft->initialRevision,raster):std::make_unique<Field>(n.id,std::move(value),std::move(rich),capacity,raster,std::move(itemID));next->generation=generation+1;next->initialScrollOffset=offset;
        if(draft)next->initialScrollOffset=find(n.id)?find(n.id)->scrollOffset:0;
        else{const auto end=static_cast<std::uint32_t>(next->document.text().size());next->document.setSelection({{end,end},text::ActiveEnd::end,false});}
        ProjectedEditorStyle e;e.width=width;e.height=height;e.fontSize=fontSize;e.lineHeight=measured->font.lineHeight;e.baseline=measured->font.ascent;e.fontFamily=measured->font.selectedFamily;e.fontFace="";e.cornerRadius=0;e.textColor=style.editorTextColor;e.caretColor=style.caretColor;e.selectionColor=style.selectionColor;e.compositionColor=style.compositionColor;
        const auto fieldRaster=notesRasterOptions(options.raster,width,height); // a large viewport rasters at a bounded density
        if(chunked){try{next->native=std::make_unique<NativeNotesEditor>(std::make_unique<NativeNotesLongEditor>(hwnd,*next->rich,next->scene,raster,std::move(e),fieldRaster,options.ownerMessage,next->generation,ProjectedEditorTextMode::rich,options.longEditor));}
            catch(const NativeNotesLongParagraphError&){throw NativeNotesEditorCapacityError{};}}
        else if(next->rich)next->native=std::make_unique<NativeNotesEditor>(std::make_unique<NativeProjectedEditor>(hwnd,*next->rich,next->scene,std::move(e),fieldRaster,PlainEditorFixtureCapacity{options.maximumEditorUnits},options.ownerMessage,next->generation));
        else next->native=std::make_unique<NativeNotesEditor>(std::make_unique<NativeProjectedEditor>(hwnd,*next->history,next->scene,std::move(e),fieldRaster,PlainEditorFixtureCapacity{options.maximumEditorUnits},options.ownerMessage,next->generation,ProjectedEditorTextMode::plainHistory));
        next->native->setScrollOffset(offset); // source select-end THEN restore session viewport
        if(options.activatedTextManager)need(SUCCEEDED(next->native->connect(*options.activatedTextManager,options.textClient)),"Cannot connect Notes field to caller TSF manager");return next;
    }
    NativeNotesFinishResult finish(bool commit){
        check();editorOwnership();if(!field)return {true,true};const auto offset=field->native->scrollOffset();if(FAILED(field->native->stop()))return {false,false};
        if(!field->itemID)if(auto*s=find(field->id))s->scrollOffset=offset;
        const auto value=commit?utf8(field->document.text()):std::string{};bool saved=true;
        std::optional<Note> before;if(commit)if(const auto*n=state.note(field->id))before=*n;
        if(commit){std::optional<std::string> payload;const auto*original=state.note(field->id);need(original!=nullptr,"Notes edited record disappeared");
            if(!field->itemID){if(field->document.revision()==field->initialDocumentRevision)payload=original->richText;
            else if(const auto rich=field->rich->richText())payload=core::notes::encodeRichText(*rich,field->document.text()).encode(16*1024*1024);}
            saved=state.finishEditing(value,std::move(payload));
            // Source finishEditing: a saved change is editedTODO, formattedText
            // (rich payload changed) or editedText.
            if(saved&&before)if(const auto*after=state.note(field->id);after&&*after!=*before)action(after->kind==ehud::data::NoteKind::todo?"editedTODO":after->richText!=before->richText?"formattedText":"editedText");
        }else state.detachEditor();
        const auto noteID=field->id;const auto itemID=field->itemID;const auto initial=field->initialScrollOffset;retiredFields.push_back(std::move(field));sync();
        if(itemID)if(auto*s=find(noteID);s&&s->checklist){const auto rows=s->checklist->rows();const auto row=std::find_if(rows.begin(),rows.end(),[&](const auto&v){return v.itemID==*itemID;});if(row!=rows.end()){const auto next=s->checklist->finishEditingOffset(static_cast<std::size_t>(row-rows.begin()),s->scrollOffset,initial,offset);if(next!=s->scrollOffset){s->scrollOffset=next;auto input=presentationInput(*s);s->presentation.updateContent(state,input);s->native->syncContent();++stats.cardContentUpdates;++compositionRevision;if(pose)applyPose(*pose);}}}return {true,saved};
    }
    void finishRequired(){need(finish(true).finished,"Notes editor is held by TSF; retry this owner action after its queued notification");}
    // A paste that grows a short text note past the single-layout field
    // reopens its unsaved draft in the chunked editor first: the same document
    // with a raised capacity, so text, runs, selection, typing style and the
    // undo history continue (the paste undoes, then the edits before it);
    // scroll and focus are kept and nothing is saved. False keeps the current
    // field unchanged.
    bool promoteField(std::size_t resultingUnits){
        auto&f=*field;if(f.itemID||!f.rich||f.native->chunked()||resultingUnits<=options.maximumEditorUnits||resultingUnits>options.maximumDocumentUnits||f.document.composition())return false;
        const auto*n=state.note(f.id);const auto card=state.card(f.id);if(!n||!card)return false;
        const auto previous=f.ownedDocument->maximumUnits();f.ownedDocument->setMaximumUnits(options.maximumDocumentUnits);
        Draft draft{f.ownedDocument,f.initialDocumentRevision,f.native->scrollOffset()};
        std::unique_ptr<Field>next;try{next=prepareField(*n,card->rect,std::nullopt,nullptr,std::move(draft));}catch(const NativeNotesEditorCapacityError&){f.ownedDocument->setMaximumUnits(previous);return false;}
        catch(...){f.ownedDocument->setMaximumUnits(previous);throw;}
        if(FAILED(f.native->stop())){next.reset();f.ownedDocument->setMaximumUnits(previous);return false;}const bool focused=f.focused;if(focused)(void)f.native->focus(false);
        generation=next->generation;retiredFields.push_back(std::move(field));field=std::move(next);
        if(focused&&SUCCEEDED(field->native->focus(true)))field->focused=true;
        ++stats.promotedFields;++compositionRevision;rebuildEntries();if(pose)applyPose(*pose);return true;
    }
};

NativeNotesWorkspace::NativeNotesWorkspace(HWND h,mod::NotesState&s,LayerRasterizer&r,NativeNotesWorkspaceStyle st,NativeNotesWorkspaceOptions o):impl_(std::make_unique<Impl>(h,s,r,std::move(st),std::move(o))){impl_->sync();}
NativeNotesWorkspace::~NativeNotesWorkspace(){try{impl_->hideMedia();}catch(...){}}
bool NativeNotesWorkspace::syncState(){return impl_->sync();}
std::uint64_t NativeNotesWorkspace::fontRevision()const noexcept{return impl_->fontRevision;}
bool NativeNotesWorkspace::setStyle(NativeNotesWorkspaceStyle style){auto&i=*impl_;i.check();validateStyle(style);if(sameStyle(i.style,style)&&i.fontRevision==i.raster.fontRevision())return false;endDrawing();updateDrawingHover({});
    need(i.slots.size()*2+i.deletingCards.size()+i.retiredCards.size()<=i.retainedCeiling(),"Retire detached Notes cards before changing their native appearance");
    // A theme/localization event does not end the owner's sampled closing
    // transition. Stage replacement identities with their outgoing holds even
    // when NotesState already marks those unpinned cards target-hidden.
    decltype(i.slots) replacements;for(const auto&[id,s]:i.slots){auto next=std::make_unique<Impl::Slot>(id,++i.slotSerial);next->outgoing=s->outgoing;next->motion=s->motion;next->token=s->token;next->tokenIndex=s->tokenIndex;next->measurement=s->measurement;next->rowMeasurements=s->rowMeasurements;next->checklist=s->checklist;next->media=s->media;replacements.emplace(id,std::move(next));}
    i.finishRequired();
    // Finishing may have captured a newer editor offset than the staged
    // replacement. The settled refresh below clamps it to the h-37 viewport.
    for(auto&[id,s]:replacements)if(const auto*old=i.find(id))s->scrollOffset=old->scrollOffset;
    // The appearance is constructor-owned by each card adapter. Keep old
    // scenes alive for the caller's one composition replacement.
    for(auto&[id,s]:i.slots)i.retiredCards.push_back(std::move(s));i.slots=std::move(replacements);for(auto&[id,s]:i.slots)i.tokenSlots[s->tokenIndex]=s.get();i.style=std::move(style);i.relabelMedia();i.synchronized=0;i.sync();return true;
}
bool NativeNotesWorkspace::setWorkspaceBounds(core::Rect bounds,std::optional<core::Point>point){auto&i=*impl_;i.check();if(!validRect(bounds)||(point&&(!std::isfinite(point->x)||!std::isfinite(point->y))))return false;
    i.preflight(bounds,i.state.notesSelected());endDrawing();updateDrawingHover({});i.finishRequired();const bool changed=i.state.setWorkspaceBounds(bounds,point);i.drag.reset();i.sync();return changed;
}
void NativeNotesWorkspace::setPresentation(bool selected,bool retainOutgoing){auto&i=*impl_;i.check();if(i.state.notesSelected()==selected)return;i.preflight(i.state.workspaceBounds(),selected);i.finishRequired();
    endMediaSeek(i.mediaTime);endDrawing();updateDrawingHover({}); // source cancelInteraction commits active gestures
    need(i.presentationGeneration!=std::numeric_limits<std::uint64_t>::max()&&i.motionSerial<=(std::numeric_limits<NativeNotesCardToken>::max()>>10)-i.slots.size(),"Notes presentation generation exhausted");
    ++i.presentationGeneration;for(auto&[id,s]:i.slots)s->outgoing=!selected&&retainOutgoing&&s->visible&&!s->pinned;
    i.state.setPresentation(selected);i.drag.reset();i.sync();
}
void NativeNotesWorkspace::settleOutgoing(){(void)settleOutgoing(impl_->presentationGeneration);}
std::uint64_t NativeNotesWorkspace::presentationGeneration()const noexcept{return impl_->presentationGeneration;}
bool NativeNotesWorkspace::settleOutgoing(std::uint64_t generation){auto&i=*impl_;i.check();if(generation!=i.presentationGeneration)return false;
    need(i.presentationGeneration!=std::numeric_limits<std::uint64_t>::max()&&i.motionSerial<=(std::numeric_limits<NativeNotesCardToken>::max()>>10)-i.slots.size(),"Notes presentation generation exhausted");
    bool changed{};for(auto&[id,s]:i.slots)if(s->outgoing){changed=true;s->outgoing=false;s->motion={};i.issueToken(*s);}if(changed){++i.presentationGeneration;i.rebuildEntries();if(i.pose)i.applyPose(*i.pose);}return changed;
}
std::optional<NativeNotesCardToken>NativeNotesWorkspace::cardToken(std::string_view id)const noexcept{const auto*s=impl_->find(id);return s?std::optional<NativeNotesCardToken>(s->token):std::nullopt;}
bool NativeNotesWorkspace::setCardMotions(std::span<const NativeNotesCardMotion> motions){auto&i=*impl_;i.check();need(motions.size()<=Impl::tokenCapacity,"Too many Notes motion samples");std::array<bool,Impl::tokenCapacity>seen{};bool stale{};
    // Validate the entire numeric batch before changing any retained pose.
    // Fixed indexed generations avoid string/map scans and transient storage.
    for(const auto&m:motions){validMotion(m.sample);auto*s=i.findToken(m.token);if(!s){stale=true;continue;}need(!seen[s->tokenIndex],"Repeated Notes motion token");seen[s->tokenIndex]=true;}
    if(stale)return false;for(const auto&m:motions)i.findToken(m.token)->motion=m.sample;return true;
}
bool NativeNotesWorkspace::updatePose(const NativeNotesWorkspacePose&p){
    // A frame sampled before a nested callback handed the workspace a later
    // time poses at that later time (the Mac's clock never decreases).
    auto&i=*impl_;if(i.lastTime&&std::isfinite(p.time)&&p.time<*i.lastTime){auto later=p;later.time=*i.lastTime;return i.applyPose(later);}
    return i.applyPose(p);}
bool NativeNotesWorkspace::requiresFrames(double t)const{auto&i=*impl_;i.check();need(std::isfinite(t),"Notes frame-demand time must be finite");if(i.lastTime)t=std::max(t,*i.lastTime);for(auto*s:i.active)if(s->motion.active||s->native->requiresFrames(t)||(s->mediaProgress&&s->mediaProgress->needsFrame(t)))return true;return i.options.videoPlayback&&i.options.videoPlayback->requiresFrames();}
void NativeNotesWorkspace::connectVideoPlayback(NativeNotesVideoPlayback&owner){auto&i=*impl_;i.check();need(!i.options.mediaBroker&&!i.options.videoPlayback&&std::none_of(i.mediaAssets.begin(),i.mediaAssets.end(),[](const auto&a){return a->content->kind==mod::NotesMediaKind::video;}),"Connect exclusive video owner before attaching movie cards");i.options.videoPlayback=&owner;}
void NativeNotesWorkspace::connectImagePlayback(NativeNotesImagePlayback&owner){auto&i=*impl_;i.check();need(!i.options.mediaBroker&&!i.options.imagePlayback&&i.mediaAssets.empty(),"Connect the exclusive media owner before attaching media cards");i.options.imagePlayback=&owner;}
void NativeNotesWorkspace::settleMediaProgress(){auto&i=*impl_;i.check();bool settled{};for(auto*s:i.mediaSlots)if(s->mediaProgress){i.progress(*s,false);settled=true;}if(settled&&i.pose)(void)i.applyPose(*i.pose);}
bool NativeNotesWorkspace::setMediaActive(bool active,double time,bool preserve){auto&i=*impl_;i.check();time=i.mediaClock(time);if(i.mediaActive==active)return false;if(!active)endMediaSeek(time);i.mediaActive=active;return i.syncMediaVisibility(preserve);}
bool NativeNotesWorkspace::acceptMedia(UINT_PTR generation,double time){auto&i=*impl_;i.check();time=i.mediaClock(time);if(i.options.mediaBroker)return i.readMedia();bool changed{};if(i.options.imagePlayback)changed=i.options.imagePlayback->accept(generation,time);if(i.options.videoPlayback){changed=i.options.videoPlayback->accept(generation,time)||changed;changed=i.options.videoPlayback->sample(time)||changed;}return changed?i.readMedia():false;}
bool NativeNotesWorkspace::sampleMedia(double time){auto&i=*impl_;i.check();time=i.mediaClock(time);if(i.options.mediaBroker)return i.readMedia();bool changed{};if(i.options.imagePlayback)changed=i.options.imagePlayback->sample(time);if(i.options.videoPlayback)changed=i.options.videoPlayback->sample(time)||changed;return changed?i.readMedia():false;}
bool NativeNotesWorkspace::refreshSharedMedia(double time){auto&i=*impl_;i.check();need(i.options.mediaBroker!=nullptr,"Notes shared refresh requires the borrowed app broker");time=i.mediaClock(time);return i.readMedia();}
std::optional<double>NativeNotesWorkspace::mediaNextWakeTime()const{auto&i=*impl_;i.check();if(i.options.mediaBroker)return{};auto result=i.options.imagePlayback?i.options.imagePlayback->nextWakeTime():std::nullopt;if(i.options.videoPlayback){const auto video=i.options.videoPlayback->nextWakeTime();if(video&&(!result||*video<*result))result=video;}return result;}
bool NativeNotesWorkspace::toggleMedia(std::string_view id,double time){auto&i=*impl_;i.check();time=i.mediaClock(time);auto*s=i.find(id);if(!s||!s->visible||s->outgoing||s->deleted||!s->media||!i.mediaActive)return false;bool changed{};if(s->media->videoRequest&&i.hasVideos())changed=i.toggleVideo(s->media->key,time);else if(s->media->request&&i.hasImages())changed=i.toggleImage(s->media->key,time);i.readMedia();if(changed)i.action("mediaPlayback");return changed;}
bool NativeNotesWorkspace::beginMediaSeek(std::string_view id,core::Point physical,double time){auto&i=*impl_;i.check();time=i.mediaClock(time);auto*s=i.find(id);if(!s||!s->visible||s->outgoing||s->deleted||!s->media||!s->media->videoRequest||!s->media->content->duration||!i.hasVideos()||!i.mediaActive)return false;const auto point=s->hitProjection.unproject(physical);if(!point)return false;mod::NotesMediaLayout layout(s->rect.width,s->rect.height,mod::NotesMediaKind::video,s->media->content->duration);if(!inside(layout.geometry().seek,{point->x-s->rect.x,point->y-s->rect.y}))return false;i.mediaSeek=Impl::MediaSeek{std::string(id),layout.seekSeconds(point->x-s->rect.x)};i.progress(*s,false);if(i.pose)i.applyPose(*i.pose);return true;}
bool NativeNotesWorkspace::updateMediaSeek(core::Point physical,double time){auto&i=*impl_;i.check();time=i.mediaClock(time);if(!i.mediaSeek)return false;auto*s=i.find(i.mediaSeek->id);if(!s||!s->media)return false;const auto point=s->hitProjection.unproject(physical);if(!point)return true;mod::NotesMediaLayout layout(s->rect.width,s->rect.height,mod::NotesMediaKind::video,s->media->content->duration);i.mediaSeek->seconds=layout.seekSeconds(point->x-s->rect.x);i.progress(*s,false);if(i.pose)i.applyPose(*i.pose);return true;}
bool NativeNotesWorkspace::endMediaSeek(double time){auto&i=*impl_;i.check();time=i.mediaClock(time);if(!i.mediaSeek)return false;const auto value=std::move(*i.mediaSeek);i.mediaSeek.reset();auto*s=i.find(value.id);if(s&&s->media&&i.hasVideos()){i.seekVideo(s->media->key,value.seconds);i.readMedia();i.progress(*s,false);if(i.pose)i.applyPose(*i.pose);}return true;}
bool NativeNotesWorkspace::mediaSeeking()const noexcept{return impl_->mediaSeek.has_value();}
void NativeNotesWorkspace::uploadMedia(Renderer&r){auto&i=*impl_;i.check();
    // Drawing ink: every change planned since the previous frame (all samples
    // of all pointer events) painted in place; a card's ink draw joins its
    // entries once its texture is resident.
    {bool joined{};for(auto*s:i.active)if(s->drawingScene)joined=s->drawingScene->upload(r)||joined;if(joined){i.rebuildEntries();if(i.pose)i.applyPose(*i.pose);}}
    // The open field's scroll-indicator quad joins its after-editor draws once.
    if(i.field)if(auto*s=i.find(i.field->id);s&&s->native->uploadEditorIndicator(r)){i.rebuildEntries();if(i.pose)i.applyPose(*i.pose);}
    // Large cards' border rings join their frame entries once resident, and
    // are replaced after a resize or a selection's border (no plate raster).
    {bool grew{};for(auto*s:i.active){grew=s->native->uploadPlate(r)||grew;grew=s->native->uploadFrameBorder(r)||grew;}if(grew){i.rebuildEntries();if(i.pose)i.applyPose(*i.pose);}}
    if(!i.mediaUploadPending)return;need(!i.mediaRenderer||i.mediaRenderer==&r,"Notes media textures belong to another renderer");i.mediaRenderer=&r;bool entryShapeChanged{},bindingChanged{};
    for(auto*s:i.mediaSlots){auto&a=*s->media;const auto beforeDraws=s->native->mediaDraws();const std::string_view prior=beforeDraws.empty()?std::string_view{}:beforeDraws[0].textureID;const auto next=a.videoRequest?std::string_view(a.videoTexture):(a.frame?std::string_view(a.key):std::string_view{});bindingChanged=bindingChanged||prior!=next;
        if(a.videoRequest){if(prior!=next||a.uploadedFrame!=a.observedContent)s->native->setMediaTexture(a.videoTexture,a.videoTexture.empty()?0:a.videoWidth,a.videoTexture.empty()?0:a.videoHeight);a.uploadedFrame=a.observedContent;}
        else if(a.frame){if(!a.uploaded||a.uploadedFrame!=a.observedFrame){const auto&f=*a.frame;r.setTexture(a.key,a.observedFrame,{f.width,f.height,f.straightRGBA});a.uploaded=true;a.uploadedFrame=a.observedFrame;}s->native->setMediaTexture(a.key,a.frame->width,a.frame->height);}else s->native->setMediaTexture({},0,0);
        const auto before=s->native->mediaDraws().size();s->native->uploadMedia(r);entryShapeChanged=entryShapeChanged||before!=s->native->mediaDraws().size();}
    i.mediaUploadPending=false;if(bindingChanged)++i.compositionRevision;if(entryShapeChanged)i.rebuildEntries();if(i.pose)i.applyPose(*i.pose);
}
std::span<const LayerCompositionEntry>NativeNotesWorkspace::entries()const noexcept{return impl_->entries;}
void NativeNotesWorkspace::compose(std::vector<LayerCompositionEntry>&out,const std::function<void(std::uint64_t,std::vector<LayerCompositionEntry>&)>&decorate)const{
    const auto&i=*impl_;for(auto*s:i.active){if(auto*plate=s->native->plateScene())out.push_back({plate,s->native->plateAfterDraws()});if(auto*frame=s->native->frameScene())out.push_back({frame,s->native->frameAfterDraws()});if(auto*lines=s->native->linesScene())out.push_back({lines,{}});
        out.push_back({&s->native->scene(),s->media?s->native->mediaDraws():std::span<const DrawObject>{}});if(s->drawingScene)for(const auto&e:s->drawingScene->entries())out.push_back(e);
        if(decorate)decorate(s->key,out);if(!s->deleted&&i.field&&i.field->id==s->presentation.noteID())out.push_back({&i.field->scene,s->native->externalEditorAfterDraws()});}
}
void NativeNotesWorkspace::announceCards(){auto&i=*impl_;i.check();if(!i.options.cards.content)return;for(auto&[id,s]:i.slots)if(s->initialized&&s->native)i.options.cards.content(s->key,s->presentation);if(i.pose)i.applyPose(*i.pose);}
std::optional<std::uint64_t>NativeNotesWorkspace::cardKey(std::string_view id)const noexcept{const auto*s=impl_->find(id);return s?std::optional<std::uint64_t>(s->key):std::nullopt;}
std::uint64_t NativeNotesWorkspace::compositionRevision()const noexcept{return impl_->compositionRevision;}
bool NativeNotesWorkspace::collectRetired(Renderer&r){auto&i=*impl_;i.check();for(auto it=i.retiredFields.begin();it!=i.retiredFields.end();)if((*it)->scene.releaseResources(r))it=i.retiredFields.erase(it);else ++it;
    for(auto it=i.retiredCards.begin();it!=i.retiredCards.end();)if((*it)->native->releaseResources(r)&&(*it)->native->releaseMedia(r)&&(*it)->native->releaseEditorIndicator(r)&&(!(*it)->drawingScene||(*it)->drawingScene->releaseResources(r))){if(i.options.cards.removed)i.options.cards.removed((*it)->key);it=i.retiredCards.erase(it);}else ++it;
    // A closed editor's indicator quad retires once its card is republished
    // without it (best effort: a still-published quad is retried next time).
    for(auto&[id,s]:i.slots){if(!s->native->externalEditorSlot())(void)s->native->releaseEditorIndicator(r);(void)s->native->collectRetired(r);}
    for(auto it=i.mediaAssets.begin();it!=i.mediaAssets.end();){auto&a=**it;
        if(a.uploaded&&(!a.frame||it->use_count()==1)&&r.removeTexture(a.key)){a.uploaded=false;a.uploadedFrame=0;}
        if(it->use_count()==1&&!a.uploaded){if((a.request&&!i.retireImage(a.key))||(a.videoRequest&&!i.retireVideo(a.key))){++it;continue;}it=i.mediaAssets.erase(it);}else ++it;
    }if(i.options.videoPlayback)(void)i.options.videoPlayback->collectRetired();return i.retiredCards.empty()&&i.retiredFields.empty();}
bool NativeNotesWorkspace::releaseResources(Renderer&r){auto&i=*impl_;i.check();bool done=collectRetired(r);if(i.field)done=i.field->scene.releaseResources(r)&&done;for(auto&[id,s]:i.slots){done=s->native->releaseResources(r)&&done;done=s->native->releaseMedia(r)&&done;done=s->native->releaseEditorIndicator(r)&&done;if(s->drawingScene)done=s->drawingScene->releaseResources(r)&&done;}for(auto&s:i.deletingCards){done=s->native->releaseResources(r)&&done;done=s->native->releaseMedia(r)&&done;done=s->native->releaseEditorIndicator(r)&&done;if(s->drawingScene)done=s->drawingScene->releaseResources(r)&&done;}for(auto&a:i.mediaAssets)if(a->uploaded){if(r.removeTexture(a->key)){a->uploaded=false;a->uploadedFrame=0;}else done=false;}if(i.options.mediaBroker){i.hideMedia();for(auto&a:i.mediaAssets){if(a->request)done=i.retireImage(a->key)&&done;if(a->videoRequest)done=i.retireVideo(a->key)&&done;}}else if(i.options.videoPlayback){i.options.videoPlayback->hide(i.mediaTime);done=i.options.videoPlayback->collectRetired()&&done;}return done;}
bool NativeNotesWorkspace::select(std::optional<std::string>id){auto&i=*impl_;i.check();if(i.drawingGesture&&(!id||*id!=i.drawingGesture->id))endDrawing();if(i.field&&(!id||*id!=i.field->id))i.finishRequired();const bool changed=i.state.select(std::move(id));i.sync();return changed;}
bool NativeNotesWorkspace::createText(std::string id,double createdAt){auto&i=*impl_;i.check();if(!i.state.notesSelected())return false;need(ehud::data::validUUID(id)&&!i.state.note(id)&&std::isfinite(createdAt),"Invalid new Notes identity/time");
    need(i.slots.size()+i.deletingCards.size()+i.retiredCards.size()<i.retainedCeiling()&&i.state.notes().size()<10000,"Notes retained-card or record capacity reached");Note prototype{.id=id,.kind=ehud::data::NoteKind::text,.width=210,.height=140,.createdAt=createdAt};
    const auto r=constrainedRect(prototype,i.state.workspaceBounds());auto next=i.prepareField(prototype,r);i.finishRequired();const bool changed=i.state.createText(std::move(id),createdAt);if(!changed)return false;i.generation=next->generation;i.field=std::move(next);i.sync();i.action("createdText");return true;}
bool NativeNotesWorkspace::beginEditing(std::string_view id){auto&i=*impl_;i.check();if(i.field&&i.field->id==id)return false;const auto*n=i.state.note(id);need(n&&i.state.visible(id),"Cannot edit an unavailable Notes card");
    auto next=i.prepareField(*n,i.state.card(id)->rect);i.finishRequired();i.state.select(next->id);i.state.beginEditing(next->id);i.generation=next->generation;i.field=std::move(next);i.sync();return true;}
bool NativeNotesWorkspace::beginEditingItem(std::string_view id,std::string_view itemID){auto&i=*impl_;i.check();if(i.field&&i.field->id==id&&i.field->itemID==itemID)return false;
    const std::string noteID(id),childID(itemID);i.finishRequired();auto*s=i.find(noteID);const auto*n=i.state.note(noteID);need(s&&s->checklist&&n&&i.state.visible(noteID),"Cannot edit unavailable checklist");const auto rows=s->checklist->rows();const auto row=std::find_if(rows.begin(),rows.end(),[&](const auto&r){return r.itemID==childID;});need(row!=rows.end(),"Cannot edit unavailable checklist row");
    const auto edit=s->checklist->beginEditing(static_cast<std::size_t>(row-rows.begin()),s->scrollOffset);auto next=i.prepareField(*n,i.state.card(noteID)->rect,childID,&edit);
    i.state.select(noteID);i.state.beginEditingItem(noteID,childID,edit.localRect,edit.editorScrollOffset,edit.fontSize);s->scrollOffset=edit.noteScrollOffset;i.generation=next->generation;i.field=std::move(next);i.sync();return true;
}
bool NativeNotesWorkspace::createChecklist(std::string id,std::string firstID,double createdAt){auto&i=*impl_;i.check();if(!i.state.notesSelected())return false;need(i.slots.size()+i.deletingCards.size()+i.retiredCards.size()<i.retainedCeiling(),"Notes retained-card capacity reached");
    Note prototype{.id=id,.kind=ehud::data::NoteKind::todo,.width=228,.height=154,.createdAt=createdAt};i.geometry(constrainedRect(prototype,i.state.workspaceBounds()),true);i.finishRequired();const bool changed=i.state.createChecklist(id,firstID,createdAt);if(!changed)return false;i.sync();i.action("createdTODO");beginEditingItem(id,firstID);return true;
}
bool NativeNotesWorkspace::createDrawing(std::string id,double createdAt){auto&i=*impl_;i.check();if(!i.state.notesSelected())return false;need(i.slots.size()+i.deletingCards.size()+i.retiredCards.size()<i.retainedCeiling(),"Notes retained-card capacity reached");
    Note prototype{.id=id,.kind=ehud::data::NoteKind::drawing,.width=300,.height=240,.createdAt=createdAt};i.geometry(constrainedRect(prototype,i.state.workspaceBounds()));i.finishRequired();endDrawing();const bool changed=i.state.createDrawing(std::move(id),createdAt);i.sync();if(changed)i.action("createdDrawing");return changed;
}
bool NativeNotesWorkspace::beginDrawing(std::string_view id,core::Point physical){auto&i=*impl_;i.check();auto*s=i.find(id);if(!i.pose||!s||!s->drawing||!s->visible||s->outgoing||s->deleted)return false;
    const auto point=s->hitProjection.unproject(physical);if(!point)return false;const auto viewport=mod::NotesDrawing::viewport({s->rect.width,s->rect.height});if(!inside(viewport,{point->x-s->rect.x,point->y-s->rect.y}))return false;
    i.finishRequired();endDrawing();i.drawingIssue=NativeNotesDrawingIssue::none;i.drawingGesture.emplace(Impl::DrawingGesture{std::string(id),*s->drawing,mod::DrawingStroke{{},i.drawingWidth,i.drawingColor},false});updateDrawing(physical);return true;
}
bool NativeNotesWorkspace::updateDrawing(core::Point physical){return updateDrawing(std::span(&physical,1));}
bool NativeNotesWorkspace::updateDrawing(std::span<const core::Point> samples){auto&i=*impl_;i.check();if(!i.drawingGesture)return false;if(samples.empty())return true;auto&gesture=*i.drawingGesture;auto*s=i.find(gesture.id);need(s&&s->drawingScene,"Active drawing card disappeared");const auto viewport=mod::NotesDrawing::viewport({s->rect.width,s->rect.height});const core::Point size{viewport.width,viewport.height};
    // Every sample in order (source updateDrawing per mouseDragged): the
    // eraser removes what each one touches, the pen appends each one past
    // the source 0.8-point threshold. The ink only plans the pixels they
    // change; the frame paints them once (NativeNotesDrawingScene::upload).
    bool erased{},appended{};
    for(const auto physical:samples){if(!std::isfinite(physical.x)||!std::isfinite(physical.y))continue;const auto point=s->hitProjection.unproject(physical);if(!point)continue;
        const core::Point local{std::clamp(point->x-s->rect.x-viewport.x,0.,size.x),std::clamp(point->y-s->rect.y-viewport.y,0.,size.y)};
        if(i.erasing){if(gesture.drawing.erase(local,i.drawingWidth*.5,size))erased=gesture.erased=true;}
        else{const auto sample=mod::sampleDrawingStroke(gesture.stroke,local,size);if(sample==mod::DrawingSample::appended)appended=true;else if(sample==mod::DrawingSample::limit)i.drawingIssue=NativeNotesDrawingIssue::strokeLimit;}
    }
    if(erased)s->drawingScene->setCompleted(gesture.drawing,++i.drawingSerial,{s->rect.width,s->rect.height});
    if(appended)s->drawingScene->setLive(&gesture.stroke,++i.drawingSerial);
    updateDrawingHover(samples.back());return true;
}
bool NativeNotesWorkspace::endDrawing(){auto&i=*impl_;i.check();if(!i.drawingGesture)return false;auto gesture=std::move(*i.drawingGesture);i.drawingGesture.reset();auto*s=i.find(gesture.id);need(s&&s->drawingScene,"Finishing drawing card disappeared");
    if(!i.erasing&&!gesture.stroke.points.empty()){if(gesture.drawing.append(std::move(gesture.stroke)))gesture.erased=true;else i.drawingIssue=NativeNotesDrawingIssue::drawingLimit;}
    const bool committed=gesture.erased&&i.state.commitDrawing(gesture.id,gesture.drawing);i.sync();if(committed)i.action("drawingEdited");
    // Successful sync already painted the new completed document once. Only
    // an unaccepted erase needs to restore its previous completed pixels.
    if(gesture.erased&&!committed){s->drawingRevision=++i.drawingSerial;s->drawingScene->setCompleted(*s->drawing,s->drawingRevision,{s->rect.width,s->rect.height});}
    s->drawingScene->setLive(nullptr,++i.drawingSerial);return true;
}
bool NativeNotesWorkspace::drawingActive()const noexcept{return impl_->drawingGesture.has_value();}
bool NativeNotesWorkspace::toggleDrawingEraser(core::Point physical){auto&i=*impl_;i.check();const auto hit=hitTest(physical);if(!hit)return false;auto*s=i.find(hit->noteID);if(!s||!s->drawing)return false;const auto viewport=mod::NotesDrawing::viewport({s->rect.width,s->rect.height});if(!inside(viewport,{hit->workspacePoint.x-s->rect.x,hit->workspacePoint.y-s->rect.y}))return false;endDrawing();i.erasing=!i.erasing;updateDrawingHover(physical);return true;}
bool NativeNotesWorkspace::updateDrawingHover(std::optional<core::Point>physical){auto&i=*impl_;i.check();Impl::Slot*next{};std::optional<core::Point>local;if(physical){const auto hit=hitTest(*physical);if(hit){auto*s=i.find(hit->noteID);if(s&&s->drawing){const auto p=core::Point{hit->workspacePoint.x-s->rect.x,hit->workspacePoint.y-s->rect.y};if(inside(mod::NotesDrawing::viewport({s->rect.width,s->rect.height}),p)){next=s;local=p;}}}}
    bool changed{};if(i.brushSlot&&i.brushSlot!=next)changed=i.brushSlot->drawingScene->setBrush({},i.drawingWidth,i.style.palette.primary)||changed;i.brushSlot=next;i.brushPhysical=physical;
    if(next){const auto before=next->drawingScene->stats().brushRasters;changed=next->drawingScene->setBrush(local,i.drawingWidth,i.erasing?i.style.eraserColor:i.style.palette.primary)||changed;if(next->drawingScene->stats().brushRasters!=before)++i.compositionRevision;}return changed;
}
bool NativeNotesWorkspace::setDrawingColor(mod::NotesColor color){auto&i=*impl_;i.check();for(double v:color)need(std::isfinite(v)&&v>=0&&v<=1,"Invalid drawing color");if(i.drawingColor==color)return false;i.drawingColor=color;
    if(const auto id=i.state.selection())if(auto*s=i.find(*id);s&&s->drawing){auto input=i.presentationInput(*s);s->presentation.updateContent(i.state,input);s->native->syncContent();++i.compositionRevision;++i.stats.cardContentUpdates;if(i.pose)i.applyPose(*i.pose);}return true;
}
mod::NotesColor NativeNotesWorkspace::drawingColor()const noexcept{return impl_->drawingColor;}
double NativeNotesWorkspace::drawingWidth()const noexcept{return impl_->drawingWidth;}
bool NativeNotesWorkspace::drawingErasing()const noexcept{return impl_->erasing;}
NativeNotesDrawingIssue NativeNotesWorkspace::drawingIssue()const noexcept{return impl_->drawingIssue;}
NativeNotesDrawingStats NativeNotesWorkspace::drawingStats(std::string_view id)const{auto&i=*impl_;i.check();const auto*s=i.find(id);return s&&s->drawingScene?s->drawingScene->stats():NativeNotesDrawingStats{};}
bool NativeNotesWorkspace::createMedia(std::string id,double createdAt,std::string reference,core::Point point,std::shared_ptr<void>access){auto&i=*impl_;i.check();if(!i.state.notesSelected())return false;
    need(i.slots.size()+i.deletingCards.size()+i.retiredCards.size()<i.retainedCeiling(),"Notes retained-card capacity reached");
    // Source aspect-derived media dimensions are at most300x260 before the
    // workspace cap. Validate that upper bound before the persistence boundary.
    Note prototype{.id=id,.kind=ehud::data::NoteKind::image,.width=300,.height=260,.createdAt=createdAt};i.geometry(constrainedRect(prototype,i.state.workspaceBounds()));
    i.finishRequired();const auto changed=i.state.createMedia(id,createdAt,std::move(reference),point);if(!changed)return false;
    need(!i.newMediaLease,"Nested media creation is not permitted");i.newMediaLease.emplace(std::move(id),std::move(access));
    struct Clear {decltype(i.newMediaLease)&value;~Clear(){value.reset();}}clear{i.newMediaLease};i.sync();i.action("createdMedia");return true;
}
bool NativeNotesWorkspace::createManagedImage(std::string id,double createdAt,std::string imageName,unsigned pixelWidth,unsigned pixelHeight,core::Point point){auto&i=*impl_;i.check();if(!i.state.notesSelected())return false;
    need(i.slots.size()+i.deletingCards.size()+i.retiredCards.size()<i.retainedCeiling(),"Notes retained-card capacity reached");
    // Source managed-image cards are at most 210x184 before the workspace cap.
    Note prototype{.id=id,.kind=ehud::data::NoteKind::image,.width=210,.height=184,.createdAt=createdAt};i.geometry(constrainedRect(prototype,i.state.workspaceBounds()));
    i.finishRequired();if(!i.state.createManagedImage(std::move(id),createdAt,std::move(imageName),pixelWidth,pixelHeight,point))return false;i.sync();return true;
}
bool NativeNotesWorkspace::relinkMedia(std::string_view id,std::string reference,std::shared_ptr<void>access){auto&i=*impl_;i.check();
    const auto*n=i.state.note(id);need(n&&n->media&&n->kind==ehud::data::NoteKind::image,"Relink requires a referenced media note");
    i.finishRequired();const std::string noteID(id);if(!i.state.replaceMedia(noteID,std::move(reference)))return false;
    need(!i.newMediaLease,"Nested media creation is not permitted");i.newMediaLease.emplace(noteID,std::move(access));
    struct Clear {decltype(i.newMediaLease)&value;~Clear(){value.reset();}}clear{i.newMediaLease};i.sync();return true;
}
std::optional<modules::NotesMediaKind>NativeNotesWorkspace::mediaKind(std::string_view id)const{auto&i=*impl_;i.check();const auto*s=i.find(id);if(!s||!s->media||!s->media->content)return std::nullopt;return s->media->content->kind;}
bool NativeNotesWorkspace::addChecklistItem(std::string_view id,std::string itemID){auto&i=*impl_;i.check();const std::string owned(id);i.finishRequired();if(!i.state.addChecklistItem(owned,itemID))return false;i.sync();auto*s=i.find(owned);need(s&&s->checklist,"Checklist missing after add");s->scrollOffset=s->checklist->maximumScrollOffset();beginEditingItem(owned,itemID);return true;}
bool NativeNotesWorkspace::mutateChecklistItem(std::string_view id,std::string_view childID,mod::NotesState::ChecklistAction action){auto&i=*impl_;i.check();const std::string owned(id),child(childID);i.finishRequired();const auto changed=i.state.mutateChecklistItem(owned,child,action);i.sync();return changed;}
std::optional<std::string_view>NativeNotesWorkspace::editingItemID()const noexcept{return impl_->field&&impl_->field->itemID?std::optional<std::string_view>(*impl_->field->itemID):std::nullopt;}
NativeNotesFinishResult NativeNotesWorkspace::finishEditing(bool commit){return impl_->finish(commit);}
bool NativeNotesWorkspace::syncEditor(){auto&i=*impl_;i.check();i.editorOwnership();if(!i.field)return false;bool changed=i.field->native->syncContent();if(changed){++i.compositionRevision;++i.stats.editorContentUpdates;}
    auto*s=i.find(i.field->id);if(s){
        if(i.openEditingColor()!=s->editingColor){changed=i.refresh(*s,*i.state.note(i.field->id),s->ordinal)||changed;i.rebuildEntries();}}
    if(changed&&i.pose)i.applyPose(*i.pose);return changed;
}
ProjectedEditorResult NativeNotesWorkspace::applyFormat(const core::notes::FormatChange&change){auto&i=*impl_;i.check();i.editorOwnership();if(!i.field)return{};auto result=i.field->native->applyFormat(change);if(result.changed)syncEditor();return result;}
ProjectedEditorResult NativeNotesWorkspace::undo(){auto&i=*impl_;i.check();i.editorOwnership();if(!i.field)return{};auto result=i.field->native->undo();if(result.changed)syncEditor();return result;}
ProjectedEditorResult NativeNotesWorkspace::redo(){auto&i=*impl_;i.check();i.editorOwnership();if(!i.field)return{};auto result=i.field->native->redo();if(result.changed)syncEditor();return result;}
std::optional<core::notes::TextStyle>NativeNotesWorkspace::selectionStyle()const{auto&i=*impl_;i.check();return i.field&&i.field->rich?std::optional<core::notes::TextStyle>(i.field->rich->selectionStyle()):std::nullopt;}
NativeNotesEditor*NativeNotesWorkspace::editor()noexcept{return impl_->field?impl_->field->native.get():nullptr;}
const text::Document*NativeNotesWorkspace::editorDocument()const noexcept{return impl_->field?&impl_->field->document:nullptr;}
std::optional<std::string_view>NativeNotesWorkspace::editingNoteID()const noexcept{return impl_->field?std::optional<std::string_view>(impl_->field->id):std::nullopt;}
UINT_PTR NativeNotesWorkspace::editorGeneration()const noexcept{return impl_->field?impl_->field->generation:0;}
unsigned NativeNotesWorkspace::takeEditorChanges(UINT_PTR generation){auto&i=*impl_;i.check();if(!i.field||i.field->generation!=generation)return 0;const auto flags=i.field->native->takeChanges(generation);if(flags)syncEditor();return flags;}
HRESULT NativeNotesWorkspace::focusEditor(bool focus)noexcept{if(GetCurrentThreadId()!=impl_->thread)return RPC_E_WRONG_THREAD;if(!impl_->field)return S_FALSE;const auto hr=impl_->field->native->focus(focus);if(SUCCEEDED(hr))impl_->field->focused=focus;return hr;}
std::optional<NotesClipboardText>NativeNotesWorkspace::copyEditorSelection()const{const auto&i=*impl_;if(!i.field)return std::nullopt;return notesClipboardSelection(i.field->document,i.field->rich&&i.field->native->richLayoutEnabled());}
ProjectedEditorResult NativeNotesWorkspace::deleteEditorSelection(){auto&i=*impl_;i.check();i.editorOwnership();if(!i.field)return {};return notesClipboardDeleteSelection(*i.field->native,i.field->document);}
ProjectedEditorResult NativeNotesWorkspace::editorNavigationKey(unsigned key,bool control,bool shift){auto&i=*impl_;i.check();i.editorOwnership();if(!i.field)return {};return notesNavigationKey(*i.field->native,i.field->document,key,control,shift);}
ProjectedEditorResult NativeNotesWorkspace::selectEditorWord(){auto&i=*impl_;i.check();i.editorOwnership();if(!i.field)return {};const auto&d=i.field->document;const auto s=d.selection();
    return notesSelectRange(*i.field->native,d,notesWordAt(d.text(),s.activeEnd==text::ActiveEnd::start?s.range.start:s.range.end));}
ProjectedEditorResult NativeNotesWorkspace::selectEditorParagraph(){auto&i=*impl_;i.check();i.editorOwnership();if(!i.field)return {};const auto&d=i.field->document;const auto s=d.selection();
    return notesSelectRange(*i.field->native,d,notesParagraphAt(d.text(),s.activeEnd==text::ActiveEnd::start?s.range.start:s.range.end));}
ProjectedEditorResult NativeNotesWorkspace::pasteIntoEditor(const NotesClipboardText&value){auto&i=*impl_;i.check();i.editorOwnership();if(!i.field)return {};
    const auto range=i.field->document.selection().range;const auto resulting=i.field->document.text().size()-(range.end-range.start)+notesClipboardPastedText(value,i.field->rich!=nullptr).size();i.promoteField(resulting);
    return notesClipboardPaste(*i.field->native,i.field->document,value,i.field->rich!=nullptr);}
bool NativeNotesWorkspace::beginGesture(std::string_view id,core::Point start,mod::NotesState::Gesture kind){auto&i=*impl_;i.check();if(!i.state.visible(id)||!std::isfinite(start.x)||!std::isfinite(start.y))return false;i.finishRequired();const auto c=*i.state.card(id);
    Impl::Drag next{std::string(id),c.rect,start,kind};const bool changed=i.state.beginGesture(id,start,kind);if(changed)i.drag=std::move(next);i.sync();return changed;}
bool NativeNotesWorkspace::dragTo(core::Point p){auto&i=*impl_;i.check();if(!i.drag||!std::isfinite(p.x)||!std::isfinite(p.y))return false;
    if(i.drag->kind==mod::NotesState::Gesture::resize){Note g{.id="",.kind=ehud::data::NoteKind::text,.x=i.drag->original.x,.y=i.drag->original.y,.width=i.drag->original.width+p.x-i.drag->start.x,.height=i.drag->original.height+p.y-i.drag->start.y,.createdAt=0};i.geometry(constrainedRect(g,i.state.workspaceBounds()));}
    const bool changed=i.state.dragTo(p);if(!changed)return false;auto*s=i.find(i.drag->id);need(s,"Notes drag has no retained card");
    if(i.drag->kind==mod::NotesState::Gesture::move){if(s->presentation.updatePlacement(i.state))++i.stats.cardPlacementUpdates;s->rect=s->presentation.placement().workspaceRect;}
    else i.refresh(*s,*i.state.note(i.drag->id),s->ordinal);
    i.synchronized=i.state.revision();if(i.pose)i.applyPose(*i.pose);return true;
}
bool NativeNotesWorkspace::endGesture(){auto&i=*impl_;i.check();const bool changed=i.state.endGesture();i.drag.reset();i.sync();return changed;}
void NativeNotesWorkspace::cancelInteraction(){auto&i=*impl_;i.check();i.finishRequired();endMediaSeek(i.mediaTime);endDrawing();updateDrawingHover({});i.state.cancelInteraction();i.drag.reset();i.sync();}
bool NativeNotesWorkspace::togglePin(std::string_view id){auto&i=*impl_;i.check();const bool changed=i.state.togglePin(id);i.sync();return changed;}
bool NativeNotesWorkspace::requestDeletion(std::string_view id){auto&i=*impl_;i.check();if(!i.state.visible(id))return false;i.finishRequired();const bool changed=i.state.requestDeletion(id);i.sync();return changed;}
void NativeNotesWorkspace::cancelDeletion(){auto&i=*impl_;i.check();i.state.cancelDeletion();i.sync();}
bool NativeNotesWorkspace::confirmDeletion(std::string_view id){auto&i=*impl_;i.check();if(i.field&&i.field->id==id)i.finishRequired();const bool changed=i.state.confirmDeletion(id);i.sync();if(changed)i.action("deletedNote");return changed;}
std::optional<NativeNotesCardToken>NativeNotesWorkspace::confirmDeletionRetainingArtwork(std::string_view id){auto&i=*impl_;i.check();if(!i.state.visible(id)||!i.state.pendingDeletion()||*i.state.pendingDeletion()!=id)return{};
    auto*s=i.find(id);need(s,"Notes deletion has no retained artwork");need(i.motionSerial<(std::numeric_limits<NativeNotesCardToken>::max()>>10),"Notes motion generation exhausted");i.deletingCards.reserve(i.deletingCards.size()+1);
    if(i.field&&i.field->id==id)i.finishRequired();if(!i.state.confirmDeletion(id)){i.sync();return{};}
    s->deleted=true;s->visible=false;s->outgoing=false;s->motion={};i.issueToken(*s);const auto token=s->token;i.sync();i.action("deletedNote");return token;
}
bool NativeNotesWorkspace::settleDeletion(NativeNotesCardToken token){auto&i=*impl_;i.check();auto*s=i.findToken(token);if(!s||!s->deleted)return false;
    const auto found=std::find_if(i.deletingCards.begin(),i.deletingCards.end(),[&](const auto&candidate){return candidate.get()==s;});need(found!=i.deletingCards.end(),"Notes deletion token has no held artwork");i.retiredCards.reserve(i.retiredCards.size()+1);
    i.unregister(*s);i.retiredCards.push_back(std::move(*found));i.deletingCards.erase(found);i.rebuildEntries();if(i.pose)i.applyPose(*i.pose);return true;
}
std::optional<NativeNotesWorkspaceHit>NativeNotesWorkspace::hitTest(core::Point client)const{auto&i=*impl_;i.check();need(i.synchronized==i.state.revision(),"Synchronize Notes before pointer hit testing");if(!i.pose||i.pose->opacity==0)return{};
    for(auto it=i.active.rbegin();it!=i.active.rend();++it){auto*s=*it;if(!s->visible||s->outgoing||s->deleted||s->motion.opacity==0)continue;const auto p=s->hitProjection.unproject(client);if(!p||!inside(s->rect,*p))continue;const auto id=std::string_view(s->presentation.noteID());const core::Point local{p->x-s->rect.x,p->y-s->rect.y};
        if(inside({s->rect.width-15,s->rect.height-15,15,15},local))return NativeNotesWorkspaceHit{id,"resize",NativeNotesWorkspaceHit::Kind::resize,*p};
        if(i.field&&i.field->id==id&&text::projectedInsertion(i.field->document,i.field->native->geometry(),client,i.field->native->placement()))return NativeNotesWorkspaceHit{id,"edit",NativeNotesWorkspaceHit::Kind::editor,*p};
        const auto actions=s->presentation.actions();for(auto a=actions.rbegin();a!=actions.rend();++a)if(!a->accessibilityOnly&&inside(a->localRect,local))return NativeNotesWorkspaceHit{id,a->verb,NativeNotesWorkspaceHit::Kind::action,*p};
        return NativeNotesWorkspaceHit{id,"select",NativeNotesWorkspaceHit::Kind::body,*p};}return{};
}
bool NativeNotesWorkspace::editorAt(core::Point client)const noexcept{const auto&i=*impl_;
    if(!i.field||!i.field->native||GetCurrentThreadId()!=i.thread||i.synchronized!=i.state.revision()||!i.pose||i.pose->opacity==0)return false;
    for(auto it=i.active.rbegin();it!=i.active.rend();++it){const auto*s=*it;if(!s->visible||s->outgoing||s->deleted||s->motion.opacity==0)continue;const auto p=s->hitProjection.unproject(client);if(!p||!inside(s->rect,*p))continue;
        if(s->presentation.noteID()!=i.field->id||inside({s->rect.width-15,s->rect.height-15,15,15},{p->x-s->rect.x,p->y-s->rect.y}))return false;
        return text::placementContains(i.field->native->placement(),client);}
    return false;
}
bool NativeNotesWorkspace::scrollAt(core::Point point,double delta){
    auto&i=*impl_;i.check();
    if(!std::isfinite(point.x)||!std::isfinite(point.y)||!std::isfinite(delta)||!std::isfinite(point.y+delta))return false;
    need(i.synchronized==i.state.revision(),"Synchronize Notes before scrolling");
    if(!i.pose||i.pose->opacity==0)return false;
    for(auto it=i.active.rbegin();it!=i.active.rend();++it){auto*s=*it;
        if(!s->visible||s->outgoing||s->deleted||s->motion.opacity==0)continue;
        const auto from=s->hitProjection.unproject(point);if(!from||!inside(s->rect,*from))continue;
        // A covered card never bubbles a wheel to the shell, including while
        // its geometry is being dragged or when no content can scroll.
        if(delta==0||i.drag||i.state.dragging()||s->media)return true;
        const auto to=s->hitProjection.unproject({point.x,point.y+delta});if(!to)return true;
        const auto localDelta=to->y-from->y;if(!std::isfinite(localDelta))return true;
        if(s->drawing){i.drawingWidth=mod::scrollDrawingWidth(i.drawingWidth,localDelta);updateDrawingHover(point);return true;}
        if(i.field&&i.field->id==s->presentation.noteID()){
            // A bubbled wheel over another part of the same card is consumed;
            // only the native editor viewport scrolls its own document.
            const auto&placement=i.field->native->placement();const auto editorPoint=placement.projection.unproject(point);if(!editorPoint||!inside(placement.viewport,*editorPoint))return true;
            // A TSF write may precede its owner notice: scrollBy lays the new
            // text out before it reads its base, and declines under a lock.
            if(i.field->native->scrollBy(localDelta)){if(!i.field->itemID)s->scrollOffset=i.field->native->scrollOffset();++i.compositionRevision;++i.stats.editorContentUpdates;if(i.pose)i.applyPose(*i.pose);}
            return true;
        }
        need(s->measurement||s->checklist,"Visible Notes card has no retained measurement");
        const auto maximum=s->checklist?s->checklist->maximumScrollOffset():std::max(0.,s->measurement->measured.height-std::max(1.,s->rect.height-37));
        const auto next=std::clamp(s->scrollOffset+localDelta,0.,maximum);if(next==s->scrollOffset)return true;
        auto input=i.presentationInput(*s);input.scrollOffset=next;
        s->presentation.updateContent(i.state,input);s->native->syncContent();s->scrollOffset=s->presentation.scrollOffset();++i.stats.cardContentUpdates;++i.compositionRevision;
        if(i.pose)i.applyPose(*i.pose);return true;
    }
    return false;
}
const mod::NotesCardPresentation*NativeNotesWorkspace::card(std::string_view id)const noexcept{const auto*s=impl_->find(id);return s?&s->presentation:nullptr;}
NativeNotesWorkspaceStats NativeNotesWorkspace::stats()const noexcept{auto result=impl_->stats;result.cards=impl_->slots.size();result.visibleCards=impl_->active.size();result.retiredCards=impl_->retiredCards.size();result.retiredEditors=impl_->retiredFields.size();result.deletingCards=impl_->deletingCards.size();return result;}
NativeNotesTextMeasureStats NativeNotesWorkspace::measurementStats()const{impl_->check();return impl_->measurer.stats();}
namespace {
// Source noteLabel: `item.text.prefix(64)` counts Characters (grapheme
// clusters). Only a bounded leading slice of a long note is converted.
std::string notesLabelPrefix(std::string_view value){
    std::size_t bytes=std::min<std::size_t>(value.size(),64*1024);
    while(bytes<value.size()&&bytes>0&&(static_cast<unsigned char>(value[bytes])&0xC0)==0x80)--bytes;
    const auto wide=utf16(value.substr(0,bytes),std::numeric_limits<std::uint32_t>::max());
    std::uint32_t end{};for(unsigned n=0;n<64&&end<wide.size();++n){const auto next=notesNextGrapheme(wide,end);if(next<=end)break;end=next;}
    return utf8(std::u16string_view(wide).substr(0,end));
}
}
void NativeNotesWorkspace::automationElements(std::vector<NotesAutomationElement>&out,const NativeNotesAutomationStrings&strings)const{
    auto&i=*impl_;i.check();if(!i.pose||i.pose->opacity==0||i.synchronized!=i.state.revision())return;
    const auto shown=[](const Impl::Slot&s){return s.visible&&!s.outgoing&&!s.deleted&&s.motion.opacity!=0;};
    for(const auto*s:i.active){if(!shown(*s))continue;const auto*n=i.state.note(s->presentation.noteID());if(!n)continue;
        const auto project=[&](core::Point local)->std::optional<core::Point>{return s->hitProjection.project({s->rect.x+local.x,s->rect.y+local.y});};
        for(const auto&a:s->presentation.actions()){const auto bounds=notesAutomationBounds(a.localRect,project);if(!bounds)continue;
            NotesAutomationElement e;e.id=a.id;e.rect=*bounds;
            if(a.verb=="select"){const auto&title=n->kind==ehud::data::NoteKind::text?strings.text:n->kind==ehud::data::NoteKind::todo?strings.checklist:n->kind==ehud::data::NoteKind::drawing?strings.drawing:strings.media;
                e.label=n->kind==ehud::data::NoteKind::text&&!n->text.empty()?title+": "+notesLabelPrefix(n->text):title;}
            else e.label=a.label;
            out.push_back(std::move(e));}
    }
    // HUDNotesSeekSlider: the source playback-position control of each video.
    for(const auto*s:i.active){if(!shown(*s)||!s->media||!s->media->videoRequest||!s->media->content||!s->media->content->duration||!(*s->media->content->duration>0))continue;
        const auto duration=*s->media->content->duration;const mod::NotesMediaLayout layout(s->rect.width,s->rect.height,mod::NotesMediaKind::video,duration);
        const auto bounds=notesAutomationBounds(layout.geometry().seek,[&](core::Point local)->std::optional<core::Point>{return s->hitProjection.project({s->rect.x+local.x,s->rect.y+local.y});});if(!bounds)continue;
        double value{};if(i.mediaSeek&&i.mediaSeek->id==s->presentation.noteID())value=i.mediaSeek->seconds;else if(const auto*r=i.video(s->media->key))value=r->pendingSeek.value_or(r->currentTime);
        NotesAutomationElement e;e.id=std::string(s->presentation.noteID());e.label=strings.playbackPosition;e.rect=*bounds;e.role=NotesAutomationRole::slider;
        e.value=std::clamp(value,0.,duration);e.minimum=0;e.maximum=duration;e.smallChange=e.largeChange=5;out.push_back(std::move(e));}
    // The projected NSTextView of the open field (first responder).
    if(i.field){const auto*s=i.find(i.field->id);if(s&&shown(*s)&&s->native->externalEditorSlot()){const auto r=s->native->externalEditorSlot()->localRect;
        if(const auto bounds=notesAutomationBounds(r,[&](core::Point local)->std::optional<core::Point>{return s->hitProjection.project({s->rect.x+local.x,s->rect.y+local.y});})){
            NotesAutomationElement e;e.id="notes:editor:"+i.field->id+(i.field->itemID?":"+*i.field->itemID:std::string{});e.label=i.field->itemID?strings.editItem:strings.editNote;e.help=strings.editHelp;e.rect=*bounds;e.role=NotesAutomationRole::edit;e.selected=true;
            const auto draft=i.field->document.text();e.text=utf8(draft.substr(0,std::min<std::size_t>(draft.size(),65536)));
            // A cut inside a surrogate pair would not convert; keep whole code points.
            if(draft.size()>65536&&draft[65535]>=0xD800&&draft[65535]<=0xDBFF)e.text=utf8(draft.substr(0,65535));
            out.push_back(std::move(e));}}}
}
bool NativeNotesWorkspace::seekMedia(std::string_view id,double seconds,double time){auto&i=*impl_;i.check();time=i.mediaClock(time);if(!std::isfinite(seconds)||i.mediaSeek)return false;auto*s=i.find(id);
    if(!s||!s->visible||s->outgoing||s->deleted||!s->media||!s->media->videoRequest||!s->media->content||!s->media->content->duration||!(*s->media->content->duration>0)||!i.hasVideos()||!i.mediaActive)return false;
    i.seekVideo(s->media->key,std::clamp(seconds,0.,*s->media->content->duration));i.readMedia();i.progress(*s,false);if(i.pose)i.applyPose(*i.pose);return true;}
} // namespace endfield::native
#endif
