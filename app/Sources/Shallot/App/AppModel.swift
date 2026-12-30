import Observation
import SwiftUI
import UIKit

@Observable
@MainActor
final class AppModel {
    enum Page: Hashable { case home, models, workspace, device }

    var page = Page.home
    let document = SliceDocument()
    let printer = PrinterStore()
    let library = ProjectLibrary()
    let makerWorld = MakerWorldBrowser()
    let appearance = Appearance()

    // MARK: Workspace, shared with the menu bar

    let viewport = ViewportModel()
    var showsPanel = true
    var printRequest: PrintRequest?
    var isNaming = false
    var showsAbout = false
    var showsAppearance = false
    var newName = ""

    // MARK: Help

    let tour = Tour()
    var showsControls = false
    var showsLog = false
    var showsWelcome = !UserDefaults.standard.bool(forKey: "welcome.seen") {
        didSet { if !showsWelcome { UserDefaults.standard.set(true, forKey: "welcome.seen") } }
    }

    /// Opens the example model in a project of its own and leads through it.
    func startTour() {
        page = .workspace
        Task {
            await autosave()
            document.newProject()
            guard let example = Bundle.main.url(forResource: "Example", withExtension: "stl"), await document.open(example, asProject: false) else { return }
            document.run("title", ["value": loc("示例")])
            document.selection = [] // the first step is to select it
            withAnimation { tour.start(self) }
        }
    }

    func printCurrentPlate() {
        guard document.state.plate.validSlice != nil else { return }
        page = .workspace
        printRequest = PrintRequest(plate: document.state.currentPlate)
    }

    func start() async {
        DebugLog.shared.start()
        DebugLog.shared.hide(printer.profile)
        library.reload()
        makerWorld.onModel = { [weak self] url in self?.importFiles([url], asProject: true) }
        printer.connectIfConfigured()
        await document.start()
    }

    // MARK: Files

    static let modelExtensions: Set<String> = ["stl", "obj", "3mf", "amf"]

    func importModel() { pick { [self] in importFiles($0, asProject: false) } }
    func openProject() { pick(multiple: false) { [self] in importFiles($0, asProject: true) } }

    private func pick(multiple: Bool = true, then handle: @escaping ([URL]) -> Void) {
        DocumentPickerCoordinator.shared.present(allowsMultiple: multiple, onPick: handle)
    }

    /// Entry for the file picker, drag and drop, and "open in" from other apps.
    /// A 3MF becomes a project of its own unless it is added to an open one.
    func importFiles(_ urls: [URL], asProject: Bool) {
        let accepted = urls.filter { Self.modelExtensions.contains($0.pathExtension.lowercased()) }
        let rejected = urls.filter { !accepted.contains($0) }
        if !rejected.isEmpty {
            document.say("不支持「\(rejected.map(\.lastPathComponent).formatted(.list(type: .and, width: .narrow)))」，可以打开 STL、OBJ 和 3MF", .warning)
        }
        guard !accepted.isEmpty else { return }
        page = .workspace
        Task {
            for (index, url) in accepted.enumerated() {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let isProject = url.pathExtension.lowercased() == "3mf"
                if index == 0, asProject || (isProject && document.state.objects.isEmpty) {
                    await autosave()
                    if isProject {
                        guard let copy = library.adopt(url) else { document.say("无法读取「\(url.lastPathComponent)」", .error); continue }
                        if await document.open(copy, asProject: true) { library.opened(copy) }
                    } else {
                        document.newProject()
                        await document.open(url, asProject: false)
                    }
                } else {
                    await document.open(url, asProject: false)
                }
            }
        }
    }

    /// A file or a MakerWorld link handed over by another app.
    func open(_ url: URL) {
        if url.isFileURL { importFiles([url], asProject: true) } else { page = .models; makerWorld.open(url) }
    }

    func open(_ project: ProjectFile) {
        page = .workspace
        guard document.state.source != project.url.path else { return }
        Task {
            await autosave()
            if await document.open(project.url, asProject: true) { library.opened(project.url) }
        }
    }

    func newProject() {
        page = .workspace
        Task { await autosave(); document.newProject() }
    }

    func saveProject() {
        Task { if let url = await store() { document.say("已保存「\(url.deletingPathExtension().lastPathComponent)」") } }
    }

    func askForName() {
        newName = document.state.title
        isNaming = true
    }

    /// Continues in a new file; the old one stays as it was last saved.
    func saveProject(as name: String) {
        let name = ProjectLibrary.fileName(name)
        Task {
            document.run("title", ["value": name])
            let url = library.freeURL(name)
            guard await document.save(to: url) else { return }
            library.reload()
            document.say("已另存为「\(url.deletingPathExtension().lastPathComponent)」")
        }
    }

    func rename(_ project: ProjectFile, to name: String) {
        let isOpen = document.state.source == project.url.path
        guard let url = library.rename(project, to: name), isOpen else { return }
        // The open document must follow, or the next save would bring the old file back.
        Task {
            document.run("title", ["value": url.deletingPathExtension().lastPathComponent])
            _ = await document.save(to: url)
            library.reload()
        }
    }

    func delete(_ project: ProjectFile) {
        let isOpen = document.state.source == project.url.path
        library.delete(project)
        if isOpen { document.newProject() }
    }

    /// Nothing is lost when the app goes to the background or another project opens.
    func autosave() async {
        guard document.isReady, document.state.modified, !document.state.objects.isEmpty else { return }
        _ = await store()
    }

    private func store() async -> URL? {
        let url = library.url(forSource: document.state.source, title: document.state.title)
        guard await document.save(to: url) else { return nil }
        library.reload()
        return url
    }

