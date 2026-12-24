import Foundation

/// The recording a home was made from, and how the home sits in its map.
struct ScanLink: Codable, Equatable, Sendable {
    var scanID: UUID
    /// SLAM map (= the scan's AR world) -> the home's stored frame.
    var mapToHome: Pose2D
}

/// Recordings on disk plus the home -> recording table.
enum ScanLibrary {
    static let root: URL = {
        var dir = URL.applicationSupportDirectory.appending(path: "Scans", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true          // hundreds of megabytes
        try? dir.setResourceValues(values)
        return dir
    }()

    static func folder(for scan: UUID) -> URL {
        root.appending(path: scan.uuidString, directoryHint: .isDirectory)
    }

    private static var table: URL { root.appending(path: "links.json") }

    private static func read() -> [UUID: ScanLink] {
        (try? Data(contentsOf: table)).flatMap { try? JSONDecoder().decode([UUID: ScanLink].self, from: $0) } ?? [:]
    }

    static func link(for home: UUID) -> ScanLink? { read()[home] }

    static func set(_ link: ScanLink, for home: UUID) {
        var all = read()
        all[home] = link
        try? JSONEncoder().encode(all).write(to: table, options: .atomic)
    }

    /// Forget a home's recording. Returns it so the server copy can go too.
    @discardableResult
    static func remove(for home: UUID) -> ScanLink? {
        var all = read()
        guard let link = all.removeValue(forKey: home) else { return nil }
        try? JSONEncoder().encode(all).write(to: table, options: .atomic)
        try? FileManager.default.removeItem(at: folder(for: link.scanID))
        return link
    }
}

extension Pose2D {
    /// `self` after `first`.
    func after(_ first: Pose2D) -> Pose2D {
        Pose2D(rotation: rotation + first.rotation, translation: apply(to: first.translation))
    }

    func rotate(_ d: Point2D) -> Point2D { Pose2D(rotation: rotation).apply(to: d) }
}
