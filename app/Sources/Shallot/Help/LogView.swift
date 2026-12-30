import SwiftUI

/// The diagnostic log, to be read before it is shared.
struct LogView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String]?
    @State private var file: URL?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let lines {
                        if lines.isEmpty { Text("还没有记录").foregroundStyle(.secondary) }
                        // The latest first; more than this nobody reads on a screen.
                        ForEach(Array(lines.suffix(500).reversed().enumerated()), id: \.offset) { _, line in
                            Text(verbatim: line).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    } else { ProgressView() }
                } header: { Text("最新的在最上面") } footer: { Text("日志只保存在这台 iPad 上，不会自动发送。访问码、序列号和打印机地址不会写进去，但可能有文件名，分享前可以先看一遍。") }
            }
            .navigationTitle("诊断日志").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭", systemImage: "xmark") { dismiss() } }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("清空", systemImage: "trash", role: .destructive) { Task { await DebugLog.shared.clear(); await load() } }
                        .disabled(lines?.isEmpty != false)
                    if let file { ShareLink(item: file) }
                }
            }
        }
        .task { await load() }
    }

    private func load() async {
        lines = await DebugLog.shared.text().split(separator: "\n").map(String.init)
        file = await DebugLog.shared.export()
    }
}
