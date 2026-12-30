// Document editing: import, objects, plates, transforms, painting, undo.
#include "SessionInternal.hpp"

#if BAMBU_HAVE_LIBSLIC3R

#include "libslic3r/AABBMesh.hpp"
#include "libslic3r/Arrange.hpp"
#include "libslic3r/BuildVolume.hpp"
#include "libslic3r/ClipperUtils.hpp"
#include "libslic3r/ModelArrange.hpp"
#include "libslic3r/Orient.hpp"
#include "libslic3r/Print.hpp"
#include "libslic3r/Utils.hpp"
#include "miniz.h"

#include <boost/algorithm/string.hpp>
#include <boost/filesystem.hpp>

#include <cstdlib>
#include <cstring>

using namespace Slic3r;

namespace bs {

static constexpr size_t MAX_UNDO = 60;

/// Ray-casting tree of a mesh. Keeps its own copy of the triangles so it cannot
/// dangle when the volume is deleted.
struct RayMesh {
    indexed_triangle_set      triangles;
    std::unique_ptr<AABBMesh> tree;
};

// --------------------------------------------------------------- the plates

Bed current_bed()
{
    Bed bed;
    const DynamicPrintConfig &config = library().presets->printers.get_edited_preset().config;
    if (const auto *area = config.option<ConfigOptionPoints>("printable_area"); area && !area->values.empty()) {
        bed.shape = area->values;
        const BoundingBoxf box(area->values);
        bed.width = box.size().x();
        bed.depth = box.size().y();
    } else {
        bed.shape = {Vec2d(0, 0), Vec2d(256, 0), Vec2d(256, 256), Vec2d(0, 256)};
    }
    bed.height = config.opt_float("printable_height");
    if (const auto *area = config.option<ConfigOptionPoints>("bed_exclude_area")) {
        // rectangles of four points, as PartPlate::generate_exclude_polygon expects
        for (size_t i = 0; i + 3 < area->values.size(); i += 4)
            bed.excluded.emplace_back(area->values.begin() + i, area->values.begin() + i + 4);
    }
    return bed;
}

static int column_count(int plates)
{
    const float root = std::sqrt(float(plates)), rounded = std::round(root);
    return std::max(1, int(root > rounded ? rounded + 1 : rounded));
}

/// PartPlateList::compute_shape_position(): plates lie on a grid with a 20 % gap.
Vec3d plate_origin(int index, int plate_count, const Bed &bed)
{
    const int columns = column_count(plate_count);
    return Vec3d((index % columns) * bed.width * 1.2, -(index / columns) * bed.depth * 1.2, 0.);
}

static BoundingBoxf3 plate_box(int index, int count, const Bed &bed)
{
    const Vec3d origin = plate_origin(index, count, bed);
    return BoundingBoxf3(origin, origin + Vec3d(bed.width, bed.depth, bed.height));
}

Placement placement_of(const bs_session &s, const ModelObject &object, size_t instance, const Bed &bed)
{
    Placement result;
    const BoundingBoxf3 box = object.instance_convex_hull_bounding_box(instance);
    const int count = int(s.plates.size());
    for (int i = 0; i < count && result.plate < 0; ++i) {
        BoundingBoxf3 plate = plate_box(i, count, bed);
        plate.min.z() = -1e6; plate.max.z() = 1e6;
        if (plate.intersects(box)) result.plate = i;
    }
    if (result.plate < 0) return result;

    BoundingBoxf3 plate = plate_box(result.plate, count, bed);
    plate.min -= Vec3d(1e-3, 1e-3, 1e6);
    plate.max += Vec3d(1e-3, 1e-3, 1e-3);
    result.outside = !plate.contains(box);
    if (!result.outside && !bed.excluded.empty()) {
        const Vec3d origin = plate_origin(result.plate, count, bed);
        const Polygon hull = object.instances[instance]->convex_hull_2d();
        for (const Pointfs &area : bed.excluded) {
            Polygon polygon;
            for (const Vec2d &point : area) polygon.points.emplace_back(scaled(Vec2d(point.x() + origin.x(), point.y() + origin.y())));
            if (!polygon.is_counter_clockwise()) polygon.reverse();
            if (!intersection({polygon}, {hull}).empty()) { result.outside = true; break; }
        }
    }
    return result;
}

/// Moves the objects of every plate along when the grid changes shape.
static void relayout_plates(bs_session &s, int old_count, int new_count, const Bed &bed)
{
    if (column_count(old_count) == column_count(new_count)) return;
    std::vector<std::pair<ModelInstance *, Vec3d>> moves;
    for (ModelObject *object : s.model.objects)
        for (size_t i = 0; i < object->instances.size(); ++i) {
            const BoundingBoxf3 box = object->instance_convex_hull_bounding_box(i);
            for (int plate = 0; plate < old_count; ++plate) {
                BoundingBoxf3 area = plate_box(plate, old_count, bed);
                area.min.z() = -1e6; area.max.z() = 1e6;
                if (!area.intersects(box)) continue;
                if (plate < new_count)
                    moves.emplace_back(object->instances[i], plate_origin(plate, new_count, bed) - plate_origin(plate, old_count, bed));
                break;
            }
        }
    for (auto &[instance, delta] : moves) {
        instance->set_offset(instance->get_offset() + delta);
        instance->get_object()->invalidate_bounding_box();
    }
}

static void resize_tower_positions(size_t plates)
{
    DynamicPrintConfig &project = library().presets->project_config;
    for (const char *key : {"wipe_tower_x", "wipe_tower_y"}) {
        auto &values = project.option<ConfigOptionFloats>(key, true)->values;
        const double fallback = values.empty() ? (key[11] == 'x' ? 165. : 220.) : values.front();
        values.resize(std::max<size_t>(1, plates), fallback);
    }
}

// --------------------------------------------------------------------- undo

static Snapshot take_snapshot(const bs_session &s, const std::string &label)
{
    Snapshot snapshot;
    snapshot.label   = label;
    snapshot.model   = std::make_shared<Model>(s.model);
    snapshot.plates  = s.plates;
    snapshot.current = s.current;
    return snapshot;
}

void push_undo(bs_session &s, const std::string &label)
{
    s.undo.push_back(take_snapshot(s, label));
    if (s.undo.size() > MAX_UNDO) s.undo.pop_front();
    s.redo.clear();
}

/// Keeps every object where it was relative to the middle of its plate after the
/// printer (and with it the bed size) changed.
void move_to_new_bed(bs_session &s, const Bed &before, const Bed &after)
{
    if (before.width == after.width && before.depth == after.depth) return;
    const int count = int(s.plates.size());
    std::vector<std::pair<ModelInstance *, Vec3d>> moves;
    for (ModelObject *object : s.model.objects)
        for (size_t i = 0; i < object->instances.size(); ++i) {
            const int plate = std::max(0, placement_of(s, *object, i, before).plate);
            moves.emplace_back(object->instances[i], plate_origin(plate, count, after) - plate_origin(plate, count, before) +
                                                         Vec3d((after.width - before.width) / 2, (after.depth - before.depth) / 2, 0));
        }
    for (auto &[instance, delta] : moves) {
        instance->set_offset(instance->get_offset() + delta);
        instance->get_object()->invalidate_bounding_box();
    }
}

void touch(bs_session &s)
{
    ++s.revision;
    std::set<const TriangleMesh *> live;
    for (const ModelObject *object : s.model.objects)
        for (const ModelVolume *volume : object->volumes) live.insert(volume->mesh_ptr());
    for (auto it = s.ray_meshes.begin(); it != s.ray_meshes.end();)
        it = live.count(it->first) ? std::next(it) : s.ray_meshes.erase(it);
}

static void restore(bs_session &s, const Snapshot &snapshot)
{
    // Slice results belong to the plates, not to the undo history: keep the newest
    // ones, the fingerprint decides whether they still match.
    std::vector<Plate> plates = snapshot.plates;
    for (size_t i = 0; i < plates.size() && i < s.plates.size(); ++i)
        if (s.plates[i].slice) plates[i].slice = s.plates[i].slice;
    s.model   = *snapshot.model;
    s.plates  = std::move(plates);
    s.current = std::min(snapshot.current, int(s.plates.size()) - 1);
    s.selectors.clear();
    s.paint_layer = -1;
    touch(s);
}

// ------------------------------------------------------------------ lookups

static ModelObject *find_object(bs_session &s, uint64_t id, size_t *index = nullptr)
{
    for (size_t i = 0; i < s.model.objects.size(); ++i)
        if (s.model.objects[i]->id().id == id) { if (index) *index = i; return s.model.objects[i]; }
    return nullptr;
}

static ModelInstance *find_instance(bs_session &s, uint64_t id, size_t *index = nullptr)
{
    for (ModelObject *object : s.model.objects)
        for (size_t i = 0; i < object->instances.size(); ++i)
            if (object->instances[i]->id().id == id) { if (index) *index = i; return object->instances[i]; }
    return nullptr;
}

static ModelVolume *find_volume(bs_session &s, uint64_t id)
{
    for (ModelObject *object : s.model.objects)
        for (ModelVolume *volume : object->volumes)
            if (volume->id().id == id) return volume;
    return nullptr;
}

/// Instances named by "ids" (instance ids); every instance of the document if absent.
static std::vector<ModelInstance *> selected_instances(bs_session &s, const json &in)
{
    std::vector<ModelInstance *> out;
    if (!in.contains("ids")) {
        for (ModelObject *object : s.model.objects)
            for (ModelInstance *instance : object->instances) out.push_back(instance);
        return out;
    }
    for (const json &id : in.at("ids"))
        if (ModelInstance *instance = find_instance(s, id.get<uint64_t>())) out.push_back(instance);
    return out;
}

static size_t instance_index(const ModelInstance *instance)
{
    const ModelObject *object = instance->get_object();
    for (size_t i = 0; i < object->instances.size(); ++i)
        if (object->instances[i] == instance) return i;
    return 0;
}

static BoundingBoxf3 instance_box(const ModelInstance *instance)
{
    return instance->get_object()->instance_convex_hull_bounding_box(instance);
}

/// Puts the lowest point of an instance on the bed.
static void drop_to_bed(ModelInstance *instance)
{
    instance->get_object()->invalidate_bounding_box();
    const double z = instance_box(instance).min.z();
    instance->set_offset(Z, instance->get_offset(Z) - z);
    instance->get_object()->invalidate_bounding_box();
}

static Transform3d matrix_from(const double *m)
{
    Transform3d out;
    for (int column = 0; column < 4; ++column)
        for (int row = 0; row < 4; ++row) out.matrix()(row, column) = m[column * 4 + row];
    return out;
}

static json matrix_json(const Transform3d &m)
{
    json out = json::array();
    for (int column = 0; column < 4; ++column)
        for (int row = 0; row < 4; ++row) out.push_back(m.matrix()(row, column));
    return out;
}

static json vector_json(const Vec3d &v) { return {v.x(), v.y(), v.z()}; }
static json box_json(const BoundingBoxf3 &b) { return {b.min.x(), b.min.y(), b.min.z(), b.max.x(), b.max.y(), b.max.z()}; }

// -------------------------------------------------------------- fingerprint

static uint64_t mix(uint64_t hash, uint64_t value)
{
    return (hash ^ (value + 0x9e3779b97f4a7c15ull + (hash << 6) + (hash >> 2)));
}

/// Identifies everything a plate's G-code depends on. Equal fingerprints mean the
/// stored slice is still valid, also after undo.
std::string plate_fingerprint(const bs_session &s, int plate, const Bed &bed)
{
    // Settings: hashing ~600 options for every state query is wasteful.
    static uint64_t cached_revision = 0, cached_hash = 0;
    if (cached_revision != library().revision) {
        const DynamicPrintConfig config = library().presets->full_config(false);
        uint64_t hash = 1469598103934665603ull;
        for (const std::string &key : config.keys())
            hash = mix(hash, mix(std::hash<std::string>{}(key), config.option(key)->hash()));
        cached_hash = hash;
        cached_revision = library().revision;
    }
    uint64_t hash = mix(cached_hash, std::hash<std::string>{}(s.plates[size_t(plate)].name));
    const DynamicPrintConfig &own = s.plates[size_t(plate)].config;
    for (const std::string &key : own.keys()) hash = mix(hash, mix(std::hash<std::string>{}(key), own.option(key)->hash()));

    const Vec3d origin = plate_origin(plate, int(s.plates.size()), bed);
    auto hash_config = [&hash](const ModelConfigObject &config) {
        for (const std::string &key : config.keys()) hash = mix(hash, mix(std::hash<std::string>{}(key), config.option(key)->hash()));
    };
    auto hash_matrix = [&hash](const Transform3d &m, const Vec3d &shift) {
        for (int row = 0; row < 3; ++row)
            for (int column = 0; column < 4; ++column)
                hash = mix(hash, uint64_t(std::llround((m.matrix()(row, column) - (column == 3 ? shift[row] : 0.)) * 1e5)));
    };
    for (const ModelObject *object : s.model.objects) {
        bool used = false;
        for (size_t i = 0; i < object->instances.size(); ++i) {
            if (placement_of(s, *object, i, bed).plate != plate) continue;
            used = true;
            hash = mix(hash, object->instances[i]->printable);
            hash_matrix(object->instances[i]->get_matrix(), origin);
        }
        if (!used) continue;
        hash = mix(hash, object->printable);
        hash = mix(hash, std::hash<std::string>{}(object->name));
        hash_config(object->config);
        for (double height : object->layer_height_profile.get()) hash = mix(hash, uint64_t(std::llround(height * 1e5)));
        for (const ModelVolume *volume : object->volumes) {
            hash = mix(hash, volume->id().id);
            hash = mix(hash, uint64_t(volume->type()));
            hash = mix(hash, volume->mesh().its.indices.size());
            hash = mix(hash, reinterpret_cast<uintptr_t>(volume->mesh_ptr()));
            for (const FacetsAnnotation *facets : {&volume->supported_facets, &volume->seam_facets, &volume->mmu_segmentation_facets, &volume->fuzzy_skin_facets})
                hash = mix(hash, facets->empty() ? 0 : facets->timestamp());
            hash_config(volume->config);
            hash_matrix(volume->get_matrix(), Vec3d::Zero());
        }
    }
    return std::to_string(hash);
}

// --------------------------------------------------------------------- state

static const char *volume_type(ModelVolumeType type)
{
    switch (type) {
    case ModelVolumeType::NEGATIVE_VOLUME:    return "negative";
    case ModelVolumeType::PARAMETER_MODIFIER: return "modifier";
    case ModelVolumeType::SUPPORT_BLOCKER:    return "blocker";
    case ModelVolumeType::SUPPORT_ENFORCER:   return "enforcer";
    default:                                  return "part";
    }
}

static json overrides_json(const ModelConfigObject &config)
{
    json out = json::object();
    for (const std::string &key : config.keys())
        if (key != "extruder") out[key] = config.option(key)->serialize();
    return out;
}

static json slice_json(const SliceOutput &slice, bool valid)
{
    json filaments = json::array();
    for (const FilamentInfo &info : slice.filaments)
        filaments.push_back({{"slot", info.id}, {"grams", info.used_g}, {"metres", info.used_m}, {"type", info.type}, {"colour", info.color}});
    json roles = json::array();
    for (const auto &[role, seconds, metres, grams] : slice.roles)
        roles.push_back({{"role", role}, {"name", tr(ExtrusionEntity::role_to_string(ExtrusionRole(role)))},
                         {"seconds", seconds}, {"metres", metres}, {"grams", grams}});
    return {{"valid", valid}, {"gcode", slice.gcode_path}, {"seconds", slice.seconds}, {"prepare_seconds", slice.prepare_seconds},
            {"grams", slice.grams}, {"metres", slice.metres}, {"cost", slice.cost}, {"filament_changes", slice.filament_changes},
            {"layers", slice.layers.size()}, {"support_used", slice.support_used}, {"outside", slice.outside},
            {"warnings", slice.warnings}, {"filaments", filaments}, {"roles", roles}};
}

/// Printed one by one, models are made in the order of the list, and only the last one may be
/// taller than the gantry allows. The desktop program sorts its list after arranging; going from
/// low to high is the order that works whenever any does.
void sort_low_to_high(Model &model)
{
    std::map<const ModelObject *, double> heights;
    for (const ModelObject *object : model.objects) {
        double top = 0;
        for (size_t i = 0; i < object->instances.size(); ++i) top = std::max(top, object->instance_convex_hull_bounding_box(i).max.z());
        heights[object] = top;
    }
    std::stable_sort(model.objects.begin(), model.objects.end(), [&](const ModelObject *a, const ModelObject *b) { return heights[a] + EPSILON < heights[b]; });
}

/// Cheaper than putting together the whole configuration.
static bool prints_by_object(const bs_session &s, int plate)
{
    const DynamicPrintConfig &own = s.plates[size_t(plate)].config;
    const auto *option = own.option<ConfigOptionEnum<PrintSequence>>("print_sequence");
    if (!option || option->value == PrintSequence::ByDefault)
        option = library().presets->prints.get_edited_preset().config.option<ConfigOptionEnum<PrintSequence>>("print_sequence");
    return option && option->value == PrintSequence::ByObject;
}

/// How far the print head reaches when models are printed one by one: the outline each model
/// needs for itself, and the heights the gantry passes at. The numbers are those of
/// Print::sequential_print_clearance_valid(), which has the last word when slicing.
static json clearance_json(bs_session &s, int plate, const Bed &bed)
{
    if (!prints_by_object(s, plate)) return nullptr;
    const DynamicPrintConfig config = slicing_config(s, plate);
    std::vector<std::pair<ModelObject *, size_t>> here;
    bool   all_short = true;
    double nozzle_height = config.opt_float("nozzle_height");
    for (ModelObject *object : s.model.objects)
        for (size_t i = 0; i < object->instances.size(); ++i) {
            if (!object->printable || !object->instances[i]->printable || placement_of(s, *object, i, bed).plate != plate) continue;
            here.emplace_back(object, i);
            all_short = all_short && object->instance_convex_hull_bounding_box(i).size().z() < nozzle_height;
        }
    if (here.size() < 2) return nullptr;

    double margin = all_short ? 0.5 * MAX_OUTER_NOZZLE_RADIUS - 0.1 : 0.5 * config.opt_float("extruder_clearance_max_radius") - 0.1;
    std::vector<unsigned int> filaments;
    for (size_t i = 0; i < library().presets->filament_presets.size(); ++i) filaments.push_back(unsigned(i));
    const double skirt = get_real_skirt_dist(config, filaments);
    margin = std::max(margin + 0.5 * skirt, skirt);

    json outlines = json::array();
    for (auto [object, index] : here) {
        const Polygons grown = offset(object->instances[index]->convex_hull_2d(), float(scaled(margin)), jtRound, scaled(0.1));
        if (grown.empty()) continue;
        json points = json::array();
        for (const Point &p : grown.front().points) { points.push_back(unscale<double>(p.x())); points.push_back(unscale<double>(p.y())); }
        outlines.push_back({{"id", object->instances[index]->id().id}, {"points", std::move(points)}});
    }
    return {{"outlines", std::move(outlines)}, {"margin", margin}, {"rod_margin", 0.5 * config.opt_float("extruder_clearance_dist_to_rod")},
            {"rod", config.opt_float("extruder_clearance_height_to_rod")}, {"lid", config.opt_float("extruder_clearance_height_to_lid")}};
}

json session_state(bs_session &s)
{
    const Bed bed = current_bed();
    const int count = int(s.plates.size());

    json out;
    out["revision"]      = s.revision;
    out["source"]        = s.source;
    out["title"]         = s.title;
    out["modified"]      = s.revision != s.saved_revision;
    out["undo"]          = s.undo.empty() ? json() : json(s.undo.back().label);
    out["redo"]          = s.redo.empty() ? json() : json(s.redo.back().label);
    out["current_plate"] = s.current;
    out["presets"]       = presets_state();

    json shape = json::array(), excluded = json::array();
    for (const Vec2d &p : bed.shape) shape.push_back({p.x(), p.y()});
    for (const Pointfs &area : bed.excluded) {
        json polygon = json::array();
        for (const Vec2d &p : area) polygon.push_back({p.x(), p.y()});
        excluded.push_back(std::move(polygon));
    }
    out["bed"] = {{"width", bed.width}, {"depth", bed.depth}, {"height", bed.height}, {"shape", shape}, {"excluded", excluded}};

    std::vector<json> members(size_t(count), json::array());
    std::vector<char> blocked(size_t(count), 0);
    json objects = json::array();
    for (ModelObject *object : s.model.objects) {
        json item;
        item["id"]        = object->id().id;
        item["name"]      = object->name;
        item["printable"] = object->printable;
        item["extruder"]  = object->config.has("extruder") ? std::max(1, object->config.extruder()) : 1;
        item["overrides"] = overrides_json(object->config);
        json volumes = json::array();
        size_t triangles = 0;
        for (const ModelVolume *volume : object->volumes) {
            triangles += volume->mesh().its.indices.size();
            const BoundingBoxf3 box = volume->mesh().bounding_box();
            volumes.push_back({{"id", volume->id().id}, {"name", volume->name}, {"type", volume_type(volume->type())},
                               {"mesh", std::to_string(volume->id().id) + ":" + std::to_string(reinterpret_cast<uintptr_t>(volume->mesh_ptr())) + ":" +
                                            std::to_string(volume->mesh().its.indices.size())},
                               {"matrix", matrix_json(volume->get_matrix())}, {"box", box_json(box)},
                               {"triangles", volume->mesh().its.indices.size()},
                               {"extruder", volume->config.has("extruder") ? volume->config.extruder() : 0},
                               {"overrides", overrides_json(volume->config)},
                               {"painted", {volume->supported_facets.empty() ? 0 : volume->supported_facets.timestamp(),
                                            volume->seam_facets.empty() ? 0 : volume->seam_facets.timestamp(),
                                            volume->mmu_segmentation_facets.empty() ? 0 : volume->mmu_segmentation_facets.timestamp(),
                                            volume->fuzzy_skin_facets.empty() ? 0 : volume->fuzzy_skin_facets.timestamp()}}});
        }
        item["triangles"] = triangles;
        item["volumes"]   = std::move(volumes);
        json instances = json::array();
        for (size_t i = 0; i < object->instances.size(); ++i) {
            const ModelInstance *instance = object->instances[i];
            const Placement place = placement_of(s, *object, i, bed);
            const BoundingBoxf3 box = object->instance_convex_hull_bounding_box(i);
            const Vec3d rotation = instance->get_rotation() * (180. / PI);
            instances.push_back({{"id", instance->id().id}, {"matrix", matrix_json(instance->get_matrix())}, {"plate", place.plate},
                                 {"outside", place.outside}, {"printable", instance->printable}, {"box", box_json(box)},
                                 {"rotation", vector_json(rotation)}, {"scale", vector_json(instance->get_scaling_factor())},
                                 {"mirror", vector_json(instance->get_mirror())}});
            if (place.plate >= 0) {
                members[size_t(place.plate)].push_back(instance->id().id);
                if (place.outside && instance->printable && object->printable) blocked[size_t(place.plate)] = 1;
            }
        }
        item["instances"] = std::move(instances);
        objects.push_back(std::move(item));
    }
    out["objects"] = std::move(objects);

    json plates = json::array();
    for (int i = 0; i < count; ++i) {
        const Plate &plate = s.plates[size_t(i)];
        const Vec3d origin = plate_origin(i, count, bed);
        json item{{"index", i}, {"name", plate.name}, {"locked", plate.locked}, {"origin", {origin.x(), origin.y()}},
                  {"instances", members[size_t(i)]}, {"blocked", bool(blocked[size_t(i)])}, {"slice", json()}};
        json own = json::object();
        for (const std::string &key : plate.config.keys()) own[key] = plate.config.option(key)->serialize();
        item["overrides"] = std::move(own);
        if (plate.slice) item["slice"] = slice_json(*plate.slice, plate.slice->fingerprint == plate_fingerprint(s, i, bed));
        item["clearance"] = clearance_json(s, i, bed);
        plates.push_back(std::move(item));
    }
    out["plates"] = std::move(plates);
    return out;
}

// -------------------------------------------------------------------- import

/// Adds filament slots until every extruder number used by the model exists.
void fit_filaments_to_model(bs_session &s)
{
    PresetBundle &bundle = *library().presets;
    int highest = 1;
    for (const ModelObject *object : s.model.objects) {
        if (object->config.has("extruder")) highest = std::max(highest, object->config.extruder());
        for (const ModelVolume *volume : object->volumes) {
            if (volume->config.has("extruder")) highest = std::max(highest, volume->config.extruder());
            for (int extruder : volume->get_extruders({})) highest = std::max(highest, extruder);
        }
    }
    static const char *palette[] = {"#00AE42", "#F4EE2A", "#0A2CA5", "#D32941", "#F55A74", "#A03CF7", "#46A8F9", "#F98C36"};
    while (int(bundle.filament_presets.size()) < std::min(highest, 16)) {
        const size_t next = bundle.filament_presets.size();
        bundle.set_num_filaments((unsigned int) next + 1, palette[next % 8]);
        bundle.update_multi_material_filament_presets();
        ++library().revision;
    }
}

static arrangement::ArrangePolygon arrange_item(ModelInstance *instance, const DynamicPrintConfig &config, const Vec3d &origin, int id)
{
    arrangement::ArrangePolygon item = get_instance_arrange_poly(instance, config);
    item.translation -= Vec2crd(scaled(origin.x()), scaled(origin.y()));
    item.itemid = id;
    return item;
}

/// Packs `moving` around `fixed`. With `spread`, objects that do not fit on the
/// first plate continue on the next ones. Returns how many did not fit.
static int arrange(bs_session &s, const std::vector<ModelInstance *> &moving, int plate, bool spread, bool rotate, double gap)
{
    if (moving.empty()) return 0;
    const Bed bed = current_bed();
    const DynamicPrintConfig config = library().presets->full_config();
    Model::setExtruderParams(config, int(library().presets->filament_presets.size()));

    arrangement::ArrangeParams params;
    params.printable_height = float(bed.height);
    params.allow_rotations  = rotate;
    params.min_obj_distance = scaled(gap);
    params.is_seq_print     = prints_by_object(s, plate);
    params.clearance_height_to_rod = float(config.opt_float("extruder_clearance_height_to_rod"));
    params.clearance_height_to_lid = float(config.opt_float("extruder_clearance_height_to_lid"));
    params.cleareance_radius       = float(config.opt_float("extruder_clearance_max_radius"));
    if (const auto *best = config.option<ConfigOptionPoint>("best_object_pos")) params.align_center = best->value;

    const std::set<ModelInstance *> moving_set(moving.begin(), moving.end());
    const int count = int(s.plates.size());
    arrangement::ArrangePolygons items, fixed;
    for (size_t i = 0; i < moving.size(); ++i) {
        const Placement place = placement_of(s, *moving[i]->get_object(), instance_index(moving[i]), bed);
        items.push_back(arrange_item(moving[i], config, plate_origin(std::max(0, place.plate), count, bed), int(i)));
        items.back().bed_idx = 0;
    }
    for (ModelObject *object : s.model.objects)
        for (size_t i = 0; i < object->instances.size(); ++i) {
            ModelInstance *instance = object->instances[i];
            if (moving_set.count(instance)) continue;
            const Placement place = placement_of(s, *object, i, bed);
            if (place.plate < 0 || (!spread && place.plate != plate)) continue;
            fixed.push_back(arrange_item(instance, config, plate_origin(place.plate, count, bed), int(fixed.size())));
            fixed.back().bed_idx = spread ? place.plate : 0;
        }

    // Centring the finished pile would push new objects away from fixed ones.
    if (!fixed.empty()) params.do_final_align = false;
    arrangement::update_arrange_params(params, config, items);
    arrangement::update_selected_items_inflation(items, config, params);
    arrangement::update_unselected_items_inflation(fixed, config, params);
    for (const Pointfs &area : bed.excluded) {
        // the exclusion applies to every plate the arranger may use
        for (int bed_index = 0; bed_index < (spread ? 36 : 1); ++bed_index) {
            arrangement::ArrangePolygon region;
            for (const Vec2d &point : area) region.poly.contour.points.emplace_back(scaled(point));
            if (!region.poly.contour.is_counter_clockwise()) region.poly.contour.reverse();
            region.bed_idx        = bed_index;
            region.is_virt_object = true;
            region.height         = 1;
            region.name           = "ExcludedRegion";
            params.excluded_regions.push_back(region);
        }
    }
    const Points bed_points = arrangement::get_shrink_bedpts(config, params);
    arrangement::arrange(items, fixed, bed_points, params);

    int needed = count;
    if (spread) for (const auto &item : items) needed = std::max(needed, item.bed_idx + 1);
    if (needed > count) {
        relayout_plates(s, count, needed, bed);
        s.plates.resize(size_t(needed));
        resize_tower_positions(s.plates.size());
    }
    int unplaced = 0;
    for (const auto &item : items) {
        ModelInstance *instance = moving[size_t(item.itemid)];
        if (item.bed_idx < 0 || (!spread && item.bed_idx > 0)) { ++unplaced; continue; }
        const Vec3d origin = plate_origin(spread ? item.bed_idx : plate, needed, bed);
        instance->apply_arrange_result(item.translation.cast<double>() + Vec2d(scaled<double>(origin.x()), scaled<double>(origin.y())), item.rotation);
        instance->get_object()->invalidate_bounding_box();
    }
    if (params.is_seq_print) sort_low_to_high(s.model);
    return unplaced;
}

/// Puts one instance on the free spot of a plate that is closest to `target`
/// (plate-local). Nothing else moves. Falls back to the packer when the search
/// finds nothing; returns false if the plate is full.
static bool place_near(bs_session &s, ModelInstance *instance, int plate, const Vec2d &target, double gap = 4.)
{
    const Bed   bed    = current_bed();
    const int   count  = int(s.plates.size());
    const Vec3d origin = plate_origin(plate, count, bed);
    const BoundingBoxf3 box  = instance_box(instance);
    const Vec2d size(box.size().x(), box.size().y());
    const Vec2d center(box.center().x(), box.center().y());

    std::vector<Polygon> taken;
    for (ModelObject *object : s.model.objects)
        for (size_t i = 0; i < object->instances.size(); ++i) {
            if (object->instances[i] == instance || placement_of(s, *object, i, bed).plate != plate) continue;
            for (Polygon &grown : offset(object->instances[i]->convex_hull_2d(), float(scaled(gap)))) taken.push_back(std::move(grown));
        }
    for (const Pointfs &area : bed.excluded) {
        Polygon polygon;
        for (const Vec2d &point : area) polygon.points.emplace_back(scaled(Vec2d(point.x() + origin.x(), point.y() + origin.y())));
        if (!polygon.is_counter_clockwise()) polygon.reverse();
        taken.push_back(std::move(polygon));
    }
    const Polygon hull = instance->convex_hull_2d();
    auto fits = [&](const Vec2d &local) {
        if (local.x() - size.x() / 2 < 0 || local.y() - size.y() / 2 < 0 || local.x() + size.x() / 2 > bed.width || local.y() + size.y() / 2 > bed.depth)
            return false;
        const Vec2d shift = Vec2d(local.x() + origin.x(), local.y() + origin.y()) - center;
        Polygon moved = hull;
        moved.translate(scaled(shift.x()), scaled(shift.y()));
        const BoundingBox moved_box = moved.bounding_box();
        for (const Polygon &other : taken)
            if (other.bounding_box().overlap(moved_box) && !intersection({moved}, {other}).empty()) return false;
        return true;
    };
    auto move_to = [&](const Vec2d &local) {
        instance->set_offset(instance->get_offset() + Vec3d(local.x() + origin.x() - center.x(), local.y() + origin.y() - center.y(), 0));
        instance->get_object()->invalidate_bounding_box();
        return true;
    };
    if (fits(target)) return move_to(target);
    const double reach = std::max(bed.width, bed.depth);
    for (double radius = 2; radius < reach; radius += 2) {
        const int steps = std::max(8, int(2 * PI * radius / 3));
        for (int i = 0; i < steps; ++i) { // starts on the right, like copies on the desktop
            const double angle = 2 * PI * i / steps;
            const Vec2d local = target + Vec2d(std::cos(angle), std::sin(angle)) * radius;
            if (fits(local)) return move_to(local);
        }
    }
    move_to(target);
    return arrange(s, {instance}, plate, false, false, 0) == 0;
}

static std::string stem_of(const std::string &path)
{
    std::string name = boost::filesystem::path(path).filename().string();
    for (const char *suffix : {".gcode.3mf", ".3mf", ".stl", ".obj", ".amf", ".svg"})
        if (boost::algorithm::iends_with(name, suffix)) return name.substr(0, name.size() - std::strlen(suffix));
    return name;
}

static void new_document(bs_session &s)
{
    s.model = Model();
    s.plates.assign(1, Plate());
    s.current = 0;
    s.source.clear();
    s.title = ui("未命名");
    s.undo.clear();
    s.redo.clear();
    s.selectors.clear();
    s.ray_meshes.clear();
    s.paint_layer = -1;
    resize_tower_positions(1);
    touch(s);
    s.saved_revision = s.revision;
}

static std::string open_file(bs_session &s, const std::string &path, bool as_project, bs_progress_fn progress, void *context, json &report)
{
    const bool is_3mf = boost::algorithm::iends_with(path, ".3mf");
    DynamicPrintConfig        config;
    ConfigSubstitutionContext substitutions(ForwardCompatibilitySubstitutionRule::Enable);
    PlateDataPtrs             plate_data;
    std::vector<Preset *>     project_presets;
    bool                      is_bambu = false;
    Semver                    version;
    // Parsing works on local data only; the document is locked just to swap it in.
    auto on_progress = [progress, context](int stage, int current, int total, bool &cancel) {
        (void) cancel;
        if (progress) progress(context, std::min(95, int(100. * (stage + (total > 0 ? double(current) / total : 0.)) / IMPORT_STAGE_MAX)), ui("读取文件").c_str());
    };
    LoadStrategy strategy = LoadStrategy::LoadModel | LoadStrategy::AddDefaultInstances;
    if (as_project && is_3mf) strategy = strategy | LoadStrategy::LoadConfig;
    Model loaded = Model::read_from_file(path, &config, &substitutions, strategy, &plate_data, &project_presets, &is_bambu, &version, on_progress);
    if (loaded.objects.empty()) return ui("文件里没有可打印的模型");
    if (progress) progress(context, 96, ui("载入到打印盘").c_str());

    std::lock_guard<std::recursive_mutex> lock(library().mutex);
    Library &lib = library();
    const bool project = as_project && is_3mf && is_bambu && !config.empty();

    if (as_project) {
        new_document(s);
        s.title = stem_of(path);
    } else {
        push_undo(s, ui("添加模型"));
    }

    if (project) {
        lib.presets->reset_project_embedded_presets();
        lib.presets->load_project_embedded_presets(project_presets, ForwardCompatibilitySubstitutionRule::Enable);
        apply_project_config(s, boost::filesystem::path(path).filename().string(), std::move(config), version, report);
        s.model = std::move(loaded);
        s.source = path;
        s.plates.assign(std::max<size_t>(1, plate_data.size()), Plate());
        for (size_t i = 0; i < plate_data.size(); ++i) {
            s.plates[i].name   = plate_data[i]->plate_name;
            s.plates[i].locked = plate_data[i]->locked;
            s.plates[i].config = plate_data[i]->config;
        }
        resize_tower_positions(s.plates.size());
        fit_filaments_to_model(s);
    } else {
        // Geometry only: presets stay as they are.
        if (!is_3mf) {
            if (loaded.looks_like_saved_in_meters()) { loaded.convert_from_meters(true); report["converted"] = "meters"; }
            else if (loaded.looks_like_imperial_units()) { loaded.convert_from_imperial_units(true); report["converted"] = "inches"; }
        }
        std::vector<ModelInstance *> added;
        const Bed bed = current_bed();
        const Vec3d center = plate_origin(s.current, int(s.plates.size()), bed) + Vec3d(bed.width / 2, bed.depth / 2, 0);
        for (const ModelObject *source : loaded.objects) {
            ModelObject *object = s.model.add_object(*source);
            const int extruder = object->config.has("extruder") ? object->config.extruder() : 1;
            if (!is_bambu) object->config.reset();
            if (!object->config.has("extruder")) object->config.set("extruder", extruder);
            if (object->name.empty()) object->name = stem_of(path);
            if (object->instances.empty()) object->add_instance();
            if (!is_3mf) object->center_around_origin();
            for (ModelInstance *instance : object->instances) {
                const BoundingBoxf3 box = instance_box(instance);
                instance->set_offset(instance->get_offset() + Vec3d(center.x() - box.center().x(), center.y() - box.center().y(), 0));
                drop_to_bed(instance);
                added.push_back(instance);
            }
        }
        fit_filaments_to_model(s);
        int unplaced = 0;
        const Vec2d middle(bed.width / 2, bed.depth / 2);
        for (ModelInstance *instance : added) unplaced += !place_near(s, instance, s.current, middle);
        report["unplaced"] = unplaced;
        json ids = json::array();
        for (const ModelInstance *instance : added) ids.push_back(instance->id().id);
        report["added"] = ids;
        // An object larger than the plate is worth telling right away.
        for (const ModelInstance *instance : added) {
            const Vec3d size = instance_box(instance).size();
            if (size.x() > bed.width || size.y() > bed.depth || size.z() > bed.height) report["too_large"] = true;
        }
    }
    for (Preset *preset : project_presets) delete preset;
    release_PlateData_list(plate_data);
    touch(s);
    if (as_project) s.saved_revision = s.revision;
    return {};
}

// ------------------------------------------------------------------ commands

static json refused(const std::string &message) { return {{"ok", false}, {"error", message}}; }

static const char *LAYER_NAMES[] = {"绘制支撑", "绘制接缝", "上色", "绘制绒毛"};

static FacetsAnnotation &facets_of(ModelVolume &volume, int layer)
{
    switch (layer) {
    case 1:  return volume.seam_facets;
    case 2:  return volume.mmu_segmentation_facets;
    case 3:  return volume.fuzzy_skin_facets;
    default: return volume.supported_facets;
    }
}

static json run_command(bs_session &s, const json &in)
{
    const std::string op = in.at("op");
    json out{{"ok", true}};
    if (settings_command(s, op, in, out)) return out;
    const Bed bed = current_bed();

    if (op == "new") { new_document(s); return out; }
    if (op == "title") { s.title = in.at("value"); return out; }

    if (op == "undo" || op == "redo") {
        auto &from = op == "undo" ? s.undo : s.redo;
        auto &to   = op == "undo" ? s.redo : s.undo;
        if (from.empty()) return refused(op == "undo" ? ui("没有可撤销的操作") : ui("没有可重做的操作"));
        const Snapshot snapshot = from.back();
        from.pop_back();
        to.push_back(take_snapshot(s, snapshot.label));
        restore(s, snapshot);
        out["label"] = snapshot.label;
        return out;
    }

    // --- transforms
    if (op == "transform") {
        // {"items": [{"id": instance, "matrix": [16]}], "drop": bool, "label": text}
        push_undo(s, in.value("label", ui("变换")));
        // Live dragging already moved the instances; undo must return to the start.
        if (in.contains("before"))
            for (const json &item : in.at("before"))
                for (ModelObject *object : s.undo.back().model->objects)
                    for (ModelInstance *instance : object->instances)
                        if (instance->id().id == item.at("id").get<uint64_t>()) {
                            const std::vector<double> m = item.at("matrix");
                            instance->set_transformation(Geometry::Transformation(matrix_from(m.data())));
                            object->invalidate_bounding_box();
                        }
        for (const json &item : in.at("items")) {
            ModelInstance *instance = find_instance(s, item.at("id").get<uint64_t>());
            if (!instance) continue;
            const std::vector<double> m = item.at("matrix");
            if (m.size() != 16) return refused("matrix needs 16 numbers");
            instance->set_transformation(Geometry::Transformation(matrix_from(m.data())));
            instance->get_object()->invalidate_bounding_box();
            if (in.value("drop", false)) drop_to_bed(instance);
        }
        touch(s);
        return out;
    }
    if (op == "drop") {
        push_undo(s, ui("落到盘面"));
        for (ModelInstance *instance : selected_instances(s, in)) drop_to_bed(instance);
        touch(s);
        return out;
    }
    if (op == "center") {
        push_undo(s, ui("居中"));
        const std::vector<ModelInstance *> items = selected_instances(s, in);
        BoundingBoxf3 all;
        for (ModelInstance *instance : items) all.merge(instance_box(instance));
        if (all.defined) {
            const Vec3d target = plate_origin(s.current, int(s.plates.size()), bed) + Vec3d(bed.width / 2, bed.depth / 2, 0);
            for (ModelInstance *instance : items) {
                instance->set_offset(instance->get_offset() + Vec3d(target.x() - all.center().x(), target.y() - all.center().y(), 0));
                instance->get_object()->invalidate_bounding_box();
            }
        }
        touch(s);
        return out;
    }
    if (op == "mirror") {
        push_undo(s, ui("镜像"));
        const std::string axis = in.at("axis");
        const Vec3d flip(axis == "x" ? -1 : 1, axis == "y" ? -1 : 1, axis == "z" ? -1 : 1);
        for (ModelInstance *instance : selected_instances(s, in)) {
            const Vec3d center = instance_box(instance).center();
            Transform3d m = Transform3d::Identity();
            m.translate(center); m.scale(flip); m.translate(-center);
            instance->set_transformation(Geometry::Transformation(Transform3d(m * instance->get_matrix())));
            drop_to_bed(instance);
        }
        touch(s);
        return out;
    }
    if (op == "lay_flat") {
        // Turns the instance so that the world-space `normal` points down.
        ModelInstance *instance = find_instance(s, in.at("id").get<uint64_t>());
        if (!instance) return refused(ui("模型不存在"));
        const std::vector<double> n = in.at("normal");
        push_undo(s, ui("选择底面"));
        const Vec3d center = instance_box(instance).center();
        Transform3d m = Transform3d::Identity();
        m.translate(center);
        m.rotate(Eigen::Quaterniond::FromTwoVectors(Vec3d(n[0], n[1], n[2]).normalized(), Vec3d(0, 0, -1)));
        m.translate(-center);
        instance->set_transformation(Geometry::Transformation(Transform3d(m * instance->get_matrix())));
        drop_to_bed(instance);
        touch(s);
        return out;
    }
    if (op == "orient") {
        push_undo(s, ui("自动朝向"));
        for (ModelInstance *instance : selected_instances(s, in)) {
            const Vec3d before = instance_box(instance).center();
            orientation::orient(instance);
            instance->get_object()->invalidate_bounding_box();
            const Vec3d after = instance_box(instance).center();
            instance->set_offset(instance->get_offset() + Vec3d(before.x() - after.x(), before.y() - after.y(), 0));
            drop_to_bed(instance);
        }
        touch(s);
        return out;
    }
    if (op == "arrange") {
        push_undo(s, ui("自动摆放"));
        const bool all = in.value("all", false);
        std::vector<ModelInstance *> items;
        for (ModelInstance *instance : selected_instances(s, in)) {
            if (!instance->printable || !instance->get_object()->printable) continue;
            const int plate = placement_of(s, *instance->get_object(), instance_index(instance), bed).plate;
            if (plate >= 0 && s.plates[size_t(plate)].locked) continue;
            if (all || in.contains("ids") || plate == s.current || plate < 0) items.push_back(instance);
        }
        out["unplaced"] = arrange(s, items, s.current, all, in.value("rotate", false), in.value("gap", 0.));
        touch(s);
        return out;
    }

    // --- objects
    if (op == "delete") {
        push_undo(s, ui("删除"));
        std::set<uint64_t> ids;
        for (const json &id : in.at("ids")) ids.insert(id.get<uint64_t>());
        for (size_t i = s.model.objects.size(); i-- > 0;) {
            ModelObject *object = s.model.objects[i];
            for (size_t k = object->instances.size(); k-- > 0;)
                if (ids.count(object->instances[k]->id().id)) object->delete_instance(k);
            if (object->instances.empty()) s.model.delete_object(i);
        }
        touch(s);
        return out;
    }
    if (op == "duplicate") {
        push_undo(s, ui("复制"));
        const int copies = std::max(1, std::min(in.value("count", 1), 200));
        std::vector<ModelInstance *> added;
        int unplaced = 0;
        for (ModelInstance *source : selected_instances(s, in)) {
            const int    plate  = std::max(0, placement_of(s, *source->get_object(), instance_index(source), bed).plate);
            const Vec3d  middle = instance_box(source).center() - plate_origin(plate, int(s.plates.size()), bed);
            for (int i = 0; i < copies; ++i) {
                ModelObject *object = s.model.add_object(*source->get_object());
                const Transform3d matrix = source->get_matrix();
                object->clear_instances();
                ModelInstance *instance = object->add_instance();
                instance->set_transformation(Geometry::Transformation(matrix));
                unplaced += !place_near(s, instance, plate, Vec2d(middle.x(), middle.y()));
                added.push_back(instance);
            }
        }
        out["unplaced"] = unplaced;
        json ids = json::array();
        for (const ModelInstance *instance : added) ids.push_back(instance->id().id);
        out["added"] = ids;
        touch(s);
        return out;
    }
    if (op == "split") {
        ModelObject *object = find_object(s, in.at("id").get<uint64_t>());
        if (!object) return refused(ui("模型不存在"));
        const bool to_parts = in.value("parts", false);
        push_undo(s, to_parts ? ui("拆分为零件") : ui("拆分为对象"));
        if (to_parts) {
            size_t parts = 0;
            for (size_t i = object->volumes.size(); i-- > 0;)
                if (object->volumes[i]->is_model_part()) parts += object->volumes[i]->split((unsigned int) library().presets->filament_presets.size());
            out["count"] = object->volumes.size();
            if (object->volumes.size() < 2) { s.undo.pop_back(); return refused(ui("这个模型只有一个部分，无法拆分")); }
        } else {
            ModelObjectPtrs pieces;
            object->split(&pieces);
            if (pieces.size() < 2) { s.undo.pop_back(); return refused(ui("这个模型只有一个部分，无法拆分")); }
            s.model.delete_object(object);
            out["count"] = pieces.size();
        }
        touch(s);
        return out;
    }
    if (op == "combine") {
        // After ObjectList::merge(true): one object whose parts stay where the models were.
        const std::vector<ModelInstance *> items = selected_instances(s, in);
        if (items.size() < 2) return refused(ui("请先选择两个以上的模型"));
        for (const ModelInstance *instance : items)
            if (instance->get_object()->is_cut()) return refused(ui("带连接件的切开模型不能组合"));
        push_undo(s, ui("组合"));
        ModelObject *whole = s.model.add_object();
        whole->name = ui("组合体");
        whole->add_instance();
        std::set<uint64_t> used, parts;
        for (const ModelInstance *instance : items) used.insert(instance->id().id);
        // Copies of one model share their parts, but every part needs an id of its own.
        for (const ModelObject *object : s.model.objects)
            for (const ModelInstance *instance : object->instances)
                if (!used.count(instance->id().id))
                    for (const ModelVolume *volume : object->volumes) parts.insert(volume->id().id);
        for (const ModelInstance *instance : items) {
            const ModelObject *object = instance->get_object();
            const Transform3d  place  = instance->get_matrix();
            const size_t first = whole->volumes.size();
            for (const ModelVolume *volume : object->volumes) {
                ModelVolume *part = parts.insert(volume->id().id).second ? whole->add_volume(*volume) : whole->add_volume(*volume, TriangleMesh(volume->mesh()));
                part->set_transformation(Geometry::Transformation(Transform3d(place * volume->get_matrix())));
                part->config.assign_config(volume->config);
                // Written down for every part, or it would take over the filament of the first model.
                if (part->is_model_part() && !(part->config.has("extruder") && part->config.extruder() > 0))
                    part->config.set("extruder", object->config.has("extruder") ? std::max(1, object->config.extruder()) : 1);
                part->supported_facets.assign(volume->supported_facets);
                part->seam_facets.assign(volume->seam_facets);
                part->mmu_segmentation_facets.assign(volume->mmu_segmentation_facets);
                part->fuzzy_skin_facets.assign(volume->fuzzy_skin_facets);
            }
            for (BrimPoint point : object->brim_points) {
                if (point.volume_idx >= int(object->volumes.size())) continue;
                if (point.volume_idx >= 0) { point.set_transform(object->volumes[size_t(point.volume_idx)]->get_matrix()); point.volume_idx += int(first); }
                point.set_transform(place);
                whole->brim_points.push_back(point);
            }
            // Where the models disagree, the first one decides.
            for (const std::string &key : object->config.keys())
                if (!whole->config.has(key)) whole->config.set_key_value(key, object->config.option(key)->clone());
            for (const auto &range : object->layer_config_ranges) whole->layer_config_ranges.emplace(range);
        }
        whole->ensure_on_bed();
        whole->center_around_origin();
        whole->translate_instances(-whole->origin_translation);
        whole->origin_translation = Vec3d::Zero();
        const Transform3d back = whole->instances.front()->get_matrix().inverse();
        for (BrimPoint &point : whole->brim_points) {
            point.set_transform(back);
            if (point.volume_idx >= 0) point.set_transform(whole->volumes[size_t(point.volume_idx)]->get_matrix().inverse());
        }
        whole->sort_volumes(true);
        for (size_t i = s.model.objects.size(); i-- > 0;) {
            ModelObject *object = s.model.objects[i];
            for (size_t k = object->instances.size(); k-- > 0;)
                if (used.count(object->instances[k]->id().id)) object->delete_instance(k);
            if (object->instances.empty()) s.model.delete_object(i);
        }
        out["added"] = json::array({whole->instances.front()->id().id});
        touch(s);
        return out;
    }
    if (op == "rename") {
        const std::string name = in.at("name");
        push_undo(s, ui("重命名"));
        if (ModelObject *object = find_object(s, in.at("id").get<uint64_t>())) object->name = name;
        else if (ModelVolume *volume = find_volume(s, in.at("id").get<uint64_t>())) volume->name = name;
        touch(s);
        return out;
    }
    if (op == "printable") {
        push_undo(s, ui("是否打印"));
        for (ModelInstance *instance : selected_instances(s, in)) instance->printable = in.at("value");
        touch(s);
        return out;
    }
    if (op == "extruder") {
        push_undo(s, ui("更换耗材"));
        const int slot = in.at("slot"); // 1-based
        // Painted areas would keep their old colours and the choice would seem to have no effect.
        bool cleared = false;
        auto clear_colours = [&cleared](ModelVolume &volume) {
            if (volume.mmu_segmentation_facets.empty()) return;
            volume.mmu_segmentation_facets.reset();
            cleared = true;
        };
        for (const json &value : in.at("targets")) {
            const uint64_t id = value.get<uint64_t>();
            if (ModelObject *object = find_object(s, id)) {
                object->config.set("extruder", slot);
                for (ModelVolume *volume : object->volumes) { volume->config.erase("extruder"); clear_colours(*volume); }
            } else if (ModelVolume *volume = find_volume(s, id)) { volume->config.set("extruder", slot); clear_colours(*volume); }
        }
        if (cleared) s.selectors.clear();
        out["cleared"] = cleared;
        touch(s);
        return out;
    }
    if (op == "volume.type") {
        ModelVolume *volume = find_volume(s, in.at("id").get<uint64_t>());
        if (!volume) return refused(ui("零件不存在"));
        push_undo(s, ui("更改零件类型"));
        const std::string type = in.at("value");
        volume->set_type(type == "negative" ? ModelVolumeType::NEGATIVE_VOLUME : type == "modifier" ? ModelVolumeType::PARAMETER_MODIFIER :
                         type == "blocker"  ? ModelVolumeType::SUPPORT_BLOCKER : type == "enforcer" ? ModelVolumeType::SUPPORT_ENFORCER :
                                              ModelVolumeType::MODEL_PART);
        touch(s);
        return out;
    }

    // --- plates
    if (op == "plate.select") {
        const int index = in.at("index");
        if (index < 0 || index >= int(s.plates.size())) return refused(ui("没有这个盘"));
        s.current = index;
        return out;
    }
    if (op == "plate.add") {
        if (s.plates.size() >= 36) return refused(ui("最多 36 个盘"));
        push_undo(s, ui("添加盘"));
        const int count = int(s.plates.size());
        relayout_plates(s, count, count + 1, bed);
        s.plates.emplace_back();
        s.current = count;
        resize_tower_positions(s.plates.size());
        touch(s);
        return out;
    }
    if (op == "plate.delete") {
        const int index = in.at("index");
        const int count = int(s.plates.size());
        if (count <= 1) return refused(ui("至少保留一个盘"));
        if (index < 0 || index >= count) return refused(ui("没有这个盘"));
        push_undo(s, ui("删除盘"));
        std::vector<std::pair<ModelInstance *, int>> owners;
        std::vector<ModelInstance *> removed;
        for (ModelObject *object : s.model.objects)
            for (size_t i = 0; i < object->instances.size(); ++i) {
                const int plate = placement_of(s, *object, i, bed).plate;
                if (plate == index) removed.push_back(object->instances[i]);
                else if (plate >= 0) owners.emplace_back(object->instances[i], plate);
            }
        for (auto &[instance, plate] : owners) {
            const int target = plate > index ? plate - 1 : plate;
            instance->set_offset(instance->get_offset() + plate_origin(target, count - 1, bed) - plate_origin(plate, count, bed));
            instance->get_object()->invalidate_bounding_box();
        }
        for (ModelInstance *instance : removed) {
            ModelObject *object = instance->get_object();
            object->delete_instance(instance_index(instance));
            if (object->instances.empty()) s.model.delete_object(object);
        }
        s.plates.erase(s.plates.begin() + index);
        s.current = std::min(s.current > index ? s.current - 1 : s.current, count - 2);
        resize_tower_positions(s.plates.size());
        touch(s);
        return out;
    }
    if (op == "plate.edit") {
        const int index = in.at("index");
        if (index < 0 || index >= int(s.plates.size())) return refused(ui("没有这个盘"));
        if (in.contains("name")) s.plates[size_t(index)].name = in.at("name");
        if (in.contains("locked")) s.plates[size_t(index)].locked = in.at("locked");
        touch(s);
        return out;
    }
    if (op == "plate.move") {
        // Moves instances to another plate, keeping their position on it.
        const int target = in.at("index");
        const int count = int(s.plates.size());
        if (target < 0 || target >= count) return refused(ui("没有这个盘"));
        push_undo(s, ui("移到其他盘"));
        for (ModelInstance *instance : selected_instances(s, in)) {
            const int plate = std::max(0, placement_of(s, *instance->get_object(), instance_index(instance), bed).plate);
            instance->set_offset(instance->get_offset() + plate_origin(target, count, bed) - plate_origin(plate, count, bed));
            instance->get_object()->invalidate_bounding_box();
        }
        touch(s);
        return out;
    }

    // --- painting
    if (op == "paint.begin") {
        const int layer = in.at("layer");
        if (layer < 0 || layer > 3) return refused("unknown paint layer");
        if (s.paint_layer != layer) s.selectors.clear();
        s.paint_layer = layer;
        push_undo(s, ui(LAYER_NAMES[layer]));
        return out;
    }
    if (op == "paint.end") {
        bool painted = false;
        for (auto &[id, selector] : s.selectors)
            if (ModelVolume *volume = find_volume(s, id)) painted |= facets_of(*volume, s.paint_layer).set(*selector);
        if (!painted && !s.undo.empty()) s.undo.pop_back();
        touch(s);
        return out;
    }
    if (op == "paint.close") { s.selectors.clear(); s.paint_layer = -1; return out; }
    if (op == "paint.clear") {
        const int layer = in.at("layer");
        push_undo(s, ui("清除绘制"));
        const std::set<uint64_t> only = in.contains("targets") ? in.at("targets").get<std::set<uint64_t>>() : std::set<uint64_t>();
        for (ModelObject *object : s.model.objects)
            if (only.empty() || only.count(object->id().id))
                for (ModelVolume *volume : object->volumes) facets_of(*volume, layer).reset();
        s.selectors.clear();
        touch(s);
        return out;
    }
    return refused("unknown command " + op);
}

} // namespace bs

