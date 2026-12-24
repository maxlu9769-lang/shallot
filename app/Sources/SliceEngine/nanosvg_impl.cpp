// nanosvg is header-only (implementation opted in by the GUI in the desktop
// build). libslic3r's NSVGUtils.cpp calls nsvgParse/nsvgParseFromFile and needs
// exactly one implementation in the link, so provide it for the iOS core.
#if BAMBU_HAVE_LIBSLIC3R
#define NANOSVG_IMPLEMENTATION
#include "nanosvg.h"
#endif
