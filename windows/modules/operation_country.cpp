// TerraCountryView.swift. Draw the static vector work once per country and
// language. Camera movement samples the result directly on the HUD's GPU.
#include "modules/operation_country.hpp"
#include "modules/map_state.hpp"
#include <d2d1.h>
#include <dwrite.h>
#include <algorithm>
#include <cmath>
#include <numbers>
#include <set>
#include <span>

namespace endfield::modules::operation_gpu {
namespace {
using native::mapCheck;
using Microsoft::WRL::ComPtr;
using Point=hud_point_t;
using Ink=D2D1_COLOR_F;
constexpr double turn=2*std::numbers::pi;
D2D1_POINT_2F point(Point p) { return {float(p.x),float(p.y)}; }
D2D1_RECT_F box(double x,double y,double w,double h) { return {float(x),float(y),float(x+w),float(y+h)}; }
Ink rgb(unsigned code,double opacity=1) { return D2D1::ColorF(code,float(opacity)); }
Ink ink(double opacity) { return rgb(0x5c5e62,opacity); }
std::string stringOf(hud_str_t s) { return {reinterpret_cast<const char*>(s.data),s.len}; }

// SeededRandom's hash consumes UTF-16 code units. Packaged sector IDs and
// the "deco" suffix are ASCII. Draw order below matches TerraDecorationPainter.
struct Random {
    std::uint32_t state;
    static std::uint32_t hash(std::string_view value) {
        std::uint32_t h=2166136261u;
        for (unsigned char ch:value) h=(h^ch)*16777619u;
        return h;
    }
    double operator()() {
        state+=0x6d2b79f5u;
        auto t=(state^(state>>15))*(1u|state);
        t=(t+((t^(t>>7))*(61u|t)))^t;
        return (t^(t>>14))/4294967296.;
    }
};

struct Drawing {
    ComPtr<ID2D1Factory> factory;
    ComPtr<ID2D1RenderTarget> target;
    ComPtr<ID2D1SolidColorBrush> solid;
    ComPtr<IDWriteFactory> text;
    ComPtr<ID3D11Texture2D> texture;
    void open(ID3D11Device* device,double canvasWidth,double canvasHeight) {
        const double density=std::min(2.,2048./std::max(canvasWidth,canvasHeight));
        D3D11_TEXTURE2D_DESC desc{};
        desc.Width=UINT(std::ceil(canvasWidth*density));
        desc.Height=UINT(std::ceil(canvasHeight*density));
        desc.MipLevels=1;desc.ArraySize=1;desc.SampleDesc.Count=1;
        desc.Format=DXGI_FORMAT_B8G8R8A8_UNORM;
        desc.BindFlags=D3D11_BIND_RENDER_TARGET|D3D11_BIND_SHADER_RESOURCE;
        mapCheck(device->CreateTexture2D(&desc,nullptr,&texture),"Allocate country artwork");
        ComPtr<IDXGISurface> surfaceView;
        mapCheck(texture.As(&surfaceView),"Get country drawing surface");
        mapCheck(D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED,factory.GetAddressOf()),"Create country brush factory");
        const auto props=D2D1::RenderTargetProperties(D2D1_RENDER_TARGET_TYPE_DEFAULT,
            D2D1::PixelFormat(desc.Format,D2D1_ALPHA_MODE_PREMULTIPLIED),
            float(96*desc.Width/canvasWidth),float(96*desc.Height/canvasHeight));
        mapCheck(factory->CreateDxgiSurfaceRenderTarget(surfaceView.Get(),props,&target),"Open country drawing surface");
        mapCheck(target->CreateSolidColorBrush(ink(1),&solid),"Create country ink");
        mapCheck(DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED,__uuidof(IDWriteFactory),
            reinterpret_cast<IUnknown**>(text.GetAddressOf())),"Open country lettering");
        target->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
    }
    ID2D1SolidColorBrush* brush(Ink color) { solid->SetColor(color);return solid.Get(); }
    void fill(double x,double y,double w,double h,Ink color) { target->FillRectangle(box(x,y,w,h),brush(color)); }
    void line(Point a,Point b,Ink color,double stroke=1) { target->DrawLine(point(a),point(b),brush(color),float(stroke)); }
    void label(const std::string& title,double size,Point p,bool centred=false) {
        const int count=MultiByteToWideChar(CP_UTF8,0,title.data(),int(title.size()),nullptr,0);
        if (!count) return;
        std::wstring value(std::size_t(count),L' ');
        MultiByteToWideChar(CP_UTF8,0,title.data(),int(title.size()),value.data(),count);
        ComPtr<IDWriteTextFormat> format;
        mapCheck(text->CreateTextFormat(L"Segoe UI",nullptr,DWRITE_FONT_WEIGHT_NORMAL,DWRITE_FONT_STYLE_NORMAL,
            DWRITE_FONT_STRETCH_NORMAL,float(size),L"",&format),"Create sector label");
        format->SetTextAlignment(centred ? DWRITE_TEXT_ALIGNMENT_CENTER : DWRITE_TEXT_ALIGNMENT_LEADING);
        format->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);
        target->DrawText(value.data(),UINT(count),format.Get(),box(p.x-(centred?100:0),p.y-size,200,2*size),
            brush(centred ? rgb(0x606266,.9) : ink(.85)));
    }
    template<class Emit> ComPtr<ID2D1PathGeometry> path(Emit emit) {
        ComPtr<ID2D1PathGeometry> result;
        ComPtr<ID2D1GeometrySink> sink;
        mapCheck(factory->CreatePathGeometry(&result),"Create country path");
        mapCheck(result->Open(&sink),"Open country path");
        sink->SetFillMode(D2D1_FILL_MODE_WINDING);
        emit(*sink.Get());
        mapCheck(sink->Close(),"Finish country path");
        return result;
    }
    static void hexagon(ID2D1GeometrySink& sink,Point center,double r) {
        for (int i=0;i<6;++i) {
            const double angle=(i-.5)*turn/6;
            const auto p=point({center.x+r*std::cos(angle),center.y+r*std::sin(angle)});
            if (!i) sink.BeginFigure(p,D2D1_FIGURE_BEGIN_FILLED);
            else sink.AddLine(p);
        }
        sink.EndFigure(D2D1_FIGURE_END_CLOSED);
    }
    template<std::size_t N>
    ComPtr<ID2D1GradientStopCollection> stops(const D2D1_GRADIENT_STOP (&colors)[N]) {
        ComPtr<ID2D1GradientStopCollection> result;
        mapCheck(target->CreateGradientStopCollection(colors,UINT(N),D2D1_GAMMA_2_2,D2D1_EXTEND_MODE_CLAMP,&result),
            "Create country gradient");
        return result;
    }
    void glow(Point center,double radius,ID2D1GradientStopCollection* colors,ID2D1Geometry* mask=nullptr) {
        ComPtr<ID2D1RadialGradientBrush> glowBrush;
        const auto props=D2D1::RadialGradientBrushProperties(point(center),{0,0},float(radius),float(radius));
        mapCheck(target->CreateRadialGradientBrush(props,colors,&glowBrush),"Create country glow");
        if (mask) target->FillGeometry(mask,glowBrush.Get());
        else target->FillEllipse({point(center),float(radius),float(radius)},glowBrush.Get());
    }
    ComPtr<ID3D11ShaderResourceView> finish(ID3D11Device* device) {
        mapCheck(target->EndDraw(),"Render Terra artwork");
        target.Reset();
        ComPtr<ID3D11ShaderResourceView> result;
        mapCheck(device->CreateShaderResourceView(texture.Get(),nullptr,&result),"Sample Terra artwork");
        return result;
    }
    ComPtr<ID2D1StrokeStyle> dash(float on,float off,float width) {
        const float pattern[]{on/width,off/width};
        const auto props=D2D1::StrokeStyleProperties(D2D1_CAP_STYLE_ROUND,D2D1_CAP_STYLE_ROUND,D2D1_CAP_STYLE_ROUND,
            D2D1_LINE_JOIN_ROUND,10,D2D1_DASH_STYLE_CUSTOM);
        ComPtr<ID2D1StrokeStyle> result;
        mapCheck(factory->CreateStrokeStyle(props,pattern,2,&result),"Make Terra dashes");
        return result;
    }
};

