import Foundation

/// Playhead of the headphone audition, observed only by the views that show it.
@MainActor
final class PreviewClock: ObservableObject {
    @Published var seconds = 0.0
}

/// Identifies one written version of the cache file. Saves replace the file, so its inode changes too.
struct CacheFileStamp: Equatable, Sendable {
    let url: URL
    let modified: Date
    let size: Int
    let inode: Int

    /// Nonisolated async: a slow volume must not block the UI.
    nonisolated static func read(_ url: URL) async -> CacheFileStamp? {
        guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = values[.modificationDate] as? Date, let size = values[.size] as? Int,
              let inode = values[.systemFileNumber] as? Int else { return nil }
        return CacheFileStamp(url: url, modified: modified, size: size, inode: inode)
    }
}
