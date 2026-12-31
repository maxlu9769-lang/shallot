// Slicing, toolpath extraction and the 3MF writers.
#include "SessionInternal.hpp"

#if BAMBU_HAVE_LIBSLIC3R

#include "libslic3r/CSGMesh/ModelToCSGMesh.hpp"
#include "libslic3r/CSGMesh/PerformCSGMeshBooleans.hpp"
#include "libslic3r/Format/STL.hpp"
#include "libslic3r/Utils.hpp"

#include <boost/filesystem.hpp>

#include <cstdlib>
#include <cstring>

using namespace Slic3r;

namespace bs {

/// Converts the G-code processor's moves into compact, layer-sorted segments.
static void extract_toolpath(const GCodeProcessorResult &result, SliceOutput &out)
{
    std::vector<std::vector<bs_path_segment>> layers(1);
    std::vector<float> heights(1, 0.f);
    std::vector<float> seconds(1, 0.f);

    Vec3f previous = Vec3f::Zero();
    bool  started = false, has_layer = false;
    for (const GCodeProcessorResult::MoveVertex &move : result.moves) {
        const bool drawn = move.type == EMoveType::Extrude || move.type == EMoveType::Travel || move.type == EMoveType::Wipe;
        if (!drawn) { if (move.type != EMoveType::Noop) { previous = move.position; started = true; } continue; }
        // A new layer starts with an extrusion at another height. The purge line of
        // the start G-code belongs to the first layer.
        if (move.type == EMoveType::Extrude && move.extrusion_role != erCustom) {
            if (!has_layer) { heights.back() = move.position.z(); has_layer = true; }
            else if (std::abs(move.position.z() - heights.back()) > 1e-4f) {
                layers.emplace_back();
                heights.push_back(move.position.z());
                seconds.push_back(0.f);
            }
            seconds.back() = std::max(seconds.back(), move.layer_duration);
        }
        if (!started) { previous = move.position; started = true; continue; }

        bs_path_segment base{};
        base.width       = move.width;
        base.height      = move.height;
        base.feedrate    = move.feedrate;
        base.flow        = move.volumetric_rate();
        base.fan         = move.fan_speed;
        base.temperature = move.temperature;
        base.layer       = uint32_t(layers.size() - 1);
        base.role        = move.type == EMoveType::Extrude ? uint8_t(move.extrusion_role) : 0;
        base.kind        = move.type == EMoveType::Extrude ? 0 : move.type == EMoveType::Travel ? 1 : 2;
        base.filament    = move.extruder_id;
        auto add = [&](const Vec3f &from, const Vec3f &to) {
            if ((to - from).squaredNorm() < 1e-8f) return;
            bs_path_segment segment = base;
            segment.ax = from.x(); segment.ay = from.y(); segment.az = from.z();
            segment.bx = to.x();   segment.by = to.y();   segment.bz = to.z();
            segment.order = uint32_t(layers.back().size());
            layers.back().push_back(segment);
        };
        Vec3f from = previous;
        if (move.is_arc_move_with_interpolation_points())
            for (const Vec3f &point : move.interpolation_points) { add(from, point); from = point; }
        add(from, move.position);
        previous = move.position;
    }

    out.segments.clear();
    out.layers.clear();
    size_t total = 0;
    for (const auto &layer : layers) total += layer.size();
    out.segments.reserve(total);
    for (size_t i = 0; i < layers.size(); ++i) {
        bs_path_layer info{};
        info.z       = heights[i];
        info.seconds = seconds[i];
        info.first   = uint32_t(out.segments.size());
        for (const bs_path_segment &segment : layers[i]) if (segment.kind == 0) out.segments.push_back(segment);
        info.extrusions = uint32_t(out.segments.size()) - info.first;
        for (const bs_path_segment &segment : layers[i]) if (segment.kind != 0) out.segments.push_back(segment);
        info.count = uint32_t(out.segments.size()) - info.first;
        out.layers.push_back(info);
        std::vector<bs_path_segment>().swap(layers[i]); // free as we go: this can be hundreds of MB
    }
    if (!has_layer) { out.layers.clear(); out.segments.clear(); }
}

/// First-layer boxes, as Plater::generate_first_layer_bbox() writes them to plate_N.json.
static PlateBBoxData first_layer_boxes(const Print &print, const GCodeProcessorResult &result, int plate, const Vec3d &origin)
{
    PlateBBoxData data;
    BoundingBoxf  all;
    data.is_seq_print     = print.config().print_sequence.value == PrintSequence::ByObject;
    data.first_extruder   = int(print.get_tool_ordering().first_extruder());
    data.bed_type         = bed_type_to_gcode_string(print.config().curr_bed_type.value);
    data.first_layer_time = result.initial_layer_time;
    if (const auto *diameter = print.config().option<ConfigOptionFloatsNullable>("nozzle_diameter"))
        data.nozzle_diameter = float(diameter->get_at(size_t(data.first_extruder)));
    for (const PrintObject *object : print.objects()) {
        BBoxData box;
        const BoundingBoxf area = unscaled(const_cast<PrintObject *>(object)->get_first_layer_bbox(box.area, box.layer_height, box.name));
        all.merge(area);
        box.area *= float(SCALING_FACTOR * SCALING_FACTOR);
        box.id    = int(object->id().id);
        box.bbox  = {area.min.x(), area.min.y(), area.max.x(), area.max.y()};
        data.bbox_objs.push_back(box);
    }
    if (print.has_wipe_tower()) {
        const std::vector<Point> corners = print.first_layer_wipe_tower_corners();
        if (corners.size() > 2) {
            BoundingBoxf area = unscaled(BoundingBox(corners[0], corners[2]));
            area.min -= Vec2d(origin.x(), origin.y());
            area.max -= Vec2d(origin.x(), origin.y());
            all.merge(area);
            BBoxData box;
            box.name = "wipe_tower"; box.id = plate + 1000; box.area = 0; box.layer_height = 0;
            box.bbox = {area.min.x(), area.min.y(), area.max.x(), area.max.y()};
            data.bbox_objs.push_back(box);
        }
    }
    data.bbox_all = {all.min.x(), all.min.y(), all.max.x(), all.max.y()};
    return data;
}

/// Nearest-neighbour scaled copy, for the sizes the G-code header asks for.
static ThumbnailData scaled_thumbnail(const ThumbnailData &source, unsigned width, unsigned height)
{
    ThumbnailData out;
    out.set(width, height);
    if (!source.is_valid()) return out;
    for (unsigned y = 0; y < height; ++y)
        for (unsigned x = 0; x < width; ++x) {
            const unsigned sx = x * source.width / width, sy = y * source.height / height;
            std::memcpy(&out.pixels[(y * width + x) * 4], &source.pixels[(sy * source.width + sx) * 4], 4);
        }
    return out;
}

static std::string describe(const StringObjectException &e)
{
    std::string text = e.string;
    if (const auto *object = dynamic_cast<const ModelObject *>(e.object); object && text.find(object->name) == std::string::npos)
        text = ui("%1%：%2%", {object->name, text});
    return text;
}

static int32_t slice_plate(bs_session &s, int plate, const std::string &gcode_path, bs_progress_fn progress, void *context, std::string &error)
{
    std::unique_lock<std::mutex> only_one(s.slice_mutex, std::try_to_lock);
    if (!only_one.owns_lock()) { error = ui("正在切片，请稍候"); return BS_BUSY; }
    s.cancel = false;

    // Everything the slicer needs is copied under the lock; editing goes on meanwhile.
    std::shared_ptr<Model> model;
    DynamicPrintConfig     config;
    Vec3d                  origin;
    std::string            fingerprint, name;
    ThumbnailData          thumbnail;
    bool                   bambu_printer = true;
    {
        std::lock_guard<std::recursive_mutex> lock(library().mutex);
        if (plate < 0 || plate >= int(s.plates.size())) { error = ui("没有这个盘"); return BS_ERR_INVALID_ARG; }
        const Bed bed = current_bed();
        model = std::make_shared<Model>(s.model);
        int printable = 0;
        std::string outside;
        for (size_t i = 0; i < model->objects.size(); ++i)
            for (size_t k = 0; k < model->objects[i]->instances.size(); ++k) {
                const Placement place = placement_of(s, *s.model.objects[i], k, bed);
                ModelInstance *instance = model->objects[i]->instances[k];
                const bool here = place.plate == plate;
                instance->print_volume_state = here ? ModelInstancePVS_Inside : ModelInstancePVS_Fully_Outside;
                if (!here || !instance->printable || !model->objects[i]->printable) continue;
                ++printable;
                if (place.outside && outside.empty()) outside = model->objects[i]->name;
            }
        if (printable == 0) { error = ui("这个盘上没有要打印的模型"); return BS_FAILED; }
        if (!outside.empty()) { error = ui("「%1%」没有完全放在打印区域内", {outside}); return BS_FAILED; }
        config        = slicing_config(s, plate);
        // The slicer itself would happily start the first layer in mid-air.
        for (size_t i = 0; i < model->objects.size(); ++i) {
            const ModelObject *object = model->objects[i];
            const auto *own = object->config.option("enable_support");
            if (own ? own->getBool() : config.opt_bool("enable_support")) continue;
            for (size_t k = 0; k < object->instances.size(); ++k) {
                const ModelInstance *instance = object->instances[k];
                if (instance->print_volume_state != ModelInstancePVS_Inside || !instance->printable || !object->printable) continue;
                const double height = object->instance_convex_hull_bounding_box(k).min.z();
                if (height > 0.05) {
                    char text[32];
                    std::snprintf(text, sizeof(text), "%.1f", height);
                    error = ui("「%1%」悬空 %2% mm，没有贴在盘上。请落到盘面，或开启支撑", {object->name, text});
                    return BS_FAILED;
                }
            }
        }
        origin        = plate_origin(plate, int(s.plates.size()), bed);
        fingerprint   = plate_fingerprint(s, plate, bed);
        name          = s.plates[size_t(plate)].name;
        thumbnail     = s.plates[size_t(plate)].thumbnails[0];
        PresetBundle &bundle = *library().presets;
        bambu_printer = bundle.printers.get_edited_preset().is_bbl_vendor_preset(&bundle);
    }

    if (!s.print) s.print = std::make_unique<Print>();
    Print &print = *s.print;
    print.restart();
    s.active_print = &print;
    struct Finish { bs_session &s; ~Finish() { s.active_print = nullptr; } } finish{s};

    auto output = std::make_shared<SliceOutput>();
    try {
        print.set_status_callback([progress, context](const PrintBase::SlicingStatus &status) {
            if (progress && status.percent >= 0 && !status.text.empty()) progress(context, status.percent, tr(status.text).c_str());
        });
        print.set_plate_index(plate);
        print.set_plate_name(name);
        print.set_plate_origin(origin);
        print.set_BBL_Printer(bambu_printer);
        if (progress) progress(context, 0, ui("准备切片").c_str());
        print.apply(*model, config);
        if (print.empty()) { error = ui("模型太小或太薄，切不出任何一层"); return BS_FAILED; }

        std::vector<StringObjectException> warnings;
        const StringObjectException problem = print.validate(&warnings);
        if (problem.type == STRING_EXCEPT_OBJECT_COLLISION_IN_SEQ_PRINT) {
            // A tall model may only be in the way because it comes first.
            const std::string first = describe(problem);
            sort_low_to_high(*model);
            print.apply(*model, config);
            warnings.clear();
            if (!print.validate(&warnings).string.empty()) { error = first; return BS_FAILED; }
            output->warnings.push_back(ui("为了避免碰撞，模型会从矮到高依次打印"));
        } else if (!problem.string.empty()) { error = describe(problem); return BS_FAILED; }
        for (const StringObjectException &warning : warnings)
            if (!warning.string.empty()) output->warnings.push_back(describe(warning));
        if (s.cancel) return BS_CANCELLED;

        print.process();

        GCodeProcessorResult result;
        const std::string written = print.export_gcode(gcode_path, &result, [&thumbnail](const ThumbnailsParams &params) {
            ThumbnailsList list;
            for (const Vec2d &size : params.sizes) list.push_back(scaled_thumbnail(thumbnail, unsigned(size.x()), unsigned(size.y())));
            return list;
        });
        if (written.empty()) { error = ui("写入 G-code 失败，请检查剩余空间"); return BS_ERR_IO; }

        const PrintEstimatedStatistics       &statistics = result.print_statistics;
        const PrintEstimatedStatistics::Mode &normal = statistics.modes[size_t(PrintEstimatedStatistics::ETimeMode::Normal)];
        const PrintStatistics                &totals = print.print_statistics();
        output->gcode_path          = written;
        output->fingerprint         = fingerprint;
        output->seconds             = normal.time;
        output->prepare_seconds     = normal.prepare_time;
        output->first_layer_seconds = result.initial_layer_time;
        output->grams               = totals.total_weight;
        output->cost                = totals.total_cost;
        output->filament_changes    = int(statistics.total_filament_changes);
        output->support_used        = print.is_support_used();
        output->support_on_tower    = print.support_material_on_wipe_tower();
        output->outside             = result.toolpath_outside;
        output->labels              = result.label_object_enabled;
        output->timelapse_code      = result.timelapse_warning_code;
        output->limit_filament_maps = result.limit_filament_maps;
        output->optimal_assignment  = result.optimal_assignment;
        output->filament_maps       = print.get_filament_maps();
        output->filament_sequence   = result.filament_change_sequence;
        output->nozzle_sequence     = result.nozzle_change_sequence;
        output->pauses              = result.pause_printing;
        output->slice_warnings      = result.warnings;
        output->layer_filaments     = result.layer_filaments;
        output->boxes               = first_layer_boxes(print, result, plate, origin);

        PlateData filament_data;
        filament_data.parse_filament_info(&result);
        output->filaments = filament_data.slice_filaments_info;
        for (FilamentInfo &info : output->filaments) {
            std::string display;
            info.type  = config.get_filament_type(display, info.id);
            const auto *colours = config.option<ConfigOptionStrings>("filament_colour");
            const auto *ids     = config.option<ConfigOptionStrings>("filament_ids");
            info.color       = colours ? colours->get_at(size_t(info.id)) : "#FFFFFF";
            info.filament_id = ids ? ids->get_at(size_t(info.id)) : "";
            output->metres += info.used_m;
        }
        std::map<int, double> role_seconds;
        for (const auto &[role, seconds] : normal.roles_times) role_seconds[int(role)] = seconds;
        for (const auto &[role, used] : statistics.used_filaments_per_role) {
            output->roles.emplace_back(int(role), role_seconds[int(role)], used.first, used.second);
            role_seconds.erase(int(role));
        }
        for (const auto &[role, seconds] : role_seconds)
            if (seconds > 0) output->roles.emplace_back(role, seconds, 0., 0.);
        if (output->outside) output->warnings.push_back(ui("有走线超出了打印区域"));
        if (result.conflict_result) output->warnings.push_back(ui("「%1%」和「%2%」的走线互相碰撞", {result.conflict_result->_objName1, result.conflict_result->_objName2}));

        extract_toolpath(result, *output);
    } catch (const CanceledException &) {
        return BS_CANCELLED;
    } catch (const std::bad_alloc &) {
        s.print.reset();
        error = ui("内存不足，请关闭其他 App 或减小模型");
        return BS_ERR_OOM;
    } catch (const std::exception &e) {
        s.print.reset();
        error = tr(e.what());
        return s.cancel ? BS_CANCELLED : BS_FAILED;
    }

    std::lock_guard<std::recursive_mutex> lock(library().mutex);
    // Plates may have been deleted meanwhile.
    if (plate < int(s.plates.size())) s.plates[size_t(plate)].slice = output;
    ++s.revision;
    return BS_OK;
}

/// The object as it gets printed: all parts, less the negative ones. After Plater::combine_mesh_fff.
static TriangleMesh object_mesh(const ModelObject &object, bool &complete)
{
    TriangleMesh mesh;
    const auto &volumes = object.volumes;
    if (std::any_of(volumes.begin(), volumes.end(), [](const ModelVolume *v) { return v->is_negative_volume(); })) {
        try {
            std::vector<csg::CSGPart> parts;
            csg::model_to_csgmesh(object.const_volumes(), Transform3d::Identity(), std::back_inserter(parts), csg::mpartsPositive | csg::mpartsNegative);
            mesh = MeshBoolean::mcut::mcut_to_triangle_mesh(*csg::perform_csgmesh_booleans_mcut(Range{parts.begin(), parts.end()}));
        } catch (...) { mesh = TriangleMesh(); }
        if (!mesh.empty()) return mesh;
        complete = false;
    }
    for (const ModelVolume *volume : volumes) {
        if (!volume->is_model_part()) continue;
        TriangleMesh part(volume->mesh());
        part.transform(volume->get_matrix(), true);
        mesh.merge(part);
    }
    return mesh;
}

static int32_t write_stl(bs_session &s, const std::set<uint64_t> &ids, bool to_origin, const std::string &path, std::string &note)
{
    TriangleMesh all;
    bool complete = true;
    {
        std::lock_guard<std::recursive_mutex> lock(library().mutex);
        for (const ModelObject *object : s.model.objects) {
            std::vector<const ModelInstance *> wanted;
            for (const ModelInstance *instance : object->instances)
                if (ids.count(instance->id().id)) wanted.push_back(instance);
            if (wanted.empty()) continue;
            const TriangleMesh mesh = object_mesh(*object, complete);
            for (const ModelInstance *instance : wanted) {
                TriangleMesh placed(mesh);
                placed.transform(instance->get_matrix(), true); // true: mirrored models stay right side out
                all.merge(placed);
            }
        }
    }
    if (all.empty()) { note = ui("没有可以导出的模型"); return BS_FAILED; }
    if (to_origin) all.align_to_origin();
    if (!store_stl(path.c_str(), &all, true)) { note = ui("写入文件失败"); return BS_FAILED; }
    if (!complete) note = ui("负零件没能从模型里减去，导出的是完整的模型");
    return BS_OK;
}

static int32_t write_3mf(bs_session &s, const std::string &path, int print_plate, std::string &error)
{
    std::lock_guard<std::recursive_mutex> lock(library().mutex);
    PresetBundle &bundle = *library().presets;
    const Bed bed = current_bed();
    const int count = int(s.plates.size());
    const bool with_gcode = print_plate >= 0;
    if (with_gcode && (print_plate >= count || !s.plates[size_t(print_plate)].slice)) { error = ui("请先切片"); return BS_FAILED; }

    DynamicPrintConfig config = bundle.full_config_for_3mf();
    const std::string printer_model = bundle.printers.get_edited_preset().get_printer_type(&bundle);
    std::string nozzles;
    if (const ConfigOption *option = config.option("nozzle_diameter")) nozzles = option->serialize();

    StoreParams store;
    PlateDataPtrs plates;
    std::vector<PlateBBoxData> boxes(static_cast<size_t>(count));
    for (int i = 0; i < count; ++i) {
        Plate &plate = s.plates[size_t(i)];
        auto *data = new PlateData();
        data->plate_index      = i;
        data->plate_name       = plate.name;
        data->locked           = plate.locked;
        data->printer_model_id = printer_model;
        data->nozzle_diameters = nozzles;
        data->config.apply(plate.config, true);
        data->plate_thumbnail.load_from(plate.thumbnails[0]);
        if (plate.thumbnails[1].is_valid()) data->no_light_thumbnail_file = "valid_no_light";
        if (plate.thumbnails[2].is_valid()) data->top_file = "valid_top";
        if (plate.thumbnails[3].is_valid()) data->pick_file = "valid_pick";
        for (size_t o = 0; o < s.model.objects.size(); ++o)
            for (size_t k = 0; k < s.model.objects[o]->instances.size(); ++k)
                if (placement_of(s, *s.model.objects[o], k, bed).plate == i) data->objects_and_instances.emplace_back(int(o), int(k));
        if (i == print_plate) {
            const SliceOutput &slice = *plate.slice;
            char weight[32];
            std::snprintf(weight, sizeof(weight), "%.2f", slice.grams);
            data->gcode_file                     = slice.gcode_path;
            data->is_sliced_valid                = true;
            data->gcode_prediction               = std::to_string(int(slice.seconds));
            data->gcode_weight                   = weight;
            data->first_layer_time               = std::to_string(slice.first_layer_seconds);
            data->toolpath_outside               = slice.outside;
            data->timelapse_warning_code         = slice.timelapse_code;
            data->is_label_object_enabled        = slice.labels;
            data->is_support_used                = slice.support_used;
            data->support_material_on_wipe_tower = slice.support_on_tower;
            data->limit_filament_maps            = slice.limit_filament_maps;
            data->filament_maps                  = slice.filament_maps;
            data->optimal_assignment             = slice.optimal_assignment;
            data->filament_change_sequence       = slice.filament_sequence;
            data->nozzle_change_sequence         = slice.nozzle_sequence;
            data->pause_printing                 = slice.pauses;
            data->warnings                       = slice.slice_warnings;
            data->layer_filaments                = slice.layer_filaments;
            data->slice_filaments_info           = slice.filaments;
            data->pattern_bbox_file              = "valid_pattern_bbox";
            boxes[size_t(i)] = slice.boxes;
            for (const FilamentInfo &info : slice.filaments) {
                boxes[size_t(i)].filament_ids.push_back(info.id);
                boxes[size_t(i)].filament_colors.push_back(info.color);
            }
        }
        plates.push_back(data);
        store.thumbnail_data.push_back(&plate.thumbnails[0]);
        store.no_light_thumbnail_data.push_back(&plate.thumbnails[1]);
        store.top_thumbnail_data.push_back(&plate.thumbnails[2]);
        store.pick_thumbnail_data.push_back(&plate.thumbnails[3]);
        store.id_bboxes.push_back(&boxes[size_t(i)]);
    }

    std::vector<Preset *> project_presets = bundle.get_current_project_embedded_presets();
    BBLProject project;
    store.path             = path.c_str();
    store.model            = &s.model;
    store.plate_data_list  = plates;
    store.export_plate_idx = with_gcode ? print_plate : -1;
    store.project_presets  = project_presets;
    store.config           = &config;
    store.project          = &project;
    // The same strategies as Plater::send_gcode() and Plater::save_project().
    store.strategy = with_gcode ? SaveStrategy::Silence | SaveStrategy::SkipModel | SaveStrategy::WithGcode | SaveStrategy::SkipAuxiliary | SaveStrategy::Zip64
                                : SaveStrategy::SplitModel | SaveStrategy::ShareMesh | SaveStrategy::Zip64;
    bool ok = false;
    try { ok = store_bbs_3mf(store); }
    catch (const std::exception &e) { error = tr(e.what()); }
    for (Preset *preset : project_presets) delete preset;
    release_PlateData_list(plates);
    if (!ok) { if (error.empty()) error = ui("写入文件失败"); return BS_ERR_IO; }
    if (!with_gcode) { s.source = path; s.saved_revision = s.revision; }
    return BS_OK;
}

} // namespace bs

