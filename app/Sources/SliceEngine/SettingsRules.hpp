// Which options are hidden or greyed out for the current values.
#pragma once
#if BAMBU_HAVE_LIBSLIC3R
#include "libslic3r/PresetBundle.hpp"
#include <set>
#include <string>

namespace bs {

void print_option_rules(const Slic3r::DynamicPrintConfig &config, const Slic3r::PresetBundle &bundle, bool global,
                        std::set<std::string> &hidden, std::set<std::string> &disabled);
void filament_option_rules(const Slic3r::DynamicPrintConfig &config, const Slic3r::PresetBundle &bundle,
                           std::set<std::string> &hidden, std::set<std::string> &disabled);
void printer_option_rules(const Slic3r::DynamicPrintConfig &config, const Slic3r::PresetBundle &bundle,
                          std::set<std::string> &hidden, std::set<std::string> &disabled);

} // namespace bs
#endif
