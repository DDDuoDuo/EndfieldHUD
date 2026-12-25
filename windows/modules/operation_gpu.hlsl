// Surface layers use encoded, premultiplied sRGB. The compositor masks
// the complete terrain, route, labels and player with one radial ramp.
float4 OpScreen(uint id : SV_VertexID) : SV_Position {
    return float4(id == 1 ? 3 : -1, id == 2 ? -3 : 1, 0, 1);
}

// The world is flat or tilted around x. Unprojecting the four corners in
// Rust gives a projective transform, including any country enlargement.
struct Emblem {
    int4 rect; // left, top, length, mask start
    int4 crop; // crop x, crop y, width, height
};
cbuffer Terra : register(b0) {
    float4 corners;               // top left, weighted bottom left
    float4 view;                  // top span, bottom weight, inverse side, dissolve
    float4 world;                 // size, inverse owner stride, header bottom
    float4 clouds;                // origin, inverse stride, box size
    float4 countryUV;             // static country art in original world units
    float4 transition;            // country opacity and slab drop
    float4 player;                // beam centre and pin scale
    float4 warp;                  // centroid for the enlarged fog field
    float4 opening;               // survey layers and player opacity
    uint4 masks;                  // held, cloudy, prior cloudy, selected country
    uint4 counts;                 // sectors, emblem source side
    float4 colors[32];            // x: label opacity, w: emblem ink
    Emblem badges[32];
};
Texture2D<float4> relief : register(t0);
Texture2D<uint> owners : register(t1);
Texture2D<float4> fog : register(t2);
Buffer<float> symbols : register(t3);

Texture2D<float4> countryArt : register(t4);
Texture2D<float4> halo : register(t5);
Texture2D<float4> beam : register(t6);
Buffer<int2> fieldWarp : register(t7);
Texture2D<float4> clearing : register(t8);
Texture2D<float4> outlines : register(t9);
Texture2D<float> cloud : register(t10);
Texture2D<float> priorCloud : register(t11);
Texture2D<float4> edgeCells : register(t12);
SamplerState linearArt : register(s0);

float3 countryColor(float2 pos) {
    float2 enlarged = (pos-warp.xy)/transition.z+warp.xy;
    float2 f = (enlarged - clouds.xy) * clouds.z;
    uint w,h;
    fog.GetDimensions(w,h);
    float3 mist = float3(223,225,227);
    if (all(f >= 0) && all(f < float2(w,h))) {
        float3 grain = fog.SampleLevel(linearArt,f/float2(w,h),0).rgb;
        float gray = clamp(226 + dot(grain - .5,float3(18,70,20)),186,248);
        int2 offset = fieldWarp[uint(f.y)*w+uint(f.x)];
        float2 samplePoint = pos+float2(offset)*transition.z/clouds.z;
        float2 coordinates = (samplePoint-countryUV.xy)*countryUV.zw;
        float m = 1-clearing.SampleLevel(linearArt,coordinates,0).r;
        float thin = .95*smoothstep(.16,.9,m+dot(grain.rb-.5,float2(.30,.34)));
        float2 edge = min(enlarged,world.xy-enlarged);
        float cover = 1-saturate(min(edge.x,edge.y)/48);
        float3 ground = relief.SampleLevel(linearArt,enlarged/world.xy,0).rgb*255;
        mist = lerp(ground,gray.xxx+float3(0,1,3),lerp(thin,1.,cover));
    }
    float2 uv = (pos-countryUV.xy)*countryUV.zw;
    float4 artwork = countryArt.SampleLevel(linearArt,uv,0);
    float3 result = 255*artwork.rgb + (1-artwork.a)*mist;
    // Only the dropped face screens the relief. The prepainted outline,
    // bevel and shadow use the Rust sector paths, independent of grid pitch.
    float2 base = pos - float2(0,transition.y);
    if (artwork.a>.6 && all(base >= 0) && all(base < world.xy) &&
        owners.Load(int3(base * world.z,0)) == uint(firstbitlow(masks.w))) {
        float3 rgb = relief.SampleLevel(linearArt,base/world.xy,0).rgb;
        float gain = max(0,dot(rgb,float3(.299,.587,.114))-60./255)*.3*.45;
        result = lerp(result,255.,gain);
    }
    return result;
}

