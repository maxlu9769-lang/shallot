// Shared internals of the document session (see include/slice_engine.h).
#pragma once
#if BAMBU_HAVE_LIBSLIC3R

#include "slice_engine.h"

#include "libslic3r/libslic3r.h"
#include "libslic3r/AppConfig.hpp"
#include "libslic3r/Format/bbs_3mf.hpp"
#include "libslic3r/GCode/GCodeProcessor.hpp"
#include "libslic3r/GCode/ThumbnailData.hpp"
#include "libslic3r/Model.hpp"
#include "libslic3r/Preset.hpp"
#include "libslic3r/PresetBundle.hpp"
#include "libslic3r/Print.hpp"
#include "libslic3r/PrintConfig.hpp"
#include "libslic3r/ProjectTask.hpp"
#include "libslic3r/TriangleSelector.hpp"

#include "nlohmann/json.hpp"

#include <atomic>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <unordered_map>
#include <vector>

namespace bs {

using json = nlohmann::json;

/// Presets, user configuration and translations; shared by all sessions.
struct Library {
    std::recursive_mutex                          mutex;
    std::unique_ptr<Slic3r::AppConfig>            app;
    std::unique_ptr<Slic3r::PresetBundle>         presets;
    std::unordered_map<std::string, std::string>  translations; // English -> language of the app
    bs_text_fn                                    text = nullptr;
    std::string                                   resources_dir;
    bool                                          ready = false;
    /// Bumped whenever a preset, option or filament slot changes.
    uint64_t                                      revision = 1;
};
Library &library();

/// Chinese text of an official English string, or the string itself.
/// Texts of Bambu Studio, from its own translations.
std::string tr(const std::string &text);
/// Texts of this engine, from the tables of the app. %1%, %2% ... stand for the arguments.
std::string ui(const char *text, std::initializer_list<std::string> arguments = {});
char *dup_string(const std::string &text);
void  set_error(char **out, const std::string &text);
std::string dump(const json &value);

/// Everything the UI and the 3MF writer need to know about one slice.
struct SliceOutput {
    std::string                    gcode_path;
    std::string                    fingerprint;
    double                         seconds = 0, prepare_seconds = 0, first_layer_seconds = 0;
    double                         grams = 0, cost = 0, metres = 0;
    int                            filament_changes = 0;
    bool                           support_used = false, support_on_tower = false;
    bool                           outside = false, labels = false;
    int                            timelapse_code = 0;
    std::vector<std::string>       warnings;
    std::vector<Slic3r::FilamentInfo> filaments;
    std::vector<int>               limit_filament_maps, optimal_assignment, filament_maps;
    std::vector<unsigned int>      filament_sequence, nozzle_sequence;
    std::vector<Slic3r::GCodeProcessorResult::PausePrintInfo> pauses;
    std::vector<Slic3r::GCodeProcessorResult::SliceWarning>   slice_warnings;
    Slic3r::PlateData::LayerFilaments layer_filaments;
    Slic3r::PlateBBoxData          boxes;
    /// (role, seconds, metres, grams)
    std::vector<std::tuple<int, double, double, double>> roles;
    std::vector<bs_path_segment>   segments;
    std::vector<bs_path_layer>     layers;
};

struct Plate {
    std::string                          name;
    bool                                 locked = false;
    Slic3r::DynamicPrintConfig           config;
    std::shared_ptr<SliceOutput>         slice;
    std::array<Slic3r::ThumbnailData, 4> thumbnails;
};

/// One undo step: meshes are shared, so copies are cheap.
struct Snapshot {
    std::string                    label;
    std::shared_ptr<Slic3r::Model> model;
    std::vector<Plate>             plates;
    int                            current = 0;
};

struct RayMesh; // cached ray-casting tree of one mesh

} // namespace bs

struct bs_session {
    std::mutex                 slice_mutex;          // held for the duration of one slice
    Slic3r::Model              model;
    std::vector<bs::Plate>     plates;
    int                        current = 0;
    std::string                source, title;
    uint64_t                   revision = 1, saved_revision = 1;
    std::deque<bs::Snapshot>   undo, redo;
    std::map<const Slic3r::TriangleMesh *, std::shared_ptr<bs::RayMesh>> ray_meshes;

    // painting
    int                        paint_layer = -1;
    std::map<uint64_t, std::unique_ptr<Slic3r::TriangleSelector>> selectors;

    // slicing; `print` is kept so an unchanged step is not recomputed
    std::unique_ptr<Slic3r::Print> print;
    std::atomic<Slic3r::Print *>   active_print{nullptr};
    std::atomic<bool>              cancel{false};

    bs_session();
    ~bs_session();
};

namespace bs {

// --- document helpers (session_model.cpp); call with library().mutex held ---
struct Bed {
    double width = 256, depth = 256, height = 256;
    Slic3r::Pointfs shape;
    std::vector<Slic3r::Pointfs> excluded;
};
Bed           current_bed();
Slic3r::Vec3d plate_origin(int index, int plate_count, const Bed &bed);
/// Plate an instance sits on (-1: none) and whether it sticks out of it.
struct Placement { int plate = -1; bool outside = true; };
Placement     placement_of(const bs_session &s, const Slic3r::ModelObject &object, size_t instance, const Bed &bed);
void          push_undo(bs_session &s, const std::string &label);
void          touch(bs_session &s);
void          move_to_new_bed(bs_session &s, const Bed &before, const Bed &after);
void          fit_filaments_to_model(bs_session &s);
void          sort_low_to_high(Slic3r::Model &model);
std::string   plate_fingerprint(const bs_session &s, int plate, const Bed &bed);
json          session_state(bs_session &s);

// --- presets and settings (session_library.cpp) ---
Slic3r::DynamicPrintConfig slicing_config(const bs_session &s, int plate);
json presets_state();
json settings_values(bs_session &s, const std::string &scope);
/// Handles preset/filament/setting commands; returns false if `op` is not one of them.
bool settings_command(bs_session &s, const std::string &op, const json &in, json &out);
void remember_selections();
void apply_project_config(bs_session &s, const std::string &name, Slic3r::DynamicPrintConfig config,
                          const Slic3r::Semver &version, json &report);

} // namespace bs

#endif // BAMBU_HAVE_LIBSLIC3R
