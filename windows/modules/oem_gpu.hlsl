// Same orthographic basis, key, fill and hemisphere lights as OEMRenderer3D.
// Material colours enter and leave in sRGB. Shading is in linear light.
cbuffer Camera : register(b0) {
    float3 target; float scale;     // clip units per scene unit
    float3 right; float pixel;      // clip units per logical HUD pixel
    float3 up; float span;          // longest scene axis
    float3 eye; float ground;
    float3 centre; float seaLevel;
    float viewportSide; float3 cameraPadding;
};
cbuffer Surface : register(b1) {
    uint tint; uint kind; uint textured; float opacity;
    float4 colourA,colourB,picture,axis;
    float4 contourA,contourB,contourC,contourD,look;
};
Texture2D<float4> decal : register(t0);
Texture2D<float> lightMap : register(t1);
SamplerState decalSampler : register(s0);
SamplerComparisonState compareDepth : register(s1);

static const uint slab=0, mechanism=1, ghost=2, bridge=3, rainbow=4, landmark=5, overview=6;
static const uint relief=7,building=8,plate=9,hull=10;
static const float3 keyDirection=normalize(float3(-550,670,460));
static const float3 fillDirection=normalize(float3(450,260,-540));

float3 rgb(uint colour) {
    return float3((colour>>16)&255,(colour>>8)&255,colour&255)/255.0;
}
float3 linearLight(float3 c) {
    return (c<=.04045) ? c/12.92 : pow((c+.055)/1.055,2.4);
}
float3 srgb(float3 c) {
    c=saturate(c);
    return (c<=.0031308) ? c*12.92 : 1.055*pow(c,1/2.4)-.055;
}
float4 project(float3 p,float lift) {
    float3 q=p-target;
    return float4(float2(dot(q,right),dot(q,up))*scale,
                  .5-(dot(p-centre,eye)+lift)/(4*span),1);
}
float4 sun(float3 p) {
    float3 u=normalize(float3(keyDirection.z,0,-keyDirection.x));
    float3 v=cross(keyDirection,u), q=p-centre;
    return float4(float2(dot(q,u),dot(q,v))/(.8*span),.5-dot(q,keyDirection)/(4*span),1);
}
float4 OEMShadowVS(float3 p:POSITION) : SV_POSITION {
    return sun(p);
}

struct TerrainVertex {
    float3 p:POSITION;
    float3 n:NORMAL;
    float2 uv:TEXCOORD0;
    uint colour:COLOR0;
};
struct TerrainPixel {
    float4 position:SV_POSITION;
    float3 normal:NORMAL;
    float3 ink:COLOR0;
    float2 uv:TEXCOORD0;
    float3 light:TEXCOORD1;
    float height:TEXCOORD2;
};
TerrainPixel OEMTerrainVS(TerrainVertex v) {
    TerrainPixel o;
    bool deck=kind==bridge || kind==rainbow;
    o.position=project(v.p,deck?.05:0);
    o.normal=v.n;
    o.uv=deck?v.p.xz:v.uv;
    o.height=v.p.y;
    if (kind>=relief) {
        // The overview has no shadow pass. Carry its second normal and
        // local height or, on the hull, the world-space face position.
        o.light=v.p;
        if (kind==relief) {
            uint3 octets=uint3(v.colour,v.colour>>8,v.colour>>16)&255u;
            o.light=(float3(octets^128u)-128)/127;
            o.height=(v.colour>>24)?1:0;
        }
        o.ink=0;
    } else {
        o.light=sun(v.p+v.n*.36).xyz*float3(.5,-.5,1)+float3(.5,.5,0);
        float3 colour=rgb(v.colour?v.colour:tint);
        o.ink=kind==overview?colour:linearLight(colour);
    }
    return o;
}

