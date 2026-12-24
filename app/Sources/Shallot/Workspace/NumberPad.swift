import SwiftUI

/// A number that is edited in place: tapping opens a small keypad next to it, so
/// the on-screen keyboard never covers the model. A hardware keyboard just types.
struct NumberField: View {
    var value: Double
    var unit = ""
    var decimals = 2
    var range: ClosedRange<Double> = -1_000_000...1_000_000
    /// Small step for the − and + keys.
    var step = 1.0
    /// Set for options that accept millimetres or a percentage.
    var isPercent: Binding<Bool>?
    var width: CGFloat? = nil
    /// Side of the keypad that points at the number; nil picks the side with room.
    var arrow: Edge?
    var commit: (Double) -> Void

    @State private var isEditing = false
    @State private var side = Edge.leading
    @State private var frame = CGRect.zero

    /// Right of the number if the keypad fits there, else left of it, else above.
    /// SwiftUI keeps to the side it is given and squeezes the keypad when it is too narrow.
    private var roomySide: Edge {
        let needed: CGFloat = 330
        let width = DocumentPickerCoordinator.topViewController()?.view.window?.bounds.width ?? 1024
        if width - frame.maxX >= needed { return .leading }
        return frame.minX >= needed ? .trailing : .bottom
    }

    var body: some View {
        Button { side = arrow ?? roomySide; isEditing = true } label: {
            HStack(spacing: 3) {
                Text(NumberField.text(value, decimals)).monospacedDigit().foregroundStyle(.primary)
                if !unit.isEmpty { Text(unit).foregroundStyle(.secondary).font(.footnote) }
            }
            .frame(width: width)
            .contentShape(.rect)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .tint(.secondary) // many of these stand together; only changes get the accent colour
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
        .popover(isPresented: $isEditing, arrowEdge: side) {
            NumberPad(initial: value, unit: unit, decimals: decimals, range: range, step: step, isPercent: isPercent) { commit($0) }
                .presentationCompactAdaptation(.popover)
        }
        .accessibilityValue("\(NumberField.text(value, decimals)) \(unit)")
    }

    static func text(_ value: Double, _ decimals: Int) -> String {
        let rounded = value.formatted(.number.precision(.fractionLength(0...max(0, decimals))).grouping(.never))
        return rounded == "-0" ? "0" : rounded
    }
}

struct NumberPad: View {
    let initial: Double
    let unit: String
    let decimals: Int
    let range: ClosedRange<Double>
    let step: Double
    let isPercent: Binding<Bool>?
    let commit: (Double) -> Void

    @State private var text = ""
    /// The first key replaces the old value, like a selected text field.
    @State private var untouched = true
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    private var parsed: Double? { Double(text) }
    private var isValid: Bool { parsed.map(range.contains) ?? false }

    var body: some View {
        VStack(spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(text.isEmpty ? "0" : text)
                    .font(.system(.title, design: .rounded).weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(untouched ? AnyShellStyle.dimmed : AnyShellStyle.normal)
                    .contentTransition(.numericText())
                Text(isPercent?.wrappedValue == true ? "%" : unit).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if let isPercent {
                    Picker("单位", selection: isPercent) { Text("mm").tag(false); Text("%").tag(true) }
                        .pickerStyle(.segmented).fixedSize()
                }
            }
            if !isValid, !text.isEmpty {
                Text("范围 \(NumberField.text(range.lowerBound, 3)) – \(NumberField.text(range.upperBound, 3))")
                    .font(.caption).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
            }
            Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow { key("7"); key("8"); key("9"); symbol("delete.left", "删除") { edit { _ = text.popLast() } } }
                GridRow { key("4"); key("5"); key("6"); symbol("plus", "增加") { nudge(1) } }
                GridRow { key("1"); key("2"); key("3"); symbol("minus", "减少") { nudge(-1) } }
                GridRow {
                    if range.lowerBound < 0 { symbol("plus.forwardslash.minus", "正负号") { edit { text = text.hasPrefix("-") ? String(text.dropFirst()) : "-" + text } } }
                    else { Color.clear.frame(width: 58, height: 48) }
                    key("0")
                    if decimals > 0 { key(".") } else { Color.clear.frame(width: 58, height: 48) }
                    Button(action: finish) { Image(systemName: "checkmark").font(.title3.weight(.semibold)).frame(width: 58, height: 48) }
                        .buttonStyle(.plain).foregroundStyle(.white)
                        .background(isValid ? AnyShapeStyle(.tint) : AnyShapeStyle(.gray.opacity(0.4)), in: .rect(cornerRadius: 12))
                        .disabled(!isValid).accessibilityLabel("完成")
                }
            }
        }
        .padding(16)
        .fixedSize(horizontal: true, vertical: false)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onAppear { text = NumberField.text(initial, decimals); focused = true }
        .onKeyPress(phases: .down) { press in
            switch press.key {
            case .return: finish()
            case .escape: dismiss()
            case .delete: edit { _ = text.popLast() }
            case .upArrow: nudge(1)
            case .downArrow: nudge(-1)
            default:
                guard let character = press.characters.first, character.isNumber || character == "." || character == "-" else { return .ignored }
                type(String(character))
            }
            return .handled
        }
    }

    private enum AnyShellStyle {
        static let dimmed = Color.secondary
        static let normal = Color.primary
    }

    private func key(_ label: String) -> some View {
        Button { type(label) } label: { Text(label).font(.title2).frame(width: 58, height: 48) }
            .buttonStyle(.plain).background(.fill.tertiary, in: .rect(cornerRadius: 12))
    }

    private func symbol(_ name: String, _ label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).font(.title3).frame(width: 58, height: 48) }
            .buttonStyle(.plain).background(.fill.quaternary, in: .rect(cornerRadius: 12)).accessibilityLabel(label)
    }

    private func edit(_ change: () -> Void) { untouched = false; change() }

    private func type(_ label: String) {
        if untouched { text = ""; untouched = false }
        if label == ".", text.contains(".") { return }
        if label == "-", !text.isEmpty { return }
        if text.count < 9 { text += label }
    }

    private func nudge(_ direction: Double) {
        let next = min(range.upperBound, max(range.lowerBound, (parsed ?? initial) + direction * step))
        untouched = false
        withAnimation(.snappy(duration: 0.15)) { text = NumberField.text(next, decimals) }
    }

    private func finish() {
        guard let parsed, isValid else { return }
        commit(parsed)
        dismiss()
    }
}
