#include "native/layer_raster.hpp"
#include "native/layer_image_source.hpp"
#include "native/renderer.hpp"
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <objbase.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <limits>
#include <stdexcept>

using namespace endfield::native;
using ehud::data::Json;
namespace {
unsigned checks{};
void check(bool value,const char* message){++checks;if(!value)throw std::runtime_error(message);}
template<class F>void rejects(F action,const char* message){bool rejected=false;try{action();}catch(const std::exception&){rejected=true;}check(rejected,message);}
Json rgba(double r,double g,double b,double a=1){return Json::Object{{"sRGB",Json::Array{r,g,b,a}}};}
Json layer(const char* id,double width=32,double height=32){
    return Json::Object{{"id",id},{"class","CALayer"},{"kind","layer"},{"bounds",Json::Array{0,0,width,height}},
        {"anchorPoint",Json::Array{0,0}},{"position",Json::Array{0,0}},{"opacity",1},
        {"children",Json::Array{}},{"allowsGroupOpacity",true}};
}
Json command(const char* op,Json::Array points={}){return Json::Object{{"op",op},{"points",std::move(points)}};}
// Wrap each point as Json explicitly: {Json::Array{x,y}} alone can select
// vector's copy constructor and flatten the one-point outer array.
Json xy(double x,double y){return Json::Array{x,y};}
Json::Array rectanglePath(double x,double y,double w,double h){return {
    command("move",{xy(x,y)}),command("line",{xy(x+w,y)}),
    command("line",{xy(x+w,y+h)}),command("line",{xy(x,y+h)}),command("close")};}
Json shape(const char* id,double width=32,double height=32){
    auto n=layer(id,width,height);n["class"]="CAShapeLayer";n["kind"]="shape";
    n["shape"]=Json::Object{{"path",rectanglePath(0,0,width,height)},{"fillColor",rgba(1,0,0)},{"fillRule","non-zero"}};return n;
}
Json matrix(double dx=0,double dy=0,double perspective=0){return Json::Array{
    Json::Array{1,0,0,perspective},Json::Array{0,1,0,0},Json::Array{0,0,1,0},Json::Array{dx,dy,0,1}};}
void pixel(const LayerRasterImage& image,double localX,double localY,std::array<int,4> expected,int tolerance,const char* message){
    const auto x=static_cast<unsigned>(std::floor((localX-image.bounds.x)*image.width/image.bounds.width));
    const auto y=static_cast<unsigned>(std::floor((localY-image.bounds.y)*image.height/image.bounds.height));
    check(x<image.width&&y<image.height,"Pixel lies inside the owned local bitmap");
    const auto offset=(std::size_t(y)*image.width+x)*4;
    for(unsigned c=0;c<4;++c){++checks;if(std::abs(int(image.straightRGBA.at(offset+c))-expected[c])>tolerance)
        throw std::runtime_error(std::string(message)+" channel "+std::to_string(c)+" got "+std::to_string(image.straightRGBA.at(offset+c))+" expected "+std::to_string(expected[c]));}
}
std::size_t nonzeroAlpha(const LayerRasterImage& image){std::size_t count=0;for(std::size_t i=3;i<image.straightRGBA.size();i+=4)if(image.straightRGBA[i])++count;return count;}
bool issueContains(const LayerRasterImage& image,const std::string& word){return std::any_of(image.unsupported.begin(),image.unsupported.end(),[&](const auto& i){return i.feature.find(word)!=std::string::npos;});}
struct TemporaryAssets {
    std::filesystem::path root=std::filesystem::temp_directory_path()/(L"EndfieldLayerRasterSynthetic-"+std::to_wstring(GetCurrentProcessId())+L"-"+std::to_wstring(GetTickCount64()));
    TemporaryAssets(){if(!std::filesystem::create_directory(root))throw std::runtime_error("Cannot create synthetic fixture directory");}
    ~TemporaryAssets(){std::error_code error;std::filesystem::remove_all(root,error);}
};
void memoryImages(){
    LayerImageSource provider;LayerRasterizer raster;LayerRasterOptions options;
    options.pixelsPerPoint=1;options.paddingPoints=0;options.memoryImages=&provider;
    const std::array<std::uint8_t,16> colors{255,0,0,255,0,255,0,255,0,0,255,255,255,255,255,128};
    auto snapshot=provider.publish("synthetic-file-icon",1,2,2,colors);
    auto source=layer("memory-checker",16,16);source["magnificationFilter"]="nearest";
    source["contents"]=Json::Object{{"memoryImage","synthetic-file-icon"},{"revision",1}};
    const auto image=raster.rasterize("memory",1,source,options);
    pixel(*image,4,4,{255,0,0,255},0,"Memory icon keeps red channel and top-left orientation");
    pixel(*image,12,4,{0,255,0,255},0,"Memory icon keeps green channel");
    pixel(*image,4,12,{0,0,255,255},0,"Memory icon keeps blue channel");
    pixel(*image,12,12,{255,255,255,128},1,"Memory icon is premultiplied exactly once");
    check(raster.stats().decodedImages==0&&raster.stats().imageDecodes==0,"Memory icon has no file decoder or duplicate decoded cache");
    const auto reads=provider.stats().cacheHits,paints=raster.stats().rasterizations;
    for(unsigned n=0;n<120;++n)check(raster.rasterize("memory",1,Json{},options)==image,"Pointer frames retain painted memory icon");
    check(provider.stats().cacheHits==reads&&raster.stats().rasterizations==paints,"Pointer frames query neither image provider nor rasterizer");
    auto missing=options;missing.memoryImages=nullptr;
    rejects([&]{raster.rasterize("missing-provider",1,source,missing);},"Memory icon requires explicit provider");
    source["contents"]["asset"]="should-not-be-read.png";
    rejects([&]{raster.rasterize("mixed",1,source,options);},"Mixed memory/file descriptor cannot trigger filesystem fallback");source["contents"].erase("asset");
    source["contents"]["revision"]=0;rejects([&]{raster.rasterize("bad-revision",1,source,options);},"Memory revision zero rejects");
    // A released icon (retired or evicted by its module) or a generation not
    // published yet draws as the empty placeholder, never a failure that
    // blanks the module; that paint is not cached.
    source["contents"]["revision"]=2;const auto placeholder=raster.rasterize("memory",2,source,options);
    check(placeholder&&placeholder!=image&&raster.stats().missingMemoryImages==1,"A missing memory image draws the placeholder instead of throwing");
    pixel(*placeholder,4,4,{0,0,0,0},0,"The placeholder is empty");pixel(*placeholder,12,12,{0,0,0,0},0,"The whole placeholder is empty");
    check(raster.rasterize("memory",1,Json{},options)==image,"Failed new icon keeps prior displayed pixels");
    {   // Volume's case: more icon keys than its source keeps evicts the oldest
        // while a row still names it; that row loads again (a new layer id).
        LayerImageSource evicting;const std::array<std::uint8_t,16> blue{0,0,255,255,0,0,255,255,0,0,255,255,0,0,255,255};
        (void)evicting.publish("evicted-0",1,2,2,blue);auto evictOptions=options;evictOptions.memoryImages=&evicting;
        auto row=layer("evicted-row",16,16);row["contents"]=Json::Object{{"memoryImage","evicted-0"},{"revision",1}};
        check(raster.rasterize("evicted-row",1,row,evictOptions)!=nullptr,"The row draws its icon");
        for(unsigned n=1;n<=100;++n)(void)evicting.publish("evicted-"+std::to_string(n),1,2,2,blue);
        const auto missingBefore=raster.stats().missingMemoryImages;
        const auto reloaded=raster.rasterize("evicted-row-again",1,row,evictOptions);
        check(reloaded&&raster.stats().missingMemoryImages==missingBefore+1,"A row naming an evicted icon draws the placeholder when it loads again");
    }
    std::array<std::uint8_t,16> red{};for(unsigned n=0;n<4;++n){red[n*4]=255;red[n*4+3]=255;}
    provider.publish("synthetic-file-icon",2,2,2,red);const auto changed=raster.rasterize("memory",2,source,options);
    pixel(*changed,12,4,{255,0,0,255},0,"New icon revision replaces only requested local artwork");
    provider.clear();snapshot.reset();check(provider.stats().liveBytes==0,"Raster owns no redundant native icon snapshots after drawing");
    check(raster.rasterize("memory",2,Json{},options)==changed,"Already painted snapshot survives provider cache retirement");
    {const auto retired=raster.rasterize("retired",1,source,options);check(retired&&retired!=changed,"A new raster of a retired image draws the placeholder, never the old pixels");pixel(*retired,12,4,{0,0,0,0},0,"The retired image is not substituted");}
}
// Releasable rasters (LayerScene's leaves): once a GPU texture holds the
// pixels they are given back, and painted again byte for byte from what
// painted them, with the typography they were painted with, whenever the
// texture must be uploaded again. No statistic but the release and repaint
// counters moves; the budget still answers for the released bytes.
void releasable(){
    LayerRasterizer raster;LayerRasterOptions options;options.pixelsPerPoint=2;options.paddingPoints=1;
    TemporaryAssets assets;options.assetRoot=assets.root;
    const std::array<unsigned char,76> png{137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82,0,0,0,2,0,0,0,2,8,6,0,0,0,114,182,13,36,0,0,0,19,73,68,65,84,120,156,99,248,207,192,240,31,12,129,52,8,52,0,0,73,73,9,120,40,160,219,119,0,0,0,0,73,69,78,68,174,66,96,130};
    {std::ofstream file(assets.root/"checker.png",std::ios::binary);file.write(reinterpret_cast<const char*>(png.data()),png.size());if(!file)throw std::runtime_error("Cannot write synthetic image");}
    auto caption=layer("caption",160,50);caption["class"]="CATextLayer";caption["kind"]="text";
    caption["text"]=Json::Object{{"string","Endfield 设置 01:23"},{"fontSize",21},{"foregroundColor",rgba(1,1,1)},
        {"font",Json::Object{{"familyName","Endfield Synthetic Missing Mac Font"},{"postScriptName",".AppleSystemUIFontMedium"},{"pointSize",21},{"ascender",22},{"descender",-5},{"leading",0}}},
        {"alignment","center"},{"wrapped",true},{"truncation","none"},
        {"runs",Json::Array{Json::Object{{"utf16Range",Json::Array{0,8}},{"attributes",Json::Object{{"NSColor",rgba(1,.8,.1,.9)},{"NSKern",1.5}}}}}}};
    auto card=layer("card",120,80);card["backgroundColor"]=rgba(.1,.2,.3,.7);card["cornerRadius"]=12;card["masksToBounds"]=true;card["borderColor"]=rgba(1,1,1,.5);card["borderWidth"]=2;
    auto spill=shape("spill",90,90);spill["position"]=Json::Array{60,-20};spill["shape"]["fillColor"]=rgba(.9,.3,.2,.6);
    auto dash=shape("dash",100,20);dash["position"]=Json::Array{8,50};dash["shape"]["path"]=Json::Array{command("move",{xy(2,10)}),command("line",{xy(98,10)})};
    dash["shape"]["fillColor"]=Json{};dash["shape"]["strokeColor"]=rgba(1,1,1);dash["shape"]["lineWidth"]=3;dash["shape"]["lineDashPattern"]=Json::Array{6,3};dash["shape"]["lineCap"]="round";
    auto fade=layer("fade",100,16);fade["kind"]="gradient";fade["class"]="CAGradientLayer";fade["position"]=Json::Array{10,4};
    fade["gradient"]=Json::Object{{"colors",Json::Array{rgba(1,0,0,.2),rgba(0,.5,1,1)}},{"startPoint",Json::Array{0,.5}},{"endPoint",Json::Array{1,.5}},{"type","axial"}};
    auto picture=layer("picture",24,24);picture["position"]=Json::Array{80,40};
    picture["contents"]=Json::Object{{"asset","checker.png"},{"sha256","3a5917747bc40e588a2c9280e6a158590f4eac1d4c89b4381b613517013d0855"}};
    card["children"]=Json::Array{spill,dash,fade,picture};
    auto title=caption;title["position"]=Json::Array{0,0};title["bounds"]=Json::Array{0,0,110,30};title["text"]["string"]="Map 地图";title["text"]["runs"]=Json::Array{};
    auto mixed=layer("mixed",130,90);mixed["children"]=Json::Array{card,title};mixed["opacity"]=.8;
    const std::vector<std::pair<std::string,Json>> cases{{"release.caption",caption},{"release.card",card},{"release.mixed",mixed}};
    std::vector<std::vector<std::uint8_t>> painted;std::vector<std::shared_ptr<const LayerRasterImage>> images;
    for(const auto&[id,content]:cases){
        auto image=raster.rasterize(id,1,content,options,LayerRasterRetention::releasable);
        check(image->releasable()&&!image->pixelsReleased()&&image->straightRGBA.size()==image->pixelBytes()&&nonzeroAlpha(*image)>100,"A releasable raster paints its pixels like any other");
        painted.push_back(image->straightRGBA);images.push_back(std::move(image));
    }
    {
        const auto plain=raster.rasterize("release.default",1,card,options);
        check(!plain->releasable()&&!raster.releasePixels("release.default",plain)&&plain->straightRGBA==painted[1],"The default retention keeps its pixels; the same content paints the same bytes");
        auto extra=images[1];check(!raster.releasePixels("release.card",images[1])&&!extra->pixelsReleased(),"Pixels another holder still reads are kept");
    }
    for(std::size_t n=0;n<cases.size();++n){
        const auto before=raster.stats();const auto&image=images[n];
        check(raster.releasePixels(cases[n].first,image)&&image->pixelsReleased()&&image->straightRGBA.capacity()==0&&image->pixelBytes()==painted[n].size(),"Released pixels leave the image, its bounds and size stay");
        const auto released=raster.stats();
        check(released.resourceBytes==before.resourceBytes&&released.releasedPixelBytes==before.releasedPixelBytes+painted[n].size()&&released.pixelReleases==before.pixelReleases+1&&released.entries==before.entries,
              "The budget still answers for released pixels; the release is counted");
        check(!raster.releasePixels(cases[n].first,image),"Released pixels are not released twice");
        std::size_t heldBytes{},releasedBytes{};raster.forEachEntry([&](const LayerRasterEntryUsage&e){if(e.id==cases[n].first){heldBytes=e.pixelBytes;releasedBytes=e.releasedPixelBytes;}});
        check(heldBytes==0&&releasedBytes==painted[n].size(),"The memory census sees the entry hold no pixels");
    }
    check(raster.stats().repaintSourceBytes>0&&raster.stats().repaintSourceBytes<painted[1].size(),"A released raster without text keeps a description smaller than its pixels");
    for(std::size_t n=0;n<cases.size();++n){
        const auto before=raster.stats();std::vector<std::uint8_t> again;raster.repaint(*images[n],again);const auto after=raster.stats();
        check(again==painted[n],"A released raster is painted again byte for byte");
        check(after.pixelRepaints==before.pixelRepaints+1&&after.rasterizations==before.rasterizations&&after.textLayoutsCreated==before.textLayoutsCreated&&
              after.nodesDrawn==before.nodesDrawn&&after.imageDecodes==before.imageDecodes&&after.cacheHits==before.cacheHits&&after.resourceBytes==before.resourceBytes&&images[n]->pixelsReleased(),
              "A repaint counts no raster, layout, node or decode and leaves the image released");
    }
    // A default-font event after the release: the repaint keeps the
    // typography the pixels were painted with; a new raster takes the new one.
    check(raster.setDefaultFontLanguage(LayerFontLanguage::korean),"The default font changes");
    {std::vector<std::uint8_t> again;raster.repaint(*images[0],again);check(again==painted[0],"A repaint after a font event keeps the original typography");}
    check(raster.setDefaultFontLanguage(LayerFontLanguage::simplifiedChinese),"The default font changes back");
    // A cache hit on a released revision gives the caller its pixels back.
    {const auto before=raster.stats();auto hit=raster.rasterize("release.card",1,card,options,LayerRasterRetention::releasable);
     check(hit==images[1]&&!hit->pixelsReleased()&&hit->straightRGBA==painted[1]&&raster.stats().cacheHits==before.cacheHits+1&&raster.stats().rasterizations==before.rasterizations&&raster.stats().releasedPixelBytes+painted[1].size()==before.releasedPixelBytes,
           "A cache hit on released pixels paints them back into the retained image");
     hit.reset();check(raster.releasePixels("release.card",images[1]),"And they can be released again");}
    // Typography refresh of a released text entry paints a new, held image.
    {const auto refreshed=raster.refreshTypography("release.caption",2);check(refreshed&&refreshed->releasable()&&refreshed->straightRGBA==painted[0],"A typography refresh of a released caption paints a new image with pixels");}
    // What cannot be painted again keeps its pixels: borrowed memory images,
    // editor documents, and a description larger than the pixels.
    {
        LayerImageSource provider;auto memory=options;memory.memoryImages=&provider;
        const std::array<std::uint8_t,16> colors{255,0,0,255,0,255,0,255,0,0,255,255,255,255,255,128};provider.publish("release-icon",1,2,2,colors);
        auto icon=layer("icon",16,16);icon["contents"]=Json::Object{{"memoryImage","release-icon"},{"revision",1}};
        const auto image=raster.rasterize("release.icon",1,icon,memory,LayerRasterRetention::releasable);
        check(!image->releasable()&&!raster.releasePixels("release.icon",image)&&!image->straightRGBA.empty(),"A raster of a borrowed memory image keeps its pixels");
        auto document=options;document.plainTextDocument=true;auto field=caption;field["text"]["runs"]=Json::Array{};
        const auto editor=raster.rasterize("release.document",1,field,document,LayerRasterRetention::releasable);
        check(!editor->releasable()&&!raster.releasePixels("release.document",editor),"An editor document keeps its pixels");
        LayerRasterOptions tiny;tiny.pixelsPerPoint=1;tiny.paddingPoints=0;
        const auto dot=raster.rasterize("release.dot",1,shape("dot",1,1),tiny,LayerRasterRetention::releasable);
        check(!dot->releasable()&&!raster.releasePixels("release.dot",dot),"A description larger than the pixels keeps the pixels instead");
        rejects([&]{std::vector<std::uint8_t> out;raster.repaint(*dot,out);},"Only a releasable raster is painted again");
    }
    // A released image outlives its cache entry: removal and a full clear
    // (decoded intrinsic images included) still let its holder repaint it.
    {
        auto held=images[1];check(raster.remove("release.card")&&held->pixelsReleased(),"Removing the entry leaves its holder's released image");
        raster.clear();std::vector<std::uint8_t> again;raster.repaint(*held,again);
        check(again==painted[1]&&raster.stats().entries==0,"A released image repaints after a clear, decoding its intrinsic image again");
    }
}
void run(){
    LayerRasterizer raster;LayerRasterOptions options;options.pixelsPerPoint=1;options.paddingPoints=1;
    auto red=shape("half-red");red["shape"]["fillColor"]=rgba(1,0,0,.5);
    const auto first=raster.rasterize("red",1,red,options);
    check(first->complete(),"Ordinary local vector shape has no unsupported feature");
    check(first->bounds.x==-1&&first->bounds.y==-1&&first->width==34&&first->height==34,"Local bounds include explicit padding");
    pixel(*first,16,16,{255,0,0,128},1,"Half-alpha output is straight RGBA, not premultiplied twice");
    pixel(*first,-.5,-.5,{0,0,0,0},0,"Padding is transparent and zero-alpha RGB is zero");
    {
        // A narrow raster reusing the same scratch target must neither see
        // previous ink nor retain the scratch target's stride in its pixels.
        const auto blank=raster.rasterize("blank",1,layer("blank",19,27),options);
        check(blank->width==21 && blank->height==29 && blank->straightRGBA.size()==21*29*4 &&
            std::all_of(blank->straightRGBA.begin(),blank->straightRGBA.end(),[](auto value){return value==0;}),
            "A reused drawing target clears and crops to the new dimensions");
        raster.remove("blank");
        Json lazy=Json::Object{{"id","lazy"},{"kind","layer"},{"bounds",Json::Array{0,0,1,1}},
            {"backgroundColor",rgba(1,1,1,0)},{"children",Json::Array{}}};
        auto clear=raster.rasterize("lazy",1,lazy,options);
        check(clear->width==3 && clear->height==3 && clear->straightRGBA==std::vector<std::uint8_t>(36),
              "A transparent placeholder keeps its padded footprint without retaining any color");
        lazy["children"]=Json::Array{red};
        auto visible=raster.rasterize("lazy",2,lazy,options);
        pixel(*visible,16,16,{255,0,0,128},1,"A transparent parent still paints visible children");
        raster.remove("lazy");
    }
    auto before=raster.stats();
    for(unsigned frame=0;frame<120;++frame)check(raster.rasterize("red",1,Json{},options)==first,"Unchanged revisions reuse the exact retained image without parsing");
    auto after=raster.stats();
    check(after.rasterizations==before.rasterizations&&after.nodesDrawn==before.nodesDrawn&&after.textLayoutsCreated==before.textLayoutsCreated,"Pointer-only repetition performs no raster, traversal, or text layout work");
    check(after.cacheHits==before.cacheHits+120,"Retained cache records every reuse");
    red["shape"]["fillColor"]=rgba(0,1,0);const auto changed=raster.rasterize("red",2,red,options);
    check(changed!=first&&raster.stats().rasterizations==before.rasterizations+1,"Content revision redraws once");
    pixel(*changed,16,16,{0,255,0,255},0,"Changed source content replaces retained color");

    {
        auto dots=shape("grid",2,2);
        dots["shape"]["grid"]=Json::Array{3,2,5};
        const auto repeated=raster.rasterize("grid",1,dots,options);
        pixel(*repeated,11,6,{255,0,0,255},0,"Repeated paths extend ink bounds through the last cell");
        pixel(*repeated,8,6,{0,0,0,0},0,"Cells do not fill their gaps");
        dots["shape"]["grid"]=Json::Array{400,400,1};
        rejects([&]{raster.rasterize("oversize-grid",1,dots,options);},"Repeated geometry obeys the expanded command limit");
        raster.remove("grid");
    }

    auto hole=shape("evenodd");auto path=rectanglePath(0,0,32,32);const auto inner=rectanglePath(8,8,16,16);path.insert(path.end(),inner.begin(),inner.end());
    hole["shape"]["path"]=path;hole["shape"]["fillRule"]="even-odd";
    auto image=raster.rasterize("hole",1,hole,options);
    pixel(*image,4,4,{255,0,0,255},0,"Even-odd outer path fills");pixel(*image,16,16,{0,0,0,0},0,"Even-odd nested path cuts a transparent hole");

    auto root=layer("offset-root",40,40);auto child=shape("offset-child",8,8);
    child["bounds"]=Json::Array{10,20,8,8};child["shape"]["path"]=rectanglePath(10,20,8,8);
    child["anchorPoint"]=Json::Array{.5,.5};child["position"]=Json::Array{12,14};
    root["sublayerTransform"]=matrix(3,2);root["children"]=Json::Array{child};root["transform"]=matrix(700,900,.002);
    root["position"]=Json::Array{999,888};root["opacity"]=.1;
    image=raster.rasterize("placement",1,root,options);
    check(image->complete(),"Root perspective and placement are left to the GPU, not flattened into the bitmap");
    pixel(*image,15,16,{255,0,0,255},0,"Child nonzero bounds, anchor, position and parent sublayer transform compose exactly once");
    pixel(*image,4,4,{0,0,0,0},0,"Root placement and perspective do not shift local pixels");
    options.includeRootOpacity=true;image=raster.rasterize("placement",2,root,options);pixel(*image,15,16,{255,0,0,26},1,"Caller may explicitly request root opacity");options.includeRootOpacity=false;

    auto turning=layer("turning-parent",32,32);turning["anchorPoint"]=Json::Array{.5,.5};
    turning["sublayerTransform"]=Json::Array{Json::Array{0,1,0,0},Json::Array{-1,0,0,0},Json::Array{0,0,1,0},Json::Array{0,0,0,1}};
    auto corner=shape("turning-child",8,8);turning["children"]=Json::Array{corner};
    image=raster.rasterize("parent-anchor",1,turning,options);
    pixel(*image,28,4,{255,0,0,255},0,"Parent sublayer rotation uses its center anchor rather than origin");
    pixel(*image,4,4,{0,0,0,0},0,"Parent rotation moves the original top-left child away");

    auto group=layer("group");auto left=shape("left",20,20),right=shape("right",20,20);
    right["position"]=Json::Array{8,0};right["shape"]["fillColor"]=rgba(0,0,1);group["children"]=Json::Array{left,right};group["opacity"]=.5;
    options.includeRootOpacity=true;image=raster.rasterize("group",1,group,options);
    pixel(*image,12,10,{0,0,255,128},1,"Group opacity applies once after overlapping children composite");
    group["allowsGroupOpacity"]=false;image=raster.rasterize("group",2,group,options);
    pixel(*image,12,10,{85,0,170,192},2,"Disabled group opacity applies independently to overlapping child paints");options.includeRootOpacity=false;
    group["allowsGroupOpacity"]=true;left["zPosition"]=2;right["zPosition"]=1;group["children"]=Json::Array{left,right};
    image=raster.rasterize("z-order",1,group,options);pixel(*image,12,10,{255,0,0,255},0,"zPosition orders children while retaining source insertion ties");

    auto rounded=layer("rounded",32,32);rounded["backgroundColor"]=rgba(0,1,0);rounded["cornerRadius"]=8;rounded["masksToBounds"]=true;
    auto huge=shape("overflow",48,48);huge["position"]=Json::Array{-8,-8};rounded["children"]=Json::Array{huge};
    image=raster.rasterize("rounded",1,rounded,options);pixel(*image,.5,.5,{0,0,0,0},0,"Rounded bounds clip children at the corner");pixel(*image,16,16,{255,0,0,255},0,"Rounded bounds keep the center");
    auto masked=shape("masked");auto mask=shape("mask",16,32);mask["shape"]["fillColor"]=rgba(0,0,0,.5);masked["mask"]=mask;
    options.includeRootMask=true;image=raster.rasterize("mask",1,masked,options);
    pixel(*image,8,16,{255,0,0,128},1,"Filled shape mask preserves its alpha");pixel(*image,24,16,{0,0,0,0},0,"Filled shape mask clips outside its path");options.includeRootMask=false;

    auto line=shape("dash",32,16);line["shape"]["path"]=Json::Array{command("move",{xy(2,8)}),command("line",{xy(30,8)})};
    line["shape"]["fillColor"]=Json{};line["shape"]["strokeColor"]=rgba(1,1,1);line["shape"]["lineWidth"]=2;line["shape"]["lineDashPattern"]=Json::Array{4,4};
    image=raster.rasterize("dash",1,line,options);pixel(*image,3,8,{255,255,255,255},1,"Dash lengths use source point units");pixel(*image,8,8,{0,0,0,0},0,"Dash gap remains transparent");
    auto curve=shape("curves");curve["shape"]["path"]=Json::Array{command("move",{xy(0,16)}),command("quadratic",{xy(16,0),xy(32,16)}),command("cubic",{xy(32,32),xy(0,32),xy(0,16)}),command("close")};
    image=raster.rasterize("curve",1,curve,options);pixel(*image,16,18,{255,0,0,255},0,"Quadratic and cubic source segments fill a coherent path");
    auto border=layer("inside-border");border["borderColor"]=rgba(1,1,1);border["borderWidth"]=4;
    image=raster.rasterize("border",1,border,options);pixel(*image,-.5,16,{0,0,0,0},0,"CALayer border does not grow outside bounds");pixel(*image,1,16,{255,255,255,255},0,"CALayer border draws inside bounds");

    auto gradient=layer("gradient");gradient["kind"]="gradient";gradient["class"]="CAGradientLayer";
    gradient["gradient"]=Json::Object{{"colors",Json::Array{rgba(1,0,0),rgba(0,0,1)}},{"startPoint",Json::Array{0,.5}},{"endPoint",Json::Array{1,.5}},{"type","axial"}};
    image=raster.rasterize("gradient",1,gradient,options);pixel(*image,16,16,{124,0,131,255},3,"Axial gradient follows authored local endpoints");

    auto text=layer("caption",160,50);text["class"]="CATextLayer";text["kind"]="text";
    text["text"]=Json::Object{{"string","Endfield"},{"fontSize",24},{"foregroundColor",rgba(1,1,1)},
        {"font",Json::Object{{"familyName","Endfield Synthetic Missing Mac Font"},{"postScriptName",".AppleSystemUIFontMedium"},{"pointSize",24},{"ascender",25},{"descender",-6},{"leading",0}}},
        {"alignment","left"},{"wrapped",false},{"truncation","none"},{"runs",Json::Array{}}};
    image=raster.rasterize("text",1,text,options);
    check(image->complete()&&!image->fontSubstitutions.empty(),"Unavailable Mac font reports an explicit substitution without claiming matching typography");
    check(image->fontSubstitutions.front().selectedFamily=="HarmonyOS Sans"&&nonzeroAlpha(*image)>100,"Fallback uses the standard face and renders glyphs");
    before=raster.stats();for(unsigned i=0;i<120;++i)raster.rasterize("text",1,text,options);
    check(raster.stats().textLayoutsCreated==before.textLayoutsCreated&&raster.stats().rasterizations==before.rasterizations,"Repeated caption frames reuse both final pixels and retained text layout");
    auto mono=text;mono["text"]["font"]["familyName"]=".AppleSystemUIFontMonospaced";mono["text"]["font"]["postScriptName"]=".AppleSystemUIFontMonospaced-Semibold";mono["text"]["font"]["symbolicTraits"]=17410;
    const auto monoImage=raster.rasterize("source-monospace",1,mono,options);check(!monoImage->fontSubstitutions.empty()&&monoImage->fontSubstitutions.front().selectedFamily=="HarmonyOS Sans","Application default typography overrides source monospace UI text");
    auto proportional=text;proportional["text"]["font"]["familyName"]=".AppleSystemUIFont";proportional["text"]["font"]["postScriptName"]=".SFNS-Semibold";proportional["text"]["font"]["symbolicTraits"]=2;
    const auto proportionalImage=raster.rasterize("source-proportional",1,proportional,options);check(!proportionalImage->fontSubstitutions.empty()&&proportionalImage->fontSubstitutions.front().selectedFamily=="HarmonyOS Sans","Proportional source is not inferred as monospace from clock usage");
    auto demi=proportional;demi["text"]["font"]["postScriptName"]=".AppleSystemUIFontDemi";
    const auto demiImage=raster.rasterize("source-demi",1,demi,options);
    check(demiImage->straightRGBA==proportionalImage->straightRGBA,"Mac system Demi source face weighs as the semibold source face despite its bold symbolic trait");
    auto bold=proportional;bold["text"]["font"]["postScriptName"]=".SFNS-Bold";
    const auto boldImage=raster.rasterize("source-bold",1,bold,options);
    check(boldImage->straightRGBA==demiImage->straightRGBA,"System semibold renders HarmonyOS Bold like true bold (HUDFontWeight: .semibold renders Bold)");
    auto medium=proportional;medium["text"]["font"]["postScriptName"]=".SFNS-Medium";medium["text"]["font"]["symbolicTraits"]=0;
    check(raster.rasterize("source-medium",1,medium,options)->straightRGBA!=boldImage->straightRGBA,"Medium stays distinct from Bold");
    auto transparent=text;transparent["text"]["runs"]=Json::Array{Json::Object{{"utf16Range",Json::Array{0,8}},{"attributes",Json::Object{{"NSColor",rgba(1,1,1,0)}}}}};
    image=raster.rasterize("transparent-text",1,transparent,options);check(nonzeroAlpha(*image)==0,"Transparent attributed run overrides the opaque layer foreground");
    auto badRange=text;badRange["text"]["string"]="A\xF0\x9F\x8E\xAE";badRange["text"]["runs"]=Json::Array{Json::Object{{"utf16Range",Json::Array{0,4}},{"attributes",Json::Object{}}}};
    rejects([&]{raster.rasterize("bad-run",1,badRange,options);},"Run ranges validate UTF-16 length rather than UTF-8 byte count");
    auto effects=text;effects["text"]["runs"]=Json::Array{Json::Object{{"utf16Range",Json::Array{0,8}},{"attributes",Json::Object{{"NSBaselineOffset",2}}}}};
    image=raster.rasterize("text-effects",1,effects,options);check(issueContains(*image,"NSBaselineOffset"),"Unimplemented baseline offsets are explicit");
    child["transform"]=matrix(0,0,.02);root["children"]=Json::Array{child};image=raster.rasterize("projective-child",1,root,options);
    check(!image->complete()&&issueContains(*image,"projective child"),"Child perspective is not silently flattened");
    auto flipped=layer("flipped");flipped["geometryFlipped"]=true;
    image=raster.rasterize("flipped",1,flipped,options);check(issueContains(*image,"flipped local layer geometry"),"Unimplemented geometry flipping is explicit and does not silently flip content too");
    flipped["geometryFlipped"]=false;flipped["contentsAreFlipped"]=false;
    image=raster.rasterize("flipped",2,flipped,options);check(issueContains(*image,"unflipped Core Animation content"),"Non-source content orientation is explicit");

    TemporaryAssets assets;options.assetRoot=assets.root;
    const std::array<unsigned char,76> png{137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82,0,0,0,2,0,0,0,2,8,6,0,0,0,114,182,13,36,0,0,0,19,73,68,65,84,120,156,99,248,207,192,240,31,12,129,52,8,52,0,0,73,73,9,120,40,160,219,119,0,0,0,0,73,69,78,68,174,66,96,130};
    {std::ofstream file(assets.root/"checker.png",std::ios::binary);file.write(reinterpret_cast<const char*>(png.data()),png.size());if(!file)throw std::runtime_error("Cannot write synthetic image");}
    auto bitmap=layer("intrinsic-checker",16,16);bitmap["magnificationFilter"]="nearest";
    bitmap["contents"]=Json::Object{{"asset","checker.png"},{"sha256","3a5917747bc40e588a2c9280e6a158590f4eac1d4c89b4381b613517013d0855"}};
    image=raster.rasterize("bitmap",1,bitmap,options);
    pixel(*image,4,4,{255,0,0,255},0,"Intrinsic image top-left is red");pixel(*image,12,4,{0,255,0,255},0,"Intrinsic image top-right is green");
    pixel(*image,4,12,{0,0,255,255},0,"Intrinsic image preserves top-left row orientation");pixel(*image,12,12,{255,255,255,128},1,"WIC premultiplied output is converted to straight RGBA once");
    before=raster.stats();raster.rasterize("bitmap",2,bitmap,options);check(raster.stats().imageDecodes==before.imageDecodes,"Changing a node revision retains verified intrinsic image decoding");
    bitmap["contents"]["asset"]="../checker.png";rejects([&]{raster.rasterize("bad-path",1,bitmap,options);},"Traversal is rejected even when its hash already exists in the image cache");
    bitmap["contents"]["asset"]="checker.png";bitmap["contents"]["sha256"]=std::string(64,'0');rejects([&]{raster.rasterize("bad-hash",1,bitmap,options);},"Intrinsic image hash mismatch is rejected");

    auto oversized=layer("oversized",10000,10000);rejects([&]{raster.rasterize("oversized",1,oversized,options);},"Local raster size is bounded before allocation");
    auto invalidOptions=options;invalidOptions.pixelsPerPoint=std::numeric_limits<double>::infinity();rejects([&]{raster.rasterize("scale",1,red,invalidOptions);},"Nonfinite pixel scale is rejected");
    check(raster.remove("text")&&!raster.remove("text"),"Explicit source removal releases its retained entry");
    raster.clear();check(raster.stats().entries==0&&raster.stats().resourceBytes==0&&raster.stats().decodedImages==0,"Explicit clear releases local rasters, text layouts and decoded images");
    LayerRasterOptions tiny;tiny.pixelsPerPoint=1;tiny.paddingPoints=0;
    // Crowded past three quarters of a shared bound (owners keeping the
    // artwork of modules switched away give it back then).
    for(std::size_t i=0;i<LayerRasterizer::maximumEntries;++i){
        if(i==LayerRasterizer::maximumEntries/4*3)check(!raster.crowded(),"Three quarters of the entries is not crowded yet");
        raster.rasterize("bounded."+std::to_string(i),1,layer("tiny",1,1),tiny);
        if(i==LayerRasterizer::maximumEntries/4*3)check(raster.crowded(),"Past three quarters of the entries the cache is crowded");}
    rejects([&]{raster.rasterize("one-too-many",1,layer("tiny",1,1),tiny);},"Retained source-ID count is bounded");
    for(std::size_t i=0;i<LayerRasterizer::maximumEntries/2;++i)(void)raster.remove("bounded."+std::to_string(i));
    check(!raster.crowded(),"Removed entries leave the crowd");
    raster.clear();
    // Held pixels: four 64 MiB layers hold the whole budget; three are not past three quarters.
    LayerRasterOptions wide;wide.pixelsPerPoint=1;wide.paddingPoints=0;
    for(unsigned i=0;i<3;++i)raster.rasterize("held."+std::to_string(i),1,layer("held",4096,4096),wide);
    check(!raster.crowded(),"Three quarters of the held pixel budget is not crowded yet");
    raster.rasterize("held.3",1,layer("held",4096,1),wide);
    check(raster.crowded(),"Held pixels past three quarters of the budget crowd the cache");
    raster.clear();
    // Typography descriptors: captions carrying a large description (about
    // 1 MiB each, short text) cross three quarters of the descriptor bound
    // while entries, pixels and text metadata stay far below theirs.
    {auto described=text;described["note"]=std::string(std::size_t(1)<<20,'x');
     const auto bound=LayerRasterizer::maximumTypographyDescriptorBytes/4*3;
     raster.rasterize("described.0",1,described,tiny);const auto each=raster.stats().typographyDescriptorBytes;
     check(each>(std::size_t(1)<<20)&&raster.stats().textMetadataBytes<1024,"A large caption description counts as typography");
     std::size_t n=1;for(;(n+1)*each<=bound;++n)raster.rasterize("described."+std::to_string(n),1,described,tiny);
     check(raster.stats().typographyDescriptorBytes<=bound&&!raster.crowded(),"Three quarters of the typography bound is not crowded yet");
     raster.rasterize("described."+std::to_string(n),1,described,tiny);
     check(raster.stats().typographyDescriptorBytes>bound&&raster.crowded(),"Typography descriptors past three quarters of their bound crowd the cache");
     raster.clear();}
    // Text metadata: painted caption leaves of 64 Ki UTF-16 units (the
    // longest text layout) keep 128 KiB of editor text each; their
    // descriptors stay below a quarter of the typography bound.
    {auto painted=text;painted["text"]["string"]=std::string(std::size_t(1)<<16,'x');
     const auto bound=LayerRasterizer::maximumTextMetadataBytes/4*3;
     raster.rasterize("painted.0",1,painted,tiny);const auto each=raster.stats().textMetadataBytes;
     check(each>=(std::size_t(1)<<17),"A painted caption leaf keeps its text metadata");
     std::size_t n=1;for(;(n+1)*each<=bound;++n)raster.rasterize("painted."+std::to_string(n),1,painted,tiny);
     check(raster.stats().textMetadataBytes<=bound&&!raster.crowded(),"Three quarters of the text metadata bound is not crowded yet");
     raster.rasterize("painted."+std::to_string(n),1,painted,tiny);
     check(raster.stats().textMetadataBytes>bound&&raster.stats().typographyDescriptorBytes<LayerRasterizer::maximumTypographyDescriptorBytes/4&&raster.crowded(),
         "Text metadata past three quarters of its bound crowds the cache");
     raster.clear();}
}

// LayerRasterOptions::textContentsScale (the design scene; HUDRenderScale.
// contentScale, LIB-97): a raster holding a shown text leaf paints at the
// leaf's contentsScale (capped at 4, never below pixelsPerPoint); without the
// option, or for other layers, contentsScale is ignored. A released image
// repaints at its own density.
void textDensity(){
    LayerRasterizer raster;LayerRasterOptions options;options.pixelsPerPoint=2;options.paddingPoints=1;
    auto label=layer("label",100,20);label["class"]="CATextLayer";label["kind"]="text";label["contentsScale"]=3;
    label["text"]=Json::Object{{"string","Endfield 设置 01"},{"fontSize",12},{"foregroundColor",rgba(1,1,1)},{"alignment","left"},{"wrapped",false},{"truncation","none"}};
    const auto plain=raster.rasterize("density.plain",1,label,options);
    check(plain->width==204&&plain->height==44,"Without the option a text leaf paints at pixelsPerPoint (its contentsScale is ignored)");
    options.textContentsScale=true;
    const auto before=raster.stats().rasterizations;
    const auto text=raster.rasterize("density.text",1,label,options,LayerRasterRetention::releasable);
    check(text->width==306&&text->height==66&&text->bounds.width==102&&text->bounds.height==22&&raster.stats().rasterizations==before+1,
        "A text leaf paints at its contentsScale: 1.5 x the pixels per side, the same bounds in points");
    check(raster.rasterize("density.text",1,label,options,LayerRasterRetention::releasable)==text&&raster.stats().rasterizations==before+1,"Unchanged content is a cache hit: no raster");
    auto plate=layer("plate",120,40);plate["backgroundColor"]=rgba(.2,.2,.2);label["position"]=Json::Array{10,10};plate["children"]=Json::Array{label};
    const auto mixed=raster.rasterize("density.mixed",1,plate,options);
    check(mixed->width==366&&mixed->height==126,"A raster compacting text with its plate paints whole at the text density");
    auto shape=plate;shape["children"]=Json::Array{};shape["contentsScale"]=3;
    check(raster.rasterize("density.shape",1,shape,options)->width==244,"Only text leaves raise the density");
    auto quiet=label;quiet["hidden"]=true;auto hidden=plate;hidden["children"]=Json::Array{quiet};
    check(raster.rasterize("density.hidden",1,hidden,options)->width==244,"A hidden text leaf does not raise it");
    auto capped=label;capped["contentsScale"]=9;capped["position"]=Json::Array{0,0};
    check(raster.rasterize("density.capped",1,capped,options)->width==408,"The text density is capped at 4");
    auto lower=label;lower["contentsScale"]=1;lower["position"]=Json::Array{0,0};
    check(raster.rasterize("density.lower",1,lower,options)->width==204,"A text scale below the raster's own keeps pixelsPerPoint");
    // A magnified surface (LayerRasterOptions::magnification, a Display > HUD
    // elements size): the cap is 4 x m, and pixelsPerPoint may reach it too.
    auto magnified=options;magnified.magnification=2;auto enlarged=label;enlarged["contentsScale"]=6;enlarged["position"]=Json::Array{0,0};
    check(raster.rasterize("density.magnified",1,enlarged,magnified)->width==612,"At magnification 2 a text leaf paints at its contentsScale 6");
    enlarged["contentsScale"]=12;check(raster.rasterize("density.magnifiedCap",1,enlarged,magnified)->width==816,"The magnified cap is 4 x 2");
    magnified.pixelsPerPoint=6;magnified.textContentsScale=false;
    check(raster.rasterize("density.magnifiedPlate",1,plate,magnified)->width==732,"A magnified surface may paint above 4 pixels per point");
    bool refused=false;try{magnified.magnification=1;(void)raster.rasterize("density.unmagnified",1,plate,magnified);}catch(const std::exception&){refused=true;}
    check(refused,"Without a magnification pixelsPerPoint stays at most 4");
    const auto painted=text->straightRGBA;check(nonzeroAlpha(*text)>50,"The dense label paints its glyphs");
    check(raster.releasePixels("density.text",text),"The dense raster gives its pixels back");
    std::vector<std::uint8_t> again;raster.repaint(*text,again);check(again==painted,"It repaints byte for byte at its own density");
}
// Crowd relief (LayerRasterizer::relieve) over fake pages: each holds its
// own entries (side x side points each; `released`: their pixels given back
// to the GPU, as a design page's after upload) and gives them back when
// parked. A page is stamped when it is left after it was shown. `outside`:
// it also holds artwork outside the cache (parts the owner draws, GPU
// textures), held until it parks.
struct FakePage final:LayerRasterTenant{
    LayerRasterizer&raster;std::vector<std::string> ids;bool showing{},refuses{},outside{};
    mutable unsigned asked{};unsigned parks{};std::vector<const FakePage*>*order{};
    FakePage(LayerRasterizer&r,const char*name,std::size_t entries,std::vector<const FakePage*>&o,unsigned side=1,bool released=false):raster(r),order(&o){
        LayerRasterOptions tiny;tiny.pixelsPerPoint=1;tiny.paddingPoints=0;
        for(std::size_t n=0;n<entries;++n){ids.push_back(std::string(name)+"."+std::to_string(n));
            if(!released){raster.rasterize(ids.back(),1,layer("tiny",side,side),tiny);continue;}
            const auto image=raster.rasterize(ids.back(),1,layer("tiny",side,side),tiny,LayerRasterRetention::releasable);
            check(raster.releasePixels(ids.back(),image),"A fake page's pixels go to the GPU");}
        raster.enlist(*this);}
    ~FakePage(){raster.withdraw(*this);}
    State tenancy()const noexcept override{++asked;return showing?State::shown:ids.empty()&&!outside?State::empty:State::held;}
    bool park(Renderer&)noexcept override{++parks;if(refuses||(ids.empty()&&!outside))return false;order->push_back(this);for(const auto&id:ids)(void)raster.remove(id);ids.clear();outside=false;return true;}
    void show(){showing=true;}
    void leave(){showing=false;raster.left(*this);}
};
void crowdRelief(){
    LayerRasterizer raster;Renderer renderer;
    LayerRasterOptions tiny;tiny.pixelsPerPoint=1;tiny.paddingPoints=0;
    const auto line=LayerRasterizer::maximumEntries/4*3,low=LayerRasterizer::maximumEntries/8*5;
    std::vector<const FakePage*> order;
    FakePage a(raster,"a",280,order),b(raster,"b",280,order),c(raster,"c",560,order),d(raster,"d",10,order),shown(raster,"s",10,order),refused(raster,"r",80,order);
    // Shown in the order refused, a, b, c, d, shown: d is the module left last.
    for(auto*p:{&refused,&a,&b,&c,&d,&shown}){p->show();if(p!=&shown)p->leave();}
    refused.refuses=true;
    check(raster.relieve(renderer)==0&&a.asked+b.asked+c.asked+d.asked+shown.asked+refused.asked==0,"With room, the relief asks no page (counters only)");
    std::size_t n=0;std::vector<std::string> crowd;
    const auto fill=[&]{while(raster.stats().entries<=line){crowd.push_back("crowd."+std::to_string(n++));raster.rasterize(crowd.back(),1,layer("tiny",1,1),tiny);}};
    fill();
    check(raster.crowded()&&raster.relieve(renderer)==2,"Crowded, two pages park");
    check(refused.parks==1&&order.size()==2&&order[0]==&a&&order[1]==&b,"Least recently shown first; a refused page is tried once and passed over");
    check(!c.ids.empty()&&!d.ids.empty()&&!shown.ids.empty()&&raster.stats().entries<=low,"The parks stop at five eighths: newer pages keep theirs");
    fill();
    check(raster.relieve(renderer)==1&&order.size()==3&&order[2]==&c&&a.parks==1&&b.parks==1&&refused.parks==2,"Crowded again, the next oldest parks; parked pages are not parked again");
    fill();
    const auto parks=a.parks+b.parks+c.parks+d.parks+shown.parks;
    check(raster.relieve(renderer)==0&&raster.crowded()&&a.parks+b.parks+c.parks+d.parks+shown.parks==parks&&!d.ids.empty()&&!shown.ids.empty(),
        "Nothing to park: the page left last and the shown page stay, the parked ones are not asked to park");
    // d shown and `shown` left: `shown` is now the page left last, d may park later.
    d.show();shown.leave();
    check(raster.relieve(renderer)==0&&!shown.ids.empty()&&!d.ids.empty(),"The page left last changes with each showing");
    refused.refuses=false;
    check(raster.relieve(renderer)==1&&refused.ids.empty()&&!shown.ids.empty(),"A page that refused parks once it can");
    FakePage gone(raster,"gone",10,order);raster.withdraw(gone);fill();
    check(raster.crowded()&&raster.relieve(renderer)==0&&gone.asked==0&&gone.parks==0&&!gone.ids.empty(),"A withdrawn page is never asked");
    // Near the hard bounds the page left last (`shown`, the only one still
    // holding artwork) parks too, so the shown page's next rasters fit.
    const auto fillPast=[&](std::size_t mark){while(raster.stats().entries<=mark){crowd.push_back("crowd."+std::to_string(n++));raster.rasterize(crowd.back(),1,layer("tiny",1,1),tiny);}};
    fillPast(LayerRasterizer::maximumEntries/16*13);
    check(raster.relieve(renderer)==0&&!shown.ids.empty()&&shown.parks==0,"Past thirteen sixteenths the page left last still stays");
    fillPast(LayerRasterizer::maximumEntries/8*7);
    check(raster.relieve(renderer)==1&&shown.ids.empty()&&shown.parks==1&&!d.ids.empty()&&d.parks==0,"Past seven eighths the page left last parks too; the shown page stays");
    check(raster.relieve(renderer)==0&&shown.parks==1&&d.parks==0,"Nothing left at all: nothing parks again");
    for(const auto&id:crowd)(void)raster.remove(id);
}
// A crowd the pages hold next to nothing of: held pixels past the bounds
// that no page holds (renderer resources, intrinsic images, editors). At or
// below seven eighths a park that gives back under a sixty-fourth of the
// held pixels and nothing of any other bound that is over ends the pass;
// any decrease of entries, text metadata or typography descriptors counts,
// as does a sixty-fourth of the held pixels. Past seven eighths one page
// giving nothing back does not stop the others (an older page whose pixels
// went to the GPU next to a newer one holding its own).
void crowdFutility(){
    LayerRasterOptions wide;wide.pixelsPerPoint=1;wide.paddingPoints=0;
    {
        // The older away page's pixels went to the GPU (it holds no held
        // bytes); a newer one holds its own. Past seven eighths the older
        // park frees nothing that is over, and the newer page still parks.
        LayerRasterizer raster;Renderer renderer;std::vector<const FakePage*> order;
        FakePage gpu(raster,"gpu",4,order,64,true),cpu(raster,"cpu",1,order,2048),last(raster,"last",4,order,64,true),shown(raster,"s",4,order,64,true);
        for(auto*p:{&gpu,&cpu,&last,&shown}){p->show();if(p!=&shown)p->leave();}
        // 3 x 64 MiB + 4096 x 1025 x 4 others, + 2048 x 2048 x 4 of `cpu`:
        // just past seven eighths; without `cpu` under it.
        for(unsigned i=0;i<3;++i)raster.rasterize("held."+std::to_string(i),1,layer("held",4096,4096),wide);
        raster.rasterize("held.3",1,layer("held",4096,1025),wide);
        check(raster.crowded()&&!cpu.ids.empty(),"Held pixels past seven eighths, a newer page holding some of them");
        check(raster.relieve(renderer)==2&&order.size()==2&&order[0]==&gpu&&order[1]==&cpu&&cpu.ids.empty()&&last.parks==0&&!last.ids.empty(),
            "Past seven eighths a page that frees nothing does not stop the pass: the newer page holding the pixels parks; the page left last stays once under seven eighths");
    }
    {
        LayerRasterizer raster;Renderer renderer;std::vector<const FakePage*> order;
        // 80 entries each, their pixels given to the GPU.
        FakePage p1(raster,"p1",80,order,64,true),p2(raster,"p2",80,order,64,true),p3(raster,"p3",80,order,64,true),p4(raster,"p4",80,order,64,true),p5(raster,"p5",80,order,64,true),shown(raster,"s",80,order,64,true);
        for(auto*p:{&p1,&p2,&p3,&p4,&p5,&shown}){p->show();if(p!=&shown)p->leave();}
        // 3 x 64 MiB + 4096 x 257 x 4: past three quarters of the held pixel
        // budget, under seven eighths.
        for(unsigned i=0;i<3;++i)raster.rasterize("held."+std::to_string(i),1,layer("held",4096,4096),wide);
        raster.rasterize("held.3",1,layer("held",4096,257),wide);
        check(raster.crowded()&&raster.stats().entries<LayerRasterizer::maximumEntries/8*5,"Held pixels past three quarters crowd the cache; the pages' entries are few");
        check(raster.relieve(renderer)==1&&order.size()==1&&order[0]==&p1&&p2.parks+p3.parks+p4.parks+p5.parks+shown.parks==0,
            "Parks that lower no bound that is over: one page is tried, then the pass stops");
        const auto asked=p2.asked;
        check(raster.relieve(renderer)==0&&p2.parks+p3.parks+p4.parks+p5.parks==0&&p2.asked==asked,"Nothing changed since: no page is asked or parked again");
        // Cycling the modules while the same bound is over: each page is
        // left in turn, and none is asked or parked (each park would free
        // nothing and rebuild the next page opened).
        {
            const auto askedAll=p2.asked+p3.asked+p4.asked+p5.asked+shown.asked;std::size_t parked{};
            for(unsigned round=0;round<2;++round)for(auto*p:{&p2,&p3,&p4,&p5,&shown}){p->show();parked+=raster.relieve(renderer);p->leave();parked+=raster.relieve(renderer);}
            check(parked==0&&order.size()==1&&p2.asked+p3.asked+p4.asked+p5.asked+shown.asked==askedAll,
                "Pages left while the same bound stays over: what was learnt holds, no page is asked or parked");
        }
        // Another bound passes five eighths (entries, which every park
        // lowers): the pages are tried again; once only the held pixels are
        // over, the next park that frees nothing ends the pass.
        {
            std::vector<std::string> many;
            while(raster.stats().entries<=LayerRasterizer::maximumEntries/8*5){many.push_back("many."+std::to_string(many.size()));raster.rasterize(many.back(),1,layer("tiny",1,1),wide);}
            check(raster.relieve(renderer)==2&&order.size()==3&&order[1]==&p2&&order[2]==&p3&&p4.parks+p5.parks+shown.parks==0,
                "Another bound over: the oldest page parks (lowering it), the next frees nothing and the pass stops");
            for(const auto&id:many)(void)raster.remove(id);
            check(raster.relieve(renderer)==0&&p4.parks+p5.parks+shown.parks==0,"Only the held pixels over again: no page is tried");
        }
        // Dipping to three quarters (not crowded) without falling to five
        // eighths keeps what was learnt: crowded again, no page is tried
        // (each crossing would otherwise park a page for nothing).
        {
            const auto asked4=p4.asked;
            check(raster.remove("held.3")&&!raster.crowded()&&raster.relieve(renderer)==0,"At three quarters nothing parks");
            raster.rasterize("held.3",1,layer("held",4096,257),wide);
            check(raster.relieve(renderer)==0&&order.size()==3&&p4.parks+p5.parks+shown.parks==0&&p4.asked==asked4,
                "Back past three quarters without falling to five eighths: what was learnt holds, no page is tried");
        }
        // Room at five eighths clears what was learnt: crowded again, one
        // page is tried.
        check(raster.remove("held.0")&&raster.relieve(renderer)==0,"At five eighths nothing parks");
        raster.rasterize("held.0",1,layer("held",4096,4096),wide);
        check(raster.relieve(renderer)==1&&order.size()==4&&order[3]==&p4&&p5.parks+shown.parks==0,"Crowded again after falling to five eighths, one page is tried again");
        // Past seven eighths what was learnt does not hold the relief back:
        // the older page and the page left last are tried as well.
        check(raster.relieve(renderer)==0&&p5.parks+shown.parks==0,"Still under seven eighths: nothing is tried again");
        raster.rasterize("held.4",1,layer("held",4096,1792),wide);
        check(raster.relieve(renderer)==2&&order.size()==6&&order[4]==&p5&&order[5]==&shown,
            "Past seven eighths, parks that gave nothing back before do not stop the older page or the page left last");
    }
    {
        // The pages hold the pixels that are over: every park lowers them,
        // and the pages park down to five eighths as before.
        LayerRasterizer raster;Renderer renderer;std::vector<const FakePage*> order;
        FakePage q1(raster,"q1",1,order,2048),q2(raster,"q2",1,order,2048),q3(raster,"q3",1,order,2048),q4(raster,"q4",1,order,2048);
        for(auto*p:{&q1,&q2,&q3,&q4}){p->show();p->leave();}
        for(unsigned i=0;i<2;++i)raster.rasterize("held."+std::to_string(i),1,layer("held",4096,4096),wide);
        raster.rasterize("held.tiny",1,layer("held",1,1),wide);
        check(raster.crowded(),"The pages' held pixels crowd the cache");
        check(raster.relieve(renderer)==3&&order.size()==3&&order[0]==&q1&&order[1]==&q2&&order[2]==&q3&&q4.parks==0&&!q4.ids.empty(),
            "Parks that lower the bound that is over go on down to five eighths; the page left last stays");
    }
    {
        // Pages that keep a few KiB of their own pixels held (a design page's
        // scroll bar: small surfaces whose description outweighs them keep no
        // recipe) under a crowd of held pixels they hold next to nothing of:
        // the first park gives back a few KiB and ends the pass, and cycling
        // the modules after it parks nothing.
        LayerRasterizer raster;Renderer renderer;std::vector<const FakePage*> order;
        FakePage k1(raster,"k1",4,order,16),k2(raster,"k2",4,order,16),k3(raster,"k3",4,order,16),k4(raster,"k4",4,order,16),shown(raster,"s",4,order,16);
        for(auto*p:{&k1,&k2,&k3,&k4,&shown}){p->show();if(p!=&shown)p->leave();}
        for(unsigned i=0;i<3;++i)raster.rasterize("held."+std::to_string(i),1,layer("held",4096,4096),wide);
        raster.rasterize("held.3",1,layer("held",4096,257),wide);
        check(raster.crowded()&&!k2.ids.empty(),"Held pixels past three quarters crowd the cache; each page holds 4 KiB of them");
        check(raster.relieve(renderer)==1&&order.size()==1&&order[0]==&k1&&k2.parks+k3.parks+k4.parks+shown.parks==0,
            "Parks that give back a few KiB of the held pixels over: one page is tried, then the pass stops");
        std::size_t parked{};
        for(unsigned round=0;round<2;++round)for(auto*p:{&k2,&k3,&k4,&shown}){p->show();parked+=raster.relieve(renderer);p->leave();parked+=raster.relieve(renderer);}
        check(parked==0&&order.size()==1,"Cycling the modules over that crowd parks nothing");
    }
    {
        // What was learnt of a bound that falls back to five eighths is
        // forgotten: passing again it is newly over, and the pages are tried.
        LayerRasterizer raster;Renderer renderer;std::vector<const FakePage*> order;
        // `thin` holds artwork outside the cache only: its park gives back
        // nothing of either bound.
        FakePage thin(raster,"thin",0,order),big(raster,"big",80,order,64,true),last(raster,"last",4,order,64,true),shown(raster,"s",4,order,64,true);
        thin.outside=true;
        for(auto*p:{&thin,&big,&last,&shown}){p->show();if(p!=&shown)p->leave();}
        for(unsigned i=0;i<3;++i)raster.rasterize("held."+std::to_string(i),1,layer("held",4096,4096),wide);
        raster.rasterize("held.3",1,layer("held",4096,257),wide);
        std::vector<std::string> many;
        const auto pastEntries=[&]{while(raster.stats().entries<=LayerRasterizer::maximumEntries/8*5){many.push_back("many."+std::to_string(many.size()));raster.rasterize(many.back(),1,layer("tiny",1,1),wide);}};
        pastEntries();
        check(raster.crowded()&&raster.relieve(renderer)==1&&order.size()==1&&order[0]==&thin&&big.parks==0,
            "Held pixels and entries over, the oldest page gives back nothing of either: the pass stops");
        for(const auto&id:many)(void)raster.remove(id);
        many.clear();
        check(raster.relieve(renderer)==0&&big.parks==0,"The entries fall to five eighths, the held pixels stay over: no page is tried");
        pastEntries();
        check(raster.relieve(renderer)==1&&order.size()==2&&order[1]==&big&&big.ids.empty()&&last.parks==0,
            "The entries pass five eighths again: newly over, the pages are tried and the page holding them parks");
        for(const auto&id:many)(void)raster.remove(id);
    }
}
// An entries crowd the pages hold, the oldest away page holding only a few
// entries (fewer than a sixty-fourth of the bound) and newer ones many. A
// park gives back all of a page's entries, so the few count as relief: the
// newer pages park after it, the oldest first, down to five eighths
// (crowded again, the next oldest parks).
void crowdFewEntries(){
    LayerRasterizer raster;Renderer renderer;std::vector<const FakePage*> order;
    LayerRasterOptions tiny;tiny.pixelsPerPoint=1;tiny.paddingPoints=0;
    FakePage few(raster,"few",8,order),big1(raster,"big1",400,order),big2(raster,"big2",400,order),big3(raster,"big3",400,order),last(raster,"last",10,order),shown(raster,"s",10,order);
    for(auto*p:{&few,&big1,&big2,&big3,&last,&shown}){p->show();if(p!=&shown)p->leave();}
    std::size_t n=0;std::vector<std::string> crowd;
    const auto fill=[&]{while(raster.stats().entries<=LayerRasterizer::maximumEntries/4*3){crowd.push_back("crowd."+std::to_string(n++));raster.rasterize(crowd.back(),1,layer("tiny",1,1),tiny);}};
    fill();
    check(raster.crowded()&&raster.stats().entries<=LayerRasterizer::maximumEntries/8*7,"Entries past three quarters crowd the cache, under seven eighths");
    check(raster.relieve(renderer)==3&&order.size()==3&&order[0]==&few&&order[1]==&big1&&order[2]==&big2,
        "The oldest page's few entries count as relief: the newer pages park after it, the oldest first");
    check(raster.stats().entries<=LayerRasterizer::maximumEntries/8*5&&!raster.crowded()&&!big3.ids.empty()&&last.parks==0&&!last.ids.empty(),
        "The parks stop at five eighths: the next page and the page left last keep theirs");
    fill();
    check(raster.relieve(renderer)==1&&order.size()==4&&order[3]==&big3&&last.parks==0,"Crowded again, the next oldest page parks");
    for(const auto&id:crowd)(void)raster.remove(id);
}
}
int main(){
    const auto status=CoInitializeEx(nullptr,COINIT_APARTMENTTHREADED);
    if(FAILED(status)){std::cerr<<"Cannot initialize fixture COM: "<<status<<'\n';return 1;}
    int result=0;try{run();memoryImages();releasable();textDensity();crowdRelief();crowdFutility();crowdFewEntries();std::cout<<"PASS "<<checks<<" local layer raster checks (owned WIC bitmaps, no window/capture)\n";}
    catch(const std::exception& error){std::cerr<<"FAIL after "<<checks<<" checks: "<<error.what()<<'\n';result=1;}
    CoUninitialize();return result;
}