// A five point Vogel disc, rotated per pixel, comparing to the local
// receiver plane to avoid shadowing the slope itself.
float shadow(float3 p,float2 px) {
    float3 dx=ddx(p),dy=ddy(p);
    float det=dx.x*dy.y-dx.y*dy.x;
    float2 slope=abs(det)>1e-15?float2(dy.y*dx.z-dx.y*dy.z,dx.x*dy.z-dy.x*dx.z)/det:float2(0,0);
    if (any(p.xy<0) || any(p.xy>1) || p.z>1) return 1;
    float angle=frac(52.9829189*frac(dot(px,float2(.06711056,.00583715))))*6.2831853;
    float2 dir=float2(cos(angle),sin(angle));
    float sum=0;
    [unroll] for (int i=0;i<5;++i) {
        float2 offset=dir*(sqrt((i+.5)/5)/2048);
        sum+=lightMap.SampleCmpLevelZero(compareDepth,p.xy+offset,p.z-.00006+dot(offset,slope));
        dir=float2(-.73736888*dir.x-.67549029*dir.y,.67549029*dir.x-.73736888*dir.y);
    }
    return lerp(1,sum*.2,.76);
}

float specular(float3 light,float3 n,float roughness) {
    float3 halfVec=normalize(eye+light+1e-9);
    float nl=saturate(dot(n,light)),nv=saturate(dot(n,eye));
    float nh=saturate(dot(n,halfVec)),vh=saturate(dot(eye,halfVec));
    float a=roughness*roughness;
    a*=a;
    float f=.04+.96*exp2((-5.55473*vh-6.98316)*vh);
    float g=nl*sqrt(a+(1-a)*nv*nv)+nv*sqrt(a+(1-a)*nl*nl);
    float d=nh*nh*(a-1)+1;
    return f*.5/max(g,1e-6)*a/(d*d);
}
float3 shade(float3 n,float3 albedo,float roughness,float lit) {
    float3 sky=linearLight(rgb(0xf5f8ff)),floorInk=linearLight(rgb(0x8e8a87));
    float3 c=lerp(floorInk,sky,.5+.5*n.y)*.94*albedo;
    c+=saturate(dot(n,keyDirection))*linearLight(rgb(0xfff8ed))*2.36*lit*(albedo+specular(keyDirection,n,roughness));
    c+=saturate(dot(n,fillDirection))*linearLight(rgb(0xe6f0ff))*.43*(albedo+specular(fillDirection,n,roughness));
    return srgb(c/3.14159265);
}
float contour(float h) {
    float w=fwidth(h), d=abs(frac(h/12+.5)-.5)*12;
    return (1-smoothstep(0,clamp(w,.22,1.25),d))*smoothstep(.06,.34,w)*(1-smoothstep(3,8,w));
}
// OEMOverviewRenderer: Unity allows reversed or coincident ramp endpoints.
float recovered(float low,float high,float value) {
    float d=high-low;
    if (abs(d)<1e-7) return value>=low?1:0;
    float t=saturate((value-low)/d);
    return t*t*(3-2*t);
}
float bandTo(float x) {
    return floor(x)*(.75-.257)+clamp(frac(x),.257,.75)-.257;
}
float hatch(float2 px) {
    float2 rate=picture.xy/viewportSide;
    float u=px.x*rate.x-px.y*rate.y;
    float w=max(abs(rate.x)+abs(rate.y),.0001);
    return picture.z*(bandTo(u+.5*w)-bandTo(u-.5*w))/w;
}
float4 diorama(TerrainPixel p,bool front) {
    if (kind==plate) {
        // Plates only add light, leaving the existing coverage untouched.
        float mask=decal.Sample(decalSampler,p.uv).a;
        return float4(colourA.rgb*(look.y*look.x*mask),0);
    }
    float3 n=normalize(p.normal+1e-9);
    float facing=saturate(dot(eye,n));
    float sf=facing*facing*(3-2*facing);
    if (kind==relief) {
        float phase=frac(p.uv.x*contourA.x);
        float2 uv=float2(p.uv.x,.5)*picture.xy+picture.zw;
        float3 ramp=decal.Sample(decalSampler,float2(uv.x,1-uv.y)).rgb;
        float nh=dot(n,axis.xyz);
        float slope=sqrt(saturate(1-nh*nh));
        float2 q=normalize(float2(dot(right,n),dot(up,n))*scale+1e-9)*(.1*contourA.y);
        float eps=contourA.z/3600;
        float2 rep=abs(q)<eps?-sign(q)*eps:0;
        float aa=max(length(rep),.1*contourA.y);
        float cover=saturate((aa*slope-phase)*contourA.w)+saturate((aa*slope+phase-1)*contourA.w);
        cover+=contourB.z*recovered(contourB.x,contourB.y,sf);
        float3 terrainN=lerp(normalize(p.light+1e-9),n,contourC.y);
        float faced=axis.w>.5 && p.height<=0?0:saturate(dot(eye,terrainN));
        float3 terrain=lerp(colourB.rgb*colourB.a,colourA.rgb*colourA.a,recovered(contourB.w,contourC.x,faced));
        float3 c=(cover*ramp*contourC.z+terrain*contourC.w)*look.y;
        float2 e=saturate(abs(p.position.xy/viewportSide*2-1)*contourD.x);
        float num=max(1-dot(e,e),0);
        float den=max((1-contourD.y)*num+contourD.y,.001);
        float a=look.x*(contourD.z==0?1:num/den);
        return float4(c*a,a);
    }
    float lines=hatch(p.position.xy);
    if (kind==building) {
        float dw=max(fwidth(sf),1e-5);
        float rim=recovered(look.z-dw,look.w+dw,sf);
        float3 c=lerp(colourA.rgb,colourB.rgb,rim)*look.y+lines*rim;
        return float4(c*look.x,look.x);
    }
    float3 raw=cross(ddy(p.light),ddx(p.light));
    float3 smoothN=front?n:-n;
    float3 faceN=length(raw)>1e-8?normalize(raw):smoothN;
    float crease=1-smoothstep(.80,.97,dot(smoothN,faceN));
    n=normalize(lerp(smoothN,faceN,.35+.65*crease));
    float3 local=float3(dot(colourA.xyz,n),dot(colourB.xyz,n),dot(axis.xyz,n));
    float3 c=lerp(linearLight(rgb(0x8e8a87)),linearLight(rgb(0xf5f8ff)),.5+.5*local.y)*.94;
    c+=linearLight(rgb(0xfff8ed))*2.36*max(dot(local,keyDirection),0);
    c+=linearLight(rgb(0xe6f0ff))*.43*max(dot(local,fillDirection),0);
    c=.84*sqrt(max(c,0)/3.14159265)+.035*pow(1-saturate(dot(n,eye)),3)+.1*lines;
    float a=front?.62:.12;
    return float4(c*a,a);
}
float4 OEMTerrainPS(TerrainPixel p,bool front:SV_IsFrontFace) : SV_TARGET {
    if (kind>=relief) return diorama(p,front);
    float3 c=p.ink;
    float alpha=opacity;
    if (kind==overview) {
        if (textured) {
            float4 texel=decal.Sample(decalSampler,p.uv);
            c*=texel.rgb;
            alpha*=texel.a;
        }
    } else if (kind==bridge || kind==rainbow) {
        float wave=.042*p.uv.x+.03*p.uv.y+.1*sin(.072*p.uv.y);
        c=kind==bridge?rgb(0xe4e4e4):(.647+.314*sin(wave*6.2831853+float3(0,2.0944,4.1888)));
        float edge=abs(frac((p.uv.x+p.uv.y)*.70710678/1.45+.5)-.5);
        float blur=saturate((pixel/scale-.25)/.55);
        alpha=lerp(edge<.11?.87:.12,.44,blur);
    } else {
        if (kind==landmark) clip(p.height-ground);
        float3 n=normalize(p.normal+1e-9);
        if (dot(n,eye)<0) n=-n;
        if (kind==slab || kind==ghost) c*=1-.3*contour(p.height/1.6+seaLevel);
        float lit=kind==slab || kind==mechanism ? shadow(p.light,p.position.xy):1;
        float roughness=kind==landmark?.9:kind==mechanism?(tint==0x83e2ca?.72:tint==0xb7cad6?.82:.95):.86;
        c=shade(n,c,roughness,lit);
    }
    clip(alpha-.02);
    return float4(c*alpha,alpha);
}

