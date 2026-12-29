import AVFoundation
import Foundation

/// What clip.json holds about one sensor of a recording.
struct SensorInfo: Codable {
    var sensor: String
    var depthWidth: Int
    var depthHeight: Int
    var intrinsics: DepthIntrinsics
    var depthIsAbsolute: Bool
    var colorFrames: Int
    var depthFrames: Int
    var droppedFrames: Int
}

struct ClipInfo: Codable {
    var date: Date
    var duration: Double
    var sensors: [SensorInfo]
}

/// One recording: a folder in Documents, also visible in the Files app.
struct Clip: Identifiable, Hashable {
    let folder: URL
    let date: Date
    let duration: Double

    var id: URL { folder }

    var files: [URL] {
        let all = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return all.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Point videos first.
    var movies: [URL] {
        files.filter { $0.pathExtension == "mov" }
            .sorted { $0.lastPathComponent.contains("points") && !$1.lastPathComponent.contains("points") }
    }
}

enum ClipStore {
    static var root: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    static func makeFolder(date: Date) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let name = formatter.string(from: date)
        var folder = root.appendingPathComponent(name, isDirectory: true)
        var number = 2
        while FileManager.default.fileExists(atPath: folder.path) {
            folder = root.appendingPathComponent("\(name)-\(number)", isDirectory: true)
            number += 1
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    static func save(_ info: ClipInfo, in folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(info).write(to: folder.appendingPathComponent("clip.json"))
    }

    static func all() -> [Clip] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return folders.compactMap { folder in
            let movies = Clip(folder: folder, date: .now, duration: 0).movies
            guard !movies.isEmpty else { return nil }
            // A recording cut short by a crash has videos but no clip.json. Still show it.
            let info = (try? Data(contentsOf: folder.appendingPathComponent("clip.json")))
                .flatMap { try? decoder.decode(ClipInfo.self, from: $0) }
            let created = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            return Clip(folder: folder, date: info?.date ?? created ?? .distantPast, duration: info?.duration ?? 0)
        }
        .sorted { $0.date > $1.date }
    }

    static func delete(_ clip: Clip) throws {
        try FileManager.default.removeItem(at: clip.folder)
    }

    static var freeBytes: Int64 {
        let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? .max
    }
}
