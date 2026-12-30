import MetalKit
import SwiftUI
import UIKit
import simd

/// Shared between the 3D view and the SwiftUI controls around it.
@Observable
@MainActor
final class ViewportModel {
    /// Value bubble next to the finger while a handle is dragged.
    struct Readout: Equatable { var text: String; var point: CGPoint }
    fileprivate(set) var readout: Readout?
    /// Set by buttons; the view animates there and clears it.
    var requestedView: OrbitCamera.Direction?
    var insets = EdgeInsets()
    /// Counts how often the user has turned, moved or zoomed the view.
    fileprivate(set) var cameraMoves = 0
}

/// The one 3D view of the workspace. Shows the models or, in preview, the
/// toolpath of the same plate; camera and plate never change in between.
struct Viewport: UIViewRepresentable {
    let document: SliceDocument
    let model: ViewportModel
    /// Colour of outlines and highlights.
    let accent: UIColor

    func makeUIView(context: Context) -> ViewportUIView {
        let view = ViewportUIView(document: document, model: model)
        document.thumbnailRenderer = { [weak view] plate, kind in view?.thumbnail(plate: plate, kind: kind) }
        return view
    }

    func updateUIView(_ view: ViewportUIView, context: Context) { if view.tintColor != accent { view.tintColor = accent } }
}

final class ViewportUIView: MTKView, MTKViewDelegate, UIGestureRecognizerDelegate, UIContextMenuInteractionDelegate {
    private let document: SliceDocument
    private let model: ViewportModel
    private let renderer = SceneRenderer()
    private lazy var handleMeshes = renderer.flatMap(HandleMeshes.init)

    private var camera = OrbitCamera()
    private var scene = SceneContent()
    private var meshes: [String: MTLMesh] = [:]
    private var painted: [String: MTLMesh?] = [:]
    private var pathBuffer: (String, PathBuffer)?
    private var outlineMeshes: [UInt64: (points: [Double], line: MTLMesh, area: MTLMesh)] = [:]

    private var animation: (from: OrbitCamera, to: OrbitCamera, start: CFTimeInterval)?
    private var framedPlate = -1
    private var shownMode = WorkspaceMode.model
    private var hovered: UInt64?
    private var drag = Drag.none
    private var activeHandle: Handle?

    /// What the running one-finger drag does; decided once, when it starts.
    private enum Drag {
        case none, orbit, pan
        case paint(last: CGPoint)
        case move(anchor: SIMD3<Double>, start: Bounds)
        case handle(Handle, start: Bounds, from: SIMD3<Double>, angle: Double)
    }

