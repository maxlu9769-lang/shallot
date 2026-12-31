import SliceEngine
import Foundation

/// A problem reported by the engine, already phrased for people.
struct EngineError: LocalizedError {
    var message: String
    var code: String?
    var errorDescription: String? { message }
}

/// Takes ownership of a string returned by the C API.
private func take(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
    guard let pointer else { return nil }
    defer { bs_string_free(pointer) }
    return String(cString: pointer)
}

/// Passes progress callbacks through the C boundary.
private final class ProgressBox {
    let report: @Sendable (Int, String) -> Void
    init(_ report: @escaping @Sendable (Int, String) -> Void) { self.report = report }

    static let callback: bs_progress_fn = { context, percent, text in
        guard let context, let text else { return }
        Unmanaged<ProgressBox>.fromOpaque(context).takeUnretainedValue().report(Int(percent), String(cString: text))
    }
}

/// Preset library: loaded once per launch, off the main thread.
enum EngineLibrary {
    /// Folder with presets, texts of Bambu Studio and the settings layout.
    static var resources: URL { Bundle.main.bundleURL.appendingPathComponent("StudioResources", isDirectory: true) }

    static func open() async throws {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Studio", isDirectory: true)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("studio", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        try await Task.detached(priority: .userInitiated) {
            var error: UnsafeMutablePointer<CChar>?
            let lookup: bs_text_fn = { key in key.flatMap { strdup(Bundle.main.localizedString(forKey: String(cString: $0), value: nil, table: nil)) } }
            let code = bs_library_open(resources.path, support.path, temporary.path, Language.current, lookup, &error)
            let text = take(error)
            guard code == BS_OK else { throw EngineError(message: loc("预设库载入失败：\(text ?? "\(code)")")) }
        }.value
    }

    static func optionSchema() async -> [String: OptionInfo] {
        await Task.detached(priority: .userInitiated) {
            guard let text = take(bs_library_option_schema()) else { return [:] }
            return (try? JSONDecoder().decode([String: OptionInfo].self, from: Data(text.utf8))) ?? [:]
        }.value
    }

    static func settingsLayout() -> SettingsLayout {
        let url = resources.appendingPathComponent("settings_layout.json")
        guard let data = try? Data(contentsOf: url),
              var layout = try? JSONDecoder().decode(SettingsLayout.self, from: data) else { return SettingsLayout() }
        layout.translate { take(bs_library_text($0)) ?? $0 }
        return layout
    }
}

/// Triangle mesh handed over by the engine; the memory is freed with the object.
final class EngineMesh: @unchecked Sendable {
    private var mesh: bs_indexed_mesh
    fileprivate init(_ mesh: bs_indexed_mesh) { self.mesh = mesh }
    deinit { bs_indexed_mesh_free(&mesh) }

    var vertexCount: Int { Int(mesh.vertex_count) }
    var indexCount: Int { Int(mesh.index_count) }
    var vertexBytes: UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(start: mesh.vertices, count: vertexCount * 3 * MemoryLayout<Float>.stride)
    }
    var indexBytes: UnsafeRawBufferPointer {
        UnsafeRawBufferPointer(start: mesh.indices, count: indexCount * MemoryLayout<UInt32>.stride)
    }
}

/// Toolpath of one sliced plate. Shares the engine's memory instead of copying it.
final class Toolpath: @unchecked Sendable {
    private var raw: bs_toolpath
    fileprivate init(_ raw: bs_toolpath) { self.raw = raw }
    deinit { bs_toolpath_free(&raw) }

    var segments: UnsafeBufferPointer<bs_path_segment> { .init(start: raw.segments, count: Int(raw.segment_count)) }
    var layers: UnsafeBufferPointer<bs_path_layer> { .init(start: raw.layers, count: Int(raw.layer_count)) }
}

struct RayHit {
    var object: UInt64
    var instance: UInt64
    var volume: UInt64
    var point: SIMD3<Double>
    var normal: SIMD3<Double>
}

/// Swift face of `bs_session`. The engine locks internally, so calls are safe
/// from any thread; edits and queries are fast enough for the main thread.
final class EngineSession: @unchecked Sendable {
    private let handle: OpaquePointer

    init() throws {
        guard let handle = bs_session_create() else { throw EngineError(message: loc("引擎没有就绪")) }
        self.handle = handle
    }

    deinit { bs_session_destroy(handle) }

    // MARK: Document

    func state() throws -> DocumentState {
        guard let text = take(bs_session_state(handle)) else { throw EngineError(message: loc("读取项目状态失败")) }
        return try JSONDecoder().decode(DocumentState.self, from: Data(text.utf8))
    }

