import CryptoKit
import Foundation
import Network

/// Uploads finished video segments to the PC/server (`/api/video/chunk` + `/api/video/finish`).
///
/// - Wi-Fi only (`allowsCellularAccess = false`); without Wi-Fi the files wait in the queue.
/// - Resumable: the server answers a wrong offset with its current size, the upload continues there.
/// - A file is deleted from the phone only after the server confirmed the same SHA-256.
@MainActor
final class VideoUploader: ObservableObject {

    /// Segments waiting on the phone (recorded, not yet confirmed by the server)
    @Published private(set) var pendingCount = 0
    /// Short status for the UI, e.g. "Uploading 2 videos" or why it waits
    @Published private(set) var status: String = ""

    /// Base URL and token of the paired server, nil when not paired
    var endpoint: (() -> (base: URL, token: String)?)?

    let queueDirectory: URL
    private static let chunkSize = 4 * 1_048_576            // server accepts up to 8 MB
    private static let hashReadSize = 4 * 1_048_576
    private static let retryInterval: TimeInterval = 60
    private static let requestTimeout: TimeInterval = 60
    private static let maxRestarts = 2
    private static let fileExtension = "mp4"
    private static let nameFormat = "yyyyMMdd-HHmmss"

    private let session: URLSession
    /// Only a trigger to retry when the network changes. Wi-Fi-only is enforced by the session
    /// (`allowsCellularAccess = false`), which also works through a VPN such as WireGuard, where a
    /// Wi-Fi-only path monitor would report "no Wi-Fi".
    private let monitor = NWPathMonitor()
    private var worker: Task<Void, Never>?
    private var retryTimer: Timer?
    private var networkUp = true

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        queueDirectory = support.appendingPathComponent("VideoQueue", isDirectory: true)
        try? FileManager.default.createDirectory(at: queueDirectory, withIntermediateDirectories: true)
        // Keep recordings out of iCloud/iTunes backups – they are large and go to the NAS anyway
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var dir = queueDirectory
        try? dir.setResourceValues(values)

        let config = URLSessionConfiguration.default
        config.allowsCellularAccess = false
        config.timeoutIntervalForRequest = Self.requestTimeout
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)

        monitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.networkUp = ok
                if ok { self.kick() }
                self.refreshStatus()
            }
        }
        monitor.start(queue: DispatchQueue(label: "raybanclaude.video-uploader.path"))
        retryTimer = Timer.scheduledTimer(withTimeInterval: Self.retryInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.kick() }
        }
        refreshStatus()
    }

    /// Recorder finished a segment: move it into the queue under its final name and start uploading.
    func enqueue(_ file: URL, recordedAt: Date) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = Self.nameFormat
        let uploadId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let name = "\(formatter.string(from: recordedAt))_\(uploadId).\(Self.fileExtension)"
        let target = queueDirectory.appendingPathComponent(name)
        do {
            try FileManager.default.moveItem(at: file, to: target)
        } catch {
            print("[Video] Could not queue segment: \(error.localizedDescription)")
        }
        refreshStatus()
        kick()
    }

    /// Start uploading if there is anything to do and no upload is running
    func kick() {
        guard worker == nil, networkUp, endpoint?() != nil, !queuedFiles().isEmpty else { return }
        worker = Task { [weak self] in
            await self?.drain()
            self?.worker = nil
            self?.refreshStatus()
        }
    }

    // MARK: Upload

    private enum UploadOutcome {
        case done
        /// Keep the file and try again later (offline, server error, video not set up)
        case later(String)
    }

    private func drain() async {
        while let file = queuedFiles().first, let target = endpoint?() {
            status = "Uploading \(queuedFiles().count) video(s)"
            switch await upload(file, base: target.base, token: target.token) {
            case .done:
                try? FileManager.default.removeItem(at: file)
                refreshStatus()
            case .later(let reason):
                status = reason
                return
            }
        }
    }

    private func upload(_ file: URL, base: URL, token: String) async -> UploadOutcome {
        let parts = file.deletingPathExtension().lastPathComponent.split(separator: "_")
        guard parts.count == 2 else {
            try? FileManager.default.removeItem(at: file) // not ours
            return .done
        }
        let recordedAt = String(parts[0]), uploadId = String(parts[1])
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue,
              size > 0, let hash = Self.sha256(of: file) else {
            try? FileManager.default.removeItem(at: file) // empty or unreadable segment
            return .done
        }

        var offset = 0
        var restarts = 0
        while true {
            while offset < size {
                guard let chunk = Self.read(file, offset: offset, length: min(Self.chunkSize, size - offset)) else {
                    return .later("Could not read a video file")
                }
                var request = Self.request(base: base, path: "/api/video/chunk", token: token)
                request.setValue(uploadId, forHTTPHeaderField: "X-Upload-Id")
                request.setValue(String(offset), forHTTPHeaderField: "X-Offset")
                request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                guard let reply = await send(request, body: chunk) else { return .later("Waiting for Wi-Fi / server") }
                let (status, body) = reply
                switch status {
                case 200, 409:
                    guard let newSize = body["size"] as? Int else { return .later("Unexpected server answer") }
                    offset = newSize
                case 501:
                    return .later("Video upload is not set up on the server")
                default:
                    return .later(body["error"] as? String ?? "Upload failed (\(status))")
                }
            }

            var finish = Self.request(base: base, path: "/api/video/finish", token: token)
            finish.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let payload = ["upload_id": uploadId, "sha256": hash, "recorded_at": recordedAt]
            guard let json = try? JSONSerialization.data(withJSONObject: payload),
                  let reply = await send(finish, body: json) else { return .later("Waiting for Wi-Fi / server") }
            let (status, body) = reply
            if status == 200, body["sha256"] as? String == hash { return .done }
            // 422: checksum mismatch (server dropped its copy) · 404: partial expired → send again from 0
            guard status == 422 || status == 404, restarts < Self.maxRestarts else {
                return .later(body["error"] as? String ?? "Upload failed (\(status))")
            }
            restarts += 1
            offset = 0
        }
    }

    private func send(_ request: URLRequest, body: Data) async -> (Int, [String: Any])? {
        do {
            let (data, response) = try await session.upload(for: request, from: body)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            return (status, json)
        } catch {
            return nil
        }
    }

    // MARK: Helpers

    private func queuedFiles() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: queueDirectory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == Self.fileExtension }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func refreshStatus() {
        pendingCount = queuedFiles().count
        guard worker == nil else { return }
        if pendingCount == 0 {
            status = ""
        } else if !networkUp || status.isEmpty {
            status = "\(pendingCount) video(s) waiting for Wi-Fi"
        }
    }

    private static func request(base: URL, path: String, token: String) -> URLRequest {
        var request = URLRequest(url: URL(string: path, relativeTo: base)?.absoluteURL ?? base)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private static func read(_ file: URL, offset: Int, length: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        try? handle.seek(toOffset: UInt64(offset))
        return try? handle.read(upToCount: length)
    }

    private static func sha256(of file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try? handle.read(upToCount: hashReadSize), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