// Ground light from WorldMapPinMarker, with the tinted
// beam screened over the terrain. Local coordinates are v1.2.0 pin units.
float3 drawPlayer(float3 scene,float2 box) {
    if (player.z<=0 || opening.y<=0) return scene;
    float2 p = (box-player.xy)/player.z;
    if (abs(p.x)>24 || p.y < -106 || p.y>26) return scene;
    float3 terrain = scene;
    float4 h = halo.SampleLevel(linearArt,p/float2(48,52)+.5,0);
    scene = lerp(scene,h.rgb,h.a*.149);
    float ring = saturate(.5+player.z*(.275-abs(length(p)-8)));
    scene = lerp(scene,float3(1,.9898965,.3056604),.65*ring);
    float4 b = beam.SampleLevel(linearArt,(p+float2(3,106))/float2(6,102),0);
    scene += (1-scene)*b.rgb*(b.a*.72);
    return lerp(terrain,scene,opening.y);
}

float4 OpTerra(float4 p : SV_Position) : SV_Target {
    float2 uv = p.xy * view.z;
    float r = length(uv - .5) * 2;
    if (r >= 1) return 0;
    float2 pos = (lerp(corners.xy, corners.zw, uv.y) + float2(uv.x * view.x, 0))
               / lerp(1, view.y, uv.y);
    float3 scene = float3(7,8,8);
    if (transition.x < 1) {
        if (all(pos >= 0) && all(pos < world.xy)) {
            float2 coords = pos/world.xy;
            scene = relief.SampleLevel(linearArt,coords,0).rgb*255;
            // TerraFogField. Both ends of a dissolve are cached reduced fields,
            // sampled at the warped coordinate from the packaged noise atlas.
            if (opening.x>0 && (masks.y | masks.z)) {
                float2 f = (pos-clouds.xy)*clouds.z;
                uint w,h;
                fog.GetDimensions(w,h);
                float4 grain = fog.SampleLevel(linearArt,f/float2(w,h),0);
                float2 delta = float2(fieldWarp[uint(f.y)*w+uint(f.x)]);
                float2 sampleUV = (clamp(f+delta,0.,float2(w,h)-1)+1)/float2(w,h);
                float density = cloud.SampleLevel(linearArt,sampleUV,0);
                if (masks.y!=masks.z) {
                    float t = smoothstep(0.,1.,view.w*1.7-.7*grain.a);
                    density = lerp(priorCloud.SampleLevel(linearArt,sampleUV,0),density,t);
                }
                float rough = dot(grain.rb-.5,float2(.50,.55))*(1-1.2*abs(density-.5));
                float a = smoothstep(.26,.74,density+rough);
                float gray = clamp(200 + dot(grain.rgb-.5,float3(60,290,46)) - (1-a)*20,112,246);
                scene = lerp(scene,gray.xxx+float3(0,1,5),a*opening.x);
            }
            float4 lines = outlines.SampleLevel(linearArt,coords,0)*opening.x;
            scene = scene*(1-lines.a)+255*lines.rgb;
        }
        // The Rust edge grid contains the same broken steps and line reach
        // as TerraEdge. Carry the brighter of adjacent lines over each seam.
        float2 grid=(pos-warp.zw)/34;
        uint gw,gh;
        edgeCells.GetDimensions(gw,gh);
        if (all(grid>=0) && all(grid<float2(gw,gh))) {
            int2 cell=int2(grid);
            float2 tile=edgeCells.Load(int3(cell,0)).rg;
            scene=lerp(scene,float3(7,8,8),tile.r);
            float2 local=frac(grid);
            float2 lineWidth=max(fwidth(grid),.002);
            float2 aa=saturate(.5+(.65/34-min(local,1-local))/lineWidth);
            if (any(aa>0)) {
                float2 next=float2(edgeCells.Load(int3(cell+int2(local.x<.5?-1:1,0),0)).g,
                                   edgeCells.Load(int3(cell+int2(0,local.y<.5?-1:1),0)).g);
                aa*=max(next,tile.g);
                scene=lerp(scene,float3(225,230,235),max(aa.x,aa.y));
            }
        }
    }
    if (transition.x > 0) scene = lerp(scene,countryColor(pos),transition.x);
    // WorldMapCanvas.headerScrim: dense shoulder above the title, then
    // 142 demo px of feather. Compose before applying the disc's alpha.
    float y = uv.y * clouds.w;
    float knee = world.w - 35 * clouds.w / 850;
    float end = world.w + 142 * clouds.w / 850;
    float veil = y < knee ? lerp(1.,.88,y/knee) : .88*saturate((end-y)/(end-knee));
    float3 composed = drawPlayer(lerp(scene/255,.04,veil),uv*clouds.w);
    return float4(saturate(composed),1);
}