    /// Runs one edit; throws the engine's explanation when it is refused.
    @discardableResult
    func command(_ op: String, _ arguments: [String: Any] = [:]) throws -> [String: Any] {
        var payload = arguments
        payload["op"] = op
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard let reply = take(bs_session_command(handle, String(decoding: data, as: UTF8.self))),
              let object = try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any] else {
            throw EngineError(message: loc("引擎没有响应"))
        }
        guard object["ok"] as? Bool == true else {
            throw EngineError(message: object["error"] as? String ?? loc("操作失败"), code: object["code"] as? String)
        }
        return object
    }

    func settings(_ scope: String) -> ScopeSettings {
        guard let text = take(bs_session_settings(handle, scope)),
              let settings = try? JSONDecoder().decode(ScopeSettings.self, from: Data(text.utf8)) else { return ScopeSettings() }
        return settings
    }

    func open(_ url: URL, asProject: Bool, progress: @escaping @Sendable (Int, String) -> Void) async throws -> OpenReport {
        try await Task.detached(priority: .userInitiated) { [self] in
            let box = Unmanaged.passRetained(ProgressBox(progress))
            defer { box.release() }
            var reply: UnsafeMutablePointer<CChar>?
            let code = bs_session_open(handle, url.path, asProject ? BS_OPEN_PROJECT : BS_OPEN_GEOMETRY,
                                       ProgressBox.callback, box.toOpaque(), &reply)
            let text = take(reply) ?? ""
            guard code == BS_OK else { throw EngineError(message: text.isEmpty ? loc("无法读取这个文件") : text) }
            return (try? JSONDecoder().decode(OpenReport.self, from: Data(text.utf8))) ?? OpenReport()
        }.value
    }

    func save(to url: URL) async throws {
        try await write { bs_session_save(self.handle, url.path, $0) }
    }

    func exportPrint(plate: Int, to url: URL) async throws {
        try await write { bs_session_export_print(self.handle, Int32(plate), url.path, $0) }
    }

    /// Returns a warning for the user, if there is one.
    func exportSTL(_ instances: [UInt64], toOrigin: Bool, to url: URL) async throws -> String? {
        try await Task.detached(priority: .userInitiated) { [self] in
            var note: UnsafeMutablePointer<CChar>?
            let code = bs_session_export_stl(handle, instances, Int32(instances.count), toOrigin ? 1 : 0, url.path, &note)
            let text = take(note)
            guard code == BS_OK else { throw EngineError(message: text ?? loc("写入文件失败")) }
            return text
        }.value
    }

    private func write(_ body: @escaping @Sendable (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32) async throws {
        try await Task.detached(priority: .userInitiated) {
            var error: UnsafeMutablePointer<CChar>?
            let code = body(&error)
            let text = take(error)
            guard code == BS_OK else { throw EngineError(message: text ?? loc("写入文件失败")) }
        }.value
    }

    // MARK: Geometry

    func volumeMesh(_ id: UInt64) -> EngineMesh? {
        var mesh = bs_indexed_mesh()
        guard bs_session_volume_mesh(handle, id, &mesh) == BS_OK, mesh.index_count > 0 else { return nil }
        return EngineMesh(mesh)
    }

    func paintedMesh(_ id: UInt64, layer: PaintLayer, state: Int) -> EngineMesh? {
        var mesh = bs_indexed_mesh()
        guard bs_session_painted_mesh(handle, id, Int32(layer.rawValue), Int32(state), &mesh) == BS_OK, mesh.index_count > 0 else { return nil }
        return EngineMesh(mesh)
    }

    func raycast(_ ray: Ray) -> RayHit? {
        var hit = bs_ray_hit()
        let origin = [ray.origin.x, ray.origin.y, ray.origin.z], direction = [ray.direction.x, ray.direction.y, ray.direction.z]
        guard bs_session_raycast(handle, origin, direction, &hit) == 1 else { return nil }
        return RayHit(object: hit.object_id, instance: hit.instance_id, volume: hit.volume_id,
                      point: .init(hit.point.0, hit.point.1, hit.point.2), normal: .init(hit.normal.0, hit.normal.1, hit.normal.2))
    }

    /// Returns the painted volume, or nil when the brush missed.
    func paint(_ ray: Ray, radius: Double, state: Int) -> UInt64? {
        let origin = [ray.origin.x, ray.origin.y, ray.origin.z], direction = [ray.direction.x, ray.direction.y, ray.direction.z]
        let volume = bs_session_paint(handle, origin, direction, radius, Int32(state))
        return volume == 0 ? nil : volume
    }

    func fill(_ ray: Ray, angle: Double, state: Int) -> UInt64? {
        let origin = [ray.origin.x, ray.origin.y, ray.origin.z], direction = [ray.direction.x, ray.direction.y, ray.direction.z]
        let volume = bs_session_fill(handle, origin, direction, angle, Int32(state))
        return volume == 0 ? nil : volume
    }

    // MARK: Slicing

    /// Returns false when the slice was cancelled.
    func slice(plate: Int, to url: URL, progress: @escaping @Sendable (Int, String) -> Void) async throws -> Bool {
        try await Task.detached(priority: .userInitiated) { [self] in
            let box = Unmanaged.passRetained(ProgressBox(progress))
            defer { box.release() }
            var error: UnsafeMutablePointer<CChar>?
            let code = bs_session_slice(handle, Int32(plate), url.path, ProgressBox.callback, box.toOpaque(), &error)
            let text = take(error)
            if code == BS_CANCELLED { return false }
            guard code == BS_OK else { throw EngineError(message: text ?? loc("切片失败")) }
            return true
        }.value
    }

    func cancelSlice() { bs_session_cancel_slice(handle) }

    func toolpath(plate: Int) -> Toolpath? {
        var raw = bs_toolpath()
        guard bs_session_toolpath(handle, Int32(plate), &raw) == BS_OK else { return nil }
        return Toolpath(raw)
    }

    func setThumbnail(_ image: RenderedImage, kind: Int, plate: Int) {
        image.pixels.withUnsafeBytes { bytes in
            _ = bs_session_set_thumbnail(handle, Int32(plate), Int32(kind), UInt32(image.width), UInt32(image.height),
                                         bytes.bindMemory(to: UInt8.self).baseAddress)
        }
    }
}

enum Archive {
    /// One entry of a zip / 3MF file.
    static func read(_ entry: String, from url: URL) -> Data? {
        var size: Int64 = 0
        guard let pointer = bs_archive_read(url.path, entry, &size) else { return nil }
        defer { bs_string_free(pointer) }
        return Data(bytes: pointer, count: Int(size))
    }
}

/// Bottom-up RGBA image, the layout the 3MF writer expects.
struct RenderedImage {
    var width: Int
    var height: Int
    var pixels: Data
}