struct Painter : Drawing {
    const hud_terra_surface_t& data;
    const hud_terra_sector_t& sector;
    std::span<const hud_terra_sector_edge_t> edges;
    double scale,unit,width,height,pad,left,top,right,bottom,cx,cy,canvasWidth,canvasHeight;

    Painter(ID3D11Device* device,const hud_terra_surface_t& surface,std::size_t index,double inverse,
            Vector& uv):data(surface),sector(surface.map.sectors[index]) {
        const auto& geometry=data.sector_geometries[index];
        if (geometry.edges_len) edges={data.sector_edges+geometry.edges_offset,geometry.edges_len};
        // Work in the demo's px at this country's fit zoom. A changing camera
        // must not move the nodes, bars or crosshairs relative to the country.
        const auto& b=sector.bounds;
        constexpr double ds=MapSurfaceGeometry::side/850.;
        unit=std::clamp(std::min(430*ds/(b.width/inverse+24),263*ds/(b.height/inverse+24)),1.,4.5)/ds;
        scale=unit/inverse;
        width=b.width*scale; height=b.height*scale;
        left=pad=std::max(330.,std::max(width,height)*.9);
        top=pad*.75;right=left+width;bottom=top+height;
        cx=left+width/2;cy=top+height/2;
        canvasWidth=width+2*left;canvasHeight=height+2*top;
        uv={float(b.x-left/scale),float(b.y-top/scale),float(scale/canvasWidth),float(scale/canvasHeight)};

        open(device,canvasWidth,canvasHeight);
    }
    Point local(Point p) const { return {left+(p.x-sector.bounds.x)*scale,top+(p.y-sector.bounds.y)*scale}; }
    ComPtr<ID3D11ShaderResourceView> mist(ID3D11Device* device) const;
    void slab();
    void decoration(const std::string&);
};