    init(document: SliceDocument, model: ViewportModel) {
        self.document = document
        self.model = model
        super.init(frame: .zero, device: renderer?.device)
        colorPixelFormat = SceneRenderer.colorFormat
        depthStencilPixelFormat = SceneRenderer.depthFormat
        sampleCount = SceneRenderer.samples
        isPaused = true // draws on demand; animations switch it on
        enableSetNeedsDisplay = true
        delegate = self
        isMultipleTouchEnabled = true
        isAccessibilityElement = true
        accessibilityIdentifier = "viewport"
        accessibilityLabel = loc("打印盘")
        accessibilityTraits = .allowsDirectInteraction
        focusEffect = nil
        installGestures()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: ViewportUIView, _) in view.setNeedsDisplay() }
    }

    required init(coder: NSCoder) { fatalError("not used") }

    // MARK: - Focus

    // With a hardware keyboard UIKit looks for a new focus item whenever the focused
    // control goes away, and walks through every settings list to find one, which
    // stops the app for a moment. This view never goes away, so it keeps the focus.
    override var canBecomeFocused: Bool { true }

    private func takeFocus() { UIFocusSystem.focusSystem(for: self)?.requestFocusUpdate(to: self) }

    override func tintColorDidChange() { super.tintColorDidChange(); setNeedsDisplay() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { takeFocus() }
    }

    // MARK: - Scene

    /// Reads the document; UIKit calls this again whenever something read here changes.
    override func updateProperties() {
        super.updateProperties()
        let state = document.state
        var next = SceneContent()
        next.bed = SIMD2(Float(state.bed.width), Float(state.bed.depth))
        next.excluded = state.bed.excluded.compactMap { points in
            guard let first = points.first, first.count == 2 else { return nil }
            var box = SIMD4<Float>(Float(first[0]), Float(first[1]), Float(first[0]), Float(first[1]))
            for p in points where p.count == 2 {
                box = SIMD4(min(box.x, Float(p[0])), min(box.y, Float(p[1])), max(box.z, Float(p[0])), max(box.w, Float(p[1])))
            }
            return box.z > box.x && box.w > box.y ? box : nil
        }
        if document.mode == .preview { next.path = pathContent(state) }
        else { addModels(state, plate: state.currentPlate, to: &next); addClearance(state.plate, state, to: &next) }
        scene = next
        if shownMode != document.mode { shownMode = document.mode; takeFocus() }

        if let direction = model.requestedView { model.requestedView = nil; frameView(direction) }
        if framedPlate < 0, bounds.width > 10 { framedPlate = state.currentPlate; camera = homeCamera(.perspective) }
        _ = model.insets
        setNeedsDisplay()
    }

    private func addModels(_ state: DocumentState, plate: Int, to scene: inout SceneContent, plain: Bool = false) {
        let origin = state.plates.indices.contains(plate) ? state.plates[plate].offset : .zero
        let toPlate = simd_double4x4.translation(-origin)
        let live = plain ? [:] : document.liveTransforms
        let painting = !plain && document.tool == .paint
        let stamp = document.paintStamp
        var used = Set<String>(), usedPaint = Set<String>()
        for object in state.objects {
            for instance in object.instances {
                guard instance.plate == plate || (!plain && isVisible(instance, on: plate, state)) else { continue }
                let place = toPlate * (live[instance.id] ?? instance.transform)
                let selected = !plain && document.selection.contains(instance.id)
                for volume in object.volumes {
                    used.insert(volume.mesh)
                    guard let mesh = mesh(for: volume) else { continue }
                    let matrix = simd_float4x4(place * simd_double4x4(columnMajor: volume.matrix))
                    let printable = object.printable && instance.printable
                    var item = SceneItem(mesh: mesh, model: matrix, color: color(slot: volume.extruder > 0 ? volume.extruder : object.extruder, state))
                    switch volume.type {
                    case .part:
                        if !printable { item.color = SIMD4(0.55, 0.55, 0.57, 1) * 0.35; scene.ghosts.append(item); continue }
                        item.outside = !plain && instance.outside && live[instance.id] == nil
                        item.emphasis = selected ? 1 : (!plain && hovered == instance.id ? 2 : 0)
                        scene.models.append(item)
                    case .negative: item.color = SIMD4(0.45, 0.45, 0.47, 1) * 0.45; scene.ghosts.append(item)
                    case .modifier: item.color = SIMD4(0.95, 0.80, 0.20, 1) * 0.40; scene.ghosts.append(item)
                    case .blocker: item.color = SIMD4(1.00, 0.27, 0.23, 1) * 0.40; scene.ghosts.append(item)
                    case .enforcer: item.color = SIMD4(0.04, 0.52, 1.00, 1) * 0.40; scene.ghosts.append(item)
                    }
                    for (layer, tint) in paintTints(volume, state: state, painting: painting) {
                        let key = "\(volume.mesh)/\(layer.0.rawValue)/\(layer.1)/\(volume.painted[layer.0.rawValue])/\(painting ? stamp : 0)"
                        usedPaint.insert(key)
                        guard let overlay = paintedMesh(key, volume.id, layer.0, layer.1) else { continue }
                        scene.models.append(SceneItem(mesh: overlay, model: matrix, color: tint, lift: 0.04, castsShadow: false))
                    }
                }
            }
        }
        if !plain {
            meshes = meshes.filter { used.contains($0.key) }
            painted = painted.filter { usedPaint.contains($0.key) }
        }
    }

    /// Printing one by one: the room each model needs, red where something is in the way.
    private func addClearance(_ plate: PlateInfo, _ state: DocumentState, to scene: inout SceneContent) {
        guard let clearance = plate.clearance else { outlineMeshes = [:]; return }
        let toPlate = simd_double4x4.translation(-plate.offset)
        var moves: [UInt64: simd_double4x4] = [:]
        let places = clearance.outlines.compactMap { outline -> (id: UInt64, corners: [SIMD2<Double>], height: Double)? in
            guard let instance = state.instance(outline.id)?.instance else { return nil }
            let move = document.liveTransforms[outline.id].map { $0 * instance.transform.inverse } ?? matrix_identity_double4x4
            moves[outline.id] = move
            return (outline.id, outline.corners.map { let p = move.apply(SIMD3($0.x, $0.y, 0)); return SIMD2(p.x, p.y) }, instance.bounds.max.z)
        }
        let conflicts = clearance.conflicts(places)
        for outline in clearance.outlines {
            guard let meshes = outlineMeshes(outline), let move = moves[outline.id] else { continue }
            let conflict = conflicts[outline.id]
            let red = SIMD4<Float>(0.92, 0.22, 0.20, 1)
            // Turning a model out of the plane must not tilt its outline.
            var flat = toPlate * move
            flat[0].z = 0; flat[1].z = 0; flat[3].z = 0
            let matrix = simd_float4x4(flat)
            if conflict != nil { scene.ghosts.append(SceneItem(mesh: meshes.area, model: matrix, color: red * 0.22, flat: true)) }
            scene.ghosts.append(SceneItem(mesh: meshes.line, model: matrix, color: conflict == nil ? SIMD4(0.55, 0.55, 0.60, 1) * 0.8 : red, flat: true))
            if let limit = conflict?.limit {
                flat[3].z = limit
                let raised = simd_float4x4(flat)
                scene.ghosts.append(SceneItem(mesh: meshes.area, model: raised, color: red * 0.30, flat: true))
                scene.ghosts.append(SceneItem(mesh: meshes.line, model: raised, color: red, flat: true))
            }
        }
        outlineMeshes = outlineMeshes.filter { moves[$0.key] != nil }
    }

    private func outlineMeshes(_ outline: Clearance.Outline) -> (line: MTLMesh, area: MTLMesh)? {
        if let cached = outlineMeshes[outline.id], cached.points == outline.points { return (cached.line, cached.area) }
        let corners = outline.corners.map { SIMD2<Float>(Float($0.x), Float($0.y)) }
        guard let renderer, corners.count > 2 else { return nil }
        let middle = corners.reduce(.zero, +) / Float(corners.count), height: Float = 0.06, width: Float = 0.7
        let inner = corners.map { corner in let way = corner - middle; return middle + way * max(0, 1 - width / max(simd_length(way), 0.001)) }
        let points = (corners + inner).flatMap { [$0.x, $0.y, height] }
        let count = UInt32(corners.count)
        let line = (0..<count).flatMap { i -> [UInt32] in let next = (i + 1) % count; return [i, next, count + i, next, count + next, count + i] }
        let area = (1..<count - 1).flatMap { i -> [UInt32] in [0, i, i + 1] }
        func mesh(_ indices: [UInt32]) -> MTLMesh? { points.withUnsafeBytes { p in indices.withUnsafeBytes { renderer.makeMesh(vertices: p, indices: $0) } } }
        guard let lineMesh = mesh(line), let areaMesh = mesh(area) else { return nil }
        outlineMeshes[outline.id] = (outline.points, lineMesh, areaMesh)
        return (lineMesh, areaMesh)
    }

    /// Nothing may vanish while it is moved: a selected object stays visible wherever it is,
    /// and one that belongs to no plate is shown with the plate closest to it.
    private func isVisible(_ instance: InstanceInfo, on plate: Int, _ state: DocumentState) -> Bool {
        if document.selection.contains(instance.id) { return true }
        guard instance.plate < 0 else { return false }
        let middle = SIMD3(state.bed.width / 2, state.bed.depth / 2, 0)
        func distance(_ other: PlateInfo) -> Double {
            let way = instance.bounds.center - other.offset - middle
            return way.x * way.x + way.y * way.y
        }
        return state.plates.min { distance($0) < distance($1) }?.index == plate
    }

    private func paintTints(_ volume: VolumeInfo, state: DocumentState, painting: Bool) -> [((PaintLayer, Int), SIMD4<Float>)] {
        guard volume.type == .part else { return [] }
        var tints: [((PaintLayer, Int), SIMD4<Float>)] = []
        let live = painting && document.paintedVolumes.contains(volume.id)
        if volume.painted[0] > 0 || (live && document.paintLayer == .support) {
            tints.append(((.support, 1), SIMD4(0.10, 0.45, 1.0, 1)))
            tints.append(((.support, 2), SIMD4(1.0, 0.25, 0.22, 1)))
        }
        if volume.painted[1] > 0 || (live && document.paintLayer == .seam) {
            tints.append(((.seam, 1), SIMD4(0.10, 0.45, 1.0, 1)))
            tints.append(((.seam, 2), SIMD4(1.0, 0.25, 0.22, 1)))
        }
        if volume.painted[2] > 0 || (live && document.paintLayer == .colour) {
            for filament in state.presets.filaments { tints.append(((.colour, filament.slot + 1), color(slot: filament.slot + 1, state))) }
        }
        return tints
    }

    private func mesh(for volume: VolumeInfo) -> MTLMesh? {
        if let cached = meshes[volume.mesh] { return cached }
        guard let data = document.mesh(of: volume.id), let mesh = renderer?.makeMesh(vertices: data.vertexBytes, indices: data.indexBytes) else { return nil }
        meshes[volume.mesh] = mesh
        return mesh
    }

    private func paintedMesh(_ key: String, _ volume: UInt64, _ layer: PaintLayer, _ state: Int) -> MTLMesh? {
        if let cached = painted[key] { return cached }
        let mesh = document.paintedMesh(of: volume, layer: layer, state: state).flatMap { renderer?.makeMesh(vertices: $0.vertexBytes, indices: $0.indexBytes) }
        painted[key] = .some(mesh)
        return mesh
    }

    private func color(slot: Int, _ state: DocumentState) -> SIMD4<Float> {
        let filaments = state.presets.filaments
        let hex = filaments.indices.contains(slot - 1) ? filaments[slot - 1].colour : filaments.first?.colour ?? "#00AE42"
        return RGBA(hex: hex).opaque
    }

    private func pathContent(_ state: DocumentState) -> PathContent? {
        guard let renderer, let path = document.toolpath else { return nil }
        if pathBuffer?.0 != document.toolpathKey {
            pathBuffer = PathBuffer(path, device: renderer.device).map { (document.toolpathKey, $0) }
        }
        guard let buffer = pathBuffer?.1, !buffer.layers.isEmpty else { return nil }
        let top = min(max(0, document.layer), buffer.layers.count - 1)
        let scheme = document.pathColour
        var content = PathContent(buffer: buffer, layer: top, order: .max, hiddenRoles: document.hiddenRoles.reduce(0) { $0 | 1 << UInt32($1) },
                                  colors: PathStyle.roleColors, mode: 0, values: nil, range: SIMD2(0, 1), showsTravel: document.showsTravel)
        if document.layerFraction < 1 { content.order = UInt32(Double(buffer.layers[top].count) * document.layerFraction) }
        switch scheme {
        case .role: break
        case .filament:
            content.mode = 1
            content.colors = state.presets.filaments.map { RGBA(hex: $0.colour).opaque }
        default:
            content.mode = 2
            if let (values, range) = buffer.values(for: scheme) { content.values = values; content.range = range; PathStyle.lastRange = range }
        }
        return content
    }

    // MARK: - Camera

    private func projection(_ camera: OrbitCamera? = nil) -> Projection {
        let insets = model.insets
        return Projection(camera: camera ?? self.camera, size: bounds.size,
                          insets: (Double(insets.top), Double(insets.leading), Double(insets.bottom), Double(insets.trailing)))
    }

    private func homeCamera(_ direction: OrbitCamera.Direction) -> OrbitCamera {
        let bed = document.state.bed
        // Tall models must not end up behind the toolbar.
        let current = document.state.currentPlate
        let top = document.state.objects.flatMap(\.instances).filter { $0.plate == current }.map(\.bounds.max.z).max() ?? 0
        let height = switch direction {
        case .top: 1.0
        case .perspective: max(1, top)
        default: max(bed.height * 0.4, top)
        }
        let plate = Bounds(min: .zero, max: SIMD3(bed.width, bed.depth, height))
        return .framing(plate, direction: direction, in: projection())
    }

    private func frameView(_ direction: OrbitCamera.Direction) {
        if let selection = plateBounds(document.selectionBounds) {
            // Look at the selection, with some of the plate around it for orientation.
            let margin = max(30, simd_length(selection.size) * 0.35)
            animate(to: .framing(Bounds(min: selection.min - margin, max: selection.max + margin), direction: direction, in: projection()))
        } else {
            animate(to: homeCamera(direction))
        }
    }

    /// World coordinates of the document to coordinates of the current plate.
    private func plateBounds(_ bounds: Bounds?) -> Bounds? {
        bounds.map { let o = document.state.plate.offset; return Bounds(min: $0.min - o, max: $0.max - o) }
    }

    private func animate(to target: OrbitCamera) {
        animation = (camera, target, CACurrentMediaTime())
        isPaused = false
    }

    private func stopAnimation() { animation = nil; isPaused = true }

    // MARK: - Drawing

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // Keep the plate framed until the user takes over the camera.
        framedPlate = -1
        setNeedsUpdateProperties()
    }

    func draw(in view: MTKView) {
        if let animation {
            let t = min(1, (CACurrentMediaTime() - animation.start) / 0.38)
            camera = animation.from.interpolated(to: animation.to, t * t * (3 - 2 * t))
            if t >= 1 { stopAnimation() }
        }
        guard let renderer else { return }
        let projection = projection()
        var content = scene
        content.handles = handleSet(projection).flatMap { set in handleMeshes.map { set.items(active: activeHandle, builder: $0) } } ?? []
        renderer.draw(content, projection: projection, appearance: appearance(), in: self)
    }

    private func appearance(dark: Bool? = nil) -> SceneRenderer.Appearance {
        let dark = dark ?? (traitCollection.userInterfaceStyle == .dark)
        let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        return .init(dark: dark, background: RGBA(UIColor.systemGroupedBackground.resolvedColor(with: traits)).value,
                     accent: RGBA(tintColor.resolvedColor(with: traits)).value, scale: Float(contentScaleFactor))
    }

    private func handleSet(_ projection: Projection) -> HandleSet? {
        guard document.mode == .model, let box = plateBounds(document.selectionBounds) else { return nil }
        return HandleSet(tool: document.tool, bounds: box, stretchable: isStretchable, projection: projection)
    }

    /// Stretching along a world axis would shear an object that is turned by an odd angle.
    private var isStretchable: Bool {
        document.selectedInstances.allSatisfy { entry in
            let m = entry.instance.transform
            return (0..<3).allSatisfy { column in
                let v = simd_normalize(SIMD3(m[column].x, m[column].y, m[column].z))
                return max(abs(v.x), abs(v.y), abs(v.z)) > 0.9999
            }
        }
    }

    func thumbnail(plate: Int, kind: Int) -> RenderedImage? {
        guard kind < 3, let renderer else { return nil } // the pick map is not used by our printers
        var content = SceneContent()
        let state = document.state
        content.bed = SIMD2(Float(state.bed.width), Float(state.bed.depth))
        addModels(state, plate: plate, to: &content, plain: true)
        guard !content.models.isEmpty else { return nil }
        let boxes = state.objects.flatMap(\.instances).filter { $0.plate == plate }.map(\.bounds)
        guard let all = boxes.dropFirst().reduce(boxes.first, { $0?.union($1) }) else { return nil }
        let origin = state.plates[plate].offset
        let size = CGSize(width: 512, height: 512)
        let frame = Projection(camera: OrbitCamera(), size: size)
        let camera = OrbitCamera.framing(Bounds(min: all.min - origin, max: all.max - origin), direction: kind == 2 ? .top : .perspective, in: frame)
        if kind == 1 { for i in content.models.indices { content.models[i].flat = true } }
        return renderer.image(content, projection: Projection(camera: camera, size: size), appearance: appearance(dark: false), transparent: true,
                              showsPlate: false, width: 512, height: 512)
    }

    // MARK: - Gestures

    private let drag1 = UIPanGestureRecognizer(), drag2 = UIPanGestureRecognizer()
    private let pinch = UIPinchGestureRecognizer()

    private func installGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        doubleTap.numberOfTapsRequired = 2
        drag1.addTarget(self, action: #selector(dragged))
        drag1.maximumNumberOfTouches = 1
        drag2.addTarget(self, action: #selector(panned))
        drag2.minimumNumberOfTouches = 2
        drag2.maximumNumberOfTouches = 2
        pinch.addTarget(self, action: #selector(pinched))
        // Trackpad: two fingers pan. Mouse wheel: zoom.
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(panned))
        scroll.allowedScrollTypesMask = .continuous
        scroll.allowedTouchTypes = []
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(wheeled))
        wheel.allowedScrollTypesMask = .discrete
        wheel.allowedTouchTypes = []
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovering))
        for recognizer in [tap, doubleTap, drag1, drag2, pinch, scroll, wheel, hover] as [UIGestureRecognizer] {
            recognizer.delegate = self
            addGestureRecognizer(recognizer)
        }
        addInteraction(UIContextMenuInteraction(delegate: self))
    }

    /// Where the finger came down. A pan is only recognised some points later, which
    /// is enough to miss a small model or a handle.
    private var touchDown = CGPoint.zero

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if recognizer === drag1 { touchDown = touch.location(in: self) }
        return true
    }

    func gestureRecognizer(_ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer) -> Bool {
        // Pan and zoom belong together; a one-finger drag never mixes with them.
        (a === drag2 && b === pinch) || (a === pinch && b === drag2) || a is UIHoverGestureRecognizer || b is UIHoverGestureRecognizer
            || (a is UITapGestureRecognizer && b is UITapGestureRecognizer)
    }

    private func worldRay(_ point: CGPoint) -> Ray {
        var ray = projection().ray(through: point)
        ray.origin += document.state.plate.offset
        return ray
    }

    private func isPointer(_ recognizer: UIGestureRecognizer) -> Bool { recognizer.buttonMask.contains(.primary) || recognizer.buttonMask.contains(.secondary) }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        guard document.mode == .model else { return }
        let point = recognizer.location(in: self)
        if document.tool == .paint {
            document.beginStroke()
            document.paint(worldRay(point))
            document.endStroke()
            return
        }
        let hit = document.raycast(worldRay(point))
        if document.tool == .layFlat {
            if let hit { document.layFlat(hit) } else { document.tool = .move }
            return
        }
        let adding = !recognizer.modifierFlags.isDisjoint(with: [.command, .shift])
        if let hit {
            if adding { document.selection.formSymmetricDifference([hit.instance]) }
            else { document.selection = [hit.instance] }
        } else if !adding, handleSet(projection())?.hit(point) == nil {
            document.selection = []
        }
    }

    @objc private func doubleTapped(_ recognizer: UITapGestureRecognizer) {
        // On a model: look at it. Next to it: back to the whole plate.
        if document.mode == .model, document.raycast(worldRay(recognizer.location(in: self))) == nil { document.selection = [] }
        frameView(.perspective)
    }

    @objc private func panned(_ recognizer: UIPanGestureRecognizer) {
        guard recognizer.state == .changed || recognizer.state == .began else { cameraMoved(recognizer); return }
        stopAnimation()
        let t = recognizer.translation(in: self)
        recognizer.setTranslation(.zero, in: self)
        camera.pan(by: CGSize(width: t.x, height: t.y), height: Double(bounds.height))
        setNeedsDisplay()
    }

    @objc private func pinched(_ recognizer: UIPinchGestureRecognizer) {
        guard recognizer.state == .changed || recognizer.state == .began else { cameraMoved(recognizer); return }
        zoom(by: Double(recognizer.scale), at: recognizer.location(in: self))
        recognizer.scale = 1
    }

    private func cameraMoved(_ recognizer: UIGestureRecognizer) { if recognizer.state == .ended { model.cameraMoves += 1 } }

    @objc private func wheeled(_ recognizer: UIPanGestureRecognizer) {
        cameraMoved(recognizer)
        let t = recognizer.translation(in: self)
        recognizer.setTranslation(.zero, in: self)
        guard t.y != 0 else { return }
        zoom(by: exp(Double(t.y) * 0.006), at: recognizer.location(in: self))
    }

    private func zoom(by factor: Double, at point: CGPoint) {
        guard factor.isFinite, factor > 0 else { return }
        stopAnimation()
        let ray = projection().ray(through: point)
        camera.zoom(by: factor, towards: ray.meet(planeThrough: camera.target, normal: camera.toEye))
        setNeedsDisplay()
    }

    @objc private func hovering(_ recognizer: UIHoverGestureRecognizer) {
        let active = recognizer.state == .began || recognizer.state == .changed
        let hit = active && document.mode == .model && document.tool != .paint ? document.raycast(worldRay(recognizer.location(in: self)))?.instance : nil
        if hit != hovered { hovered = hit; setNeedsUpdateProperties() }
    }

    // MARK: One-finger drag

    @objc private func dragged(_ recognizer: UIPanGestureRecognizer) {
        let point = recognizer.location(in: self)
        switch recognizer.state {
        case .began:
            drag = beginDrag(at: touchDown, pointer: isPointer(recognizer), flags: recognizer.modifierFlags)
            continueDrag(recognizer, point)
        case .changed: continueDrag(recognizer, point)
        default: endDrag(cancelled: recognizer.state != .ended)
        }
    }

    private func beginDrag(at start: CGPoint, pointer: Bool, flags: UIKeyModifierFlags) -> Drag {
        stopAnimation()
        if flags.contains(.shift) { return .pan }
        guard document.mode == .model else { return .orbit }
        let hit = document.raycast(worldRay(start))
        if document.tool == .paint {
            // The bucket works by tapping, so a drag is free to turn the view.
            guard hit != nil, !document.fillsFaces else { return .orbit }
            document.beginStroke()
            document.paint(worldRay(start))
            return .paint(last: start)
        }
        let projection = projection()
        if let set = handleSet(projection), let handle = set.hit(start), let box = plateBounds(document.selectionBounds) {
            activeHandle = handle
            let anchor = set.anchor(handle)
            let from = grab(handle, at: start, through: anchor, projection) ?? anchor
            return .handle(handle, start: box, from: from, angle: 0)
        }
        guard let hit else { return .orbit }
        // A mouse moves what it grabs, as on the desktop. A finger first has to
        // select, so that turning the view over a large model stays possible.
        if !document.selection.contains(hit.instance) {
            guard pointer else { return .orbit }
            document.selection = [hit.instance]
        }
        guard document.tool != .layFlat, let box = plateBounds(document.selectionBounds) else { return .orbit }
        return .move(anchor: hit.point - document.state.plate.offset, start: box)
    }

    private func continueDrag(_ recognizer: UIPanGestureRecognizer, _ point: CGPoint) {
        switch drag {
        case .none: break
        case .orbit, .pan:
            let t = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            let delta = CGSize(width: t.x, height: t.y)
            if case .pan = drag { camera.pan(by: delta, height: Double(bounds.height)) } else { camera.orbit(by: delta) }
            setNeedsDisplay()
        case .paint(let last): paintLine(from: last, to: point); drag = .paint(last: point)
        case .move(let anchor, let start): moveSelection(to: point, anchor: anchor, start: start)
        case .handle(let handle, let start, let from, _): dragHandle(handle, start: start, from: from, to: point)
        }
    }

    private func endDrag(cancelled: Bool) {
        switch drag {
        case .paint: document.endStroke()
        case .move, .handle:
            if cancelled { document.liveTransforms = [:] }
            else {
                var label = loc("移动"), drop = false
                if case .handle(let handle, _, _, _) = drag {
                    switch handle {
                    case .rotate(let axis): label = loc("旋转"); drop = axis != 2
                    case .resize, .stretch: label = loc("缩放")
                    case .move: break
                    }
                }
                document.commitPreview(label: label, drop: drop)
            }
        case .orbit, .pan: if !cancelled { model.cameraMoves += 1 }
        case .none: break
        }
        drag = .none
        activeHandle = nil
        model.readout = nil
        setNeedsDisplay()
    }

    /// A quick finger reports points far apart; dabs in between make one stroke of them.
    private func paintLine(from start: CGPoint, to end: CGPoint) {
        let length = hypot(end.x - start.x, end.y - start.y)
        let brush = document.brushRadius / projection().millimetresPerPoint(at: camera.target)
        let steps = min(80, max(1, Int((length / max(1.5, brush * 0.5)).rounded(.up))))
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            document.paint(worldRay(CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)))
        }
    }

    /// Slides the selection over the plate, following the point that was grabbed.
    private func moveSelection(to point: CGPoint, anchor: SIMD3<Double>, start: Bounds) {
        let ray = projection().ray(through: point)
        var delta: SIMD3<Double>
        if abs(ray.direction.z) > 0.12, let hit = ray.meet(planeThrough: anchor, normal: SIMD3(0, 0, 1)) {
            delta = hit - anchor
        } else {
            // Seen from the side the plate has no depth to drag along.
            guard let hit = ray.meet(planeThrough: anchor, normal: camera.toEye) else { return }
            delta = camera.right * simd_dot(hit - anchor, camera.right)
        }
        delta.z = 0
        let bed = document.state.bed
        let limit = SIMD3(bed.width, bed.depth, 0) * 1.5
        delta = simd_clamp(delta, -limit, limit)
        // Settle on the centre lines of the plate.
        let snap = 7 * projection().millimetresPerPoint(at: anchor)
        let center = start.center + delta
        if abs(center.x - bed.width / 2) < snap { delta.x = bed.width / 2 - start.center.x }
        if abs(center.y - bed.depth / 2) < snap { delta.y = bed.depth / 2 - start.center.y }
        document.previewTransform(.translation(delta))
        let now = start.center + delta
        model.readout = .init(text: String(format: "X %.1f   Y %.1f", now.x, now.y), point: point)
    }

    /// Point under the finger that a handle works with: on its axis, or on its plane.
    private func grab(_ handle: Handle, at point: CGPoint, through anchor: SIMD3<Double>, _ projection: Projection) -> SIMD3<Double>? {
        let ray = projection.ray(through: point)
        switch handle {
        case .move(let axis), .stretch(let axis):
            // The plane that contains the axis and faces the camera best.
            let direction = HandleSet.axes[axis]
            let side = simd_cross(direction, camera.toEye)
            guard simd_length(side) > 1e-3 else { return nil }
            guard let hit = ray.meet(planeThrough: anchor, normal: simd_normalize(simd_cross(side, direction))) else { return nil }
            return anchor + direction * simd_dot(hit - anchor, direction)
        case .rotate(let axis): return ray.meet(planeThrough: anchor, normal: HandleSet.axes[axis])
        case .resize: return ray.meet(planeThrough: anchor, normal: SIMD3(0, 0, 1))
        }
    }

    private func dragHandle(_ handle: Handle, start: Bounds, from: SIMD3<Double>, to point: CGPoint) {
        let projection = projection()
        let set = HandleSet(tool: document.tool, bounds: start, stretchable: true, projection: projection)
        guard let now = grab(handle, at: point, through: set.anchor(handle), projection) else { return }
        let world = document.state.plate.offset
        switch handle {
        case .move(let axis):
            var delta = SIMD3<Double>.zero
            delta[axis] = now[axis] - from[axis]
            if axis == 2 {
                let snap = 6 * projection.millimetresPerPoint(at: start.center)
                if abs(start.min.z + delta.z) < snap { delta.z = -start.min.z } // back onto the plate
            }
            document.previewTransform(.translation(delta))
            let value = axis == 2 ? start.min.z + delta.z : start.center[axis] + delta[axis]
            model.readout = .init(text: String(format: "%@ %.1f mm", ["X", "Y", "Z"][axis], value), point: point)
        case .rotate(let axis):
            let u = HandleSet.axes[(axis + 1) % 3], v = HandleSet.axes[(axis + 2) % 3]
            func angle(_ p: SIMD3<Double>) -> Double { atan2(simd_dot(p - start.center, v), simd_dot(p - start.center, u)) }
            var degrees = (angle(now) - angle(from)) * 180 / .pi
            if degrees > 180 { degrees -= 360 } else if degrees < -180 { degrees += 360 }
            let step = (degrees / 45).rounded() * 45
            degrees = abs(degrees - step) < 4 ? step : degrees.rounded()
            document.previewTransform(.about(start.center + world, .rotation(degrees * .pi / 180, axis: HandleSet.axes[axis])))
            model.readout = .init(text: String(format: "%.0f°", degrees), point: point)
        case .resize(let corner):
            // The object's own corner follows the finger one to one.
            let opposite = set.corner((corner + 2) % 4), own = set.corner(corner)
            let diagonal = own - opposite
            let factor = max(0.02, 1 + simd_dot(now - from, diagonal) / max(1e-6, simd_length_squared(diagonal)))
            document.previewTransform(.about(opposite + world, .scale(SIMD3(repeating: factor))))
            let size = start.size * factor
            model.readout = .init(text: String(format: "%.0f%%   %.1f × %.1f × %.1f", factor * 100, size.x, size.y, size.z), point: point)
        case .stretch(let axis):
            let grown = max(0.2, start.size[axis] + now[axis] - from[axis])
            var factor = SIMD3<Double>(repeating: 1)
            factor[axis] = grown / max(1e-6, start.size[axis])
            var fixed = start.center
            fixed[axis] = start.min[axis]
            document.previewTransform(.about(fixed + world, .scale(factor)))
            model.readout = .init(text: String(format: "%@ %.1f mm", ["X", "Y", "Z"][axis], grown), point: point)
        }
    }

    // MARK: Long press / right click

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        // UIKit asks on every touch, long before a menu is due. Nothing may change
        // here; the selection follows when the menu is really built.
        guard document.mode == .model, document.tool != .paint, handleSet(projection())?.hit(location) == nil else { return nil }
        let hit = document.raycast(worldRay(location))?.instance
        return UIContextMenuConfiguration(actionProvider: { [document] _ in
            MainActor.assumeIsolated {
                if let hit { if !document.selection.contains(hit) { document.selection = [hit] } } else { document.selection = [] }
                return ObjectActions.menu(document)
            }
        })
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                                highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        // The menu should grow out of the finger, not lift the whole view.
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        let dot = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        let target = UIPreviewTarget(container: self, center: interaction.location(in: self))
        return UITargetedPreview(view: dot, parameters: parameters, target: target)
    }
}