// Static line segments and mark instances expanded into screen-aligned
// quads. The contact points remain in scene space for depth testing.
struct LinkVertex {
    float3 a:POSITION0;
    float3 b:POSITION1;
    uint colour:COLOR;
    uint shape:TEXCOORD0;
    float gap:TEXCOORD1;
    float radius:TEXCOORD2;
};
struct LinkPixel {
    float4 position:SV_POSITION;
    float3 ink:COLOR0;
    float2 offset:TEXCOORD0;
    nointerpolation float3 params:TEXCOORD1;
};
LinkPixel OEMLinkVS(LinkVertex v,uint id:SV_VertexID) {
    LinkPixel o;
    float4 a=project(v.a,.35), b=project(v.b,.35);
    float2 d=(b.xy-a.xy)/pixel;
    float extent=length(d);
    float2 x=extent>.001?d/extent:float2(1,0), y=float2(-x.y,x.x);
    float halfSize=v.radius+.5;
    float2 corner=float2(id&1,(id>>1)&1)*2-1;
    float2 shift=corner*halfSize;
    bool end=(id&1)!=0;
    o.position=end?b:a;
    o.position.xy+=(x*shift.x+y*shift.y)*pixel;
    o.offset=float2(shift.x+(end?extent:0),-shift.y);
    o.params=float3(v.radius,v.gap,extent);
    o.ink=rgb(v.colour);
    o.params.y=v.shape?-(float)v.shape:v.gap;
    return o;
}
float4 OEMLinkPS(LinkPixel p) : SV_TARGET {
    float2 t=p.offset;
    float shape=-p.params.y;
    float dist;
    if (shape<=0) {
        float along=clamp(t.x,0,p.params.z);
        if (shape<0 && fmod(along,4-shape)>=4) discard;
        dist=length(float2(t.x-along,t.y));
    } else if (shape==1) dist=max(t.y,1.8*abs(t.x)-t.y);
    else if (shape==2) dist=length(t);
    else dist=max(abs(t.x),abs(t.y));
    float alpha=saturate(p.params.x+.5-dist);
    return float4(p.ink*alpha,alpha);
}

