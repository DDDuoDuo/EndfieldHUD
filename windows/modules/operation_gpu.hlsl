// Surface layers use encoded, premultiplied sRGB. The disc fades out in
// local coordinates so the same texture can be moved by the HUD compositor.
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
    float4 slab;                  // country top, height, drop, sea flag
    uint4 masks;                  // held, cloudy, prior cloudy, selected country
    uint4 counts;                 // sectors, emblem source side
    float4 colors[32];            // TerraMap.maximumSectors
    Emblem badges[32];
};
Texture2D<float4> relief : register(t0);
Texture2D<uint> owners : register(t1);
Texture2D<float4> fog : register(t2);
Buffer<float> symbols : register(t3);

// TerraSlabPainter gradient stops, in the same encoded colour space as
// the source relief. Aegir has a separate sea palette.
float4 slabFill(float t) {
    if (slab.w > 0) {
        float4 sea = float4(24,56,90,.92);
        return t < .5 ? lerp(float4(6,20,36,.97),sea,2*t) : lerp(sea,float4(150,190,220,.62),2*t-1);
    }
    float4 a = float4(26,27,30,.96), b = float4(84,86,90,.92);
    if (t < .48) return lerp(float4(8,9,10,.98),a,t/.48);
    return t < .78 ? lerp(a,b,(t-.48)/.30) : lerp(b,float4(196,198,202,.82),(t-.78)/.22);
}

float3 countryColor(float2 pos, float3 rgb, float3 grain) {
    // The country's light well and the channel lifts of TerraMist.pixel.
    float3 mist = clamp(226 + dot(grain - .5,float3(18,70,20)),186,248) + float3(0,1,3);
    float3 result = lerp(float3(223,225,227),mist,.95);
    uint target = firstbitlow(masks.w);
    int2 cell = int2(pos * world.z);
    float2 drop = float2(0,slab.z);
    bool face = owners.Load(int3((pos-drop)*world.z,0)) == target;
    if (face) {
        float4 fill = slabFill(saturate((pos.y-slab.x)/(slab.y+slab.z)));
        result = lerp(result,fill.rgb,fill.a);
        float reliefScreen = max(0,dot(rgb,float3(.299,.587,.114)) - 60./255) * .3 * .45;
        result = lerp(result,255.,reliefScreen);
    } else if (owners.Load(int3((pos-2*drop)*world.z,0)) == target) {
        result *= .86;
    }
    bool here = owners.Load(int3(cell,0)) == target;
    bool above = owners.Load(int3(cell-int2(0,1),0)) == target;
    bool left = owners.Load(int3(cell-int2(1,0),0)) == target;
    if (here != above || here != left) {
        float3 hue = colors[target].rgb;
        result = here != above && here ? hue*.78 : lerp(hue,255.,here != above ? .22 : .08);
    } else if (here && !face) result = lerp(result,255.,.88);
    return result;
}

float4 OpTerra(float4 p : SV_Position) : SV_Target {
    float2 uv = p.xy * view.z;
    float r = length(uv - .5) * 2;
    if (r >= 1) return 0;
    float2 pos = (lerp(corners.xy, corners.zw, uv.y) + float2(uv.x * view.x, 0))
               / lerp(1, view.y, uv.y);
    float shade = 27, tint = 0;
    float3 color = 0;
    float3 scene = masks.w ? float3(223,225,227) : shade.xxx;
    if (all(pos >= 0) && all(pos < world.xy)) {
        uint w, h;
        relief.GetDimensions(w, h);
        float3 rgb = relief.Load(int3(pos * float2(w,h) / world.xy,0)).rgb;
        if (masks.w) {
            float2 f = (pos - clouds.xy) * clouds.z;
            fog.GetDimensions(w,h);
            float3 grain = all(f >= 0) && all(f < float2(w,h)) ? fog.Load(int3(f,0)).rgb : .5;
            scene = countryColor(pos,rgb,grain);
        } else {
            shade = 22 + 255 * dot(rgb, float3(.13,.32,.05));
            uint2 cell = uint2(pos * world.z);
            uint id = owners.Load(int3(cell,0));
            if (id < counts.x) {
                uint bit = 1u << id;
                bool held = (masks.x & bit) != 0;
                bool border = (cell.x > 0 && owners.Load(int3(cell - uint2(1,0),0)) != id)
                           || (cell.y > 0 && owners.Load(int3(cell - uint2(0,1),0)) != id);
                color = colors[id].rgb;
                tint = held || !masks.x ? .50 : .28;
                if ((masks.y | masks.z) & bit) {
                    float2 f = (pos - clouds.xy) * clouds.z;
                    fog.GetDimensions(w,h);
                    if (all(f >= 0) && all(f < float2(w,h))) {
                        float4 grain = fog.Load(int3(f,0));
                        float dissolve = saturate((view.w - .70 * grain.a) / .30);
                        float opacity = lerp((masks.z & bit) ? 1.0 : 0.0, (masks.y & bit) ? 1.0 : 0.0, dissolve);
                        shade = lerp(shade, .22 * shade + 255 * dot(grain.rgb, float3(.27,.26,.12)), opacity);
                        tint *= 1 - .65 * opacity;
                    }
                }
                if (border) { shade += held ? 93 : 55; tint *= .6; }
            } else shade *= .49;
            scene = lerp(shade.xxx,color,tint);
        }
    }
    // WorldMapCanvas.headerScrim: dense shoulder above the title, then
    // 142 demo px of feather. Compose before applying the disc's alpha.
    float y = uv.y * clouds.w;
    float knee = world.w - 35 * clouds.w / 850;
    float end = world.w + 142 * clouds.w / 850;
    float veil = y < knee ? lerp(1.,.88,y/knee) : .88*saturate((end-y)/(end-knee));
    float alpha = r < .52 ? 1 : r < .74 ? 1 - .45 * (r - .52) / .22 : .55 * (1 - r) / .26;
    return float4(saturate(lerp(scene / 255,.04,veil)) * alpha, alpha);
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
float4 OpEmblemColor(EmblemVertex v) : SV_Target {
    uint id = v.instance / 2;
    Emblem e = badges[id];
    int2 coord = (int2(v.position.xy) - v.origin) * int(counts.y) / e.rect.z - e.crop.xy;
    if (any(coord < 0) || any(coord >= e.crop.zw)) return 0;
    float a = symbols[e.rect.w + coord.y * e.crop.z + coord.x];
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
