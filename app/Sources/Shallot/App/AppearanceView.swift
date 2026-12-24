import SwiftUI

struct AppearanceView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        @Bindable var appearance = app.appearance
        NavigationStack {
            List {
                Section("主题色") {
                    choices(selected: appearance.theme) { theme in
                        Circle().fill(theme.color).frame(width: 52, height: 52)
                    } choose: { appearance.choose($0) }
                }
                Section {
                    Toggle("图标跟随主题色", isOn: $appearance.iconFollowsTheme)
                    if !appearance.iconFollowsTheme {
                        choices(selected: appearance.icon) { theme in icon(theme) } choose: { appearance.choose(icon: $0) }
                    } else {
                        LabeledContent("当前图标") { icon(appearance.icon) }
                    }
                } header: { Text("桌面图标") } footer: {
                    if let problem = appearance.problem { Text(problem).foregroundStyle(.red) }
                    else { Text("换图标时系统会弹出一条提示。") }
                }
                Section {
                    LabeledContent("语言") {
                        Button(Locale(identifier: Language.current).localizedString(forIdentifier: Language.current) ?? Language.current) {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    }
                } footer: { Text("跟随系统语言。点一下可以到系统设置里为 \(Brand.name) 单独选择。") }
            }
            .navigationTitle("外观和语言").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }

    private func icon(_ theme: Theme) -> some View {
        Image(uiImage: theme.preview ?? UIImage()).resizable().frame(width: 60, height: 60).clipShape(.rect(cornerRadius: 14))
    }

    private func choices(selected: Theme, @ViewBuilder sample: @escaping (Theme) -> some View, choose: @escaping (Theme) -> Void) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 12) {
            ForEach(Theme.allCases) { theme in
                Button { choose(theme) } label: {
                    VStack(spacing: 8) {
                        sample(theme)
                            .overlay { if theme == selected { Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(.white, theme.color).offset(x: 22, y: 22) } }
                        Text(theme.title).font(.caption).foregroundStyle(theme == selected ? .primary : .secondary)
                    }
                    .frame(maxWidth: .infinity).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(theme == selected ? .isSelected : [])
            }
        }
        .padding(.vertical, 8)
    }
}