// Two small quads per emblem, shade then ink. The blend state preserves the
// disc's existing alpha. The immutable masks stay in their native packed order.
struct EmblemVertex {
    float4 position : SV_Position;
    nointerpolation uint instance : TEXCOORD0;
    nointerpolation int2 origin : TEXCOORD1;
};
EmblemVertex OpEmblem(uint id : SV_VertexID, uint instance : SV_InstanceID) {
    EmblemVertex v;
    int4 rect = badges[instance / 2].rect;
    int shift = (instance & 1) ? 0 : max(1,rect.z / 12);
    v.origin = rect.xy + int2(-shift,shift);
    v.instance = instance;
    float2 corner = float2(id == 1 || id == 4 || id == 5, id == 2 || id == 3 || id == 5);
    float2 screen = (v.origin + corner * rect.z) * view.z;
    v.position = float4(screen * float2(2,-2) + float2(-1,1),0,1);
    return v;
}
float emblemCoverage(Emblem e, int2 coord) {
    coord -= e.crop.xy;
    if (any(coord < 0) || any(coord >= e.crop.zw)) return 0;
    return symbols[e.rect.w + coord.y * e.crop.z + coord.x];
}
float4 OpEmblemColor(EmblemVertex v) : SV_Target {
    uint id = v.instance / 2;
    Emblem e = badges[id];
    // The trimmed mask is a packed buffer. Sample the pixel footprint
    // symmetrically so thin emblem strokes survive minification.
    float stepSize = float(counts.y) / e.rect.z;
    float2 center = (v.position.xy - v.origin) * stepSize;
    int2 lo = int2(floor(center - stepSize * .25));
    int2 hi = int2(floor(center + stepSize * .25));
    float a = .25 * (emblemCoverage(e,lo) + emblemCoverage(e,hi) +
                     emblemCoverage(e,int2(lo.x,hi.y)) + emblemCoverage(e,int2(hi.x,lo.y)));
    a *= (1-transition.x)*colors[id].x;
    float ink = (v.instance & 1) ? colors[id].w : 0;
    return float4(ink.xxx * a,a);
}

// DEPLOY. A single draw instances the original hexagonal land and three
// square prisms for each revealed site. The camera also drives the HUD tags.
cbuffer Briefing : register(b1) {
    float4 across, down, forward;
    float4 sector; // colour, tile reveal
    float4 accent; // highlight, inverse side
    float4 sites[3]; // centre, elevation, reveal
    float tileRadius;
    uint tileCount;
    float2 padding;
};
Buffer<float4> geometry : register(t4); // two unit prisms followed by cell records
struct ReliefVertex { float4 position : SV_Position; float3 color : COLOR0; };

ReliefVertex OpBriefing(uint vertex : SV_VertexID, uint instance : SV_InstanceID) {
    ReliefVertex v;
    float3 pos;
    float3 color;
    if (instance < tileCount) {
        float4 tile = geometry[54+36+instance];
        float4 hex = geometry[vertex];
        float rise = saturate((sector.a - tile.w) / .48);
        pos = float3(tile.xy + hex.xy * tileRadius, -.075 + hex.z * rise * (tile.z + .075));
        color = sector.rgb * (.55 + tile.z * 5) * abs(hex.w);
        if (rise <= 0) pos = 0;
    } else {
        uint index = instance - tileCount;
        float4 site = sites[index / 3];
        uint part = index % 3;
        float4 corner = geometry[54 + min(vertex,35u)];
        float height = .095 * site.w;
        float radius = part == 0 ? .021 : part == 1 ? .03 : .003;
        float bottom = part == 0 ? 0 : part == 1 ? height : height + .008;
        float rise = part == 0 ? height : part == 1 ? .008 : height * .4;
        pos = float3(site.xy + corner.xy * radius, site.z + bottom + corner.z * rise);
        bool wall = corner.w < 0;
        color = part == 0 ? (wall ? 189./255. : .97).xxx :
                part == 1 && wall ? (119./255.).xxx : accent.rgb;
        color *= abs(corner.w);
        if (site.w <= 0) pos = 0;
    }
    float4 worldPoint = float4(pos,1);
    float z = dot(worldPoint,forward);
    v.position = float4(dot(worldPoint,across), dot(worldPoint,down), z-.005,z);
    v.color = color;
    return v;
}

float4 faded(float3 color,float2 uv) {
    float alpha = saturate((1 - length(uv - .5) * 2) * 7);
    return float4(saturate(color) * alpha,alpha);
}
float4 OpGrid(float4 p : SV_Position) : SV_Target {
    float2 uv = p.xy * accent.w;
    float level = any((uint2(uv * 430) % 18u) == 0) ? 17 : 5;
    return faded(float3(level,level+1,level+1)/255,uv);
}
float4 OpRelief(ReliefVertex v) : SV_Target {
    return faded(v.color,v.position.xy * accent.w);
}
