import Foundation
import Observation
import SwiftUI
import simd

/// What the bottom bar edits right now. Every tool works on the selection, so
/// there is no separate "edit mode".
enum EditTool: String, CaseIterable, Identifiable {
    case move, rotate, scale, layFlat, paint
    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .move: "移动"
        case .rotate: "旋转"
        case .scale: "缩放"
        case .layFlat: "放平"
        case .paint: "绘制"
        }
    }
    var symbol: String {
        switch self {
        case .move: "arrow.up.and.down.and.arrow.left.and.right"
        case .rotate: "arrow.trianglehead.2.clockwise.rotate.90"
        case .scale: "arrow.up.left.and.arrow.down.right"
        case .layFlat: "square.3.layers.3d.bottom.filled"
        case .paint: "paintbrush.pointed"
        }
    }
}

enum WorkspaceMode: Hashable { case model, preview }

/// Short message at the top of the workspace.
struct Notice: Identifiable, Equatable {
    enum Kind { case info, warning, error }
    let id = UUID()
    var kind: Kind
    var text: String
}

/// A decision the document needs before it can go on.
struct UnsavedPresetQuestion: Identifiable {
    let id = UUID()
    var message: String
    var retry: () -> Void
}

/// The open project. Views read `state` and call the methods below; nothing
/// else talks to the engine.
@Observable
@MainActor
final class SliceDocument {
    private(set) var state = DocumentState()
    private(set) var isReady = false
    /// Non-nil while a file is loading.
    private(set) var loading: String?
    var notice: Notice? { didSet { if let notice, notice.kind != .info { DebugLog.note("notice", notice.text) } } }
    var question: UnsavedPresetQuestion?

    // MARK: Workspace

    private(set) var mode: WorkspaceMode = .model
    var selection: Set<UInt64> = [] { didSet { if selection != oldValue { selectionChanged() } } }
    var tool: EditTool = .move { didSet { if tool != oldValue { toolChanged(from: oldValue) } } }
    /// Transforms applied by the renderer only, while a finger is down.
    var liveTransforms: [UInt64: simd_double4x4] = [:]

    // MARK: Painting

    var brushRadius = 2.0
    /// A tap fills a whole face instead of leaving a dab.
    var fillsFaces = false
    /// The bucket stops at edges sharper than this, in degrees.
    var fillAngle = 30.0
    /// 1 enforce, 2 block, 0 erase.
    var brushState = 1
    var paintLayer = PaintLayer.support
    /// Bumped with every dab so the renderer refreshes the overlay.
    private(set) var paintStamp = 0
    private(set) var paintedVolumes: Set<UInt64> = []

    // MARK: Slicing

    struct SliceProgress: Equatable { var plate: Int; var percent: Int; var text: String }
    private(set) var slicing: SliceProgress?
    private(set) var toolpath: Toolpath?
    /// Identifies `toolpath` for the renderer.
    private(set) var toolpathKey = ""
    var layer = 0
    /// Part of the top layer that is shown, 0...1.
    var layerFraction = 1.0
    var pathColour = PathColour.role
    var hiddenRoles: Set<Int> = []
    var showsTravel = false

    // MARK: Settings

    private(set) var schema: [String: OptionInfo] = [:]
    private(set) var layout = SettingsLayout()
    private var settingsCache: [String: ScopeSettings] = [:]
    private var listCache: [String: [PresetItem]] = [:]
    private(set) var printers: [PrinterModelItem] = []

    /// Bumped when the view should turn to newly added models.
    private(set) var focusRequest = 0

    /// Renders plate pictures for saved files; set by the viewport.
    @ObservationIgnored var thumbnailRenderer: ((Int, Int) -> RenderedImage?)?

    @ObservationIgnored private var engine: EngineSession?
    private var isPainting = false
    private var hasShownFilaments = false

    // MARK: - Start

    func start() async {
        guard engine == nil else { return }
        loading = loc("正在载入预设")
        do {
            try await EngineLibrary.open()
            engine = try EngineSession()
            layout = EngineLibrary.settingsLayout()
            schema = await EngineLibrary.optionSchema()
            refresh()
            loadPrinters()
            isReady = true
        } catch {
            report(error)
        }
        loading = nil
    }

    // MARK: - State

    /// Re-reads the document after a change.
    private func refresh() {
        guard let engine else { return }
        do {
            state = try engine.state()
        } catch {
            report(error)
        }
        settingsCache.removeAll()
        let known = Set(state.objects.flatMap { $0.instances.map(\.id) })
        if !selection.isSubset(of: known) { selection.formIntersection(known) }
        // Editing in the preview, or undoing, can make the shown slice stale.
        if mode == .preview, slicing == nil, state.plate.validSlice == nil { mode = .model }
    }

