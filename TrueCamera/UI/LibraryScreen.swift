import AVKit
import Photos
import SwiftUI

struct LibraryScreen: View {
    @State private var clips: [Clip] = []
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                ForEach(clips) { clip in
                    NavigationLink(value: clip) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(clip.date, format: .dateTime.day().month().hour().minute())
                            Text("\(Duration.seconds(clip.duration).formatted(.time(pattern: .minuteSecond))), видео: \(clip.movies.count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    do {
                        for index in offsets { try ClipStore.delete(clips[index]) }
                    } catch {
                        self.error = error.localizedDescription
                    }
                    clips = ClipStore.all()
                }
            }
            .overlay {
                if clips.isEmpty { ContentUnavailableView("Записей пока нет", systemImage: "film.stack") }
            }
            .navigationTitle("Записи")
            .navigationDestination(for: Clip.self) { ClipScreen(clip: $0) }
            .onAppear { clips = ClipStore.all() }
            .alert("Не удалось удалить", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("Понятно", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
        }
    }
}

struct ClipScreen: View {
    let clip: Clip
    @State private var movies: [URL] = []
    @State private var selected: URL?
    @State private var player = AVPlayer()
    @State private var result: String?

    var body: some View {
        VStack(spacing: 16) {
            VideoPlayer(player: player)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Picker("Видео", selection: $selected) {
                ForEach(movies, id: \.self) { Text(title($0)).tag(Optional($0)) }
            }
            .pickerStyle(.menu)
            HStack(spacing: 24) {
                Button("Сохранить всё в Фото", systemImage: "photo.badge.plus", action: saveToPhotos)
                ShareLink(items: clip.files) { Label("Отправить всё", systemImage: "square.and.arrow.up") }
            }
            .padding(.bottom)
        }
        .navigationTitle(clip.date.formatted(.dateTime.day().month().hour().minute()))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            movies = clip.movies
            selected = movies.first
        }
        .onChange(of: selected) { _, url in
            guard let url else { return }
            player.replaceCurrentItem(with: AVPlayerItem(url: url))
            player.play()
        }
        .onDisappear { player.pause() }
        .alert("Фото", isPresented: Binding(get: { result != nil }, set: { if !$0 { result = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: {
            Text(result ?? "")
        }
    }

    private func title(_ url: URL) -> String {
        switch url.deletingPathExtension().lastPathComponent {
        case "lidar_points": "Точки LiDAR"
        case "truedepth_points": "Точки TrueDepth"
        case "scene_points": "3D-сцена"
        case "lidar_color": "Задняя камера"
        case "truedepth_color": "Фронтальная камера"
        default: url.lastPathComponent
        }
    }

    private func saveToPhotos() {
        let movies = movies
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { result = "Нет доступа к Фото. Включите его в Настройках iPhone." }
                return
            }
            // One by one, so that a damaged file does not hold back the others.
            Task { @MainActor in
                var saved = 0
                for url in movies {
                    let done: Void? = try? await PHPhotoLibrary.shared().performChanges {
                        PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                    }
                    if done != nil { saved += 1 }
                }
                result = "Сохранено видео: \(saved) из \(movies.count)."
            }
        }
    }
}
