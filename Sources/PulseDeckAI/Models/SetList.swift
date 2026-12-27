import AppKit
import UniformTypeIdentifiers

/// One song of the set, in the order it was played.
struct PlayedTrack: Codable, Equatable {
    let path: String
    let startedAt: Date
}

/// What survives a restart, per library folder. `log` is missing in sets saved before the set list existed.
struct SavedSet: Codable {
    var upNext: [String]
    var played: [String]
    var log: [PlayedTrack]?
}

enum SetList {
    /// Plain text a DJ can send after the event: a dated title, then "1.  20:15  Artist - Song".
    static func text(_ log: [PlayedTrack], locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard let first = log.first else { return "" }
        var day = Date.FormatStyle(date: .long, time: .omitted, locale: locale)
        day.timeZone = timeZone
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX") // Always HH:mm, so the lines align on every Mac.
        time.timeZone = timeZone
        time.dateFormat = "HH:mm"
        let lines = log.enumerated().map { index, track in
            let title = LibraryTrackTitle.display((track.path as NSString).lastPathComponent)
            return "\(index + 1).  \(time.string(from: track.startedAt))  \(title)"
        }
        return (["Set list, \(first.startedAt.formatted(day))", ""] + lines).joined(separator: "\n") + "\n"
    }

    /// Asks where to save. Returns nil when cancelled.
    @MainActor
    static func save(_ log: [PlayedTrack]) throws -> URL? {
        guard let first = log.first else { return nil }
        let panel = NSSavePanel()
        panel.title = "Export Set List"
        panel.prompt = "Export"
        panel.allowedContentTypes = [.plainText]
        var day = Date.ISO8601FormatStyle(timeZone: .current)
        day = day.year().month().day()
        panel.nameFieldStringValue = "Set list \(first.startedAt.formatted(day)).txt"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        try write(log, to: url)
        return url
    }

    static func write(_ log: [PlayedTrack], to url: URL) throws {
        try Data(text(log).utf8).write(to: url, options: .atomic)
    }
}
