/// Compiled at launch: there is no Metal compiler on the build machine.
enum Shaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Frame {
        float4x4 viewProjection;
        float4   eye;            // xyz
        float4   keyLight;       // direction to the light
        float4   background;
        float4   accent;
        float2   viewport;       // pixels
        float    dark;           // 1 in dark mode
        float    pixelScale;
    };

    // ------------------------------------------------------------- models

    struct Draw {
        float4x4 model;
        float4   color;
        float    outside;        // 1 when out of the printable area
        float    lift;           // towards the camera, for overlays on a surface
        float    flat;           // 1: unlit
        float    pad;
    };

    struct Surface { float4 position [[position]]; float3 world; float3 seen; };

    vertex Surface model_vertex(uint id [[vertex_id]], const device packed_float3 *points [[buffer(0)]],
                                constant Frame &frame [[buffer(1)]], constant Draw &draw [[buffer(2)]]) {
        Surface out;
        float4 world = draw.model * float4(float3(points[id]), 1);
        out.world = world.xyz;
        out.seen = frame.eye.xyz - world.xyz;
        world.xyz += normalize(out.seen) * draw.lift;
        out.position = frame.viewProjection * world;
        return out;
    }

    static float3 shade(float3 base, float3 normal, float3 toEye, constant Frame &frame) {
        float key  = saturate(dot(normal, frame.keyLight.xyz));
        float fill = saturate(dot(normal, normalize(toEye)));
        float sky  = normal.z * 0.5 + 0.5;
        float3 halfway = normalize(frame.keyLight.xyz + normalize(toEye));
        float gloss = pow(saturate(dot(normal, halfway)), 28.0) * 0.10;
        float light = 0.30 + 0.20 * sky + 0.38 * key + 0.20 * fill;
        return base * light + gloss;
    }

    fragment float4 model_fragment(Surface in [[stage_in]], constant Frame &frame [[buffer(1)]], constant Draw &draw [[buffer(2)]]) {
        if (draw.flat > 0.5) return draw.color;
        // Facet normals straight from the surface: sharp edges, no normal buffer,
        // and right for either winding order.
        float3 normal = normalize(cross(dfdx(in.world), dfdy(in.world)));
        if (dot(normal, in.seen) < 0) normal = -normal;
        float3 color = shade(draw.color.rgb, normal, in.seen, frame);
        if (draw.outside > 0.5) {
            float stripe = step(0.5, fract((in.position.x + in.position.y) / (18.0 * frame.pixelScale)));
            color = mix(color, float3(0.92, 0.22, 0.20), 0.45 + 0.25 * stripe);
        }
        return float4(color, 1) * draw.color.a;
    }

    // ------------------------------------------------- shadow on the plate

    vertex Surface shadow_vertex(uint id [[vertex_id]], const device packed_float3 *points [[buffer(0)]],
                                 constant Frame &frame [[buffer(1)]], constant Draw &draw [[buffer(2)]]) {
        Surface out;
        float3 world = (draw.model * float4(float3(points[id]), 1)).xyz;
        // Light from almost straight above keeps the shadow close to the object.
        float3 light = normalize(float3(frame.keyLight.xy * 0.35, 1.0));
        world -= light * (max(world.z, 0.0) / light.z);
        world.z = 0.02;
        out.world = world;
        out.seen = float3(0, 0, 1);
        out.position = frame.viewProjection * float4(world, 1);
        return out;
    }
    fragment float4 shadow_fragment(Surface in [[stage_in]], constant Frame &frame [[buffer(1)]]) {
        return float4(0, 0, 0, mix(0.16, 0.34, frame.dark));
    }

    // -------------------------------------------------------------- plate

    struct PlateInfo { float2 size; float radius; float below; };
    struct PlatePoint { float4 position [[position]]; float2 uv; };

    vertex PlatePoint plate_vertex(uint id [[vertex_id]], constant Frame &frame [[buffer(1)]], constant PlateInfo &plate [[buffer(2)]]) {
        float2 corner = float2(id & 1, id >> 1);
        float2 margin = float2(6);
        PlatePoint out;
        out.uv = -margin + corner * (plate.size + 2 * margin);
        out.position = frame.viewProjection * float4(out.uv, 0, 1);
        return out;
    }

    static float grid(float2 p, float step, float width) {
        float2 g = abs(fract(p / step - 0.5) - 0.5) * step;
        float2 w = fwidth(p);
        float2 line = 1 - smoothstep(w * (width - 0.5), w * (width + 0.5), g);
        // Fade out where lines would merge into a grey haze.
        float2 fade = saturate(1 - w * 5 / step);
        return max(line.x * fade.x, line.y * fade.y);
    }

    fragment float4 plate_fragment(PlatePoint in [[stage_in]], constant Frame &frame [[buffer(1)]], constant PlateInfo &plate [[buffer(2)]],
                                   constant float4 *excluded [[buffer(3)]], constant uint &excludedCount [[buffer(4)]]) {
        float2 middle = plate.size * 0.5;
        float2 q = abs(in.uv - middle) - middle + plate.radius;
        float edge = length(max(q, 0)) + min(max(q.x, q.y), 0.0) - plate.radius;
        float aa = fwidth(edge);
        float inside = 1 - smoothstep(-aa, aa, edge);
        float3 base = mix(float3(0.985), float3(0.215, 0.215, 0.225), frame.dark);
        float3 ink  = mix(float3(0.0), float3(1.0), frame.dark);
        float3 color = base;
        color = mix(color, ink, grid(in.uv, 10, 0.5) * 0.055);
        color = mix(color, ink, grid(in.uv, 50, 0.7) * 0.085);
        for (uint i = 0; i < excludedCount; ++i) {
            float4 r = excluded[i];
            if (in.uv.x >= r.x && in.uv.y >= r.y && in.uv.x <= r.z && in.uv.y <= r.w) {
                float stripe = step(0.5, fract((in.uv.x + in.uv.y) / 5.0));
                color = mix(color, ink, 0.05 + 0.07 * stripe);
            }
        }
        float rim = 1 - smoothstep(aa * 0.6, aa * 1.6, abs(edge + aa));
        color = mix(color, ink, rim * 0.20);
        float alpha = inside * mix(1.0, 0.35, plate.below);
        return float4(color, 1) * alpha;
    }

    // ---------------------------------------------------------- toolpaths

    struct Segment { packed_float3 a; packed_float3 b; float width; float height; uint order; uint bits; };
    struct PathInfo {
        float4 colors[32];
        uint   hidden;           // bit per role
        uint   order;            // moves up to this one in the top layer
        uint   topLayer;         // 1 while drawing the top layer
        uint   mode;             // 0 role, 1 filament, 2 scalar
        float2 range;            // scalar range
        float2 pad;
    };
    struct PathPoint { float4 position [[position]]; float3 normal; float3 seen; float3 color [[flat]]; };

    static float3 ramp(float t) {
        const float3 stops[6] = { float3(0.16,0.35,0.80), float3(0.10,0.62,0.78), float3(0.20,0.72,0.42),
                                  float3(0.72,0.78,0.20), float3(0.96,0.62,0.14), float3(0.86,0.22,0.18) };
        float x = saturate(t) * 5;
        int i = min(int(x), 4);
        return mix(stops[i], stops[i + 1], x - i);
    }

    vertex PathPoint path_vertex(uint id [[vertex_id]], uint instance [[instance_id]], const device Segment *segments [[buffer(0)]],
                                 constant Frame &frame [[buffer(1)]], constant PathInfo &info [[buffer(2)]], const device float *values [[buffer(3)]]) {
        // A box around the extruded line: 4 sides of 2 triangles.
        const uint corners[24] = { 0,1,5, 0,5,4,  1,2,6, 1,6,5,  2,3,7, 2,7,6,  3,0,4, 3,4,7 };
        const float2 profile[4] = { float2(-1, -1), float2(1, -1), float2(1, 1), float2(-1, 1) };
        Segment s = segments[instance];
        uint role = s.bits & 31, kind = (s.bits >> 5) & 3, filament = (s.bits >> 7) & 31;
        PathPoint out;
        bool gone = (kind == 0 && ((info.hidden >> role) & 1)) || (info.topLayer && s.order > info.order);
        if (gone) { out.position = float4(2, 2, 2, 1); out.normal = float3(0); out.seen = float3(0); out.color = float3(0); return out; }

        float3 a = float3(s.a), b = float3(s.b);
        float3 along = b - a;
        float span = length(along);
        along = span > 1e-5 ? along / span : float3(1, 0, 0);
        float3 side = abs(along.z) > 0.99 ? float3(1, 0, 0) : normalize(cross(float3(0, 0, 1), along));
        float3 up = cross(along, side);
        float2 half_ = kind == 0 ? float2(max(s.width, 0.05), max(s.height, 0.05)) * 0.5 : float2(0.05);

        uint corner = corners[id];
        float2 p = profile[corner & 3];
        float3 center = corner < 4 ? a - along * half_.x * 0.8 : b + along * half_.x * 0.8;
        // The nozzle is at the top of the line it lays down.
        if (kind == 0) center.z -= half_.y;
        float3 offset = side * p.x * half_.x + up * p.y * half_.y;
        float3 world = center + offset;
        out.position = frame.viewProjection * float4(world, 1);
        out.normal = normalize(side * p.x * 0.75 + up * p.y);
        out.seen = frame.eye.xyz - world;
        if (kind != 0) out.color = kind == 1 ? float3(0.35, 0.50, 0.75) : float3(0.75, 0.65, 0.20);
        else if (info.mode == 0) out.color = info.colors[role].rgb;
        else if (info.mode == 1) out.color = info.colors[filament].rgb;
        else out.color = ramp((values[instance] - info.range.x) / max(info.range.y - info.range.x, 1e-5));
        return out;
    }
    fragment float4 path_fragment(PathPoint in [[stage_in]], constant Frame &frame [[buffer(1)]]) {
        return float4(shade(in.color, normalize(in.normal), in.seen, frame), 1);
    }

    // ------------------------------------------------ outline of a selection

    fragment float4 mask_fragment(Surface in [[stage_in]], constant Draw &draw [[buffer(2)]]) { return draw.color; }

    struct Screen { float4 position [[position]]; float2 uv; };
    vertex Screen screen_vertex(uint id [[vertex_id]]) {
        Screen out;
        out.uv = float2((id << 1) & 2, id & 2);
        out.position = float4(out.uv * float2(2, -2) + float2(-1, 1), 0, 1);
        return out;
    }
    // The mask holds "selected" in red and "hovered" in green.
    fragment float4 outline_fragment(Screen in [[stage_in]], texture2d<float> mask [[texture(0)]], constant Frame &frame [[buffer(1)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float2 here = mask.sample(s, in.uv).rg;
        float2 around = 0;
        for (int i = 0; i < 12; ++i) {
            float angle = float(i) * 0.5235988;
            around = max(around, mask.sample(s, in.uv + float2(cos(angle), sin(angle)) * 2.2 * frame.pixelScale / frame.viewport).rg);
        }
        float2 edge = saturate(around - here);
        float alpha = max(edge.r, edge.g * 0.55);
        if (alpha < 0.01) discard_fragment();
        return float4(frame.accent.rgb, 1) * alpha;
    }
    """
}
