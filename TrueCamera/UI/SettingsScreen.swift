import SwiftUI

struct SettingsScreen: View {
    @EnvironmentObject private var capture: CaptureController

    var body: some View {
        NavigationStack {
            Form {
                Section("Точки") {
                    Toggle("Цвет по расстоянию", isOn: $capture.style.colored)
                    if capture.mode != .lidar {
                        Toggle("Узор как у Face ID", isOn: $capture.style.scattered)
                    }
                    if capture.mode == .both {
                        Toggle("Плавный поворот 3D-сцены", isOn: $capture.style.sway)
                    }
                    slider("Сглаживание", value: $capture.style.smoothing, in: 0...1, step: 0.1,
                           text: capture.style.smoothing.formatted(.percent.precision(.fractionLength(0))))
                    slider("Рельеф (свет и тень)", value: $capture.style.relief, in: 0...1, step: 0.1,
                           text: capture.style.relief.formatted(.percent.precision(.fractionLength(0))))
                    if capture.style.colored {
                        slider("Контраст цвета", value: $capture.style.contrast, in: 0...1, step: 0.1,
                               text: capture.style.contrast.formatted(.percent.precision(.fractionLength(0))))
                    }
                    slider("Размер точек", value: $capture.style.pointScale, in: 0.3...1.5, step: 0.05,
                           text: capture.style.pointScale.formatted(.percent.precision(.fractionLength(0))))
                    slider("Точек по ширине кадра", value: $capture.style.density, in: 60...480, step: 20,
                           text: "\(Int(capture.style.density))")
                    if capture.mode != .trueDepth {
                        slider("Дальность LiDAR", value: $capture.style.range, in: 0.5...5, step: 0.5,
                               text: "\(capture.style.range.formatted()) м")
                    }
                    if capture.mode != .lidar {
                        slider("Дальность Face ID", value: $capture.style.frontRange, in: 0.4...3, step: 0.1,
                               text: "\(capture.style.frontRange.formatted(.number.precision(.fractionLength(1)))) м")
                    }
                }
                Section {
                    Button("Вернуть как было", role: .destructive) { capture.style = PointStyle() }
                } footer: {
                    Text("Настройки сразу видны на экране и попадают в запись.")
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
