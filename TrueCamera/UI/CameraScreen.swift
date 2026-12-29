import SwiftUI

struct CameraScreen: View {
    @EnvironmentObject private var capture: CaptureController
    @Environment(\.scenePhase) private var phase
    @State private var showsLibrary = false
    @State private var showsSettings = false
    @State private var dragStart: (yaw: Float, pitch: Float)?

    var body: some View {
        VStack(spacing: 12) {
            status
            previews
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay { if !capture.isReady, capture.message == nil { ProgressView() } }
            if capture.modes.count > 1 {
                Picker("Режим", selection: Binding(get: { capture.mode }, set: { capture.select($0) })) {
                    ForEach(capture.modes) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(capture.isRecording || capture.isSaving)
                .padding(.horizontal)
            }
            controls
        }
        .padding(.bottom, 8)
        .background(.black)
        .onChange(of: phase, initial: true) { _, phase in
            switch phase {
            case .active: capture.activate()
            case .background: capture.deactivate()
            default: break
            }
        }
        .sheet(isPresented: $showsLibrary) { LibraryScreen() }
        .sheet(isPresented: $showsSettings) { SettingsScreen().presentationDetents([.medium, .large]) }
        .onChange(of: capture.message) { _, message in
            // The alert cannot appear over an open sheet.
            guard message != nil else { return }
            showsLibrary = false
            showsSettings = false
        }
        .alert("True Camera", isPresented: Binding(get: { capture.message != nil }, set: { if !$0 { capture.message = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: {
            Text(capture.message ?? "")
        }
    }

    private var status: some View {
        HStack {
            if let since = capture.recordingSince {
                Circle().fill(.red).frame(width: 8, height: 8)
                Text(since, style: .timer).monospacedDigit()
            }
            Spacer()
            if capture.isHot { Label("Нагрев", systemImage: "thermometer.high").foregroundStyle(.orange) }
        }
        .font(.subheadline)
        .frame(height: 20)
        .padding(.horizontal)
    }

    @ViewBuilder private var previews: some View {
        if capture.mode == .both {
            VStack(spacing: 2) {
                HStack(spacing: 2) {
                    color(.trueDepth, "Фронтальная")
                    points(.trueDepth, "TrueDepth")
                }
                HStack(spacing: 2) {
                    color(.lidar, "Задняя")
                    points(.lidar, "LiDAR")
                }
                tile("3D-сцена") { PreviewTile(sink: capture.sceneSink) }
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .gesture(turn(mirrored: false))
                    .onTapGesture(count: 2, perform: resetTurn)
            }
        } else if let kind = capture.mode.sensors.first {
            points(kind, kind == .lidar ? "LiDAR" : "TrueDepth")
                .gesture(turn(mirrored: kind == .trueDepth))
                .onTapGesture(count: 2, perform: resetTurn)
                .overlay(alignment: .bottomTrailing) {
                    color(kind, "Камера")
                        .frame(width: 105, height: 140)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .padding(10)
                }
        }
    }

    private func color(_ kind: SensorKind, _ title: String) -> some View {
        tile(title) {
            if let sink = capture.colorSinks[kind] {
                PreviewTile(sink: sink, isSideways: true, isMirrored: kind == .trueDepth)
                    .id(ObjectIdentifier(sink))
            }
        }
    }

    private func points(_ kind: SensorKind, _ title: String) -> some View {
        tile(title) {
            if let sink = capture.pointSinks[kind] {
                PreviewTile(sink: sink, isMirrored: kind == .trueDepth)
                    .id(ObjectIdentifier(sink))
            }
        }
    }

    private func tile(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        content()
            .overlay(alignment: .topLeading) {
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(6)
            }
            .contentShape(Rectangle())
    }

    private var controls: some View {
        HStack {
            Button { showsLibrary = true } label: { icon("film.stack", "Записи") }
                // The clip being written must not be opened or deleted.
                .disabled(capture.isRecording)
            Spacer()
            Button {
                if capture.isRecording { capture.stopRecording() } else { capture.startRecording() }
            } label: {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 74, height: 74)
                    if capture.isSaving {
                        ProgressView()
                    } else {
                        RoundedRectangle(cornerRadius: capture.isRecording ? 6 : 30)
                            .fill(.red)
                            .frame(width: capture.isRecording ? 30 : 60, height: capture.isRecording ? 30 : 60)
                    }
                }
            }
            .disabled(!capture.isReady || capture.isSaving)
            .accessibilityLabel(capture.isRecording ? "Остановить запись" : "Начать запись")
            Spacer()
            Button { showsSettings = true } label: { icon("slider.horizontal.3", "Настройки") }
        }
        .padding(.horizontal, 28)
        .disabled(capture.isSaving)
    }

    private func icon(_ name: String, _ title: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: name).font(.title2)
            Text(title).font(.caption2)
        }
        .foregroundStyle(.white)
        .frame(width: 72)
    }

    private func turn(mirrored: Bool) -> some Gesture {
        DragGesture()
            .onChanged { value in
                let start = dragStart ?? (capture.style.yaw, capture.style.pitch)
                dragStart = start
                let dx = Float(value.translation.width) * (mirrored ? -1 : 1)
                var style = capture.style
                // A subject turns towards the finger.
                style.yaw = start.yaw - dx * 0.006
                style.pitch = min(max(start.pitch + Float(value.translation.height) * 0.006, -1.2), 1.2)
                capture.style = style
            }
            .onEnded { _ in dragStart = nil }
    }

    private func resetTurn() {
        capture.style.yaw = 0
        capture.style.pitch = 0
    }
}