// Both TerraFog and TerraMist use a separable Gaussian on the reduced
// grid. Keep a single normalized byte per sample for hardware interpolation.
template<float Sigma>
ComPtr<ID3D11ShaderResourceView> blurred(ID3D11Device* device,int w,int h,std::vector<float>& field) {
    std::vector<float> temp(field.size());
    constexpr int reach=int(Sigma*3+.5f);
    std::array<float,2*reach+1> weights{};
    float total=0;
    for (int i=-reach;i<=reach;++i) total+=(weights[i+reach]=std::exp(float(-i*i)/(2*Sigma*Sigma)));
    for (auto& weight:weights) weight/=total;
    for (int y=0;y<h;++y) for (int x=0;x<w;++x) {
        const auto at=y*w+x;
        for (int i=std::max(-reach,-x);i<=std::min(reach,w-1-x);++i) temp[at]+=field[at+i]*weights[i+reach];
    }
    std::vector<std::uint8_t> pixels(field.size());
    for (int y=0;y<h;++y) for (int x=0;x<w;++x) {
        float value=0;
        for (int i=std::max(-reach,-y);i<=std::min(reach,h-1-y);++i) value+=temp[(y+i)*w+x]*weights[i+reach];
        pixels[y*w+x]=std::uint8_t(std::clamp(value,0.f,1.f)*255+.5f);
    }
    return native::mapTexture(device,UINT(w),UINT(h),pixels.data(),DXGI_FORMAT_R8_UNORM);
}

// TerraMist stamps a clearing around every enlarged cell on the half-size
// fog grid. The separable filter runs once on the small country crop. The
// camera shader applies TerraFog's warp, noise, threshold and edge cover.
ComPtr<ID3D11ShaderResourceView> Painter::mist(ID3D11Device* device) const {
    const double step=2*data.fog.step*unit;
    const int w=std::clamp(int(std::ceil(canvasWidth/step)),2,1024);
    const int h=std::clamp(int(std::ceil(canvasHeight/step)),2,1024);
    std::vector<float> field(std::size_t(w)*h);
    const auto stamp=[&](Point p,double rx,double ry,bool oval){
        const int y0=std::max(0,int((p.y-ry)/step)),y1=std::min(h,int(std::ceil((p.y+ry)/step)));
        for (int y=y0;y<y1;++y) {
            const auto dy=std::abs((y+.5)*step-p.y)/ry;
            if (dy>=1) continue;
            const auto half=rx*(oval ? std::sqrt(1-dy*dy) : std::sqrt(.75)*std::min(1.,2*(1-dy)));
            const auto leftEdge=std::clamp(int(std::round((p.x-half)/step)),0,w);
            const auto rightEdge=std::clamp(int(std::round((p.x+half)/step)),0,w);
            std::fill(field.begin()+y*w+leftEdge,field.begin()+y*w+rightEdge,1.f);
        }
    };
    if (sector.has_oval) {
        const auto& oval=sector.oval;
        stamp(local(oval.centre),oval.radii.width*scale*1.5/.93,oval.radii.height*scale*1.5/.93,true);
    } else {
        const double reach=data.map.cell_radius*2.8*scale;
        for (const auto i:std::span(data.map.sector_cells+sector.cells_offset,sector.cells_len))
            stamp(local(data.map.cells[i].position),reach,reach,false);
    }
    return blurred<6.f>(device,w,h,field);
}

