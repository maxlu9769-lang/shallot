import SwiftUI

struct AboutView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private struct Credit: Identifiable { var work: String; var people: String; var id: String { work } }

    private let core = [
        Credit(work: "Bambu Studio", people: loc("Bambu Lab 与贡献者")),
        Credit(work: "PrusaSlicer", people: loc("Prusa Research 与贡献者")),
        Credit(work: "Slic3r", people: loc("Alessandro Ranellucci 与贡献者")),
    ]
    private let app = [
        Credit(work: loc("产品设计、测试与维护"), people: Brand.author),
        Credit(work: loc("内核的 iOS 移植、局域网通信、摄像头"), people: "DeepSeek"),
        Credit(work: loc("引擎接口、界面与交互、MakerWorld"), people: "Claude"),
    ]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 10) {
                        if let icon = model.appearance.icon.preview {
                            Image(uiImage: icon).resizable().frame(width: 104, height: 104).clipShape(.rect(cornerRadius: 24))
                        }
                        Text(Brand.name).font(.title.bold())
                        Text("版本 \(Brand.version)（\(Brand.build)）").font(.subheadline).foregroundStyle(.secondary)
                        Text("iPad 上的 3D 打印切片软件").font(.subheadline)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                }
                .listRowBackground(Color.clear)
                Section {
                    NavigationLink("GNU AGPL 第 3 版") { LicenseText() }
                    Link("源代码", destination: Brand.source)
                    NavigationLink("第三方组件") { ComponentList() }
                } header: { Text("开源协议") } footer: {
                    Text("Copyright © 2026 \(Brand.author) 与 \(Brand.name) 贡献者。你可以自由使用、修改和分发这个软件；分发修改版时要以同样的协议公开源代码。本软件不附带任何担保。")
                }
                Section("切片内核来自") { ForEach(core) { row($0) } }
                Section { ForEach(app) { row($0) } } header: { Text("这个 app") } footer: {
                    Text("\(Brand.name) 是独立项目，与 Bambu Lab（拓竹科技）没有关联，也未获其认可。Bambu Lab、Bambu Studio 和 MakerWorld 是各自所有者的商标，这里只用来说明兼容的设备和服务。")
                }
            }
            .navigationTitle("关于").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }

    private func row(_ credit: Credit) -> some View {
        LabeledContent(credit.work) { Text(credit.people).multilineTextAlignment(.trailing) }
    }
}

private struct LicenseText: View {
    @State private var paragraphs: [String] = []

    var body: some View {
        ScrollView {
            // In pieces, because one text of this length is slow to lay out.
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(paragraphs.indices, id: \.self) { Text(verbatim: paragraphs[$0]).font(.footnote) }
            }
            .textSelection(.enabled).padding()
        }
        .navigationTitle("GNU AGPL 第 3 版")
        .task {
            guard let url = Bundle.main.url(forResource: "LICENSE", withExtension: "txt"), let text = try? String(contentsOf: url, encoding: .utf8) else { return }
            // The file is broken into lines for a terminal; here the page does that.
            paragraphs = text.components(separatedBy: "\n\n").map { paragraph in
                paragraph.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
            }
            .filter { !$0.isEmpty }
        }
    }
}

private struct ComponentList: View {
    private struct Component: Identifiable { var name: String; var license: String; var id: String { name } }

    private let components = [
        ("ADMesh", "GPL-2.0-or-later"), ("Boost", "BSL-1.0"), ("cereal", "BSD-3-Clause"), ("CGAL", "GPL-3.0-or-later / LGPL-3.0-or-later"),
        ("Clipper、Clipper2", "BSL-1.0"), ("Eigen", "MPL-2.0"), ("Expat", "MIT"), ("FreeType", "FTL / GPL-2.0"), ("GLU libtess", "SGI-B-2.0"),
        ("GMP", "LGPL-3.0-or-later / GPL-2.0-or-later"), ("libigl", "MPL-2.0"), ("libnest2d", "LGPL-3.0"), ("libnoise", "LGPL-2.1-or-later"),
        ("libpng", "libpng-2.0"), ("MCUT", "GPL-3.0-or-later"), ("miniz", "MIT"), ("MPFR", "LGPL-3.0-or-later"),
        ("NanoSVG", "Zlib"), ("nlohmann/json", "MIT"), ("NLopt", "LGPL-2.1-or-later"), ("oneTBB", "Apache-2.0"), ("OpenSSL", "Apache-2.0"),
        ("Qhull", "Qhull"), ("Shiny", "MIT"), ("zlib", "Zlib"),
    ].map { Component(name: $0.0, license: $0.1) }

    var body: some View {
        List(components) { component in LabeledContent(component.name, value: component.license) }
            .navigationTitle("第三方组件")
    }
}
