import Foundation
import simd

// Decoded form of bs_session_state(). Field names follow the engine's JSON.

struct DocumentState: Decodable, Equatable {
    var revision: UInt64 = 0
    var source = ""
    var title = ""
    var modified = false
    var undo: String?
    var redo: String?
    var currentPlate = 0
    var bed = BedInfo()
    var presets = PresetsState()
    var objects: [ObjectInfo] = []
    var plates: [PlateInfo] = [PlateInfo()]

    enum CodingKeys: String, CodingKey {
        case revision, source, title, modified, undo, redo, bed, presets, objects, plates
        case currentPlate = "current_plate"
    }

    var plate: PlateInfo { plates.indices.contains(currentPlate) ? plates[currentPlate] : PlateInfo() }

    func instance(_ id: UInt64) -> (object: ObjectInfo, instance: InstanceInfo)? {
        for object in objects { if let match = object.instances.first(where: { $0.id == id }) { return (object, match) } }
        return nil
    }
}

struct BedInfo: Decodable, Equatable {
    var width = 256.0
    var depth = 256.0
    var height = 256.0
    var excluded: [[[Double]]] = []
}

struct PlateInfo: Decodable, Equatable, Identifiable {
    var index = 0
    var name = ""
    var locked = false
    var origin: [Double] = [0, 0]
    var instances: [UInt64] = []
    /// Something sticks out of the printable area.
    var blocked = false
    var slice: SliceInfo?
    /// Only while the models are printed one by one.
    var clearance: Clearance?

    var id: Int { index }
    var title: String { name.isEmpty ? loc("盘 \(index + 1)") : name }
    var offset: SIMD3<Double> { SIMD3(origin[0], origin[1], 0) }
    /// A slice that still matches the models and settings.
    var validSlice: SliceInfo? { slice?.valid == true ? slice : nil }
}

/// The room the print head needs around each model when they are printed one after the other.
struct Clearance: Decodable, Equatable {
    struct Outline: Decodable, Equatable {
        var id: UInt64
        /// x, y, x, y ... in world coordinates; always convex.
        var points: [Double]
        var corners: [SIMD2<Double>] { stride(from: 0, to: points.count - 1, by: 2).map { SIMD2(points[$0], points[$0 + 1]) } }
    }
    /// What is wrong with one model.
    struct Conflict: Equatable {
        var tooClose = false
        /// The height it may have at most, if it is taller.
        var limit: Double?
    }

    var outlines: [Outline]
    var margin: Double
    var rodMargin: Double
    var rod: Double
    var lid: Double

    private enum CodingKeys: String, CodingKey { case outlines, margin, rod, lid; case rodMargin = "rod_margin" }

    /// `places` are in printing order: the outline as it is now and the height of each model.
    func conflicts(_ places: [(id: UInt64, corners: [SIMD2<Double>], height: Double)]) -> [UInt64: Conflict] {
        var result: [UInt64: Conflict] = [:]
        for (i, a) in places.enumerated() {
            for b in places[(i + 1)...] where Self.overlap(a.corners, b.corners) {
                result[a.id, default: Conflict()].tooClose = true
                result[b.id, default: Conflict()].tooClose = true
            }
        }
        // The slicer falls back to the order from low to high, see `slice_plate`.
        var limits = tooTall(places)
        if !limits.isEmpty { limits = tooTall(places.enumerated().sorted { ($0.element.height, $0.offset) < ($1.element.height, $1.offset) }.map(\.element)) }
        for (id, limit) in limits { result[id, default: Conflict()].limit = limit }
        return result
    }

    /// While a later model is made, the gantry passes above the earlier ones: its rods where
    /// both share a stretch of Y, the lid elsewhere.
    private func tooTall(_ places: [(id: UInt64, corners: [SIMD2<Double>], height: Double)]) -> [UInt64: Double] {
        let bands = places.map { place in
            let y = place.corners.map(\.y)
            return ((y.min() ?? 0) - rodMargin + margin, (y.max() ?? 0) + rodMargin - margin)
        }
        var limits: [UInt64: Double] = [:]
        for i in places.indices.dropLast() {
            let shares = bands[(i + 1)...].contains { min(bands[i].1, $0.1) > max(bands[i].0, $0.0) }
            let limit = shares ? rod : lid
            if places[i].height > limit { limits[places[i].id] = limit }
        }
        return limits
    }

    /// Two convex shapes are apart if there is a line between them, along one of their edges.
    private static func overlap(_ a: [SIMD2<Double>], _ b: [SIMD2<Double>]) -> Bool {
        guard a.count > 2, b.count > 2 else { return false }
        for shape in [a, b] {
            for i in shape.indices {
                let edge = shape[(i + 1) % shape.count] - shape[i], normal = SIMD2(-edge.y, edge.x)
                let first = a.map { simd_dot($0, normal) }, second = b.map { simd_dot($0, normal) }
                if first.max()! <= second.min()! || second.max()! <= first.min()! { return false }
            }
        }
        return true
    }
}