void Painter::slab() {
    const auto& oval=sector.oval;
    const auto center=point(local(oval.centre));
    const auto rx=float(oval.radii.width*scale),ry=float(oval.radii.height*scale);
    const auto ellipse=[&](double factor) {
        ComPtr<ID2D1EllipseGeometry> result;
        mapCheck(factory->CreateEllipseGeometry(D2D1::Ellipse(center,float(rx*factor),float(ry*factor)),&result),"Create sea contour");
        return result;
    };
    ComPtr<ID2D1Geometry> wash;
    if (sector.has_oval) wash=ellipse(1.06/.93);
    else wash=path([&](ID2D1GeometrySink& sink){
        for (const auto index:std::span(data.map.sector_cells+sector.cells_offset,sector.cells_len))
            hexagon(sink,local(data.map.cells[index].position),data.map.cell_radius*scale*1.06);
    });
    const float drop=float(5*unit);
    target->SetTransform(D2D1::Matrix3x2F::Translation(0,2*drop));
    target->FillGeometry(wash.Get(),brush(rgb(0,.14)));
    const D2D1_GRADIENT_STOP land[]{{0,rgb(0x08090a,.98)},{.48f,rgb(0x1a1b1e,.96)},
        {.78f,rgb(0x54565a,.92)},{1,rgb(0xc4c6ca,.82)}};
    const D2D1_GRADIENT_STOP sea[]{{0,rgb(0x061424,.97)},{.5f,rgb(0x18385a,.92)},{1,rgb(0x96bedc,.62)}};
    const auto tones=sector.has_oval ? stops(sea) : stops(land);
    ComPtr<ID2D1LinearGradientBrush> gradient;
    const auto props=D2D1::LinearGradientBrushProperties({0,float(top)-drop},{0,float(bottom)});
    mapCheck(target->CreateLinearGradientBrush(props,tones.Get(),&gradient),"Create country slab");
    target->SetTransform(D2D1::Matrix3x2F::Translation(0,drop));
    target->FillGeometry(wash.Get(),gradient.Get());
    target->SetTransform(D2D1::Matrix3x2F::Identity());
    const auto tone=sector.colour;
    const auto shade=[&](float tint){
        const auto channel=[&](float c){return c/255*(1-std::abs(tint))+std::max(0.f,tint);};
        return D2D1::ColorF(channel(tone.red),channel(tone.green),channel(tone.blue));
    };
    if (sector.has_oval) {
        auto boundary=ellipse(1);
        const D2D1_GRADIENT_STOP glowColors[]{{0,rgb(0x50a0dc,.46)},{1,rgb(0x124078,.3)}};
        glow(local(oval.centre),rx,stops(glowColors).Get(),boundary.Get());
        const auto sonar=rgb(0xafdcfa,.38);
        for (float k:{.34f,.66f}) target->DrawEllipse({center,k*rx,k*ry},brush(sonar),float(.6*unit));
        for (const auto axis:{Point{1,0},Point{0,1}}) {
            const auto radius=axis.x ? rx : ry;
            for (double x=-radius;x<radius;x+=4.5*unit) {
                const double end=std::min<double>(radius,x+1.5*unit);
                line({center.x+x*axis.x,center.y+x*axis.y},{center.x+end*axis.x,center.y+end*axis.y},sonar,.6*unit);
            }
        }
        target->SetTransform(D2D1::Matrix3x2F::Translation(0,float(1.8*unit)));
        target->DrawGeometry(boundary.Get(),brush(rgb(0xffffff,.85)),float(1.3*unit));
        target->SetTransform(D2D1::Matrix3x2F::Identity());
        target->DrawGeometry(boundary.Get(),brush(shade(.2f)),float(2.2*unit));
    } else {
        target->SetTransform(D2D1::Matrix3x2F::Translation(0,float(1.9*unit)));
        for (const auto& e:edges) line(local(e.a),local(e.b),rgb(0xffffff,.88),1.3*unit);
        target->SetTransform(D2D1::Matrix3x2F::Identity());
        for (const auto& e:edges) {
            const auto color=shade(e.side==0 || e.side==3 ? .08f : e.side<3 ? .22f : -.22f);
            line(local(e.a),local(e.b),color,2.2*unit);
        }
    }
}

