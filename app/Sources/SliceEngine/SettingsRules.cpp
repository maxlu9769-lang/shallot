// print_option_rules() is a port of upstream's
// ConfigManipulation::toggle_print_fff_options() (src/slic3r/GUI/ConfigManipulation.cpp)
// with the wxWidgets globals replaced by parameters; re-check it when upstream
// is updated.
#include "SettingsRules.hpp"
#if BAMBU_HAVE_LIBSLIC3R

#include "nlohmann/json.hpp"
#include "libslic3r/Utils.hpp"
#include <fstream>

using namespace Slic3r;

namespace {

/// Collects toggle_line()/toggle_field() calls. As in the desktop tab, the last call for a key wins.
struct Rules {
    std::set<std::string> &hidden, &disabled;
    void line(const std::string &key, bool show, int = -1)  { if (show) hidden.erase(key); else hidden.insert(key); }
    void field(const std::string &key, bool enable, int = -1) { if (enable) disabled.erase(key); else disabled.insert(key); }
};

bool bbl_printer(const PresetBundle &bundle)
{
    PresetBundle &mutable_bundle = const_cast<PresetBundle &>(bundle);
    return mutable_bundle.printers.get_edited_preset().is_bbl_vendor_preset(&mutable_bundle);
}

/// DevPrinterConfigUtil::support_wrapping_detection()
bool supports_wrapping_detection(const PresetBundle &bundle)
{
    PresetBundle &mutable_bundle = const_cast<PresetBundle &>(bundle);
    const std::string type = mutable_bundle.printers.get_edited_preset().get_printer_type(&mutable_bundle);
    std::ifstream file(resources_dir() + "/printers/" + type + ".json");
    if (!file) return false;
    const auto data = nlohmann::json::parse(file, nullptr, false);
    if (!data.is_object()) return false;
    for (const auto &entry : data) {
        if (!entry.is_object()) continue;
        if (entry.contains("support_wrapping_detection")) return entry["support_wrapping_detection"] == true;
        if (entry.contains("print") && entry["print"].is_object() && entry["print"].contains("support_wrapping_detection"))
            return entry["print"]["support_wrapping_detection"] == true;
    }
    return false;
}

} // namespace

