#include "native/now_playing_image.hpp"
#include "modules/artwork_scaling.hpp"
#include "modules/now_playing_model.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdlib>
#include <optional>
#include <stdexcept>
#include <thread>
namespace endfield::native {
namespace {
bool bounded(const NotesImageFrame&i){return i.width&&i.height&&i.width<=modules::nowPlayingMaximumCoverPixels&&i.height<=modules::nowPlayingMaximumCoverPixels&&i.straightRGBA.size()==std::size_t(i.width)*i.height*4;}
bool valid(const NowPlayingImageResult&r){if(!r.image)return r.failure!=NowPlayingImageFailure::none&&!r.backdrop;return r.failure==NowPlayingImageFailure::none&&bounded(*r.image)&&(!r.backdrop||bounded(*r.backdrop));}
// The source's upright size, or the image's for a result that names none.
std::pair<unsigned,unsigned>native(const NowPlayingImageResult&r){if(r.nativeWidth&&r.nativeHeight)return {r.nativeWidth,r.nativeHeight};return r.image?std::pair{r.image->width,r.image->height}:std::pair{0u,0u};}
std::shared_ptr<const NotesImageFrame>frame(const modules::ProfileImage&image){
 const auto straight=modules::profileStraight(image);auto out=std::make_shared<NotesImageFrame>();out->width=straight.width;out->height=straight.height;out->straightRGBA=straight.rgba;return out;}
}
std::shared_ptr<const NotesImageFrame>nowPlayingTrimmedLetterbox(std::shared_ptr<const NotesImageFrame>image){
 if(!image)return image;const unsigned width=image->width,height=image->height;
 if(!(width>height)||width>modules::nowPlayingMaximumCoverPixels||image->straightRGBA.size()!=std::size_t(width)*height*4)return image;
 const auto&p=image->straightRGBA;
 // The Mac reads the picture drawn into a premultiplied context.
 const auto dark=[&](unsigned row){for(unsigned x=0;x<width;++x){const auto*c=&p[(std::size_t(row)*width+x)*4];const unsigned a=c[3];if(a<250)return false;
  for(unsigned k=0;k<3;++k)if(std::lround(c[k]*a/255.)>24)return false;}return true;};
 unsigned top{},bottom{};
 while(top<height/2&&dark(top))++top;
 while(bottom<height/2&&dark(height-1-bottom))++bottom;
 const long kept=long(height)-long(top)-long(bottom);
 if(top<2||bottom<2||std::abs(long(top)-long(bottom))>long(std::max(2u,height/40))||kept<=0)return image;
 const double ratio=double(width)/double(kept);if(ratio<1.70||ratio>1.86)return image;
 auto out=std::make_shared<NotesImageFrame>();out->width=width;out->height=unsigned(kept);
 const auto begin=p.begin()+static_cast<std::ptrdiff_t>(std::size_t(top)*width*4);out->straightRGBA.assign(begin,begin+static_cast<std::ptrdiff_t>(std::size_t(kept)*width*4));
 return out;
}
NowPlayingImageResult nowPlayingSmallCover(std::shared_ptr<const NotesImageFrame>image,unsigned nativeWidth,unsigned nativeHeight,modules::NowPlayingCoverSlot slot){
 NowPlayingImageResult out{image,NowPlayingImageFailure::none,0,nullptr,nativeWidth,nativeHeight};
 if(!image||!image->width||!image->height||image->straightRGBA.size()!=std::size_t(image->width)*image->height*4)return out;
 auto drawn=slot;drawn.fills=false;
 const auto plan=modules::nowPlayingCoverLayout(nativeWidth,nativeHeight,drawn);
 if(!plan.isSmall)return out;
 if(slot.fills)try{
  const auto trimmed=nowPlayingTrimmedLetterbox(image);
  const modules::ProfileImage picture{trimmed->width,trimmed->height,trimmed->straightRGBA,false};
  const double w=picture.width,h=picture.height,square=std::min(w,h);
  out.image=frame(modules::artworkScaled(picture,1,{(w-square)/2,(h-square)/2,square,square},double(slot.layout)/square,modules::ArtworkEdges::clamped));
  return out;
 }catch(const std::exception&){return {{},NowPlayingImageFailure::decode};}
 try{
  const auto trimmed=nowPlayingTrimmedLetterbox(image);
  const modules::ProfileImage picture{trimmed->width,trimmed->height,trimmed->straightRGBA,false};
  const double w=picture.width,h=picture.height,factor=double(plan.side)/std::max(w,h),square=std::min(w,h);
  // HUDPortraitArtwork.scaledImage: one factor on both axes, max(1, round(region x factor)) per side.
  auto foreground=factor>1?frame(modules::artworkScaled(picture,1,{0,0,w,h},factor,modules::ArtworkEdges::clamped)):trimmed;
  const double scale=double(modules::nowPlayingCoverBackdropPixels)/square;
  const auto finish=modules::artworkBlurAndExposure(modules::nowPlayingCoverBackdropBlur,modules::nowPlayingCoverBackdropExposure);
  auto backdrop=frame(modules::artworkScaled(picture,1,{(w-square)/2,(h-square)/2,square,square},scale,modules::ArtworkEdges::clamped,&finish));
  out.image=std::move(foreground);out.backdrop=std::move(backdrop);
 }catch(const std::exception&){out.image=image;out.backdrop.reset();}
 return out;
}
struct NativeNowPlayingArtwork::Impl:std::enable_shared_from_this<Impl>{
 // `pixels`: the decode size this entry stands for.
 struct Entry{std::weak_ptr<const std::vector<std::uint8_t>>bytes;NowPlayingImageResult value;modules::NowPlayingCoverSlot pixels{};};
 app::UtilityExecutor&queue;std::function<void()>changed;SizedDecoder decode;app::UtilityExecutor::Route route;const std::thread::id owner=std::this_thread::get_id();
 Bytes desired;std::array<Entry,2>cache;NowPlayingImageResult value{{},NowPlayingImageFailure::unavailable};Stats counts;std::uint64_t generation{},published{};bool alive{true},inFlight{},pending{};
 modules::NowPlayingCoverSlot pixels{};
 Impl(app::UtilityExecutor&q,std::function<void()>c,SizedDecoder d):queue(q),changed(std::move(c)),decode(std::move(d)),route(q.makeRoute()){if(!changed||!decode)throw std::invalid_argument("Now Playing artwork needs decoder and owner invalidation");}
 void check()const{if(std::this_thread::get_id()!=owner)throw std::logic_error("Now Playing artwork belongs to its owner thread");}
 void notify(){auto callback=changed;if(alive&&callback)callback();}
 // NowPlayingArtworkLoader.fits: no cover, the same slot, or a new decode
 // would draw it the same (a cover at its own size within both slots, a
 // small one at the same enlarged side).
 bool fits(const Entry&e)const noexcept{if(!e.value.image||e.pixels==pixels)return true;const auto[w,h]=native(e.value);return modules::nowPlayingCoverLayout(w,h,e.pixels)==modules::nowPlayingCoverLayout(w,h,pixels);}
 bool submit(){check();if(!alive||inFlight||!pending||!desired)return false;const auto bytes=desired;const auto token=generation;const auto size=pixels;const auto weak=weak_from_this();auto result=std::make_shared<NowPlayingImageResult>();const auto decoder=decode;
  const bool accepted=queue.submit(route,[result,decoder,bytes,size]{*result=decoder(*bytes,size);if(!valid(*result))*result={{},NowPlayingImageFailure::decode};},[weak,result,bytes,token,size](std::exception_ptr error){if(auto self=weak.lock()){self->inFlight=false;++self->counts.decoded;if(error)*result={{},NowPlayingImageFailure::decode};
    // Two bounded immutable thumbnails/negative entries; encoded buffers are
    // weak keys, so retiring a provider does not retain up to16MiB of payloads.
    if(self->alive&&token==self->generation&&self->desired==bytes){
     // A failed decode for a new size keeps the cover already shown (finish, :173-189).
     if(!result->image&&self->value.image)*result=self->value;
     self->cache[1]=std::move(self->cache[0]);self->cache[0]={bytes,*result,size};
     if(self->value.image!=result->image||self->value.failure!=result->failure){self->value=*result;++self->published;self->notify();}
    }else ++self->counts.discarded;
    if(self->alive)self->submit();
  }});if(!accepted){++counts.backpressure;return false;}inFlight=true;pending=false;++counts.submitted;return true;
 }
};
NativeNowPlayingArtwork::NativeNowPlayingArtwork(app::UtilityExecutor&q,std::function<void()>c,Decoder d)
 :NativeNowPlayingArtwork(q,std::move(c),d?SizedDecoder([d=std::move(d)](std::span<const std::uint8_t>b,modules::NowPlayingCoverSlot){return d(b);}):SizedDecoder{}){}
NativeNowPlayingArtwork::NativeNowPlayingArtwork(app::UtilityExecutor&q,std::function<void()>c,SizedDecoder d):impl_(std::make_shared<Impl>(q,std::move(c),std::move(d))){}
NativeNowPlayingArtwork::~NativeNowPlayingArtwork(){auto i=impl_;i->check();i->alive=false;i->changed={};i->desired.reset();i->pending=false;i->queue.invalidate(i->route);}
bool NativeNowPlayingArtwork::request(Bytes bytes){auto i=impl_;i->check();if(bytes&&bytes->empty())bytes.reset();if(i->desired==bytes)return false;++i->generation;i->desired=std::move(bytes);i->pending=false;i->value={{},NowPlayingImageFailure::unavailable};++i->published;
 if(!i->desired)return true;if(i->desired->size()>modules::nowPlayingMaximumEmbeddedArtworkBytes){i->value.failure=NowPlayingImageFailure::invalidPayload;return true;}
 for(std::size_t n=0;n<i->cache.size();++n)if(i->cache[n].bytes.lock()==i->desired&&i->fits(i->cache[n])){i->value=i->cache[n].value;if(n)std::swap(i->cache[0],i->cache[n]);++i->counts.cacheHits;return true;}
 i->pending=true;i->submit();return true;
}
bool NativeNowPlayingArtwork::setPixelSize(modules::NowPlayingCoverSlot value){auto i=impl_;i->check();
 for(auto*side:{&value.layout,&value.decode})*side=std::clamp(*side,modules::nowPlayingMinimumCoverPixels,modules::nowPlayingMaximumCoverPixels);if(value==i->pixels)return false;i->pixels=value;
 for(auto&e:i->cache)if(!i->fits(e)&&e.value.image!=i->value.image)e={};
 if(!i->desired||i->value.failure==NowPlayingImageFailure::invalidPayload)return false;
 const auto current=std::find_if(i->cache.begin(),i->cache.end(),[&](const auto&e){return e.bytes.lock()==i->desired&&e.value.image==i->value.image;});
 if(current!=i->cache.end()&&i->fits(*current))return false;
 // The shown cover stays until the re-decode for the new size is ready.
 ++i->generation;i->pending=true;i->submit();return true;
}
modules::NowPlayingCoverSlot NativeNowPlayingArtwork::pixelSize()const noexcept{return impl_->pixels;}
void NativeNowPlayingArtwork::cancel(){auto i=impl_;i->check();++i->generation;i->desired.reset();i->pending=false;i->value={{},NowPlayingImageFailure::unavailable};++i->published;}
bool NativeNowPlayingArtwork::submitPending(){return impl_->submit();}
void NativeNowPlayingArtwork::trim(const std::shared_ptr<const NotesImageFrame>&keep){auto i=impl_;i->check();for(auto&e:i->cache)if(e.value.image&&e.value.image!=keep)e={};if(i->value.image&&i->value.image!=keep)i->value={{},NowPlayingImageFailure::unavailable};}
const NowPlayingImageResult&NativeNowPlayingArtwork::result()const{impl_->check();return impl_->value;}
std::uint64_t NativeNowPlayingArtwork::revision()const noexcept{return impl_->published;}
NativeNowPlayingArtwork::Stats NativeNowPlayingArtwork::stats()const{impl_->check();auto s=impl_->counts;s.inFlight=impl_->inFlight;s.pending=impl_->pending;
 const NotesImageFrame*seen[6]{};std::size_t count{};const auto add=[&](const std::shared_ptr<const NotesImageFrame>&f){if(!f)return;for(std::size_t k=0;k<count;++k)if(seen[k]==f.get())return;seen[count++]=f.get();s.residentBytes+=f->straightRGBA.size();};
 add(impl_->value.image);add(impl_->value.backdrop);for(const auto&e:impl_->cache){add(e.value.image);add(e.value.backdrop);}return s;}
}
#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <wincodec.h>
#include <propidl.h>
#include <wrl/client.h>
#include "native/wic_orientation.hpp"
namespace endfield::native {namespace {
using Microsoft::WRL::ComPtr;
struct Error{NowPlayingImageFailure kind;HRESULT code;};
void checked(HRESULT hr){if(FAILED(hr))throw Error{NowPlayingImageFailure::decode,hr};}
struct Apartment{HRESULT hr=CoInitializeEx(nullptr,COINIT_MULTITHREADED);Apartment(){if(FAILED(hr)&&hr!=RPC_E_CHANGED_MODE)checked(hr);}~Apartment(){if(SUCCEEDED(hr))CoUninitialize();}};
// ImageIO honors embedded orientation even where a WIC codec omits its
// metadata query block (notably PNG eXIf). Inspect only bounded original bytes.
unsigned tiffOrientation(std::span<const std::uint8_t>b){if(b.size()<8)return 0;const bool little=b[0]=='I'&&b[1]=='I',big=b[0]=='M'&&b[1]=='M';if(!little&&!big)return 0;
 auto u16=[&](std::size_t p){return little?unsigned(b[p])|(unsigned(b[p+1])<<8):(unsigned(b[p])<<8)|b[p+1];};auto u32=[&](std::size_t p){std::uint32_t v{};for(unsigned k=0;k<4;++k)v|=std::uint32_t(b[p+k])<<(little?k*8:(3-k)*8);return v;};if(u16(2)!=42)return 0;const auto at=u32(4);if(at>b.size()-2)return 0;const auto count=u16(at);if(count>(b.size()-at-2)/12)return 0;for(std::size_t k=0;k<count;++k){const auto p=std::size_t(at)+2+k*12;if(u16(p)==274&&u16(p+2)==3&&u32(p+4)==1){const auto n=u16(p+8);return n>=1&&n<=8?n:0;}}return 0;
}
unsigned encodedOrientation(std::span<const std::uint8_t>b){if(auto n=tiffOrientation(b))return n;
 constexpr std::array<std::uint8_t,8>png{137,80,78,71,13,10,26,10};if(b.size()>=8&&std::equal(png.begin(),png.end(),b.begin())){for(std::size_t p=8;b.size()-p>=12;){const auto size=(std::uint32_t(b[p])<<24)|(std::uint32_t(b[p+1])<<16)|(std::uint32_t(b[p+2])<<8)|b[p+3];if(size>b.size()-p-12)break;if(b[p+4]=='e'&&b[p+5]=='X'&&b[p+6]=='I'&&b[p+7]=='f')return tiffOrientation(b.subspan(p+8,size));p+=std::size_t(size)+12;}}
 if(b.size()>=4&&b[0]==255&&b[1]==216){std::size_t p=2;while(p<b.size()){if(b[p++]!=255)break;while(p<b.size()&&b[p]==255)++p;if(p>=b.size())break;const auto marker=b[p++];if(marker==218||marker==217)break;if(marker==1||(marker>=208&&marker<=215))continue;if(b.size()-p<2)break;const auto length=unsigned(b[p])*256+b[p+1];if(length<2||length>b.size()-p)break;if(marker==225&&length>=8&&b[p+2]=='E'&&b[p+3]=='x'&&b[p+4]=='i'&&b[p+5]=='f'&&!b[p+6]&&!b[p+7])if(auto n=tiffOrientation(b.subspan(p+8,length-8)))return n;p+=length;}}
 return 0;
}
unsigned orientation(IWICBitmapFrameDecode*frame,std::span<const std::uint8_t>bytes){if(auto n=encodedOrientation(bytes))return n;ComPtr<IWICMetadataQueryReader>reader;if(FAILED(frame->GetMetadataQueryReader(&reader)))return 1;
 for(const auto*query:{L"/app1/ifd/{ushort=274}",L"/ifd/{ushort=274}"}){PROPVARIANT value{};const auto hr=reader->GetMetadataByName(query,&value);const unsigned n=SUCCEEDED(hr)&&value.vt==VT_UI2?value.uiVal:1;PropVariantClear(&value);if(n>=2&&n<=8)return n;}return 1;
}
ComPtr<IWICColorContext>colorContext(IWICImagingFactory*f,IWICBitmapFrameDecode*frame){UINT count{};const auto hr=frame->GetColorContexts(0,nullptr,&count);if(hr==WINCODEC_ERR_UNSUPPORTEDOPERATION||hr==E_NOTIMPL)return {};checked(hr);if(!count)return {};ComPtr<IWICColorContext>c;checked(f->CreateColorContext(&c));auto*raw=c.Get();checked(frame->GetColorContexts(1,&raw,&count));WICColorContextType type{};checked(c->GetType(&type));if(type==WICColorContextUninitialized)return {};if(type==WICColorContextProfile){UINT size{};checked(c->GetProfileBytes(0,nullptr,&size));if(size>modules::nowPlayingMaximumArtworkBytes)throw Error{NowPlayingImageFailure::unsupportedProfile,E_INVALIDARG};}if(type==WICColorContextExifColorSpace){UINT space{};checked(c->GetExifColorSpace(&space));if(space!=1&&space!=2)throw Error{NowPlayingImageFailure::unsupportedProfile,E_INVALIDARG};}return c;}
// The fixed-size source thumbnail has no slot. For a displayed cover preserve
// the original upright dimensions for the layout and cache checks.
NowPlayingImageResult wic(std::span<const std::uint8_t>bytes,std::optional<modules::NowPlayingCoverSlot> slot){
 Apartment apartment;ComPtr<IWICImagingFactory>factory;checked(CoCreateInstance(CLSID_WICImagingFactory,nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(&factory)));
 // Worker keeps original bytes alive until every lazy codec/transform and
 // stream below has been destroyed; only the copied RGBA thumbnail escapes.
 ComPtr<IWICStream>stream;checked(factory->CreateStream(&stream));checked(stream->InitializeFromMemory(const_cast<BYTE*>(bytes.data()),static_cast<DWORD>(bytes.size())));ComPtr<IWICBitmapDecoder>decoder;checked(factory->CreateDecoderFromStream(stream.Get(),nullptr,WICDecodeMetadataCacheOnDemand,&decoder));
 ComPtr<IWICBitmapFrameDecode>frame;checked(decoder->GetFrame(0,&frame));UINT width{},height{};checked(frame->GetSize(&width,&height));if(!modules::nowPlayingArtworkMetadata(width,height,bytes.size()))return {{},NowPlayingImageFailure::dimensions};
 // The native size is upright (Mac: swapped for EXIF orientations 5...8).
 const auto rotation=orientation(frame.Get(),bytes);const unsigned nativeWidth=rotation>=5?height:width,nativeHeight=rotation>=5?width:height;
 ComPtr<IWICBitmapSource>source=frame;
 unsigned maximum=modules::nowPlayingArtworkThumbnailSize;
 if(slot){
  auto drawn=*slot;drawn.fills=false;
  const auto plan=modules::nowPlayingCoverLayout(nativeWidth,nativeHeight,drawn);
  maximum=plan.isSmall?slot->layout:slot->decode;
  if(plan.isSmall&&slot->fills){
   // Keep the full picture for letterbox detection and the existing Lanczos fill.
   maximum=modules::nowPlayingMaximumCoverPixels;
  }else if(!plan.isSmall&&width!=height&&std::max(width,height)>maximum){
   // WIC sizes the long side. Clip the visible square first so the short
   // side is not downsampled and then magnified again by the canvas.
   const UINT side=std::min(width,height);
   const WICRect centre{INT((width-side)/2),INT((height-side)/2),INT(side),INT(side)};
   ComPtr<IWICBitmapClipper>clipper;
   checked(factory->CreateBitmapClipper(&clipper));
   checked(clipper->Initialize(source.Get(),&centre));
   source=clipper;width=height=side;
  }
 }
 const auto scale=std::min(1.,double(maximum)/double(std::max(width,height)));UINT tw=std::max(1u,static_cast<unsigned>(std::floor(width*scale+.5))),th=std::max(1u,static_cast<unsigned>(std::floor(height*scale+.5)));
 ComPtr<IWICBitmapScaler>scaler;if(tw!=width||th!=height){checked(factory->CreateBitmapScaler(&scaler));checked(scaler->Initialize(source.Get(),tw,th,WICBitmapInterpolationModeFant));source=scaler;}
 {ComPtr<IWICBitmapSource>upright;checked(orientWICSource(factory.Get(),source.Get(),rotation,&upright));source=upright;}if(rotation>=5)std::swap(tw,th);
 const auto profile=colorContext(factory.Get(),frame.Get());ComPtr<IWICColorContext>srgb;ComPtr<IWICColorTransform>color;if(profile){checked(factory->CreateColorContext(&srgb));checked(srgb->InitializeFromExifColorSpace(1));checked(factory->CreateColorTransformer(&color));checked(color->Initialize(source.Get(),profile.Get(),srgb.Get(),GUID_WICPixelFormat32bppRGBA));source=color;}
 ComPtr<IWICFormatConverter>converter;checked(factory->CreateFormatConverter(&converter));checked(converter->Initialize(source.Get(),GUID_WICPixelFormat32bppRGBA,WICBitmapDitherTypeNone,nullptr,0,WICBitmapPaletteTypeCustom));auto image=std::make_shared<NotesImageFrame>();image->width=tw;image->height=th;image->straightRGBA.resize(std::size_t(tw)*th*4);checked(converter->CopyPixels(nullptr,tw*4,static_cast<UINT>(image->straightRGBA.size()),image->straightRGBA.data()));
 NowPlayingImageResult out{std::move(image)};out.nativeWidth=nativeWidth;out.nativeHeight=nativeHeight;return out;
}
}}
#endif
namespace endfield::native {
namespace {
NowPlayingImageResult decode(std::span<const std::uint8_t>bytes,std::optional<modules::NowPlayingCoverSlot> slot){if(bytes.empty()||bytes.size()>modules::nowPlayingMaximumEmbeddedArtworkBytes)return {{},NowPlayingImageFailure::invalidPayload};
#ifdef _WIN32
 try{return wic(bytes,slot);}catch(const Error&e){return {{},e.kind,static_cast<std::int32_t>(e.code)};}
#else
 (void)slot;return {{},NowPlayingImageFailure::unavailable};
#endif
}
}
NowPlayingImageResult decodeNowPlayingCover(std::span<const std::uint8_t>bytes,modules::NowPlayingCoverSlot slot){
 for(auto*side:{&slot.layout,&slot.decode})*side=std::clamp(*side,modules::nowPlayingMinimumCoverPixels,modules::nowPlayingMaximumCoverPixels);
 auto result=decode(bytes,slot);
 if(!result.image)return result;
 return nowPlayingSmallCover(std::move(result.image),result.nativeWidth,result.nativeHeight,slot);
}
NowPlayingImageResult decodeNowPlayingImage(std::span<const std::uint8_t>bytes){return decode(bytes,std::nullopt);}
}