void Painter::decoration(const std::string& keyText) {
    const auto id=stringOf(sector.id);
    const auto code=stringOf(sector.code);
    Random next{Random::hash(id+"deco")};
    const double r=std::max(width,height)*.5;
    const double start=r*.6,end=std::min(canvasWidth,canvasHeight)*.5;
    for (double y=5.5;y<canvasHeight;y+=11) for (double x=5.5;x<canvasWidth;x+=11) {
        const auto alpha=std::clamp((end-std::hypot(x-cx,y-cy))/(end-start),0.,1.);
        if (alpha>0) fill(x-.6,y-.6,1.2,1.2,rgb(0x6e7074,.38*alpha));
    }
    line({left-pad*.7,top-pad*.3},{right+pad*.5,bottom+pad*.4},ink(.26));
    line({right+pad*.6,top-pad*.4},{left-pad*.4,bottom+pad*.5},ink(.26));
    target->DrawEllipse({point({cx,cy}),float(r+70),float(r+70)},brush(ink(.26)));

    const auto node=[&](Point p) {
        const auto rect=box(p.x-5,p.y-5,10,10);
        target->FillRectangle(rect,brush(rgb(0xf0f1f2,.95)));
        target->DrawRectangle(rect,brush(ink(.8)),.9f);
        for (double dy:{-2.6,-.55,1.5}) fill(p.x-2.6,p.y+dy,5.2,1.1,ink(.85));
        fill(p.x-.55,p.y-2.6,1.1,5.2,ink(.85));
    };
    const auto count=6u+unsigned(next()*2);
    const double initial=next()*turn;
    std::array<Point,7> nodes{};
    for (unsigned i=0;i<count;++i) {
        const double angle=initial+i*turn/count+(next()-.5)*.35;
        nodes[i]={cx+std::cos(angle)*(width/2+48+next()*26),cy+std::sin(angle)*(height/2+40+next()*22)};
    }
    for (unsigned i=0;i<count;++i) if (i!=unsigned(count*.6)) line(nodes[i],nodes[(i+1)%count],ink(.42),.8);
    for (unsigned i=0;i<count;++i) {
        const auto p=nodes[i];
        if (i%2==0 && !edges.empty()) {
            const auto distance=[&](const auto& e){const auto a=local(e.a);return std::hypot(a.x-p.x,a.y-p.y);};
            const auto nearest=std::min_element(edges.begin(),edges.end(),[&](const auto& a,const auto& b){return distance(a)<distance(b);});
            line(p,local(nearest->a),ink(.5),i==0?.8:.9);
        }
        node(p);
        label(code+"~"+std::to_string(100+int(next()*900)),6.5,{p.x+(p.x>=cx ? 8 : -34),p.y});
    }
    if (!edges.empty()) for (int i=0;i<4;++i) {
        const auto a=local(edges[std::size_t(next()*double(edges.size()))].a);
        const double reach=(26+next()*30)/std::max(1.,std::hypot(a.x-cx,a.y-cy));
        const Point b{a.x+(a.x-cx)*reach,a.y+(a.y-cy)*reach};
        line(a,b,ink(.55),.9);
        node(b);
    }
    for (int i=0;i<8;++i) for (int j=0;j<6;++j) if (next()>.12)
        target->FillEllipse({point({left-pad*.5+i*10,bottom-height*.25+j*10}),1.3f,1.3f},brush(ink(.7)));

    const auto mosaic=[&](Point origin,int length,double step) {
        using TilePosition=std::pair<int,int>;
        std::vector<TilePosition> order;
        std::set<TilePosition> seen;
        const auto add=[&](int i,int j){if (seen.emplace(i,j).second) order.emplace_back(i,j);};
        int row=0;
        for (int i=0;i<length;++i) {
            for (int j=0;j<2+int(next()*2);++j) add(i,row+j);
            if (next()<.3) row+=next()<.5 ? -1 : 1;
        }
        for (int i=0;i<length*.35;++i) {
            const auto picked=order[std::size_t(next()*double(order.size()))];
            const auto dx=next()<.5 ? 1 : -1;
            add(picked.first+dx,picked.second+(next()<.5 ? 1 : -1));
        }
        for (int i=0;i<5;++i) {
            const auto col=int(next()*length);
            const auto base=next()<.5 ? -3 : 4;
            add(col,base+int(next()*2));
        }
        double tone=150;
        for (const auto& [x,y]:order) {
            tone=std::clamp(tone+(next()-.5)*60,70.,225.);
            fill(origin.x+x*step,origin.y+y*step,step,step,rgb(unsigned(tone)*0x010101u+0x0205u,.82));
        }
    };
    mosaic({cx-80,bottom+26},20,7);
    mosaic({left-pad*.6,cy-10},12,6);
    const auto hatch=[&](double x,double y,double w,double h) {
        target->PushAxisAlignedClip(box(x,y,w,h),D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);
        for (double dx=-h+std::sqrt(.5);dx<w+1;dx+=3.5*std::sqrt(2.))
            line({x+dx,y+h},{x+dx+h,y},rgb(0,.42));
        target->PopAxisAlignedClip();
    };
    hatch(left-.45*pad,top-26,110,16);
    for (int i=0;i<8;++i) {
        const double angle=next()*turn,distance=r+70+next()*130;
        const double x=cx+std::cos(angle)*distance,y=cy+std::sin(angle)*distance*.8;
        fill(x-.5,y-7,1,14,ink(.65));fill(x-7,y-.5,14,1,ink(.65));
    }
    for (int n=0;n<22;++n) fill(right-40+n*5,bottom+46,1+int(next()*3),12,rgb(0x323234,.75));
    const auto number=std::to_string(std::abs(std::int64_t(std::int32_t(Random::hash(id))))%100000000);
    label(keyText,8,{cx,bottom+.55*pad},true);
    label(std::string(8-number.size(),'0')+number,8,{cx,bottom+.55*pad+11},true);

    const double size=std::clamp(height*.9,150.,260.),ex=right-.42*size,ey=top-.22*size;
    struct Hex { Point p; double radius; };
    std::vector<Hex> hexes;
    for (int n=0;n<8;++n) for (int j=0;j<(n<3 ? 20 : 30);++j) {
        Hex hex{};
        if (n<3) {
            hex.radius=16+next()*12;
            hex.p={ex+size*(.15+next()*.7),ey+size*(.65+next()*.35)};
        } else {
            const double angle=next()*turn,distance=r+20+next()*60;
            hex.radius=14+next()*12;
            hex.p={cx+std::cos(angle)*distance,cy+std::sin(angle)*distance*.85};
        }
        if (std::none_of(hexes.begin(),hexes.end(),[&](Hex other){
            return std::hypot(other.p.x-hex.p.x,other.p.y-hex.p.y)<hex.radius+other.radius+6;
        })) { hexes.push_back(hex); break; }
    }
    for (const auto& [p,rad]:hexes) {
        const auto shape=path([&](auto& sink){hexagon(sink,p,rad);});
        target->PushLayer(D2D1::LayerParameters(D2D1::InfiniteRect(),shape.Get()),nullptr);
        hatch(p.x-rad,p.y-rad,2*rad,2*rad);
        target->PopLayer();
        target->DrawGeometry(shape.Get(),brush(rgb(0x787a7e,.6)),.8f);
    }
    mosaic({ex+size*.05,ey+size*.86},13,7);
    const D2D1_GRADIENT_STOP puff[]{{0,rgb(0xecedef,.92)},{.6f,rgb(0xecedef,.55)},{1,rgb(0xecedef,0)}};
    glow({ex+size*.55,ey+size*1.02},size*.62,stops(puff).Get());
    const auto& atlas=data.emblems;
    for (const auto& entry:std::span(atlas.emblems,atlas.emblems_len)) if (stringOf(entry.id)==id) {
        ComPtr<ID2D1Bitmap> mask;
        const auto props=D2D1::BitmapProperties(D2D1::PixelFormat(DXGI_FORMAT_A8_UNORM,D2D1_ALPHA_MODE_PREMULTIPLIED));
        mapCheck(target->CreateBitmap({entry.width,entry.height},entry.mask,entry.width,props,&mask),"Create country emblem");
        const double k=size/entry.side;
        const auto dest=box(ex+entry.x*k,ey+entry.y*k,entry.width*k,entry.height*k);
        target->SetAntialiasMode(D2D1_ANTIALIAS_MODE_ALIASED);
        target->FillOpacityMask(mask.Get(),brush(rgb(0x2c2e32,.9)),D2D1_OPACITY_MASK_CONTENT_GRAPHICS,&dest,nullptr);
        target->SetAntialiasMode(D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);
        break;
    }
}
} // namespace