struct SliceInfo: Decodable, Equatable {
    struct Filament: Decodable, Equatable, Identifiable {
        var slot: Int
        var grams: Double
        var metres: Double
        var type: String
        var colour: String
        var id: Int { slot }
    }
    struct Role: Decodable, Equatable, Identifiable {
        var role: Int
        var name: String
        var seconds: Double
        var metres: Double
        var grams: Double
        var id: Int { role }
    }

    var valid: Bool
    var gcode: String
    var seconds: Double
    var prepareSeconds: Double
    var grams: Double
    var metres: Double
    var cost: Double
    var filamentChanges: Int
    var layers: Int
    var supportUsed: Bool
    var outside: Bool
    var warnings: [String]
    var filaments: [Filament]
    var roles: [Role]

    enum CodingKeys: String, CodingKey {
        case valid, gcode, seconds, grams, metres, cost, layers, outside, warnings, filaments, roles
        case prepareSeconds = "prepare_seconds"
        case filamentChanges = "filament_changes"
        case supportUsed = "support_used"
    }
}

struct ObjectInfo: Decodable, Equatable, Identifiable {
    var id: UInt64
    var name: String
    var printable: Bool
    /// 1-based filament slot.
    var extruder: Int
    var triangles: Int
    var overrides: [String: String]
    var volumes: [VolumeInfo]
    var instances: [InstanceInfo]
}

struct VolumeInfo: Decodable, Equatable, Identifiable {
    enum Kind: String, Decodable { case part, negative, modifier, blocker, enforcer }

    var id: UInt64
    var name: String
    var type: Kind
    /// Changes whenever the triangles change.
    var mesh: String
    var matrix: [Double]
    var triangles: Int
    /// 0 = same as the object.
    var extruder: Int
    /// Change stamps of support, seam, colour and fuzzy-skin painting; 0 = unpainted.
    var painted: [UInt64]
}

struct InstanceInfo: Decodable, Equatable, Identifiable {
    var id: UInt64
    var matrix: [Double]
    var plate: Int
    var outside: Bool
    var printable: Bool
    /// World-space bounds: min xyz, max xyz.
    var box: [Double]
    var scale: [Double]

    var bounds: Bounds { Bounds(min: SIMD3(box[0], box[1], box[2]), max: SIMD3(box[3], box[4], box[5])) }
    var transform: simd_double4x4 { simd_double4x4(columnMajor: matrix) }
}

struct PresetsState: Decodable, Equatable {
    struct Printer: Decodable, Equatable {
        var name = ""
        var label = ""
        var model = ""
        var nozzle = ""
        var dirty = false
        var modelID = ""
        enum CodingKeys: String, CodingKey { case name, label, model, nozzle, dirty; case modelID = "model_id" }
    }
    struct Process: Decodable, Equatable {
        var name = ""
        var label = ""
        var dirty = false
        var user = false
        var project = false
    }
    struct Filament: Decodable, Equatable, Identifiable {
        var slot: Int
        var preset: String
        var label: String
        var type: String
        var vendor: String
        var colour: String
        var dirty: Bool?
        var id: Int { slot }
    }
    struct BedType: Decodable, Equatable, Identifiable {
        var value: String
        var label: String
        var id: String { value }
    }

    var printer = Printer()
    var process = Process()
    var filaments: [Filament] = []
    var bedTypes: [BedType] = []
    var bedType = ""

    enum CodingKeys: String, CodingKey {
        case printer, process, filaments
        case bedTypes = "bed_types"
        case bedType = "bed_type"
    }
}

struct PresetItem: Decodable, Equatable, Identifiable {
    var name: String
    var label: String
    var system: Bool
    var user: Bool
    var project: Bool
    var visible: Bool
    var filamentType: String?
    var vendor: String?
    var id: String { name }
    enum CodingKeys: String, CodingKey { case name, label, system, user, project, visible, vendor; case filamentType = "filament_type" }
}

struct PrinterModelItem: Decodable, Equatable, Identifiable {
    struct Variant: Decodable, Equatable, Identifiable { var nozzle: String; var name: String; var id: String { name } }
    var model: String
    var id: String
    var family: String
    var cover: String
    var variants: [Variant]
}

/// What an import wants to tell the user.
struct OpenReport: Decodable {
    var added: [UInt64]?
    var unplaced: Int?
    var converted: String?
    var tooLarge: Bool?
    var customKind: String?
    var customItems: [String]?
    enum CodingKeys: String, CodingKey {
        case added, unplaced, converted
        case tooLarge = "too_large"
        case customKind = "custom_kind"
        case customItems = "custom_items"
    }
}

// MARK: - Settings

/// Value of an option: one text, or one text per variant for list options.
enum OptionValue: Decodable, Equatable {
    case single(String)
    case list([String])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) { self = .single(text) }
        else { self = .list(try container.decode([String].self)) }
    }

    /// The text that is edited: the first entry of a list.
    var text: String {
        switch self {
        case .single(let text): text
        case .list(let items): items.first ?? ""
        }
    }
    var isList: Bool { if case .list = self { true } else { false } }
}

