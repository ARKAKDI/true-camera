import SwiftUI

struct SettingsScreen: View {
    @EnvironmentObject private var capture: CaptureController

    var body: some View {
        NavigationStack {
            Form {
                Section("Точки") {
                    Toggle("Цвет по расстоянию", isOn: $capture.style.colored)
                    if capture.mode == .both {
                        Toggle("Плавный поворот 3D-сцены", isOn: $capture.style.sway)
                    }
                    slider("Точек по ширине кадра", value: $capture.style.density, in: 60...240, step: 10,
                           text: "\(Int(capture.style.density))")
                    slider("Дальность", value: $capture.style.range, in: 0.5...5, step: 0.5,
                           text: "\(capture.style.range.formatted()) м")
                }
                Section {
                    Text(capture.diagnostics).font(.footnote.monospaced()).textSelection(.enabled)
                    Button("Скопировать") { UIPasteboard.general.string = capture.diagnostics }
                } header: {
                    Text("Возможности этого iPhone")
                }
            }
            .navigationTitle("Настройки")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func slider(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>,
                        step: Double, text: String) -> some View {
        VStack(alignment: .leading) {
            LabeledContent(title, value: text)
            Slider(value: value, in: range, step: step).accessibilityLabel(title)
        }
    }
}