// OEMRouteDrawing. Plane-space paths are uploaded once. The shader advances
// the draw-in and the Aurylene band without replacing textures each frame.
cbuffer RouteView : register(b2) {
    float2 routeCenter; float routeScale; float routePixel;
    float2 routeTime; float runBands; float casing;
    float3 routeAccent; float hasBubble;
};
struct RouteVertex {
    float4 ends:POSITION;
    float4 timing:TEXCOORD0;
    uint2 symbol:TEXCOORD1;
};
struct RoutePixel {
    float4 position:SV_POSITION;
    float2 offset:TEXCOORD0;
    nointerpolation float4 distances:TEXCOORD1;
    nointerpolation uint symbol:TEXCOORD2;
};
// Cubic timing function (.215, .61, .355, 1).
float routeEase(float progress) {
    float x=saturate(progress);
    float t=x;
    [unroll] for (int i=0;i<4;i++) {
        float error=t*(.645+t*(-.225+t*.58))-x;
        t=saturate(t-error/(.645+t*(-.45+t*1.74)));
    }
    return t*(1.83+t*(-.66-t*.17));
}
RoutePixel OEMRouteVS(RouteVertex v,uint id:SV_VertexID) {
    RoutePixel o;
    uint symbol=v.symbol.x;
    float time=routeTime[v.symbol.y]-v.timing.z;
    float total=v.timing.y*routeScale;
    float prefix=v.timing.x*routeScale;
    float2 a=(v.ends.xy-routeCenter)*routeScale;
    float2 d=(v.ends.zw-v.ends.xy)*routeScale;
    float extent=length(d);
    float2 along=extent>.0001?d/extent:float2(1,0);
    float2 across=float2(-along.y,along.x);
    float remain=total*routeEase(time/max(v.timing.w,.0001))-prefix;
    float shown=clamp(remain,0,extent);
    float reach=symbol==8 && hasBubble>0?24:6;
    float2 corner=float2(id&1,(id>>1)&1)*2-1;
    o.offset=corner*reach+float2((id&1)?shown:0,0);
    float2 p=a+along*o.offset.x+across*o.offset.y+float2(0,casing);
    o.position=float4(p*float2(routePixel,-routePixel),0,1);
    if (symbol<5 && shown<=0) o.position=float4(2,2,0,1);
    o.distances=float4(prefix,total,shown,time-v.timing.w);
    o.symbol=symbol;
    return o;
}
float4 OEMRoutePS(RoutePixel p):SV_TARGET {
    uint symbol=p.symbol;
    float3 ink=symbol==0 || symbol==5?rgb(0xfffc51):
               symbol==1?rgb(0xffe524):symbol==2 || symbol==8?rgb(0xfdff95):routeAccent;
    float2 coord=p.offset;
    if (symbol>=5) {
        if (symbol==8 && hasBubble>0) return decal.SampleLevel(decalSampler,coord/48+.5,0);
        float radius=symbol==6?3.5:symbol==7?4:5;
        float r=length(coord);
        float a=saturate(radius+1-r);
        if (symbol==6) a*=saturate(r-radius+1);
        else ink*=saturate(radius-r);
        return float4(ink*a,a);
    }
    float radius=symbol==2?1:symbol==3?1.375:symbol==4?.85:1.25;
    float x=clamp(coord.x,0,p.distances.z);
    float offset=p.distances.x+x;
    float dx=abs(coord.x-x);
    float dash=symbol==0?5:symbol==2?3:symbol==4?4:0;
    if (dash>0) {
        float period=dash+(symbol==2?4:5);
        float u=fmod(offset,period);
        dx+=max(0,min(u-dash,period-u));
    }
    float alpha=saturate(radius+1.5*casing+.5-length(float2(dx,coord.y)));
    if (casing>0) return float4(0,0,0,alpha*.45);
    if (symbol==4) alpha*=.95;
    if (symbol==1 && runBands>0 && p.distances.w>=0) {
        float extent=max(.001,p.distances.y);
        float band=clamp(.15*extent,16,40);
        float delta=abs(frac(offset/extent-p.distances.w/1.55+.5)-.5)*extent;
        ink=lerp(rgb(0xbd1d20),ink,smoothstep(.15,.5,delta/band));
    }
    return float4(ink*alpha,alpha);
}