/// Colour conversions between hex texts, UIKit and the shaders.
struct RGBA {
    var value: SIMD4<Float>

    init(hex: String) {
        let digits = hex.hasPrefix("#") ? hex.dropFirst() : Substring(hex)
        let number = UInt32(digits.prefix(6), radix: 16) ?? 0x8E8E93
        value = SIMD4(Float(number >> 16 & 255) / 255, Float(number >> 8 & 255) / 255, Float(number & 255) / 255, 1)
    }

    init(_ color: UIColor) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        value = SIMD4(Float(r), Float(g), Float(b), Float(a))
    }

    var opaque: SIMD4<Float> { SIMD4(value.x, value.y, value.z, 1) }
    var color: Color { Color(red: Double(value.x), green: Double(value.y), blue: Double(value.z)) }
    var hex: String { String(format: "#%02X%02X%02X", Int((value.x * 255).rounded()), Int((value.y * 255).rounded()), Int((value.z * 255).rounded())) }
}

/// Official line colours, indexed by Slic3r::ExtrusionRole.
enum PathStyle {
    private static let hex: [Int: String] = [
        1: "#FFE64D", 2: "#FF7D38", 3: "#1F1FFF", 4: "#B03029", 5: "#9654CC", 6: "#E6B3B3", 7: "#F04040", 8: "#665CC7", 9: "#FF8C69",
        10: "#4D80BA", 11: "#FFFFFF", 12: "#00876E", 13: "#003B6E", 14: "#00FF00", 15: "#008000", 16: "#004000", 17: "#99FF99", 18: "#B3E3AB", 19: "#5ED194", 20: "#D9A6F2",
    ]
    static let roleColors: [SIMD4<Float>] = (0..<32).map { RGBA(hex: hex[$0] ?? "#B0B0B0").value }
    static func color(role: Int) -> Color { RGBA(hex: hex[role] ?? "#B0B0B0").color }
    /// Range of the scalar scheme drawn last, for the legend.
    @MainActor static var lastRange = SIMD2<Float>(0, 1)
}