// ------------------------------------------------------------------- C ABI

using namespace bs;

bs_session::bs_session() = default;
bs_session::~bs_session() = default;

static bool copy_mesh(const indexed_triangle_set &its, bs_indexed_mesh *out)
{
    std::memset(out, 0, sizeof(*out));
    if (its.indices.empty()) return true;
    out->vertices = static_cast<float *>(std::malloc(its.vertices.size() * 3 * sizeof(float)));
    out->indices  = static_cast<uint32_t *>(std::malloc(its.indices.size() * 3 * sizeof(uint32_t)));
    if (!out->vertices || !out->indices) { bs_indexed_mesh_free(out); return false; }
    static_assert(sizeof(stl_vertex) == 3 * sizeof(float) && sizeof(stl_triangle_vertex_indices) == 3 * sizeof(int32_t), "packed mesh");
    std::memcpy(out->vertices, its.vertices.data(), its.vertices.size() * sizeof(stl_vertex));
    std::memcpy(out->indices, its.indices.data(), its.indices.size() * sizeof(stl_triangle_vertex_indices));
    out->vertex_count = uint32_t(its.vertices.size());
    out->index_count  = uint32_t(its.indices.size() * 3);
    return true;
}

/// Finds the facet under a ray and hands it to `apply`; shared by the brush and the bucket.
template<class Apply> static uint64_t paint_hit(bs_session *session, const double *origin3, const double *direction3, Apply apply)
{
    if (!session || session->paint_layer < 0) return 0;
    bs_ray_hit hit;
    if (!bs_session_raycast(session, origin3, direction3, &hit)) return 0;
    std::lock_guard<std::recursive_mutex> lock(library().mutex);
    try {
        ModelVolume *volume = find_volume(*session, hit.volume_id);
        const ModelInstance *instance = find_instance(*session, hit.instance_id);
        if (!volume || !instance) return 0;
        const Transform3d world   = instance->get_matrix() * volume->get_matrix();
        const Transform3d inverse = world.inverse();
        const Vec3f point  = (inverse * Vec3d(hit.point[0], hit.point[1], hit.point[2])).cast<float>();
        const Vec3f camera = (inverse * Vec3d(origin3[0], origin3[1], origin3[2])).cast<float>();
        Transform3d rotation = world;
        rotation.translation() = Vec3d::Zero();

        std::unique_ptr<TriangleSelector> &selector = session->selectors[hit.volume_id];
        if (!selector) {
            selector = std::make_unique<TriangleSelector>(volume->mesh(), 0.6f);
            const FacetsAnnotation &stored = facets_of(*volume, session->paint_layer);
            if (!stored.empty()) selector->deserialize(stored.get_data(), false);
        }
        apply(*selector, volume->mesh().its, hit.facet, point, camera, rotation);
        return hit.volume_id;
    } catch (const std::exception &) {
        return 0;
    }
}

