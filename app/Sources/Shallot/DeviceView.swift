import SwiftUI

/// Camera and job on the left, controls on the right.
struct DeviceView: View {
    @Environment(AppModel.self) private var app
    @State private var camera = CameraStream()
    @State private var showsSetup = false
    @State private var confirmsStop = false
    @State private var tray: AmsSlot?
    @State private var step = 10.0
    @State private var resumesCamera = false
    @Environment(\.scenePhase) private var scenePhase

    private var printer: PrinterStore { app.printer }
    private var snapshot: PrinterSnapshot { printer.snapshot }

    var body: some View {
        NavigationStack {
            Group {
                if printer.profile.isConfigured { content } else {
                    ContentUnavailableView {
                        Label("还没有打印机", systemImage: "printer")
                    } description: { Text("填入 IP 地址、序列号和访问码，就能在这里查看和控制打印机") } actions: {
                        Button("添加打印机") { showsSetup = true }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                    }
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(printer.profile.isConfigured ? printer.displayName : loc("设备"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("打印机", systemImage: "ellipsis") {
                        if printer.isLive { Button("断开", systemImage: "wifi.slash") { printer.disconnect() } }
                        else { Button("连接", systemImage: "wifi") { printer.connect() } }
                        Button("打印机设置…", systemImage: "gearshape") { showsSetup = true }
                    }
                }
            }
        }
        .sheet(isPresented: $showsSetup) { PrinterSetup() }
        .onDisappear { camera.stop() }
        .onChange(of: scenePhase) {
            // The picture would freeze while the app is away.
            if scenePhase == .background { resumesCamera = camera.isRunning; camera.stop() }
            if scenePhase == .active, resumesCamera { resumesCamera = false; camera.start(printer.profile) }
        }
        .confirmationDialog("停止当前打印？", isPresented: $confirmsStop, titleVisibility: .visible) {
            Button("停止打印", role: .destructive) { printer.stopJob() }
        } message: { Text("停止后不能继续这次打印。") }
    }

    private var content: some View {
        HStack(alignment: .top, spacing: 0) {
            ScrollView {
                VStack(spacing: 20) { cameraView; job; filaments }.padding(20)
            }
            .frame(maxWidth: .infinity)
            controls.frame(width: 380)
        }
    }

    // MARK: Left

    private var cameraView: some View {
        ZStack {
            Color.black
            if let frame = camera.frame {
                Image(uiImage: frame).resizable().scaledToFit()
            } else {
                VStack(spacing: 12) {
                    if camera.isRunning { ProgressView().tint(.white) } else {
                        Button("打开摄像头", systemImage: "video") { camera.start(printer.profile) }.buttonStyle(.glass).disabled(!printer.isLive)
                    }
                    if let message = camera.message { Text(message).font(.footnote).foregroundStyle(.white.opacity(0.7)) }
                }
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .overlay(alignment: .topTrailing) {
            if camera.isRunning { Button("关闭摄像头", systemImage: "xmark") { camera.stop() }.labelStyle(.iconOnly).buttonStyle(.glass).buttonBorderShape(.circle).padding(12) }
        }
        .clipShape(.rect(cornerRadius: 24))
        .environment(\.colorScheme, .dark)
    }

    private var job: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(printer.stateText).font(.title3.weight(.semibold))
                    if !snapshot.jobName.isEmpty, printer.isLive { Text(snapshot.jobName).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer()
                if printer.isJobActive {
                    Button(printer.isPaused ? "继续打印" : "暂停", systemImage: printer.isPaused ? "play.fill" : "pause.fill") { printer.isPaused ? printer.resume() : printer.pause() }.buttonStyle(.bordered)
                    Button("停止", systemImage: "stop.fill", role: .destructive) { confirmsStop = true }.buttonStyle(.bordered)
                } else if !printer.isLive, printer.link != .connecting {
                    Button("连接") { printer.connect() }.buttonStyle(.borderedProminent)
                }
            }
            .buttonBorderShape(.capsule)
            if printer.isJobActive {
                ProgressView(value: Double(snapshot.progress), total: 100)
                HStack {
                    Text("\(snapshot.progress)%")
                    if snapshot.layerTotal > 0 { Text("第 \(snapshot.layerCurrent) / \(snapshot.layerTotal) 层") }
                    Spacer()
                    Text("剩余 \(ResultSidebar.duration(Double(snapshot.remainingMinutes) * 60))")
                }
                .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            if let error = printer.errorText { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
        }
        .padding(20)
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 24))
    }

    @ViewBuilder private var filaments: some View {
        if printer.isLive, !snapshot.ams.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                Text("AMS").font(.title3.weight(.semibold))
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
                    ForEach(snapshot.ams.indices, id: \.self) { index in
                        let slot = snapshot.ams[index]
                        Button { tray = slot } label: {
                            VStack(spacing: 8) {
                                if slot.isEmpty { Circle().strokeBorder(.tertiary, style: StrokeStyle(lineWidth: 1.5, dash: [4])).frame(width: 40, height: 40) }
                                else { FilamentSwatch(colour: slot.color, size: 40) }
                                Text(slot.displayName).font(.subheadline.weight(.semibold))
                                Text(slot.isEmpty ? loc("空") : slot.material).font(.footnote).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity).padding(.vertical, 14)
                            .background(.fill.quaternary, in: .rect(cornerRadius: 16))
                        }
                        .buttonStyle(.plain)
                        .popover(isPresented: Binding(get: { tray?.unit == slot.unit && tray?.id == slot.id }, set: { if !$0 { tray = nil } })) { trayActions(slot) }
                    }
                }
            }
            .padding(20)
            .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 24))
        }
    }

    private func trayActions(_ slot: AmsSlot) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(slot.trayLabel).font(.headline)
            LabeledContent("材料", value: slot.materialText)
            LabeledContent("余量", value: slot.remainingText)
            HStack {
                Button("进料", systemImage: "arrow.down.to.line") { printer.changeFilament(load: true, tray: slot); tray = nil }.disabled(slot.isEmpty)
                Button("退料", systemImage: "arrow.up.to.line") { printer.changeFilament(load: false, tray: slot); tray = nil }
            }
            .buttonStyle(.bordered).buttonBorderShape(.capsule).disabled(!printer.canMove)
            if !printer.canMove { Text("打印时不能换料").font(.footnote).foregroundStyle(.secondary) }
        }
        .padding().frame(width: 270)
        .presentationCompactAdaptation(.popover)
    }

    // MARK: Right

    private var controls: some View {
        Form {
            Section("温度") {
                temperature("喷嘴", snapshot.nozzleTemp, snapshot.nozzleTarget, 0...300) { printer.setNozzle($0) }
                temperature("热床", snapshot.bedTemp, snapshot.bedTarget, 0...110) { printer.setBed($0) }
            }
            Section("风扇与灯") {
                LabeledContent("部件风扇") { NumberField(value: Double(snapshot.fanSpeed), unit: "%", decimals: 0, range: 0...100, step: 10) { printer.setFan(Int($0)) } }
                Toggle("腔体灯", isOn: Binding(get: { snapshot.lightOn }, set: { printer.setLight($0) }))
                Picker("打印速度", selection: Binding(get: { snapshot.speedLevel }, set: { printer.setSpeed($0) })) {
                    Text("静音").tag(1); Text("标准").tag(2); Text("运动").tag(3); Text("狂暴").tag(4)
                }
                .disabled(!printer.isJobActive)
            }
            Section {
                Picker("距离", selection: $step) { Text("1 mm").tag(1.0); Text("10 mm").tag(10.0); Text("50 mm").tag(50.0) }.pickerStyle(.segmented)
                HStack(spacing: 28) {
                    Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                        GridRow { blank; jog("chevron.up", "Y", 1); blank }
                        GridRow { jog("chevron.left", "X", -1); Button("回零", systemImage: "house") { printer.home() }.modifier(JogButton()); jog("chevron.right", "X", 1) }
                        GridRow { blank; jog("chevron.down", "Y", -1); blank }
                    }
                    VStack(spacing: 8) {
                        jog("arrow.up.to.line", "Z", -1)
                        Text("热床").font(.footnote).foregroundStyle(.secondary).frame(height: 44)
                        jog("arrow.down.to.line", "Z", 1)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            } header: { Text("移动") } footer: {
                Text(printer.isJobActive ? "打印时不能移动工具头" : "开机后第一次移动前，请先回零")
            }
            .disabled(!printer.canMove)
        }
        .scrollContentBackground(.hidden)
        .disabled(!printer.isLive)
    }

    private func temperature(_ title: LocalizedStringKey, _ now: Double, _ target: Double, _ range: ClosedRange<Double>, set: @escaping (Int) -> Void) -> some View {
        LabeledContent {
            NumberField(value: target, unit: "°C", decimals: 0, range: range, step: 5) { set(Int($0)) }
        } label: {
            Text(title)
            Text("当前 \(Int(now.rounded()))°C").monospacedDigit()
        }
    }

    private var blank: some View { Color.clear.frame(width: 44, height: 44) }

    private func jog(_ symbol: String, _ axis: String, _ direction: Double) -> some View {
        Button("\(axis) \(direction > 0 ? "+" : "−")", systemImage: symbol) { printer.jog(axis, direction * step) }.modifier(JogButton())
    }

    private struct JogButton: ViewModifier {
        func body(content: Content) -> some View { content.labelStyle(.iconOnly).font(.body.weight(.semibold)).frame(width: 44, height: 44).background(.fill.tertiary, in: .circle).buttonStyle(.plain) }
    }
}