struct ScopeSettings: Decodable, Equatable {
    var values: [String: OptionValue] = [:]
    /// Value of the parent preset (or of the global settings, for objects).
    var base: [String: OptionValue] = [:]
    /// Differs from the saved preset.
    var dirty: Set<String> = []
    /// Differs from the system preset / is overridden.
    var changed: Set<String> = []
    var hidden: Set<String> = []
    var disabled: Set<String> = []
}

struct OptionInfo: Decodable, Equatable {
    enum Kind: String, Decodable { case float, int, string, percent, floatOrPercent = "float_or_percent", points, bool, enumeration = "enum", other }

    var type: Kind
    var label: String
    var fullLabel: String?
    var tooltip: String?
    var unit: String?
    var min: Double?
    var max: Double?
    /// 0 simple, 1 advanced, 2 expert.
    var mode: Int
    var multiline: Bool
    var readonly: Bool
    var color: Bool?
    var enumValues: [String]?
    var enumLabels: [String]?
    var open: Bool?

    enum CodingKeys: String, CodingKey {
        case type, label, tooltip, unit, min, max, mode, multiline, readonly, color, open
        case fullLabel = "full_label"
        case enumValues = "enum_values"
        case enumLabels = "enum_labels"
    }

    func enumLabel(_ value: String) -> String {
        guard let index = enumValues?.firstIndex(of: value), let labels = enumLabels, labels.indices.contains(index) else { return value }
        return labels[index]
    }
}

/// Pages, groups and lines in the order desktop Bambu Studio shows them.
struct SettingsLayout: Decodable, Equatable {
    struct Page: Decodable, Equatable, Identifiable {
        var title: String
        var groups: [Group]
        var id: String { title }
    }
    struct Group: Decodable, Equatable, Identifiable {
        var title: String
        var lines: [Line]
        var id: String { title + (lines.first?.keys.first ?? "") }
    }
    struct Line: Decodable, Equatable, Identifiable {
        /// Set when several options share one line.
        var title: String?
        var keys: [String]
        var id: String { keys.joined(separator: ",") }
    }
    var print: [Page] = []
    var filament: [Page] = []
    var printer: [Page] = []

    /// The file has the English titles of the source.
    mutating func translate(_ text: (String) -> String) {
        func translated(_ pages: [Page]) -> [Page] {
            pages.map { page in
                var page = page
                page.title = text(page.title)
                for g in page.groups.indices {
                    page.groups[g].title = text(page.groups[g].title)
                    for l in page.groups[g].lines.indices { page.groups[g].lines[l].title = page.groups[g].lines[l].title.map(text) }
                }
                return page
            }
        }
        print = translated(print); filament = translated(filament); printer = translated(printer)
    }
}

enum PaintLayer: Int, CaseIterable, Identifiable {
    case support, seam, colour, fuzzy
    var id: Int { rawValue }
}

// MARK: - Geometry

struct Bounds: Equatable {
    var min: SIMD3<Double>
    var max: SIMD3<Double>
    var center: SIMD3<Double> { (min + max) / 2 }
    var size: SIMD3<Double> { max - min }
    func union(_ other: Bounds) -> Bounds { Bounds(min: simd_min(min, other.min), max: simd_max(max, other.max)) }
}

struct Ray {
    var origin: SIMD3<Double>
    var direction: SIMD3<Double>

    /// Intersection with the plane through `point`; nil when parallel or behind.
    func meet(planeThrough point: SIMD3<Double>, normal: SIMD3<Double>) -> SIMD3<Double>? {
        let slope = simd_dot(direction, normal)
        guard abs(slope) > 1e-6 else { return nil }
        let distance = simd_dot(point - origin, normal) / slope
        return distance > 0 ? origin + direction * distance : nil
    }
}

extension simd_double4x4 {
    init(columnMajor m: [Double]) {
        guard m.count == 16 else { self = matrix_identity_double4x4; return }
        self.init(columns: (SIMD4(m[0], m[1], m[2], m[3]), SIMD4(m[4], m[5], m[6], m[7]),
                            SIMD4(m[8], m[9], m[10], m[11]), SIMD4(m[12], m[13], m[14], m[15])))
    }
    var columnMajor: [Double] { [columns.0, columns.1, columns.2, columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] } }

    static func translation(_ t: SIMD3<Double>) -> simd_double4x4 {
        var m = matrix_identity_double4x4
        m.columns.3 = SIMD4(t, 1)
        return m
    }
    static func scale(_ s: SIMD3<Double>) -> simd_double4x4 { simd_double4x4(diagonal: SIMD4(s, 1)) }
    static func rotation(_ angle: Double, axis: SIMD3<Double>) -> simd_double4x4 { simd_double4x4(simd_quatd(angle: angle, axis: axis)) }
    /// `inner` applied around `center` instead of the origin.
    static func about(_ center: SIMD3<Double>, _ inner: simd_double4x4) -> simd_double4x4 {
        translation(center) * inner * translation(-center)
    }
    func apply(_ p: SIMD3<Double>) -> SIMD3<Double> { let r = self * SIMD4(p, 1); return SIMD3(r.x, r.y, r.z) / r.w }
}