extern "C" {

bs_session *bs_session_create(void)
{
    std::lock_guard<std::recursive_mutex> lock(library().mutex);
    if (!library().ready) return nullptr;
    auto *session = new bs_session();
    new_document(*session);
    return session;
}

void bs_session_destroy(bs_session *session)
{
    if (!session) return;
    bs_session_cancel_slice(session);
    { std::lock_guard<std::mutex> finished(session->slice_mutex); } // wait for a running slice
    std::lock_guard<std::recursive_mutex> lock(library().mutex);
    delete session;
}

int32_t bs_session_open(bs_session *session, const char *path, int32_t mode, bs_progress_fn progress, void *context, char **out_error)
{
    if (!session || !path) return BS_ERR_INVALID_ARG;
    json report = json::object();
    try {
        const std::string problem = open_file(*session, path, mode == BS_OPEN_PROJECT, progress, context, report);
        if (!problem.empty()) { set_error(out_error, problem); return BS_FAILED; }
        // On success the "error" string carries the import report.
        if (out_error) *out_error = dup_string(dump(report));
        return BS_OK;
    } catch (const std::exception &e) {
        set_error(out_error, tr(e.what()));
        return BS_ERR_PARSE;
    }
}

char *bs_session_state(bs_session *session)
{
    if (!session) return nullptr;
    std::lock_guard<std::recursive_mutex> lock(library().mutex);
    try { return dup_string(dump(session_state(*session))); }
    catch (const std::exception &e) { return dup_string(dump({{"error", e.what()}})); }
}

char *bs_session_command(bs_session *session, const char *command)
{
    if (!session || !command) return nullptr;
    std::lock_guard<std::recursive_mutex> lock(library().mutex);
    try { return dup_string(dump(run_command(*session, json::parse(command)))); }
    catch (const std::exception &e) { return dup_string(dump({{"ok", false}, {"error", tr(e.what())}})); }
}

void bs_indexed_mesh_free(bs_indexed_mesh *mesh)
{
    if (!mesh) return;
    std::free(mesh->vertices);
    std::free(mesh->indices);
    std::memset(mesh, 0, sizeof(*mesh));
}

int32_t bs_session_volume_mesh(bs_session *session, uint64_t volume_id, bs_indexed_mesh *out)
{
    if (!session || !out) return BS_ERR_INVALID_ARG;
    std::lock_guard<std::recursive_mutex> lock(library().mutex);
    const ModelVolume *volume = find_volume(*session, volume_id);
    if (!volume) return BS_ERR_INVALID_ARG;
    return copy_mesh(volume->mesh().its, out) ? BS_OK : BS_ERR_OOM;
}

int32_t bs_session_painted_mesh(bs_session *session, uint64_t volume_id, int32_t layer, int32_t state, bs_indexed_mesh *out)
{
    if (!session || !out || state <= 0) return BS_ERR_INVALID_ARG;
    std::lock_guard<std::recursive_mutex> lock(library().mutex);
    ModelVolume *volume = find_volume(*session, volume_id);
    if (!volume) return BS_ERR_INVALID_ARG;
    // While painting, the live selector is ahead of the stored annotation.
    auto live = session->selectors.find(volume_id);
    if (layer == session->paint_layer && live != session->selectors.end())
        return copy_mesh(live->second->get_facets(EnforcerBlockerType(state)), out) ? BS_OK : BS_ERR_OOM;
    const FacetsAnnotation &facets = facets_of(*volume, layer);
    if (facets.empty()) { std::memset(out, 0, sizeof(*out)); return BS_OK; }
    return copy_mesh(facets.get_facets(*volume, EnforcerBlockerType(state)), out) ? BS_OK : BS_ERR_OOM;
}

int32_t bs_session_preview_matrix(bs_session *session, uint64_t instance_id, const double *matrix16)
{
    if (!session || !matrix16) return BS_ERR_INVALID_ARG;
    std::lock_guard<std::recursive_mutex> lock(library().mutex);
    ModelInstance *instance = find_instance(*session, instance_id);
    if (!instance) return BS_ERR_INVALID_ARG;
    instance->set_transformation(Geometry::Transformation(matrix_from(matrix16)));
    instance->get_object()->invalidate_bounding_box();
    return BS_OK;
}

int32_t bs_session_raycast(bs_session *session, const double *origin3, const double *direction3, bs_ray_hit *out)
{
    if (!session || !origin3 || !direction3 || !out) return 0;
    std::lock_guard<std::recursive_mutex> lock(library().mutex);
    const Vec3d origin(origin3[0], origin3[1], origin3[2]);
    const Vec3d direction = Vec3d(direction3[0], direction3[1], direction3[2]).normalized();
    double best = std::numeric_limits<double>::infinity();
    for (ModelObject *object : session->model.objects)
        for (ModelInstance *instance : object->instances)
            for (ModelVolume *volume : object->volumes) {
                if (!volume->is_model_part() || volume->mesh().its.indices.empty()) continue;
                const Transform3d world   = instance->get_matrix() * volume->get_matrix();
                const Transform3d inverse = world.inverse();
                std::shared_ptr<RayMesh> &cached = session->ray_meshes[volume->mesh_ptr()];
                if (!cached) {
                    cached = std::make_shared<RayMesh>();
                    cached->triangles = volume->mesh().its;
                    cached->tree = std::make_unique<AABBMesh>(cached->triangles);
                }
                const Vec3d local_origin = inverse * origin;
                const Vec3d local_direction = (inverse.linear() * direction).normalized();
                const AABBMesh::hit_result hit = cached->tree->query_ray_hit(local_origin, local_direction);
                if (!hit.is_hit()) continue;
                const Vec3d point = world * Vec3d(local_origin + local_direction * hit.distance());
                const double distance = (point - origin).dot(direction);
                if (distance <= 0 || distance >= best) continue;
                best = distance;
                const Vec3d normal = (inverse.linear().transpose() * cached->tree->normal_by_face_id(hit.face())).normalized();
                out->object_id   = object->id().id;
                out->instance_id = instance->id().id;
                out->volume_id   = volume->id().id;
                out->facet       = hit.face();
                out->distance    = distance;
                for (int i = 0; i < 3; ++i) { out->point[i] = point[i]; out->normal[i] = normal[i]; }
            }
    return std::isfinite(best) ? 1 : 0;
}

uint64_t bs_session_paint(bs_session *session, const double *origin3, const double *direction3, double radius_mm, int32_t state)
{
    return paint_hit(session, origin3, direction3, [&](TriangleSelector &selector, const indexed_triangle_set &, int facet, const Vec3f &point, const Vec3f &camera, const Transform3d &rotation) {
        const TriangleSelector::ClippingPlane no_clipping;
        selector.select_patch(facet, std::make_unique<TriangleSelector::Sphere>(point, camera, float(std::max(0.1, radius_mm)), rotation, no_clipping),
                              EnforcerBlockerType(state), rotation, true);
    });
}

uint64_t bs_session_fill(bs_session *session, const double *origin3, const double *direction3, double angle_deg, int32_t state)
{
    return paint_hit(session, origin3, direction3, [&](TriangleSelector &selector, const indexed_triangle_set &its, int facet, const Vec3f &point, const Vec3f &, const Transform3d &) {
        // Exactly on an edge the point would belong to no triangle; a hair inside it does.
        const Vec3i triangle = its.indices[size_t(facet)];
        const Vec3f middle   = (its.vertices[triangle(0)] + its.vertices[triangle(1)] + its.vertices[triangle(2)]) / 3.f;
        selector.bucket_fill_select_triangles(point + (middle - point) * 1e-3f, facet, TriangleSelector::ClippingPlane(), float(std::clamp(angle_deg, 0., 90.)), true, true);
        selector.seed_fill_apply_on_triangles(EnforcerBlockerType(state));
    });
}

char *bs_archive_read(const char *archive_path, const char *entry, int64_t *out_size)
{
    if (out_size) *out_size = 0;
    if (!archive_path || !entry) return nullptr;
    mz_zip_archive zip;
    std::memset(&zip, 0, sizeof(zip));
    if (!mz_zip_reader_init_file(&zip, archive_path, 0)) return nullptr;
    char *text = nullptr;
    const int index = mz_zip_reader_locate_file(&zip, entry, nullptr, 0);
    if (index >= 0) {
        size_t size = 0;
        if (void *data = mz_zip_reader_extract_to_heap(&zip, mz_uint(index), &size, 0)) {
            text = static_cast<char *>(std::malloc(size + 1));
            if (text) { std::memcpy(text, data, size); text[size] = 0; if (out_size) *out_size = int64_t(size); }
            mz_free(data);
        }
    }
    mz_zip_reader_end(&zip);
    return text;
}

} // extern "C"

#endif // BAMBU_HAVE_LIBSLIC3R
