import Foundation
import CryptoKit

enum DownloadStatus: Equatable {
    case idle
    case preparing
    case downloading(Double)
    case downloaded
    case failed(String)
}

struct DownloadedItem: Codable, Identifiable, Equatable {
    var id: String { track.id }
    var track: Track
    var fileName: String
    var downloadedAt: Date
}

@MainActor final class DownloadManager: NSObject, ObservableObject {
    static let shared = DownloadManager()

    @Published private(set) var items: [DownloadedItem] = []
    @Published private(set) var states: [String: DownloadStatus] = [:]
    @Published private(set) var activeTracks: [String: Track] = [:]

    private var activeTasks: [String: Task<Void, Never>] = [:]
    private var urlTasks: [Int: (track: Track, fileName: String)] = [:]

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private static var offlineDir: URL {
        let dir = Store.documents.appendingPathComponent("Offline", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private static var indexFile: URL {
        Store.documents.appendingPathComponent("offline-downloads.json")
    }

    override private init() {
        super.init()
        loadIndex()
    }

    private func loadIndex() {
        guard let data = try? Data(contentsOf: Self.indexFile),
              let saved = try? JSONDecoder().decode([DownloadedItem].self, from: data) else { return }
        items = saved.filter { item in
            let file = Self.offlineDir.appendingPathComponent(item.fileName)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let size = attrs[.size] as? Int64, size > 0 else { return false }
            return true
        }
        for item in items {
            states[item.track.id] = .downloaded
        }
        if items.count != saved.count {
            saveIndex()
        }
    }

    private func saveIndex() {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: Self.indexFile, options: .atomic)
        }
    }

    private func safeFileName(for track: Track, ext: String = "m4a") -> String {
        let digest = SHA256.hash(data: Data(track.id.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(hex).\(ext)"
    }

    func status(for track: Track) -> DownloadStatus {
        if track.local { return .downloaded }
        if let s = states[track.id] { return s }
        if localURL(for: track) != nil { return .downloaded }
        return .idle
    }

    func localURL(for track: Track) -> URL? {
        guard !track.local,
              let item = items.first(where: { $0.track.id == track.id }) else { return nil }
        let file = Self.offlineDir.appendingPathComponent(item.fileName)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let size = attrs[.size] as? Int64, size > 0 else { return nil }
        return file
    }

    func download(_ track: Track) {
        guard !track.local else { return }
        switch status(for: track) {
        case .downloaded, .preparing, .downloading:
            return
        case .idle, .failed:
            break
        }

        states[track.id] = .preparing
        activeTracks[track.id] = track
        let trackID = track.id
        activeTasks[trackID]?.cancel()
        activeTasks[trackID] = Task {
            do {
                let candidates = try await YouTubeSource.shared.resolveDownloadCandidates(track)
                guard !Task.isCancelled else { return }
                guard let url = candidates.first else {
                    throw NSError(domain: "DownloadManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "No downloadable audio file found for this track."])
                }
                let ext = url.pathExtension.isEmpty ? "m4a" : url.pathExtension
                let fileName = safeFileName(for: track, ext: ext == "m3u8" ? "m4a" : ext)
                var request = URLRequest(url: url, timeoutInterval: 60)
                request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                let task = session.downloadTask(with: request)
                urlTasks[task.taskIdentifier] = (track, fileName)
                states[trackID] = .downloading(0)
                task.resume()
            } catch {
                if !Task.isCancelled {
                    states[trackID] = .failed(error.localizedDescription)
                }
            }
            activeTasks[trackID] = nil
        }
    }

    func downloadAll(_ tracks: [Track]) {
        for track in tracks where !track.local {
            download(track)
        }
    }

    func remove(_ track: Track) {
        activeTasks[track.id]?.cancel()
        activeTasks[track.id] = nil
        activeTracks[track.id] = nil
        if let idx = items.firstIndex(where: { $0.track.id == track.id }) {
            let file = Self.offlineDir.appendingPathComponent(items[idx].fileName)
            try? FileManager.default.removeItem(at: file)
            items.remove(at: idx)
            saveIndex()
        }
        states[track.id] = .idle
    }
}

extension DownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let progress = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        Task { @MainActor in
            guard let entry = self.urlTasks[downloadTask.taskIdentifier] else { return }
            self.states[entry.track.id] = .downloading(progress)
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let tempCopy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".tmp")
        do {
            try? FileManager.default.removeItem(at: tempCopy)
            try FileManager.default.moveItem(at: location, to: tempCopy)
        } catch {
            Task { @MainActor in
                if let entry = self.urlTasks.removeValue(forKey: downloadTask.taskIdentifier) {
                    self.states[entry.track.id] = .failed(error.localizedDescription)
                }
            }
            return
        }

        Task { @MainActor in
            guard let entry = self.urlTasks.removeValue(forKey: downloadTask.taskIdentifier) else {
                try? FileManager.default.removeItem(at: tempCopy)
                return
            }
            if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                try? FileManager.default.removeItem(at: tempCopy)
                self.states[entry.track.id] = .failed("Download failed (HTTP \(http.statusCode)).")
                return
            }
            let dest = Self.offlineDir.appendingPathComponent(entry.fileName)
            do {
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tempCopy, to: dest)
                let attrs = try FileManager.default.attributesOfItem(atPath: dest.path)
                let size = attrs[.size] as? Int64 ?? 0
                guard size > 0 else { throw NSError(domain: "DownloadManager", code: 2, userInfo: [NSLocalizedDescriptionKey: "Downloaded file was empty."]) }
                self.items.removeAll { $0.track.id == entry.track.id }
                self.items.insert(DownloadedItem(track: entry.track, fileName: entry.fileName, downloadedAt: Date()), at: 0)
                self.saveIndex()
                self.activeTracks[entry.track.id] = nil
                self.states[entry.track.id] = .downloaded
            } catch {
                try? FileManager.default.removeItem(at: tempCopy)
                self.states[entry.track.id] = .failed(error.localizedDescription)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        Task { @MainActor in
            if let entry = self.urlTasks.removeValue(forKey: task.taskIdentifier) {
                self.states[entry.track.id] = .failed(error.localizedDescription)
            }
        }
    }
}
