/*
 * Bambu Studio iOS — document session (C ABI v3).
 *
 * One `bs_session` is one open project, exactly like the desktop "Plater":
 * a Slic3r::Model, its plates, the official preset system (PresetBundle) and
 * the slice result of every plate.
 *
 * Conventions
 *  - Every `char *` returned by the engine is UTF-8, heap allocated and must be
 *    released with bs_string_free().
 *  - Object / instance / volume ids are Slic3r ObjectIDs: stable across edits
 *    and undo, unlike list indices.
 *  - All functions may be called from any thread. Slicing works on a snapshot,
 *    so the document stays editable while a slice is running.
 *  - Matrices are column-major 4x4 doubles, millimetres, Z up.
 */
#ifndef SLICE_ENGINE_H
#define SLICE_ENGINE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define BS_OK 0
#define BS_ERR_INVALID_ARG (-1)
#define BS_ERR_IO (-2)
#define BS_ERR_PARSE (-3)
#define BS_ERR_OOM (-5)
#define BS_CANCELLED (-20)
#define BS_BUSY (-21)
#define BS_FAILED (-22)

typedef struct bs_session bs_session;

/* percent is 0...100, or -1 when the step has no measurable progress. */
typedef void (*bs_progress_fn)(void *context, int32_t percent, const char *message);

/* ---- library ------------------------------------------------------------ */

/* Looks up a text of the engine itself, which is written in Chinese, in the tables of
 * the app. Returns a malloc'ed string, or NULL to keep the text. Any thread. */
typedef char *(*bs_text_fn)(const char *text);

/* Loads the official system presets, the user presets and the translations.
 * resources_dir: contains profiles/BBL.json, profiles/BBL/, i18n/<language>.json, ...
 * data_dir:      writable; user presets and the last selections live here.
 * language:      for texts of Bambu Studio: settings, slicer messages. English if unknown.
 * text:          for texts of the engine itself, may be NULL.
 * Slow (thousands of JSON files): call once, off the main thread. */
int32_t bs_library_open(const char *resources_dir, const char *data_dir, const char *temporary_dir,
                        const char *language, bs_text_fn text, char **out_error);

/* A text of Bambu Studio in the language of the library. */
char *bs_library_text(const char *english);

/* Metadata of every slicing option (label, type, limits, enum values, ...). */
char *bs_library_option_schema(void);

void bs_string_free(char *text);

/* ---- session ------------------------------------------------------------ */

bs_session *bs_session_create(void);
void bs_session_destroy(bs_session *session);

#define BS_OPEN_PROJECT 0  /* replace the document; a 3MF brings its presets  */
#define BS_OPEN_GEOMETRY 1 /* add the geometry to the current plate           */

int32_t bs_session_open(bs_session *session, const char *path, int32_t mode,
                        bs_progress_fn progress, void *context, char **out_error);

/* Whole document as JSON: plates, objects, instances, filaments, presets. */
char *bs_session_state(bs_session *session);

/* Runs one edit. `command` is {"op": "...", ...}; the reply always contains
 * "ok" and, when it is false, a readable "error". */
char *bs_session_command(bs_session *session, const char *command);

/* Values of one settings scope: "print", "printer", "filament",
 * "object:<id>", "volume:<id>" or "plate:<index>". */
char *bs_session_settings(bs_session *session, const char *scope);

/* ---- geometry ----------------------------------------------------------- */

typedef struct bs_indexed_mesh {
    float *vertices;       /* xyz triples */
    uint32_t *indices;     /* 3 per triangle */
    uint32_t vertex_count;
    uint32_t index_count;
} bs_indexed_mesh;

void bs_indexed_mesh_free(bs_indexed_mesh *mesh);

/* Mesh of one volume in its own coordinates. */
int32_t bs_session_volume_mesh(bs_session *session, uint64_t volume_id, bs_indexed_mesh *out);

/* Painted facets of one volume. layer: 0 support, 1 seam, 2 colour, 3 fuzzy skin.
 * state: 1 enforcer / filament 1, 2 blocker / filament 2, ... */
int32_t bs_session_painted_mesh(bs_session *session, uint64_t volume_id, int32_t layer,
                                int32_t state, bs_indexed_mesh *out);

