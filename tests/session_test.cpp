// Command line driver for the document session: runs a list of steps against
// real files and prints what the app would see.
//
//   session-test <resources> <data-dir> step...
//     open:FILE  add:FILE  cmd:JSON  state  settings:SCOPE  schema
//     slice:PLATE:OUT.gcode  save:FILE  export:PLATE:FILE  ray:x,y,z,dx,dy,dz
#include "slice_engine.h"
#include "nlohmann/json.hpp"

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <string>

using json = nlohmann::json;

static std::string take(char *text) { std::string out = text ? text : ""; bs_string_free(text); return out; }
static double now() { return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count(); }

int main(int argc, char **argv)
{
    if (argc < 3) return 2;
    char *error = nullptr;
    double start = now();
    int code = bs_library_open(argv[1], argv[2], (std::string(argv[2]) + "/tmp").c_str(), std::getenv("BS_LANGUAGE") ? std::getenv("BS_LANGUAGE") : "zh-Hans", nullptr, &error);
    std::printf("library rc=%d %.2fs %s\n", code, now() - start, take(error).c_str());
    if (code != BS_OK) return 1;
    bs_session *session = bs_session_create();
    int failures = 0;
    for (int i = 3; i < argc; ++i) {
        const std::string step = argv[i];
        const size_t colon = step.find(':');
        const std::string verb = step.substr(0, colon), rest = colon == std::string::npos ? "" : step.substr(colon + 1);
        start = now();
        error = nullptr;
        if (verb == "open" || verb == "add") {
            code = bs_session_open(session, rest.c_str(), verb == "open" ? BS_OPEN_PROJECT : BS_OPEN_GEOMETRY, nullptr, nullptr, &error);
            std::printf("%s rc=%d %.2fs %s\n", verb.c_str(), code, now() - start, take(error).c_str());
            failures += code != BS_OK;
        } else if (verb == "cmd") {
            const std::string reply = take(bs_session_command(session, rest.c_str()));
            std::printf("cmd %s -> %s\n", rest.substr(0, 90).c_str(), reply.substr(0, 400).c_str());
        } else if (verb == "state") {
            const json state = json::parse(take(bs_session_state(session)));
            if (rest == "full") { std::printf("%s\n", state.dump(1).c_str()); continue; }
            std::printf("state %.3fs title=%s plates=%zu objects=%zu current=%d undo=%s\n", now() - start, state["title"].get<std::string>().c_str(),
                        state["plates"].size(), state["objects"].size(), state["current_plate"].get<int>(), state["undo"].dump().c_str());
            std::printf("  printer=%s process=%s bed=%s\n", state["presets"]["printer"]["name"].dump().c_str(), state["presets"]["process"]["name"].dump().c_str(), state["presets"]["bed_type"].dump().c_str());
            for (const json &f : state["presets"]["filaments"]) std::printf("  filament %s %s %s\n", f["preset"].dump().c_str(), f["type"].dump().c_str(), f["colour"].dump().c_str());
            for (const json &o : state["objects"])
                for (const json &n : o["instances"])
                    std::printf("  object %s id=%s inst=%s plate=%s outside=%s box=%s tris=%s ext=%s\n", o["name"].dump().c_str(), o["id"].dump().c_str(), n["id"].dump().c_str(),
                                n["plate"].dump().c_str(), n["outside"].dump().c_str(), n["box"].dump().c_str(), o["triangles"].dump().c_str(), o["extruder"].dump().c_str());
            for (const json &p : state["plates"]) std::printf("  plate %s origin=%s n=%zu blocked=%s slice=%s\n", p["index"].dump().c_str(), p["origin"].dump().c_str(), p["instances"].size(), p["blocked"].dump().c_str(), p["slice"].dump().substr(0, 700).c_str());
        } else if (verb == "settings") {
            const json values = json::parse(take(bs_session_settings(session, rest.c_str())));
            std::printf("settings %s: %zu values, changed=%s dirty=%s hidden=%zu disabled=%zu\n", rest.c_str(), values["values"].size(), values["changed"].dump().c_str(), values["dirty"].dump().c_str(), values["hidden"].size(), values["disabled"].size());
        } else if (verb == "value") { // value:scope:key
            const size_t split = rest.rfind(':');
            const json values = json::parse(take(bs_session_settings(session, rest.substr(0, split).c_str())));
            const std::string key = rest.substr(split + 1);
            std::printf("value %s = %s (base %s)\n", key.c_str(), values["values"].value(key, json()).dump().c_str(), values["base"].value(key, json()).dump().c_str());
        } else if (verb == "schema") {
            const json schema = json::parse(take(bs_library_option_schema()));
            std::printf("schema %zu options, layer_height=%s\n", schema.size(), schema["layer_height"].dump().c_str());
            if (!rest.empty()) { FILE *f = std::fopen(rest.c_str(), "w"); std::fputs(schema.dump(1).c_str(), f); std::fclose(f); }
        } else if (verb == "slice") {
            const size_t split = rest.find(':');
            const int plate = std::atoi(rest.c_str());
            code = bs_session_slice(session, plate, rest.substr(split + 1).c_str(), [](void *, int32_t percent, const char *text) { std::printf("    %3d%% %s\n", percent, text); }, nullptr, &error);
            std::printf("slice rc=%d %.2fs %s\n", code, now() - start, take(error).c_str());
            failures += code != BS_OK;
            bs_toolpath path;
            if (code == BS_OK && bs_session_toolpath(session, plate, &path) == BS_OK) {
                std::printf("toolpath segments=%llu layers=%u z0=%.3f zN=%.3f\n", (unsigned long long) path.segment_count, path.layer_count, path.layers[0].z, path.layers[path.layer_count - 1].z);
                bs_toolpath_free(&path);
            }
        } else if (verb == "save") {
            code = bs_session_save(session, rest.c_str(), &error);
            std::printf("save rc=%d %.2fs %s\n", code, now() - start, take(error).c_str());
            failures += code != BS_OK;
        } else if (verb == "export") {
            const size_t split = rest.find(':');
            code = bs_session_export_print(session, std::atoi(rest.c_str()), rest.substr(split + 1).c_str(), &error);
            std::printf("export rc=%d %.2fs %s\n", code, now() - start, take(error).c_str());
            failures += code != BS_OK;
        } else if (verb == "stl") { // stl:origin,id,id...:path
            const size_t split = rest.find(':');
            std::vector<uint64_t> ids;
            for (size_t at = rest.find(','); at < split; at = rest.find(',', at + 1)) ids.push_back(std::strtoull(rest.c_str() + at + 1, nullptr, 10));
            code = bs_session_export_stl(session, ids.data(), int32_t(ids.size()), std::atoi(rest.c_str()), rest.substr(split + 1).c_str(), &error);
            std::printf("stl rc=%d %.2fs %s\n", code, now() - start, take(error).c_str());
            failures += code != BS_OK;
        } else if (verb == "ray") {
            double v[6]; std::sscanf(rest.c_str(), "%lf,%lf,%lf,%lf,%lf,%lf", v, v + 1, v + 2, v + 3, v + 4, v + 5);
            bs_ray_hit hit;
            const int found = bs_session_raycast(session, v, v + 3, &hit);
            if (found) std::printf("ray hit object=%llu instance=%llu facet=%d point=%.3f,%.3f,%.3f normal=%.3f,%.3f,%.3f\n", (unsigned long long) hit.object_id, (unsigned long long) hit.instance_id, hit.facet,
                                   hit.point[0], hit.point[1], hit.point[2], hit.normal[0], hit.normal[1], hit.normal[2]);
            else std::printf("ray miss\n");
        } else if (verb == "fill") { // fill:x,y,z,dx,dy,dz,angle,state,layer
            double v[9]; std::sscanf(rest.c_str(), "%lf,%lf,%lf,%lf,%lf,%lf,%lf,%lf,%lf", v, v + 1, v + 2, v + 3, v + 4, v + 5, v + 6, v + 7, v + 8);
            const uint64_t volume = bs_session_fill(session, v, v + 3, v[6], int(v[7]));
            bs_indexed_mesh mesh{};
            if (volume) bs_session_painted_mesh(session, volume, int(v[8]), int(v[7]), &mesh);
            std::printf("fill volume=%llu filled triangles=%u\n", (unsigned long long) volume, mesh.index_count / 3);
            bs_indexed_mesh_free(&mesh);
        } else if (verb == "paint") { // paint:x,y,z,dx,dy,dz,radius,state
            double v[8]; std::sscanf(rest.c_str(), "%lf,%lf,%lf,%lf,%lf,%lf,%lf,%lf", v, v + 1, v + 2, v + 3, v + 4, v + 5, v + 6, v + 7);
            const uint64_t volume = bs_session_paint(session, v, v + 3, v[6], int(v[7]));
            bs_indexed_mesh mesh{};
            if (volume) bs_session_painted_mesh(session, volume, 0, int(v[7]), &mesh);
            std::printf("paint volume=%llu painted triangles=%u\n", (unsigned long long) volume, mesh.index_count / 3);
            bs_indexed_mesh_free(&mesh);
        }
    }
    bs_session_destroy(session);
    std::printf("failures=%d\n", failures);
    return failures;
}