ComPtr<ID3D11ShaderResourceView> cloudField(ID3D11Device* device,const hud_terra_surface_t& data,std::uint32_t held) {
    const auto& map=data.map;
    const int w=int((data.fog.width+1)/2),h=int((data.fog.height+1)/2);
    const auto pixel=data.fog.step*2;
    std::vector<float> field(std::size_t(w)*h);
    const auto clear=[&](unsigned rule){return rule<map.wild_rules_len && (map.wild_rules[rule]&held)==map.wild_rules[rule];};
    // Stamp all locked ground first, then wider clearings for held territory
    // and wild cells satisfying either of the archive's unlock rules.
    for (bool erase:{false,true}) for (const auto& cell:std::span(map.cells,map.cells_len)) {
        const bool land=cell.kind==HUD_TERRA_CELL_SECTOR;
        const bool open=land ? (held&(1u<<cell.sector_index))!=0 : clear(cell.region_rule)||clear(cell.local_rule);
        if (open!=erase) continue;
        const auto half=map.cell_radius*(!erase ? 1.45 : land ? 2.3 : 1.25);
        const auto x=cell.position.x-data.fog.origin.x,y=cell.position.y-data.fog.origin.y;
        const auto x0=(x-half)/pixel,x1=(x+half)/pixel,y0=(y-half)/pixel,y1=(y+half)/pixel;
        for (int row=std::max(0,int(y0));row<std::min(h,int(std::ceil(y1)));++row)
            for (int col=std::max(0,int(x0));col<std::min(w,int(std::ceil(x1)));++col) {
                const auto cover=(std::min(row+1.,y1)-std::max(double(row),y0))*(std::min(col+1.,x1)-std::max(double(col),x0));
                auto& value=field[row*w+col];
                value+=float(cover)*((erase ? 0.f : 1.f)-value);
            }
    }
    return blurred<2.75f>(device,w,h,field);
}

