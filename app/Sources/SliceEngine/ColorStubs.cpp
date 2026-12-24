// Missing GUI-side helpers for the iOS libslic3r build.
//
// libslic3r's FlushVolCalc.cpp calls RGB2HSV, which upstream implements in
// src/slic3r (the wxWidgets application layer) -- not part of the iOS core.
// Provide the same conversion here: inputs in [0,1], h in [0,360], s/v in [0,1].
#include <algorithm>
#include <cmath>

void RGB2HSV(float r, float g, float b, float *h, float *s, float *v)
{
    const float Cmax  = std::max(std::max(r, g), b);
    const float Cmin  = std::min(std::min(r, g), b);
    const float delta = Cmax - Cmin;

    if (std::abs(delta) < 0.001f)
        *h = 0.f;
    else if (Cmax == r)
        *h = 60.f * std::fmod((g - b) / delta, 6.f);
    else if (Cmax == g)
        *h = 60.f * ((b - r) / delta + 2.f);
    else
        *h = 60.f * ((r - g) / delta + 4.f);

    if (*h < 0.f)
        *h += 360.f;

    *s = std::abs(Cmax) < 0.001f ? 0.f : delta / Cmax;
    *v = Cmax;
}