    func say(_ text: String.LocalizationValue, _ kind: Notice.Kind = .info) { notice = Notice(kind: kind, text: loc(text)) }
    /// For texts that are in the right language already.
    func say(verbatim text: String, _ kind: Notice.Kind = .info) { notice = Notice(kind: kind, text: text) }
    func report(_ error: Error) { say(verbatim: error.localizedDescription, .error) }

    @discardableResult
    func run(_ op: String, _ arguments: [String: Any] = [:]) -> [String: Any]? {
        guard let engine else { return nil }
        do {
            DebugLog.note("edit", op)
            let reply = try engine.command(op, arguments)
            refresh()
            return reply
        } catch let error as EngineError where error.code == "dirty" {
            question = UnsavedPresetQuestion(message: error.message) { [weak self] in
                var forced = arguments
                forced["force"] = true
                self?.run(op, forced)
                self?.presetsChanged()
            }
        } catch {
            report(error)
        }
        return nil
    }

    // MARK: - Files

    func newProject() {
        cancelSlice()
        selection = []
        mode = .model
        run("new")
    }

    /// Opens a project, or adds geometry to the current plate.
    @discardableResult
    func open(_ url: URL, asProject: Bool) async -> Bool {
        guard let engine else { return false }
        if asProject { cancelSlice() }
        loading = loc("正在打开 \(url.lastPathComponent)")
        defer { loading = nil }
        // Before the work: this is the line that matters if it never ends.
        DebugLog.note("file", "opening .\(url.pathExtension), \(((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) / 1024) KB, as project: \(asProject)")
        do {
            let report = try await engine.open(url, asProject: asProject) { _, _ in }
            if asProject { selection = []; hiddenRoles = []; pathColour = .role; hasShownFilaments = false }
            mode = .model
            listCache.removeAll()
            refresh()
            if let added = report.added, !added.isEmpty {
                selection = Set(added)
                // A first small model would be a dot on an empty plate.
                if state.plate.instances.count == added.count { focusRequest += 1 }
            }
            announce(report, file: url)
            return true
        } catch {
            say("无法打开 \(url.lastPathComponent)：\(error.localizedDescription)", .error)
            return false
        }
    }

    private func announce(_ report: OpenReport, file: URL) {
        if report.tooLarge == true { say("模型比打印区域大，请缩小或切开后再打印", .warning) }
        else if let unplaced = report.unplaced, unplaced > 0 { say("这个盘放不下了，模型先放在旁边", .warning) }
        else if report.converted == "inches" { say("模型尺寸很小，已按英寸换算为毫米") }
        else if report.converted == "meters" { say("模型尺寸很小，已按米换算为毫米") }
        else if report.customKind != nil {
            let names = (report.customItems ?? []).prefix(3).formatted(.list(type: .and, width: .narrow))
            say("这个项目带有自定义的 G-code 或预设（\(names)），打印前请确认来源可信", .warning)
        }
    }

    func save(to url: URL) async -> Bool {
        guard let engine else { return false }
        updateThumbnails()
        do { try await engine.save(to: url); refresh(); return true }
        catch { report(error); return false }
    }

    func exportPrint(plate: Int, to url: URL) async throws {
        guard let engine else { throw EngineError(message: loc("引擎没有就绪")) }
        updateThumbnails(only: plate)
        try await engine.exportPrint(plate: plate, to: url)
    }