SurveyArt::SurveyArt(ID3D11Device* device,const Terrain& frame):survey(frame.survey),held(frame.held),home(frame.home) {
    const auto& data=frame.resources->surface;
    const auto& map=data.map;
    Drawing art;
    art.open(device,map.world_size.width,map.world_size.height);
    auto* canvas=art.target.Get();
    canvas->BeginDraw();
    canvas->Clear(D2D1::ColorF(0,0.f));
    const auto picks=art.dash(3,2.5f,1.3f),rings=art.dash(3,4,.8f),sea=art.dash(5,3,2);
    const auto tone=[](hud_colour_t c,float tint=0.f,float alpha=1.f){
        const auto value=[&](float channel){return channel/255*(1-std::abs(tint))+std::max(0.f,tint);};
        return D2D1::ColorF(value(c.red),value(c.green),value(c.blue),alpha);
    };
    for (std::size_t i=0;i<map.sectors_len;++i) {
        const unsigned bit=1u<<i;
        if (!((held|survey.pickable)&bit)) continue;
        const auto& sector=map.sectors[i];
        const auto& shape=data.sector_geometries[i];
        const auto& oval=sector.oval;
        const auto ellipse=[&](float scale) {
            return D2D1::Ellipse(point(oval.centre),scale*float(oval.radii.width),scale*float(oval.radii.height));
        };
        ComPtr<ID2D1Geometry> boundary,wash;
        if (sector.has_oval) {
            ComPtr<ID2D1EllipseGeometry> edge,body;
            mapCheck(art.factory->CreateEllipseGeometry(ellipse(1),&edge),"Create sea outline");
            mapCheck(art.factory->CreateEllipseGeometry(ellipse(1.06f/.93f),&body),"Create sea fill");
            boundary=edge;wash=body;
        } else {
            boundary=art.path([&](ID2D1GeometrySink& path) {
                for (std::size_t j=0;j<shape.edges_len;++j) {
                    const auto& edge=data.sector_edges[shape.edges_offset+j];
                    path.BeginFigure(point(edge.a),D2D1_FIGURE_BEGIN_HOLLOW);
                    path.AddLine(point(edge.b));path.EndFigure(D2D1_FIGURE_END_OPEN);
                }
            });
            if (held&bit) wash=art.path([&](ID2D1GeometrySink& path) {
                for (const auto index:std::span(map.sector_cells+sector.cells_offset,sector.cells_len))
                    Drawing::hexagon(path,map.cells[index].position,map.cell_radius*1.06);
            });
        }
        if (survey.pickable&bit) {
            const auto& c=survey.accent;
            canvas->DrawGeometry(boundary.Get(),art.brush({c[0],c[1],c[2],.65f}),1.3f,picks.Get());
            continue;
        }
        if (sector.has_oval) {
            const D2D1_GRADIENT_STOP colors[]{{0,rgb(0x50a0dc,.46)},{1,rgb(0x124078,.3)}};
            art.glow(oval.centre,oval.radii.width,art.stops(colors).Get(),boundary.Get());
            for (float k:{.34f,.66f}) canvas->DrawEllipse(ellipse(k),art.brush(rgb(0xafdcfa,.38)),.6f);
            const auto sonar=art.dash(1.5f,3,.6f);
            for (auto axis:{Point{oval.radii.width,0},Point{0,oval.radii.height}})
                canvas->DrawLine(point({oval.centre.x-axis.x,oval.centre.y-axis.y}),point({oval.centre.x+axis.x,oval.centre.y+axis.y}),
                    art.brush(rgb(0xafdcfa,.38)),.6f,sonar.Get());
            canvas->DrawGeometry(boundary.Get(),art.brush(tone(sector.colour,.45f)),2,sea.Get());
        } else {
            canvas->FillGeometry(wash.Get(),art.brush(rgb(0xffffff,.09)));
            canvas->DrawGeometry(boundary.Get(),art.brush(rgb(0,.62)),4.6f);
            for (const auto& edge:std::span(data.sector_edges+shape.edges_offset,shape.edges_len))
                art.line(edge.a,edge.b,tone(edge.tone,.42f),3.2); // TerraGeometry.outlineTint
            const auto r=float(shape.ring_radius);
            canvas->DrawEllipse({point(shape.ring_centre),r,r},art.brush(survey.overdue&bit ? rgb(0xf44a4c,.5) : rgb(0xffffff,.16)),.8f,rings.Get());
        }
        if (home==i) {
            for (int layer=5;layer>0;--layer) {
                canvas->SetTransform(D2D1::Matrix3x2F::Translation(0,-1.1f*float(layer)));
                canvas->FillGeometry(wash.Get(),art.brush(tone(sector.colour,-.64f,.2f)));
            }
            canvas->SetTransform(D2D1::Matrix3x2F::Translation(0,-6.6f));
            canvas->FillGeometry(wash.Get(),art.brush(tone(sector.colour,-.28f,.3f)));
            canvas->DrawGeometry(boundary.Get(),art.brush(tone(sector.colour,.2f,.92f)),1.6f);
            canvas->SetTransform(D2D1::Matrix3x2F::Identity());
        }
    }
    view=art.finish(device);
}

CountryArt::CountryArt(ID3D11Device* device,const Terrain& frame,double inverseEnlargement)
    :sector(*frame.country),keyText(frame.keyText) {
    Painter art(device,frame.resources->surface,sector,inverseEnlargement,uv);
    clearing=art.mist(device);
    art.target->BeginDraw();
    art.target->Clear(D2D1::ColorF(0,0.f));
    art.decoration(keyText);
    art.slab();
    view=art.finish(device);
}
} // namespace endfield::modules::operation_gpu