    func shareProject() { Task { if let url = await store() { share(url) } } }
    func exportProject() { Task { if let url = await store() { DocumentPickerCoordinator.shared.export(url) } } }

    func exportPrintFile() {
        let plate = document.state.currentPlate
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(ProjectLibrary.fileName(document.state.title))_\(plate + 1).gcode.3mf")
        Task {
            do { try await document.exportPrint(plate: plate, to: url); DocumentPickerCoordinator.shared.export(url) }
            catch { document.report(error) }
        }
    }

    private func share(_ url: URL) {
        guard let top = DocumentPickerCoordinator.topViewController() else { return }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = top.view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: 60, width: 1, height: 1)
        top.present(sheet, animated: true)
    }

    // MARK: Filaments from the printer

    /// Replaces the project's filaments with what is loaded in the AMS.
    func syncFilamentsFromPrinter() {
        let trays = printer.snapshot.ams.filter { !$0.isEmpty }
        guard !trays.isEmpty else { document.say("AMS 里没有识别到耗材", .warning); return }
        let presets = document.presets("filament")
        func preset(for material: String) -> String? {
            let wanted = material.uppercased()
            return (presets.first { $0.vendor == "Bambu Lab" && $0.filamentType?.uppercased() == wanted }
                ?? presets.first { $0.filamentType?.uppercased() == wanted }
                ?? presets.first { $0.vendor == "Bambu Lab" && wanted.hasPrefix($0.filamentType?.uppercased() ?? "-") })?.name
        }
        for (index, tray) in trays.enumerated() {
            let colour = "#" + String(tray.color.prefix(6))
            if index >= document.state.presets.filaments.count { document.run("filament.add", ["colour": colour]) }
            else { document.run("filament.colour", ["slot": index, "colour": colour]) }
            if let name = preset(for: tray.material) { document.run("preset.select", ["type": "filament", "name": name, "slot": index, "force": true]) }
        }
        let used = Set(document.state.objects.flatMap { [$0.extruder] + $0.volumes.map(\.extruder) })
        for slot in stride(from: document.state.presets.filaments.count - 1, through: trays.count, by: -1) where !used.contains(slot + 1) {
            document.run("filament.remove", ["slot": slot])
        }
        document.say("已按 AMS 更新 \(trays.count) 种耗材")
    }
}

/// A project stored in the app.
struct ProjectFile: Identifiable, Equatable {
    var url: URL
    var modified: Date
    var id: String { url.path }
    var name: String { url.deletingPathExtension().lastPathComponent }
}

/// Projects live in their own folder in Documents, visible in the Files app.
@Observable
@MainActor
final class ProjectLibrary {
    private(set) var projects: [ProjectFile] = []
    @ObservationIgnored private var pictures: [String: UIImage] = [:]

    /// Named in the language of the first launch and kept when the language changes.
    private var folder: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let stored = UserDefaults.standard.string(forKey: "projects.folder")
        // Before there were several languages it was always this one.
        let name = stored ?? (FileManager.default.fileExists(atPath: documents.appendingPathComponent("项目").path) ? "项目" : loc("项目"))
        if stored == nil { UserDefaults.standard.set(name, forKey: "projects.folder") }
        let url = documents.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        projects = files.filter { $0.pathExtension.lowercased() == "3mf" }.map { url in
            ProjectFile(url: url, modified: (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        .sorted { $0.modified > $1.modified }
    }

    static func fileName(_ title: String) -> String {
        let name = title.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: "_").trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? loc("未命名") : name
    }

    func freeURL(_ name: String) -> URL {
        var url = folder.appendingPathComponent(name + ".3mf"), number = 2
        while FileManager.default.fileExists(atPath: url.path) { url = folder.appendingPathComponent("\(name) \(number).3mf"); number += 1 }
        return url
    }

    /// Copies a file from elsewhere into the library.
    func adopt(_ url: URL) -> URL? {
        if url.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL { return url }
        var name = url.deletingPathExtension().lastPathComponent
        if name.lowercased().hasSuffix(".gcode") { name = String(name.dropLast(6)) }
        let target = freeURL(Self.fileName(name))
        do { try FileManager.default.copyItem(at: url, to: target); return target } catch { return nil }
    }

    func url(forSource source: String, title: String) -> URL {
        let current = URL(fileURLWithPath: source)
        if !source.isEmpty, current.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL { return current }
        return freeURL(Self.fileName(title))
    }

    func opened(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        reload()
    }

    func picture(_ project: ProjectFile) -> UIImage? {
        let key = "\(project.id)@\(project.modified.timeIntervalSince1970)"
        if let cached = pictures[key] { return cached }
        guard let data = Archive.read("Metadata/plate_1.png", from: project.url), let image = UIImage(data: data) else { return nil }
        pictures[key] = image
        return image
    }

    func delete(_ project: ProjectFile) {
        try? FileManager.default.trashItem(at: project.url, resultingItemURL: nil)
        if FileManager.default.fileExists(atPath: project.url.path) { try? FileManager.default.removeItem(at: project.url) }
        reload()
    }

    func rename(_ project: ProjectFile, to name: String) -> URL? {
        guard Self.fileName(name) != project.name else { return nil }
        let target = freeURL(Self.fileName(name))
        defer { reload() }
        do { try FileManager.default.moveItem(at: project.url, to: target); return target } catch { return nil }
    }

    func duplicate(_ project: ProjectFile) {
        try? FileManager.default.copyItem(at: project.url, to: freeURL(loc("\(project.name) 副本")))
        reload()
    }
}
