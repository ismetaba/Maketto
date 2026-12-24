import Foundation
import Observation

/// Sends a recording to the server and waits for its map. Files already there
/// are skipped, so a dropped connection continues where it stopped.
@MainActor
@Observable
final class MapJob {
    private(set) var stage = "Tarama gönderiliyor"
    private(set) var share = 0.0

    func run(_ scan: UUID, client: ServerClient) async throws -> ServerClient.Plan {
        var status = try await client.status(of: scan)
        if status.state != .ready, status.state != .processing {
            try await upload(scan, client: client)
            try await client.process(scan)
            status = try await client.status(of: scan)
        }
        while status.state == .processing {
            stage = status.stage ?? "İşleniyor"
            share = status.share ?? 0
            try await Task.sleep(for: .milliseconds(700))
            status = try await client.status(of: scan)
        }
        guard status.state == .ready else {
            throw ServerClient.Failure.refused(500, status.error ?? "Harita çıkarılamadı.")
        }
        return try await client.plan(of: scan)
    }

    private func upload(_ scan: UUID, client: ServerClient) async throws {
        stage = "Tarama gönderiliyor"
        share = 0
        let folder = ScanLibrary.folder(for: scan)
        let there = Set(try await client.files(of: scan))
        // meta.json goes last: it marks the recording as complete.
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? [])
            .filter { !there.contains($0) || $0 == "meta.json" }
            .sorted { ($0 == "meta.json" ? 1 : 0, $0) < ($1 == "meta.json" ? 1 : 0, $1) }
        guard names.last == "meta.json" else {
            throw ServerClient.Failure.refused(409, "Bu taramanın kaydı telefonda bulunamadı.")
        }
        let frames = names.dropLast()
        var done = 0
        try await withThrowingTaskGroup(of: Void.self) { group in
            var waiting = frames.makeIterator()
            func addNext() {
                guard let name = waiting.next() else { return }
                group.addTask {
                    try await client.upload(Data(contentsOf: folder.appending(path: name)), as: name, to: scan)
                }
            }
            for _ in 0..<4 { addNext() }
            while try await group.next() != nil {
                done += 1
                share = Double(done) / Double(max(frames.count, 1))
                addNext()
            }
        }
        try await client.upload(Data(contentsOf: folder.appending(path: "meta.json")), as: "meta.json", to: scan)
    }
}