/* Sets one instance's transform without creating an undo step (live drag).
 * Use the "transform" command to commit. */
int32_t bs_session_preview_matrix(bs_session *session, uint64_t instance_id, const double *matrix16);

typedef struct bs_ray_hit {
    uint64_t object_id;
    uint64_t instance_id;
    uint64_t volume_id;
    int32_t facet;
    double point[3];   /* world */
    double normal[3];  /* world, unit length */
    double distance;
} bs_ray_hit;

/* Nearest model part hit by a world-space ray. Returns 1 on hit, 0 on miss. */
int32_t bs_session_raycast(bs_session *session, const double *origin3, const double *direction3,
                           bs_ray_hit *out);

/* One brush dab along a ray; between "paint.begin" and "paint.end" commands.
 * Returns the id of the painted volume, or 0 when the ray misses. */
uint64_t bs_session_paint(bs_session *session, const double *origin3, const double *direction3,
                          double radius_mm, int32_t state);

/* The same with a paint bucket: fills the area around the hit that has one colour and no
 * edge sharper than angle_deg. */
uint64_t bs_session_fill(bs_session *session, const double *origin3, const double *direction3,
                         double angle_deg, int32_t state);

/* ---- slicing ------------------------------------------------------------ */

/* Slices one plate and writes its G-code. Blocks; call off the main thread. */
int32_t bs_session_slice(bs_session *session, int32_t plate_index, const char *gcode_path,
                         bs_progress_fn progress, void *context, char **out_error);
void bs_session_cancel_slice(bs_session *session);

typedef struct bs_path_segment {
    float ax, ay, az;
    float bx, by, bz;
    float width, height;
    float feedrate;     /* mm/s */
    float flow;         /* mm3/s */
    float fan;          /* percent */
    float temperature;  /* degC */
    uint32_t layer;     /* 0-based */
    uint32_t order;     /* print order inside the layer */
    uint8_t role;       /* Slic3r::ExtrusionRole; 0 for travel */
    uint8_t kind;       /* 0 extrusion, 1 travel, 2 wipe */
    uint8_t filament;   /* 0-based */
    uint8_t reserved;
} bs_path_segment;

typedef struct bs_path_layer {
    float z;
    float seconds;
    uint32_t first;     /* index of the first segment */
    uint32_t extrusions;/* extrusion segments, first in the layer */
    uint32_t count;     /* all segments, travels last */
} bs_path_layer;

typedef struct bs_toolpath {
    const bs_path_segment *segments;
    uint64_t segment_count;
    const bs_path_layer *layers;
    uint32_t layer_count;
    void *owner; /* keeps the data alive until bs_toolpath_free() */
} bs_toolpath;

/* Toolpath of a sliced plate in plate-local coordinates. Not a copy: the data is
 * shared with the session and stays valid after the plate is sliced again. */
int32_t bs_session_toolpath(bs_session *session, int32_t plate_index, bs_toolpath *out);
void bs_toolpath_free(bs_toolpath *toolpath);

/* ---- files -------------------------------------------------------------- */

/* kind: 0 plate (iso), 1 plate without lighting, 2 top view, 3 pick ids. */
int32_t bs_session_set_thumbnail(bs_session *session, int32_t plate_index, int32_t kind,
                                 uint32_t width, uint32_t height, const uint8_t *rgba);

/* Saves the editable project (.3mf). */
int32_t bs_session_save(bs_session *session, const char *path, char **out_error);

/* Writes the .gcode.3mf a printer accepts for one sliced plate. */
int32_t bs_session_export_print(bs_session *session, int32_t plate_index, const char *path,
                                char **out_error);

/* Writes the given instances into one binary STL (mm). `to_origin` moves the result to 0,0,0;
 * otherwise the models keep their place. With BS_OK `out_note` may hold a warning. */
int32_t bs_session_export_stl(bs_session *session, const uint64_t *instance_ids, int32_t count, int32_t to_origin,
                              const char *path, char **out_note);

/* Reads one entry of a zip/3mf archive. `out_size` receives the byte count;
 * the buffer is NUL terminated and released with bs_string_free(). */
char *bs_archive_read(const char *archive_path, const char *entry, int64_t *out_size);

#ifdef __cplusplus
}
#endif

#endif /* SLICE_ENGINE_H */