    /// Writes the selected models as STL files and lets the user choose where to put them.
    /// One model goes to the origin, several keep their places, as in Bambu Studio.
    func exportSelectionAsSTL(separately: Bool = false) {
        let models = selectedInstances
        guard let engine, !models.isEmpty else { return }
        func name(_ title: String) -> String {
            let ending = (title as NSString).pathExtension.lowercased()
            return ProjectLibrary.fileName(["stl", "obj", "3mf"].contains(ending) ? (title as NSString).deletingPathExtension : title)
        }
        var files: [(name: String, ids: [UInt64])] = []
        if separately || models.count == 1 {
            var taken: Set<String> = []
            for model in models {
                let base = name(model.object.name)
                var free = base, number = 2
                while !taken.insert(free.lowercased()).inserted { free = "\(base) (\(number))"; number += 1 }
                files.append((free, [model.instance.id]))
            }
        } else { files = [(name(state.title), models.map(\.instance.id))] }
        Task {
            do {
                // A folder of its own each time, so that the files can have their plain names.
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("stl-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var urls: [URL] = [], note: String?
                for file in files {
                    let url = folder.appendingPathComponent(file.name + ".stl")
                    if let text = try await engine.exportSTL(file.ids, toOrigin: models.count == 1, to: url) { note = text }
                    urls.append(url)
                }
                if let note { say(verbatim: note, .warning) }
                DocumentPickerCoordinator.shared.export(urls)
            } catch { report(error) }
        }
    }

    private func updateThumbnails(only plate: Int? = nil) {
        guard let engine, let thumbnailRenderer else { return }
        for index in state.plates.indices where plate == nil || plate == index {
            for kind in 0..<4 {
                if let image = thumbnailRenderer(index, kind) { engine.setThumbnail(image, kind: kind, plate: index) }
            }
        }
    }

    // MARK: - Selection

    var selectedInstances: [(object: ObjectInfo, instance: InstanceInfo)] {
        selection.sorted().compactMap { state.instance($0) }
    }

    /// Bounds of the selection including a running drag, in world coordinates.
    var selectionBounds: Bounds? {
        selectedInstances.map { bounds(of: $0.instance) }.reduce(nil) { $0?.union($1) ?? $1 }
    }

    private func bounds(of instance: InstanceInfo) -> Bounds {
        guard let live = liveTransforms[instance.id] else { return instance.bounds }
        let change = live * instance.transform.inverse
        let box = instance.bounds
        var result: Bounds?
        for corner in 0..<8 {
            let p = change.apply(SIMD3(corner & 1 == 0 ? box.min.x : box.max.x, corner & 2 == 0 ? box.min.y : box.max.y, corner & 4 == 0 ? box.min.z : box.max.z))
            result = result?.union(Bounds(min: p, max: p)) ?? Bounds(min: p, max: p)
        }
        return result ?? box
    }

    func selectAll() { selection = Set(state.plate.instances) }

    private func selectionChanged() {
        liveTransforms = [:]
        if selection.isEmpty, tool != .paint { tool = .move }
    }

    private func toolChanged(from old: EditTool) {
        if old == .paint { run("paint.close") }
        liveTransforms = [:]
    }

    // MARK: - Editing

    /// Commits `change` (a world-space transform) to the whole selection.
    func transformSelection(_ change: simd_double4x4, label: String, drop: Bool = false) {
        let items: [[String: Any]] = selectedInstances.map { ["id": $0.instance.id, "matrix": (change * $0.instance.transform).columnMajor] }
        guard !items.isEmpty else { return }
        run("transform", ["items": items, "label": label, "drop": drop])
        liveTransforms = [:]
        announceOtherPlate()
    }

    /// Shows `change` without committing it.
    func previewTransform(_ change: simd_double4x4) {
        liveTransforms = Dictionary(uniqueKeysWithValues: selectedInstances.map { ($0.instance.id, change * $0.instance.transform) })
    }

    /// Ends a drag: writes what is on screen into the document.
    func commitPreview(label: String, drop: Bool = false) {
        let items: [[String: Any]] = liveTransforms.map { ["id": $0.key, "matrix": $0.value.columnMajor] }
        guard !items.isEmpty else { return }
        run("transform", ["items": items, "label": label, "drop": drop])
        liveTransforms = [:]
        announceOtherPlate()
    }

    /// Only one plate is shown, so it would go unnoticed that a model now lies on another.
    private func announceOtherPlate() {
        guard let plate = selectedInstances.map(\.instance.plate).first(where: { $0 >= 0 && $0 != state.currentPlate }),
              state.plates.indices.contains(plate) else { return }
        say("模型现在在「\(state.plates[plate].title)」上")
    }

    func move(by delta: SIMD3<Double>) { transformSelection(.translation(delta), label: loc("移动")) }

    func rotate(_ degrees: Double, axis: SIMD3<Double>) {
        guard let center = selectionBounds?.center else { return }
        transformSelection(.about(center, .rotation(degrees * .pi / 180, axis: axis)), label: loc("旋转"), drop: axis.z == 0)
    }

    /// Scales around the middle of the footprint, so the object stays on the bed.
    func scale(by factor: SIMD3<Double>) {
        guard let box = selectionBounds, factor.min() > 0 else { return }
        transformSelection(.about(SIMD3(box.center.x, box.center.y, box.min.z), .scale(factor)), label: loc("缩放"))
    }

    /// Back to the size in the file; position on the plate and rotation stay.
    func resetScale() {
        let items: [[String: Any]] = selectedInstances.map { entry in
            var old = entry.instance.transform
            old.columns.3 = SIMD4(0, 0, 0, 1)
            var new = old
            for i in 0..<3 { new[i] = simd_normalize(new[i]) }
            let box = entry.instance.bounds
            let pivot = SIMD3(box.center.x, box.center.y, box.min.z)
            return ["id": entry.instance.id, "matrix": (.about(pivot, new * old.inverse) * entry.instance.transform).columnMajor]
        }
        run("transform", ["items": items, "label": loc("恢复原始大小"), "drop": true])
    }

    func deleteSelection() {
        guard !selection.isEmpty else { return }
        let ids = Array(selection)
        selection = []
        run("delete", ["ids": ids])
    }

    func duplicateSelection(count: Int = 1) {
        guard !selection.isEmpty, let reply = run("duplicate", ["ids": Array(selection), "count": count]) else { return }
        if let added = reply["added"] as? [NSNumber] { selection = Set(added.map(\.uint64Value)) }
        if (reply["unplaced"] as? Int ?? 0) > 0 { say("这个盘放不下全部副本", .warning) }
    }

    /// Makes one object of the selected models; "split" undoes it.
    func combineSelection() {
        guard selection.count > 1, let added = run("combine", ["ids": selection.sorted()])?["added"] as? [NSNumber] else { return }
        selection = Set(added.map(\.uint64Value))
    }

    func onSelection(_ op: String, _ extra: [String: Any] = [:]) {
        guard !selection.isEmpty else { return }
        run(op, extra.merging(["ids": Array(selection)]) { current, _ in current })
    }

    func arrange(allPlates: Bool = false) {
        guard let reply = run("arrange", ["all": allPlates]) else { return }
        if let unplaced = reply["unplaced"] as? Int, unplaced > 0 { say("有 \(unplaced) 个模型放不下", .warning) }
    }

    func layFlat(_ hit: RayHit) {
        selection = [hit.instance]
        run("lay_flat", ["id": hit.instance, "normal": [hit.normal.x, hit.normal.y, hit.normal.z]])
        tool = .move
    }

    func undo() { liveTransforms = [:]; run("undo") }
    func redo() { liveTransforms = [:]; run("redo") }

    func raycast(_ ray: Ray) -> RayHit? { engine?.raycast(ray) }
    func mesh(of volume: UInt64) -> EngineMesh? { engine?.volumeMesh(volume) }
    func paintedMesh(of volume: UInt64, layer: PaintLayer, state: Int) -> EngineMesh? { engine?.paintedMesh(volume, layer: layer, state: state) }

    // MARK: Plates

    func selectPlate(_ index: Int) {
        guard index != state.currentPlate else { return }
        selection = []
        run("plate.select", ["index": index])
        if mode == .preview { showPreview() }
    }

    // MARK: Painting

    func beginStroke() {
        guard let engine, (try? engine.command("paint.begin", ["layer": paintLayer.rawValue])) != nil else { return }
        isPainting = true
    }

    func paint(_ ray: Ray) {
        guard isPainting, let engine,
              let volume = fillsFaces ? engine.fill(ray, angle: fillAngle, state: brushState) : engine.paint(ray, radius: brushRadius, state: brushState) else { return }
        paintedVolumes.insert(volume)
        paintStamp += 1
    }

    func endStroke() {
        guard isPainting else { return }
        isPainting = false
        run("paint.end")
        paintedVolumes = []
        paintStamp += 1
    }

    // MARK: - Slicing and preview

    /// The model and the preview are two looks at the same plate. Asking for the
    /// preview shows the stored slice, or slices first when something changed.
    func show(_ target: WorkspaceMode) {
        switch target {
        case .model: mode = .model
        case .preview: showPreview()
        }
    }

    private func showPreview() {
        if state.plate.validSlice != nil {
            loadToolpath()
            mode = .preview
        } else {
            slice()
        }
    }

    func slice() {
        guard let engine, slicing == nil else { return }
        let plate = state.currentPlate
        guard !state.plate.instances.isEmpty else { say("这个盘上还没有模型"); return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("slices", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("plate_\(plate + 1)_\(UUID().uuidString.prefix(6)).gcode")
        slicing = SliceProgress(plate: plate, percent: 0, text: loc("准备切片"))
        DebugLog.note("slice", "plate \(plate + 1), \(state.plate.instances.count) models, \(state.presets.printer.model) \(state.presets.printer.nozzle)")
        updateThumbnails(only: plate)
        Task {
            do {
                let finished = try await engine.slice(plate: plate, to: url) { percent, text in
                    Task { @MainActor [weak self] in
                        guard let self, self.slicing != nil else { return }
                        self.slicing = SliceProgress(plate: plate, percent: max(percent, self.slicing?.percent ?? 0), text: text)
                    }
                }
                slicing = nil
                refresh()
                DebugLog.note("slice", finished ? "finished" : "cancelled")
                guard finished, plate == state.currentPlate, let result = state.plate.validSlice else { return }
                loadToolpath()
                // Colours matter most the first time a plate uses several filaments;
                // after that the choice made in the preview stays.
                if result.filaments.count > 1, !hasShownFilaments { pathColour = .filament; hasShownFilaments = true }
                mode = .preview
                if let warning = result.warnings.first { say(verbatim: warning, .warning) }
            } catch {
                slicing = nil
                refresh()
                report(error)
            }
        }
    }

    func cancelSlice() { if slicing != nil { engine?.cancelSlice() } }

    private func loadToolpath() {
        guard let engine, let slice = state.plate.validSlice else { return }
        let key = slice.gcode
        guard key != toolpathKey else { return }
        toolpath = engine.toolpath(plate: state.currentPlate)
        toolpathKey = key
        layer = max(0, (toolpath?.layers.count ?? 1) - 1)
        layerFraction = 1
    }

    // MARK: - Presets and settings

    func settings(_ scope: String) -> ScopeSettings {
        if let cached = settingsCache[scope] { return cached }
        let fresh = engine?.settings(scope) ?? ScopeSettings()
        // Not a view update: filling a cache while a view reads it.
        Task { @MainActor in if settingsCache[scope] == nil { settingsCache[scope] = fresh } }
        return fresh
    }

    func setOption(_ key: String, _ value: String, scope: String, list: Bool) {
        run("setting.set", ["scope": scope, "key": key, "value": value, "index": list ? 0 : -1])
    }

    func resetOption(_ key: String, scope: String) { run("setting.reset", ["scope": scope, "key": key]) }

    func presets(_ type: String) -> [PresetItem] {
        if let cached = listCache[type] { return cached }
        guard let engine, let reply = try? engine.command("presets.list", ["type": type]), let items = reply["items"],
              let data = try? JSONSerialization.data(withJSONObject: items),
              let list = try? JSONDecoder().decode([PresetItem].self, from: data) else { return [] }
        Task { @MainActor in listCache[type] = list }
        return list
    }

    private func loadPrinters() {
        guard let engine, let reply = try? engine.command("presets.list", ["type": "printer"]), let items = reply["items"],
              let data = try? JSONSerialization.data(withJSONObject: items) else { return }
        // The engine keeps the models in no particular order.
        printers = ((try? JSONDecoder().decode([PrinterModelItem].self, from: data)) ?? []).sorted {
            ($0.family == "user" ? 1 : 0, $0.model) < ($1.family == "user" ? 1 : 0, $1.model)
        }
    }

    func presetsChanged() { listCache.removeAll() }

    func selectPreset(_ type: String, _ name: String, slot: Int? = nil) {
        var arguments: [String: Any] = ["type": type, "name": name]
        if let slot { arguments["slot"] = slot }
        let reply = run("preset.select", arguments)
        presetsChanged()
        if type == "printer", let reply { announcePrinterChange(reply) }
    }

    /// Another printer means another process and filament; what became of the changes to them.
    private func announcePrinterChange(_ reply: [String: Any]) {
        let carried = reply["carried"] as? Int ?? 0, dropped = reply["dropped"] as? Int ?? 0
        let process = state.presets.process.label
        if dropped > 0 { say("工艺现在是「\(process)」。保留了 \(carried) 处修改，另外 \(dropped) 处不适用于这台打印机", .warning) }
        else if carried > 0 { say("工艺现在是「\(process)」，保留了 \(carried) 处修改") }
        else if reply["process_changed"] as? Bool == true { say("工艺现在是「\(process)」") }
    }

    /// Gives objects or parts one filament, also where they were painted.
    func setFilament(_ slot: Int, for targets: [UInt64]) {
        if run("extruder", ["targets": targets, "slot": slot])?["cleared"] as? Bool == true { say("涂过的颜色已清除，可以撤销") }
    }

    func savePreset(_ type: String, name: String) {
        if run("preset.save", ["type": type, "name": name, "overwrite": true]) != nil { say("已保存预设「\(name)」") }
        presetsChanged()
    }
}

/// What the preview colours show.
enum PathColour: CaseIterable, Identifiable {
    case role, filament, speed, height, width, flow, fan, temperature, layerTime
    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .role: "线型"
        case .filament: "耗材"
        case .speed: "速度"
        case .height: "层高"
        case .width: "线宽"
        case .flow: "体积流量"
        case .fan: "风扇"
        case .temperature: "温度"
        case .layerTime: "层时间"
        }
    }
}