// ------------------------------------------------------------------- C ABI

using namespace bs;

extern "C" {

int32_t bs_session_slice(bs_session *session, int32_t plate_index, const char *gcode_path, bs_progress_fn progress, void *context, char **out_error)
{
    if (!session || !gcode_path) return BS_ERR_INVALID_ARG;
    std::string error;
    const int32_t code = slice_plate(*session, plate_index, gcode_path, progress, context, error);
    if (!error.empty()) set_error(out_error, error);
    return code;
}

void bs_session_cancel_slice(bs_session *session)
{
    if (!session) return;
    session->cancel = true;
    if (Print *print = session->active_print.load()) print->cancel();
}

int32_t bs_session_toolpath(bs_session *session, int32_t plate_index, bs_toolpath *out)
{
    if (!session || !out) return BS_ERR_INVALID_ARG;
    std::memset(out, 0, sizeof(*out));
    std::shared_ptr<SliceOutput> slice;
    {
        std::lock_guard<std::recursive_mutex> lock(library().mutex);
        if (plate_index < 0 || plate_index >= int32_t(session->plates.size())) return BS_ERR_INVALID_ARG;
        slice = session->plates[size_t(plate_index)].slice;
    }
    if (!slice || slice->segments.empty()) return BS_FAILED;
    out->segments      = slice->segments.data();
    out->segment_count = slice->segments.size();
    out->layers        = slice->layers.data();
    out->layer_count   = uint32_t(slice->layers.size());
    out->owner         = new std::shared_ptr<SliceOutput>(std::move(slice));
    return BS_OK;
}

void bs_toolpath_free(bs_toolpath *toolpath)
{
    if (!toolpath) return;
    delete static_cast<std::shared_ptr<SliceOutput> *>(toolpath->owner);
    std::memset(toolpath, 0, sizeof(*toolpath));
}

int32_t bs_session_set_thumbnail(bs_session *session, int32_t plate_index, int32_t kind, uint32_t width, uint32_t height, const uint8_t *rgba)
{
    if (!session || !rgba || kind < 0 || kind > 3 || width == 0 || height == 0) return BS_ERR_INVALID_ARG;
    std::lock_guard<std::recursive_mutex> lock(library().mutex);
    if (plate_index < 0 || plate_index >= int32_t(session->plates.size())) return BS_ERR_INVALID_ARG;
    ThumbnailData &data = session->plates[size_t(plate_index)].thumbnails[size_t(kind)];
    data.set(width, height);
    std::memcpy(data.pixels.data(), rgba, size_t(width) * height * 4);
    return BS_OK;
}

int32_t bs_session_save(bs_session *session, const char *path, char **out_error)
{
    if (!session || !path) return BS_ERR_INVALID_ARG;
    std::string error;
    const int32_t code = write_3mf(*session, path, -1, error);
    if (!error.empty()) set_error(out_error, error);
    return code;
}

int32_t bs_session_export_print(bs_session *session, int32_t plate_index, const char *path, char **out_error)
{
    if (!session || !path || plate_index < 0) return BS_ERR_INVALID_ARG;
    std::string error;
    const int32_t code = write_3mf(*session, path, plate_index, error);
    if (!error.empty()) set_error(out_error, error);
    return code;
}

int32_t bs_session_export_stl(bs_session *session, const uint64_t *instance_ids, int32_t count, int32_t to_origin, const char *path, char **out_note)
{
    if (!session || !path || !instance_ids || count < 1) return BS_ERR_INVALID_ARG;
    std::string note;
    int32_t code = BS_FAILED;
    try { code = write_stl(*session, std::set<uint64_t>(instance_ids, instance_ids + count), to_origin != 0, path, note); }
    catch (const std::exception &e) { note = e.what(); }
    if (!note.empty()) set_error(out_note, note);
    return code;
}

} // extern "C"

#endif // BAMBU_HAVE_LIBSLIC3R