namespace bs {

void print_option_rules(const DynamicPrintConfig &source, const PresetBundle &bundle, bool is_global_config,
                        std::set<std::string> &hidden, std::set<std::string> &disabled)
{
    DynamicPrintConfig  copy          = source; // upstream takes a mutable pointer
    DynamicPrintConfig *config        = &copy;
    const int           variant_index = 0;
    const bool          is_bbl        = bbl_printer(bundle);
    Rules               rules{hidden, disabled};
    auto toggle_line  = [&rules](const std::string &key, bool show, int = -1) { rules.line(key, show); };
    auto toggle_field = [&rules](const std::string &key, bool enable, int = -1) { rules.field(key, enable); };
    // --- upstream body ---
    bool have_perimeters = config->opt_int("wall_loops") > 0;
    for (auto el : { "ensure_vertical_shell_thickness", "detect_thin_wall", "detect_overhang_wall",
                    "seam_position","seam_placement_away_from_overhangs","seam_embedded_headroom","seam_gap","wipe_speed", "wall_sequence", "outer_wall_line_width",
                    "inner_wall_speed", "outer_wall_speed","small_perimeter_speed", "small_perimeter_threshold" })
        toggle_field(el, have_perimeters);

    SeamPosition seam_pos = config->option<ConfigOptionEnum<SeamPosition>>("seam_position")->value;
    toggle_line("seam_placement_away_from_overhangs", seam_pos == SeamPosition::spAligned || seam_pos == SeamPosition::spRear);

    bool have_infill = config->option<ConfigOptionPercent>("sparse_infill_density")->value > 0;
    // sparse_infill_filament uses the same logic as in Print::extruders()
    for (auto el : {"sparse_infill_pattern", "sparse_infill_anchor_max", "infill_combination", "minimum_sparse_infill_area", "sparse_infill_filament", "infill_shift_step",
                    "infill_rotate_step", "symmetric_infill_y_axis", "sparse_infill_lattice_angle_1", "sparse_infill_lattice_angle_2"})
        toggle_line(el, have_infill);

    // Determine if the selected infill pattern supports multiline infill.
    InfillPattern pattern = config->opt_enum<InfillPattern>("sparse_infill_pattern");

    bool support_multiline_infill = pattern == ipCubic || pattern == ipGrid || pattern == ipRectilinear || pattern == ipStars || pattern == ipAlignedRectilinear ||
                                    pattern == ipGyroid || pattern == ipHoneycomb || pattern == ipLightning || pattern == ip3DHoneycomb ||
                                    pattern == ipAdaptiveCubic || pattern == ipSupportCubic;

    toggle_line("fill_multiline", have_infill && support_multiline_infill);
    // Only allow configuration of open anchors if the anchoring is enabled.
    bool has_infill_anchors = have_infill && config->option<ConfigOptionFloatOrPercent>("sparse_infill_anchor_max")->value > 0;
    toggle_line("sparse_infill_anchor", has_infill_anchors);

    //cross zag
    bool is_cross_zag  = have_infill && config->option<ConfigOptionEnum<InfillPattern>>("sparse_infill_pattern")->value == InfillPattern::ipCrossZag;
    bool is_locked_zig = have_infill && config->option<ConfigOptionEnum<InfillPattern>>("sparse_infill_pattern")->value == InfillPattern::ipLockedZag;
    bool is_conformal_pattern = have_infill && (pattern == InfillPattern::ipZigZag || pattern == InfillPattern::ipCrossZag ||
                                                pattern == InfillPattern::ipLockedZag || pattern == InfillPattern::ipRectilinear ||
                                                pattern == InfillPattern::ipAlignedRectilinear);
    toggle_line("conformal_infill", is_conformal_pattern);
    bool conformal_on = is_conformal_pattern && config->option<ConfigOptionBool>("conformal_infill") &&
                        config->option<ConfigOptionBool>("conformal_infill")->value;
    toggle_line("conformal_stagger", conformal_on);
    toggle_line("conformal_link_keep_layers", conformal_on);
    toggle_line("conformal_link_flip_layers", conformal_on);
    toggle_line("conformal_pole", conformal_on);
    toggle_line("conformal_ray_count", conformal_on);
    toggle_line("conformal_hub_radius", conformal_on);

    for (auto el : {"infill_instead_top_bottom_surfaces","skeleton_infill_density", "skin_infill_density", "infill_lock_depth", "skin_infill_depth", "skin_infill_line_width", "skeleton_infill_line_width", "locked_skin_infill_pattern", "locked_skeleton_infill_pattern"})
        toggle_line(el, is_locked_zig);

    bool is_zig_zag = have_infill && config->option<ConfigOptionEnum<InfillPattern>>("sparse_infill_pattern")->value == InfillPattern::ipZigZag;

    toggle_line("infill_rotate_step", is_zig_zag);
    toggle_line("infill_shift_step", is_cross_zag || is_locked_zig);
    toggle_line("symmetric_infill_y_axis", is_zig_zag || is_cross_zag || is_locked_zig);

    bool lattice_options = have_infill && config->option<ConfigOptionEnum<InfillPattern>>("sparse_infill_pattern")->value == InfillPattern::ip2DLattice;
    for (auto el : {"sparse_infill_lattice_angle_1", "sparse_infill_lattice_angle_2"}) toggle_line(el, lattice_options);

    bool have_periodic_modifier = config->has("periodic_modifier") && config->opt_bool("periodic_modifier");
    for (auto el : { "periodic_modifier_skip_layers", "periodic_modifier_apply_layers" })
        toggle_line(el, have_periodic_modifier);

    bool has_spiral_vase         = config->opt_bool("spiral_mode");
    toggle_line("spiral_mode_smooth", has_spiral_vase);
    toggle_line("spiral_mode_max_xy_smoothing", config->opt_bool("spiral_mode_smooth"));
    toggle_field("z_direction_outwall_speed_continuous", !has_spiral_vase);
    bool has_top_solid_infill 	 = config->opt_int("top_shell_layers") > 0;
    bool has_bottom_solid_infill = config->opt_int("bottom_shell_layers") > 0;
    bool has_solid_infill 		 = has_top_solid_infill || has_bottom_solid_infill;
    // solid_infill_filament uses the same logic as in Print::extruders()
    for (auto el : {"top_surface_pattern", "bottom_surface_pattern", "top_surface_density", "bottom_surface_density", "internal_solid_infill_pattern", "sub_top_surface_pattern", "solid_infill_filament"})
        toggle_field(el, has_solid_infill);

    for (auto el : { "infill_direction", "sparse_infill_line_width", "bridge_angle",
                    "sparse_infill_speed", "bridge_speed" })
        toggle_field(el, have_infill || has_solid_infill);

    toggle_field("top_shell_thickness", ! has_spiral_vase && has_top_solid_infill);
    toggle_field("bottom_shell_thickness", ! has_spiral_vase && has_bottom_solid_infill);

    // Gap fill is newly allowed in between perimeter lines even for empty infill (see GH #1476).
    toggle_field("gap_infill_speed", have_perimeters);

    for (auto el : { "top_surface_line_width", "top_surface_speed" })
        toggle_field(el, has_top_solid_infill || (has_spiral_vase && has_bottom_solid_infill));

    bool have_default_acceleration = config->opt_float_nullable("default_acceleration", variant_index) > 0;
    //BBS
    for (auto el : { "initial_layer_acceleration", "outer_wall_acceleration", "top_surface_acceleration", "inner_wall_acceleration", "sparse_infill_acceleration" })
        toggle_field(el, have_default_acceleration);
    if (is_bbl) {
        for (auto el : {"default_jerk", "outer_wall_jerk", "inner_wall_jerk", "infill_jerk", "top_surface_jerk", "initial_layer_jerk", "travel_jerk"})
            toggle_line(el, false);
    } else {
        for (auto el : {"default_jerk", "outer_wall_jerk", "inner_wall_jerk", "infill_jerk", "top_surface_jerk", "initial_layer_jerk", "travel_jerk"})
            toggle_line(el, true);

        bool quality_default_jerk = config->opt_float("default_jerk") > 0;
        for (auto el : {"outer_wall_jerk", "inner_wall_jerk", "infill_jerk", "top_surface_jerk", "initial_layer_jerk", "travel_jerk"})
            toggle_field(el, quality_default_jerk);
    }

    bool have_skirt = config->opt_int("skirt_loops") > 0;
    toggle_field("skirt_height", have_skirt && config->opt_enum<DraftShield>("draft_shield") != dsEnabled);
    for (auto el : { "skirt_distance", "draft_shield"})
        toggle_field(el, have_skirt);

    bool have_brim = (config->opt_enum<BrimType>("brim_type") != btNoBrim);
    toggle_field("brim_object_gap", have_brim);
    bool have_brim_width = (config->opt_enum<BrimType>("brim_type") != btNoBrim) && config->opt_enum<BrimType>("brim_type") != btAutoBrim && config->opt_enum<BrimType>("brim_type") != btBrimEars;
    toggle_field("brim_width", have_brim_width);
    // wall_filament uses the same logic as in Print::extruders()
    toggle_field("wall_filament", have_perimeters || have_brim);

    bool have_raft = config->opt_int("raft_layers") > 0;
    bool have_support_material = config->opt_bool("enable_support") || have_raft;
    // BBS
    SupportType support_type = config->opt_enum<SupportType>("support_type");
    bool have_support_interface = config->opt_int("support_interface_top_layers") > 0 || config->opt_int("support_interface_bottom_layers") > 0;
    // Multi-diameter: a set project gap replaces the preset one; auto keeps reading the preset.
    double top_z_distance = config->opt_float("support_top_z_distance");
    if (is_global_config && multi_nozzle_diameter_mode_enabled(bundle.project_config)) {
        if (const double project_gap = project_support_z_distance(bundle.project_config, "support_top_z_distance");
            project_gap >= 0.)
            top_z_distance = project_gap;
    }
    bool have_support_soluble = have_support_material && top_z_distance == 0;
    auto support_style = config->opt_enum<SupportMaterialStyle>("support_style");
    for (auto el : { "support_style", "support_base_pattern",
                    "support_base_pattern_spacing", "support_expansion", "support_angle",
                    "support_interface_pattern", "support_interface_top_layers",
                    "bridge_no_support", "max_bridge_length", "support_top_z_distance", "support_bottom_z_distance",
                     //BBS: add more support params to dependent of enable_support
                    "support_type", "support_on_build_plate_only",
                    "support_remove_small_overhang","support_interface_not_for_body",
                    "support_object_xy_distance","support_object_first_layer_gap"/*, "independent_support_layer_height"*/})
        toggle_field(el, have_support_material);
    toggle_field("support_threshold_angle", have_support_material && is_auto(support_type));
    //toggle_field("support_closing_radius", have_support_material && support_style == smsSnug);

    bool support_is_tree = config->opt_bool("enable_support") && is_tree(support_type);
    for (auto el : {"tree_support_branch_angle", "tree_support_branch_distance", "tree_support_branch_diameter", "tree_support_branch_diameter_angle", "tree_support_tip_diameter"})
        toggle_field(el, support_is_tree);

    // hide tree support settings when normal is selected
    for (auto el : {"tree_support_branch_angle", "tree_support_branch_distance", "tree_support_branch_diameter", "tree_support_branch_diameter_angle", "tree_support_tip_diameter", "max_bridge_length"})
        toggle_line(el, support_is_tree);
    toggle_line("support_critical_regions_only", is_auto(support_type) && support_is_tree);

    toggle_line("detect_floating_vertical_shell", config->option<ConfigOptionBool>("detect_narrow_internal_solid_infill")->value);
    toggle_line("vertical_shell_speed", config->option<ConfigOptionBool>("detect_narrow_internal_solid_infill")->value, variant_index);

    // tree support use max_bridge_length instead of bridge_no_support
    toggle_line("bridge_no_support", !support_is_tree);
    // only normal support has bottom interfaces
    toggle_line("support_bottom_interface_spacing", !support_is_tree);
    toggle_line("support_interface_bottom_layers", !support_is_tree);

    for (auto el : {"support_interface_spacing", "support_interface_filament", "support_interface_loop_pattern"})
        toggle_field(el, have_support_material && have_support_interface);

    //BBS
    bool have_skirt_height = have_skirt &&
                             (config->opt_int("skirt_height") > 1 || config->opt_enum<DraftShield>("draft_shield") != dsEnabled);
    toggle_line("support_speed", have_support_material || have_skirt_height);
    toggle_line("support_interface_speed", have_support_material && have_support_interface);

    // BBS
    //toggle_field("support_material_synchronize_layers", have_support_soluble);

    toggle_field("inner_wall_line_width", have_perimeters || have_skirt || have_brim);
    toggle_field("support_filament", have_support_material || have_skirt);

    toggle_line("raft_contact_distance", have_raft && !have_support_soluble);

    bool has_ironing = (config->opt_enum<IroningType>("ironing_type") != IroningType::NoIroning);
    for (auto el : {
        "ironing_pattern","ironing_speed", "ironing_flow", "ironing_spacing", "ironing_direction", "ironing_inset"})
        toggle_line(el, has_ironing);

    // has ironingable support interface
    bool has_ironing_support = config->opt_int("raft_layers") > 1 || (config->opt_bool("enable_support") && config->opt_int("support_interface_top_layers") > 0);
    toggle_field("enable_support_ironing", has_ironing_support);
    for (auto el : {"support_ironing_pattern", "support_ironing_speed", "support_ironing_flow", "support_ironing_spacing", "support_ironing_direction", "support_ironing_inset"})
        toggle_line(el, config->opt_bool("enable_support_ironing") && has_ironing_support);

    // bool have_sequential_printing = (config->opt_enum<PrintSequence>("print_sequence") == PrintSequence::ByObject);
    // for (auto el : { "extruder_clearance_dist_to_rod", "extruder_clearance_height_to_rod", "extruder_clearance_height_to_lid" })
    //     toggle_field(el, have_sequential_printing);

    bool have_ooze_prevention = config->opt_bool("ooze_prevention");
    toggle_field("standby_temperature_delta", have_ooze_prevention);

    bool have_prime_tower = config->opt_bool("enable_prime_tower");
    for (auto el :
         {"prime_tower_width", "prime_tower_brim_width", "prime_tower_skip_points", "prime_tower_rib_wall", "prime_tower_infill_gap", "prime_tower_enable_framework", "prime_tower_max_speed",
          "prime_tower_acceleration", "prime_tower_line_width", "prime_tower_ramming_line_width",
          "prime_tower_wipe_speed", "prime_tower_wipe_distance",
          "prime_tower_flat_ironing", "prime_tower_line_ironing", "prime_tower_ironing_speed",
          "prime_tower_side_scrape"})
        toggle_line(el, have_prime_tower);

    bool have_side_scrape = config->opt_bool("prime_tower_side_scrape") && have_prime_tower;
    for (auto el : {"prime_tower_side_scrape_face", "prime_tower_side_scrape_length", "prime_tower_side_scrape_height", "prime_tower_side_scrape_speed", "prime_tower_side_scrape_wall_gap",
                    "prime_tower_side_scrape_point_spacing", "prime_tower_side_scrape_along_length"})
        toggle_line(el, have_side_scrape);

    {
        // The prime-tower feedrate factor and tail slowdown only apply to single-extruder
        // multi-nozzle machines (N1x, handle_hotend_as_extruder), so hide them on other printers.
        bool handle_hotend_as_extruder = bundle.printers.get_edited_preset().config.opt_bool("handle_hotend_as_extruder");
        for (auto el : {"prime_tower_feedrate_factor", "prime_tower_tail_speed_factor", "prime_tower_tail_slowdown_volume"})
            toggle_line(el, have_prime_tower && handle_hotend_as_extruder);
    }

    {
        // Enable tower interface on N1x-style machines (handle_hotend_as_extruder)
        // and on multi-extruder printers (nozzle_diameter.size() > 1).
        const auto &printer_config = bundle.printers.get_edited_preset().config;
        bool handle_hotend_as_extruder = printer_config.opt_bool("handle_hotend_as_extruder");
        bool is_multi_extruder = printer_config.option<ConfigOptionFloatsNullable>("nozzle_diameter")->size() > 1;
        bool is_tower_interface_supported = handle_hotend_as_extruder || is_multi_extruder;
        toggle_line("enable_tower_interface_features", have_prime_tower && is_tower_interface_supported);
    }
    toggle_line("wipe_tower_no_sparse_layers", have_prime_tower);

    bool have_rib_wall = config->opt_bool("prime_tower_rib_wall")&&have_prime_tower;
    for (auto el : {"prime_tower_extra_rib_length", "prime_tower_rib_width", "prime_tower_fillet_wall"})
        toggle_line(el, have_rib_wall);
    toggle_field("prime_tower_width", !have_rib_wall);
    for (auto el : {"flush_into_infill", "flush_into_support", "flush_into_objects"})
        toggle_field(el, have_prime_tower);

    bool have_avoid_crossing_perimeters = config->opt_bool("reduce_crossing_wall");
    toggle_line("max_travel_detour_distance", have_avoid_crossing_perimeters);
    toggle_line("avoid_crossing_wall_includes_support", have_avoid_crossing_perimeters);

    bool has_overhang_speed = config->opt_bool_nullable("enable_overhang_speed", variant_index);
    for (auto el : { "overhang_1_4_speed", "overhang_2_4_speed", "overhang_3_4_speed", "overhang_4_4_speed"})
        toggle_line(el, has_overhang_speed, variant_index);

    bool has_height_slowdown = config->opt_bool("enable_height_slowdown", variant_index);
    for (auto el : { "slowdown_start_height", "slowdown_start_speed", "slowdown_start_acc", "slowdown_end_height", "slowdown_end_speed", "slowdown_end_acc" })
        toggle_line(el, has_height_slowdown, variant_index);

    toggle_line("flush_into_objects", !is_global_config);
    toggle_line("print_flow_ratio", !is_global_config);

    toggle_line("support_interface_not_for_body",config->opt_int("support_interface_filament")&&!config->opt_int("support_filament"));

    bool has_fuzzy_skin = (config->opt_enum<FuzzySkinType>("fuzzy_skin") != FuzzySkinType::Disabled_fuzzy);
    for (auto el : { "fuzzy_skin_thickness", "fuzzy_skin_point_distance", "fuzzy_skin_first_layer", "fuzzy_skin_noise_type", "fuzzy_skin_mode" })
        toggle_line(el, has_fuzzy_skin);

    NoiseType fuzzy_skin_noise_type = config->opt_enum<NoiseType>("fuzzy_skin_noise_type");
    toggle_line("fuzzy_skin_scale", fuzzy_skin_noise_type != NoiseType::Classic && has_fuzzy_skin);
    toggle_line("fuzzy_skin_octaves", fuzzy_skin_noise_type != NoiseType::Classic && fuzzy_skin_noise_type != NoiseType::Voronoi && has_fuzzy_skin);
    toggle_line("fuzzy_skin_persistence", (fuzzy_skin_noise_type == NoiseType::Perlin || fuzzy_skin_noise_type == NoiseType::Billow) && has_fuzzy_skin);

    bool have_arachne = config->opt_enum<PerimeterGeneratorType>("wall_generator") == PerimeterGeneratorType::Arachne;
    for (auto el : { "wall_transition_length", "wall_transition_filter_deviation", "wall_transition_angle",
        "min_feature_size", "min_bead_width", "wall_distribution_count" })
        toggle_line(el, have_arachne);
    toggle_field("detect_thin_wall", !have_arachne);

        // OrcaSlicer
    auto gcflavor = bundle.printers.get_edited_preset().config.option<ConfigOptionEnum<GCodeFlavor>>("gcode_flavor")->value;
    if( gcflavor != gcfKlipper )
    {
        for (auto el : {"accel_to_decel_enable", "accel_to_decel_factor"})
            toggle_line(el, false);
    }
    else {
        for (auto el : {"accel_to_decel_enable", "accel_to_decel_factor"})
            toggle_line(el, true);

        toggle_field("accel_to_decel_factor", config->opt_bool("accel_to_decel_enable"));
    }
    toggle_line("exclude_object", gcflavor == gcfKlipper);

    bool use_beam_interlocking = config->opt_bool("interlocking_beam");
    toggle_line("mmu_segmented_region_interlocking_depth", !use_beam_interlocking);
    toggle_line("interlocking_beam_width", use_beam_interlocking);
    toggle_line("interlocking_orientation", use_beam_interlocking);
    toggle_line("interlocking_beam_layer_count", use_beam_interlocking);
    toggle_line("interlocking_depth", use_beam_interlocking);
    toggle_line("interlocking_boundary_avoidance", use_beam_interlocking);

    bool enable_auto_hole_and_contour_compensation = config->opt_bool("enable_circle_compensation");
    toggle_field("xy_hole_compensation", !enable_auto_hole_and_contour_compensation);
    toggle_field("xy_contour_compensation", !enable_auto_hole_and_contour_compensation);
    toggle_line("circle_compensation_manual_offset", enable_auto_hole_and_contour_compensation);

    // override filament scarf seam settings
    bool override_filament_scarf_seam_settings = config->opt_bool("override_filament_scarf_seam_setting");
    for (auto el : {"seam_slope_type", "seam_slope_start_height", "seam_slope_gap", "seam_slope_min_length"})
        toggle_line(el, override_filament_scarf_seam_settings);

    toggle_line("enable_wrapping_detection", supports_wrapping_detection(bundle));
    // --- end of upstream body ---
    for (const char *key : {"project_support_top_z_distance", "project_support_bottom_z_distance"}) rules.line(key, false);
}

/// TabFilament::toggle_options()
void filament_option_rules(const DynamicPrintConfig &config, const PresetBundle &bundle,
                           std::set<std::string> &hidden, std::set<std::string> &disabled)
{
    Rules rules{hidden, disabled};
    const DynamicPrintConfig &printer = bundle.printers.get_edited_preset().config;
    const bool bbl            = bbl_printer(bundle);
    const bool multi_extruder = printer.option<ConfigOptionFloatsNullable>("nozzle_diameter")->size() > 1;
    const bool hotend_change  = printer.opt_bool("handle_hotend_as_extruder");

    const bool cooling = config.opt_bool("slow_down_for_layer_cooling", 0);
    for (const char *key : {"slow_down_min_speed", "no_slow_down_for_cooling_on_outwalls", "cooling_slowdown_logic"}) rules.field(key, cooling);
    const auto *logic = config.option<ConfigOptionEnumsGeneric>("cooling_slowdown_logic");
    rules.field("cooling_perimeter_transition_distance",
                cooling && logic && !logic->values.empty() && logic->values.front() == int(cslConsistentSurface));
    const bool overhang_fan = config.opt_bool("enable_overhang_bridge_fan", 0);
    for (const char *key : {"overhang_fan_speed", "pre_start_fan_time", "overhang_fan_threshold"}) rules.field(key, overhang_fan);
    const bool filtration = printer.opt_bool("support_air_filtration");
    rules.line("activate_air_filtration", bbl && filtration);
    for (const char *key : {"during_print_exhaust_fan_speed", "complete_print_exhaust_fan_speed"})
        rules.line(key, filtration && config.opt_bool("activate_air_filtration", 0));
    // The second auxiliary fan exists on H2-class machines only.
    for (const char *key : {"close_optional_fan_first_x_layers", "first_x_layer_optional_fan_speed", "optional_fan_full_speed_layer", "optional_cooling_fan_speed"})
        rules.line(key, multi_extruder && printer.opt_bool("auxiliary_fan"));

    for (const char *key : {"filament_type", "filament_vendor", "impact_strength_z"}) rules.field(key, false);
    rules.line("enable_pressure_advance", !bbl);
    rules.line("pressure_advance", !bbl);
    if (!bbl) rules.field("pressure_advance", config.opt_bool("enable_pressure_advance", 0));
    rules.line("chamber_temperatures", printer.opt_bool("support_chamber_temp_control"));
    for (const char *key : {"supertack_plate_temp", "supertack_plate_temp_initial_layer", "cool_plate_temp", "cool_plate_temp_initial_layer",
                            "eng_plate_temp", "eng_plate_temp_initial_layer", "textured_plate_temp", "textured_plate_temp_initial_layer"})
        rules.line(key, bbl);
    for (const char *key : {"filament_tower_interface_pre_extrusion_dist", "filament_tower_interface_pre_extrusion_length",
                            "filament_tower_interface_purge_volume", "filament_tower_interface_print_temp"})
        rules.line(key, hotend_change || multi_extruder);
    rules.line("filament_cooling_before_tower", !hotend_change);
    rules.line("filament_idle_travel_cooling_enabled", hotend_change);

    const auto *fast_purge = printer.option<ConfigOptionBool>("support_fast_purge_mode");
    rules.line("filament_flush_temp_fast", fast_purge && fast_purge->value);
    rules.line("filament_preheat_temperature_delta", hotend_change);
    rules.line("long_retractions_when_ec", (multi_extruder || hotend_change) && bbl);
    rules.line("retraction_distances_when_ec", (multi_extruder || hotend_change) && bbl && config.opt_bool_nullable("long_retractions_when_ec", 0));
    rules.line("filament_pre_heating_enabled", hotend_change && printer.opt_bool("enable_pre_heating"));
    if (hotend_change)
        for (const char *key : {"filament_prime_volume_nc", "filament_change_length_nc", "filament_ramming_travel_time_nc",
                                "filament_pre_cooling_temperature_nc", "filament_ramming_volumetric_speed_nc"})
            rules.line(key, false);
}

/// TabPrinter::toggle_options()
void printer_option_rules(const DynamicPrintConfig &config, const PresetBundle &bundle,
                          std::set<std::string> &hidden, std::set<std::string> &disabled)
{
    Rules rules{hidden, disabled};
    const bool bbl            = bbl_printer(bundle);
    const bool multi_extruder = config.option<ConfigOptionFloatsNullable>("nozzle_diameter")->size() > 1;
    for (const char *key : {"gcode_flavor", "thumbnail_size", "printer_structure", "use_relative_e_distances", "support_chamber_temp_control",
                            "use_firmware_retraction", "print_in_clockwise", "extruder_clearance_max_radius", "extruder_clearance_dist_to_rod",
                            "extruder_clearance_height_to_rod", "extruder_clearance_height_to_lid", "extruder_type", "nozzle_diameter", "extruder_offset"})
        rules.field(key, !bbl);
    rules.field("single_extruder_multi_material", multi_extruder);
    rules.line("support_air_filtration", bbl && !config.opt_bool("support_cooling_filter"));
    rules.line("cooling_filter_enabled", bbl && config.opt_bool("support_cooling_filter"));
    rules.line("wrapping_detection_gcode", supports_wrapping_detection(bundle));

    for (const char *key : {"extruder_printable_area", "extruder_printable_height"}) { rules.field(key, false); rules.line(key, multi_extruder); }
    const bool firmware = config.opt_bool("use_firmware_retraction");
    const bool retract  = config.opt_float_nullable("retraction_length", 0) > 0 || firmware;
    for (const char *key : {"retraction_minimum_travel", "z_hop", "retract_when_changing_layer"}) rules.field(key, retract);
    for (const char *key : {"retraction_speed", "deretraction_speed", "retract_restart_extra", "wipe"}) rules.field(key, retract && !firmware);
    const bool wipe = retract && config.opt_bool_nullable("wipe", 0);
    for (const char *key : {"retract_before_wipe", "wipe_distance"}) rules.field(key, wipe);
    const bool change = multi_extruder || config.opt_bool("handle_hotend_as_extruder");
    rules.field("retract_length_toolchange", change);
    rules.field("retract_restart_extra_toolchange", change && config.opt_float_nullable("retract_length_toolchange", 0) > 0);
    rules.field("long_retractions_when_cut", !firmware && config.opt_int("enable_long_retraction_when_cut") != 0);
    rules.line("retraction_distances_when_cut", config.opt_bool_nullable("long_retractions_when_cut", 0));
    for (const char *key : {"machine_max_acceleration_extruding", "machine_max_acceleration_retracting", "machine_max_acceleration_travel",
                            "machine_max_acceleration_x", "machine_max_acceleration_y", "machine_max_acceleration_z", "machine_max_acceleration_e",
                            "machine_max_speed_x", "machine_max_speed_y", "machine_max_speed_z", "machine_max_speed_e",
                            "machine_min_extruding_rate", "machine_min_travel_rate", "machine_max_force_Y", "machine_bed_mass_Y", "machine_max_printed_mass"})
        rules.field(key, !bbl);
    rules.line("fan_direction", config.opt_bool("auxiliary_fan"));
}

} // namespace bs
#endif // BAMBU_HAVE_LIBSLIC3R