// OEMPointsPainter and OEMSpriteAtlas. Each instance samples the same
// uploaded SDK icon at all zooms. Compositing in the shader lets the count
// change without painting or uploading that icon again.
cbuffer MarkerView : register(b3) {
    float3 markerAccent; float atlasUnit;
    float markerPixel; float screenPixel; float snapAnchor; float markerPadding;
};
struct MarkerVertex {
    float4 origin:TEXCOORD0;
    float4 plate:TEXCOORD1;
    float4 plateBox:TEXCOORD2;
    float4 icon:TEXCOORD3;
    float4 subIcon:TEXCOORD4;
    float4 badge:TEXCOORD5;
    float4 badgeBox:TEXCOORD6;
    float4 look:TEXCOORD7;
};
struct MarkerPixel {
    float4 position:SV_POSITION;
    float2 local:TEXCOORD0;
    nointerpolation float4 plate:TEXCOORD1;
    nointerpolation float4 plateBox:TEXCOORD2;
    nointerpolation float4 icon:TEXCOORD3;
    nointerpolation float4 subIcon:TEXCOORD4;
    nointerpolation float4 badge:TEXCOORD5;
    nointerpolation float4 badgeBox:TEXCOORD6;
    nointerpolation float4 look:TEXCOORD7;
    nointerpolation float2 flags:TEXCOORD8;
};
MarkerPixel OEMMarkerVS(MarkerVertex v,uint id:SV_VertexID) {
    MarkerPixel o;
    // OEMRules.Marker: disc, drop shadow, pointer and the optional sub icon.
    float2 corner=float2(id&1,(id>>1)&1);
    o.local=lerp(float2(-29,-29),float2(v.subIcon.z>0?56:29,35),corner);
    // OEM's 3D projection snaps to a device pixel. The flat map and its
    // accompanying marker plane move continuously through fractional pans.
    float2 at=snapAnchor>0 ? floor(v.origin.xy/screenPixel+.5)*screenPixel : v.origin.xy;
    o.position=float4((at+o.local)*float2(markerPixel,-markerPixel),v.look.w,1);
    o.flags=v.origin.zw;
    o.plate=v.plate;
    o.plateBox=v.plateBox;
    o.icon=v.icon;
    o.subIcon=v.subIcon;
    o.badge=v.badge;
    o.badgeBox=v.badgeBox;
    o.look=v.look;
    return o;
}
float4 sprite(float4 slot,float2 uv) {
    float2 texel=clamp(uv*slot.zw,.5,slot.zw-.5);
    return decal.SampleLevel(decalSampler,(slot.xy+texel)*atlasUnit,0);
}
float4 markerArt(float4 slot,float4 box,float2 p) {
    if (slot.z==0 || any(p<box.xy) || any(p>box.xy+box.zw)) return 0;
    float4 c=sprite(slot,(p-box.xy)/box.zw);
    return float4(c.rgb*c.a,c.a);
}
float4 markerIcon(float4 slot,float2 p,float box,bool cover) {
    if (slot.z==0 || any(abs(p)>box*.5)) return 0;
    float2 fitted=slot.zw*(box/(cover?min(slot.z,slot.w):max(slot.z,slot.w)));
    if (any(abs(p)>fitted*.5)) return 0;
    // LayerMemoryImage stores premultiplied BGRA, the device atlas is RGBA.
    return sprite(slot,.5+p/fitted).bgra;
}
float4 overMarker(float4 front,float4 back) {
    return front+back*(1-front.a);
}
float4 OEMMarkerPS(MarkerPixel p):SV_TARGET {
    bool bare=p.flags.x>0, inverseGoal=bare && p.flags.y>0;
    float4 c=markerArt(p.plate,p.plateBox,p.local);
    float4 icon=markerIcon(p.icon,p.local,bare?50:32,!bare);
    if (inverseGoal) icon.rgb=icon.a-icon.rgb;
    c=overMarker(icon,c);
    if (p.look.z>0) {
        float a=frac(atan2(p.local.x,-p.local.y)/6.2831853+1);
        float edge=abs(length(p.local)-(bare?27:17));
        float mask=a<=p.look.z?saturate(.5+(1-edge)/screenPixel):0;
        c=overMarker(float4(markerAccent,1)*mask,c);
    }
    float4 sub=markerIcon(p.subIcon,p.local-float2(36,0),40,false);
    c=overMarker(sub*(p.look.y<1?.5:1),c);
    if (p.look.x>0 && !inverseGoal) c.rgb=dot(c.rgb,float3(.30,.59,.11));
    return overMarker(markerArt(p.badge,p.badgeBox,p.local)*p.look.y,c*p.look.y);
}
