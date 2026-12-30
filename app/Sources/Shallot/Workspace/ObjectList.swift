import SwiftUI

/// Every object of the project, plate by plate. The way to reach small, hidden or
/// stacked objects, and the parts inside an object.
struct ObjectList: View {
    @Environment(SliceDocument.self) private var document
    @State private var renaming: Named?
    @State private var name = ""

    private struct Named: Identifiable { var id: UInt64; var name: String }

    var body: some View {
        NavigationStack {
            List {
                ForEach(document.state.plates) { plate in
                    section(plate.title, plate.index, isCurrent: plate.index == document.state.currentPlate)
                }
                section(loc("盘外"), -1, isCurrent: false)
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .listSectionSpacing(12)
            .environment(\.defaultMinListRowHeight, 44)
            .navigationTitle("对象").navigationBarTitleDisplayMode(.inline)
            .overlay { if document.state.objects.isEmpty { ContentUnavailableView("还没有对象", systemImage: "cube") } }
        }
        .frame(width: 380, height: 520)
        .presentationCompactAdaptation(.popover)
        .alert("重命名", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { item in
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("好") { document.run("rename", ["id": item.id, "name": name]) }
        }
    }

    @ViewBuilder private func section(_ title: String, _ plate: Int, isCurrent: Bool) -> some View {
        let entries = document.state.objects.flatMap { object in
            object.instances.filter { $0.plate == plate }.map { Entry(object: object, instance: $0) }
        }
        if !entries.isEmpty {
            Section {
                ForEach(entries) { entry in
                    if entry.object.volumes.count > 1 {
                        DisclosureGroup { ForEach(entry.object.volumes) { part($0, of: entry.object) } } label: { row(entry) }
                            .listRowBackground(background(entry)) // the one inside the label does not reach the list
                    } else { row(entry) }
                }
            } header: {
                HStack { Text(title); if isCurrent { Text("当前").foregroundStyle(.tint) } }
            }
        }
    }

    private struct Entry: Identifiable {
        var object: ObjectInfo
        var instance: InstanceInfo
        var id: UInt64 { instance.id }
    }

    private func row(_ entry: Entry) -> some View {
        let isSelected = document.selection.contains(entry.instance.id)
        let isPrinted = entry.instance.printable && entry.object.printable
        return HStack(spacing: 10) {
            slotMenu(entry.object.extruder, target: entry.object.id)
            Button { select(entry) } label: {
                HStack {
                    Text(entry.object.name).lineLimit(1).truncationMode(.middle).foregroundStyle(isPrinted ? .primary : .secondary)
                    if entry.instance.outside, isPrinted { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel("超出打印区域") }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            Button(isPrinted ? "不打印" : "打印", systemImage: isPrinted ? "eye" : "eye.slash") {
                document.run("printable", ["ids": [entry.instance.id], "value": !isPrinted])
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
        }
        .listRowBackground(background(entry))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            Button("重命名", systemImage: "pencil") { name = entry.object.name; renaming = Named(id: entry.object.id, name: entry.object.name) }
            Button("删除", systemImage: "trash", role: .destructive) { document.selection = [entry.instance.id]; document.deleteSelection() }
        }
        .swipeActions {
            Button("删除", systemImage: "trash", role: .destructive) { document.selection = [entry.instance.id]; document.deleteSelection() }
        }
    }

    private func background(_ entry: Entry) -> some View {
        Rectangle().fill(document.selection.contains(entry.instance.id) ? AnyShapeStyle(.tint.opacity(0.18)) : AnyShapeStyle(.fill.quaternary))
    }

    private func part(_ volume: VolumeInfo, of object: ObjectInfo) -> some View {
        HStack(spacing: 10) {
            slotMenu(volume.extruder > 0 ? volume.extruder : object.extruder, target: volume.id)
            Text(volume.name.isEmpty ? loc("零件") : volume.name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Picker("零件类型", selection: Binding(get: { volume.type }, set: { document.run("volume.type", ["id": volume.id, "value": $0.rawValue]) })) {
                Text("零件").tag(VolumeInfo.Kind.part)
                Text("负零件").tag(VolumeInfo.Kind.negative)
                Text("修改器").tag(VolumeInfo.Kind.modifier)
                Text("禁止支撑").tag(VolumeInfo.Kind.blocker)
                Text("强制支撑").tag(VolumeInfo.Kind.enforcer)
            }
            .labelsHidden().pickerStyle(.menu).tint(.secondary)
        }
        .font(.subheadline)
        .listRowBackground(Rectangle().fill(.fill.quaternary))
        .contextMenu { Button("重命名", systemImage: "pencil") { name = volume.name; renaming = Named(id: volume.id, name: volume.name) } }
    }

    /// The swatch doubles as the button that changes the filament.
    private func slotMenu(_ slot: Int, target: UInt64) -> some View {
        let filaments = document.state.presets.filaments
        return Menu {
            ForEach(filaments) { filament in
                FilamentChoice(title: "\(filament.slot + 1) · \(filament.label)", colour: filament.colour, isOn: filament.slot + 1 == slot) {
                    document.setFilament(filament.slot + 1, for: [target])
                }
            }
        } label: { FilamentSwatch(colour: filaments.first { $0.slot + 1 == slot }?.colour ?? "#00AE42", number: filaments.count > 1 ? slot : nil) }
            .disabled(filaments.count < 2)
            .accessibilityLabel("耗材 \(slot)")
    }

    private func select(_ entry: Entry) {
        if entry.instance.plate >= 0 { document.selectPlate(entry.instance.plate) }
        document.selection = [entry.instance.id]
    }
}
