import Foundation
import Combine

enum DownloadStatus: String, Codable { case preparing, downloading, done, failed }

/// A movie or episode saved (or being saved) to the device for offline play.
struct DownloadItem: Identifiable, Codable, Hashable {
    let id: String          // movie streamId as text; "e<episodeId>" for an episode
    var title: String
    var poster: String
    var container: String
    var url: String         // the gateway address the file was last requested from
    var fileName: String    // file under the downloads dir
    var status: DownloadStatus
    var bytes: Int64
    var total: Int64
    var message: String = ""   // shown on .failed (e.g. out of space)
    var kind: String?          // "movie" | "series", as the gateway names it
    var ref: String?           // "<streamId>.<container>", as the gateway names it
    var prep: Int?             // percent of the copy the gateway has made so far

    var percent: Int { total > 0 ? Int(min(100, max(0, bytes * 100 / total))) : 0 }
    var inFlight: Bool { status == .preparing || status == .downloading }
    /// The id this title is known by in Continue Watching.
    var historyId: String { kind == "series" && id.hasPrefix("e") ? String(id.dropFirst()) : id }
}

/**
 * Downloads for offline play.
 *
 * An iPhone cannot play most of the catalogue as it is stored (MKV), so every download goes
 * through the gateway: it builds one iPhone-ready MP4 of the title ("preparing"), and this
 * class then fetches that file ("downloading"). The fetch runs in a *background* URLSession,
 * which iOS keeps going while the app is in the background or suspended, and which resumes
 * after a dropped connection. A small JSON registry lists the downloads so they survive
 * restarts and can be played with no network at all.
 */
@MainActor
final class Downloads: NSObject, ObservableObject {
    static let shared = Downloads()

    /// Keyed by download id. Views observe this.
    @Published private(set) var items: [String: DownloadItem] = [:]

    /// Handed over by the app delegate when iOS wakes the app for finished background transfers.
    var backgroundCompletion: (() -> Void)?

    private var client: XtreamClient?
    private var tasks: [String: URLSessionDownloadTask] = [:]   // id -> live transfer
    private var pollers: [String: Task<Void, Never>] = [:]      // id -> "preparing" progress loop
    private var attempts: [String: Int] = [:]                   // consecutive retries without progress
    private var lastBytes: [String: Int64] = [:]
    private var adopted = false

    private static let sessionId = "com.novastorm.iptv.downloads"
    /// Give up only after this many retries make NO new bytes.
    private static let maxStalls = 8
    /// Keep this much headroom so a download never fills the device.
    private static let margin: Int64 = 600 * 1024 * 1024
    /// How long the gateway may hold a request open while it is still making the file.
    private static let holdSeconds = 240

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.background(withIdentifier: Downloads.sessionId)
        cfg.sessionSendsLaunchEvents = true
        cfg.isDiscretionary = false
        cfg.allowsCellularAccess = true
        cfg.timeoutIntervalForRequest = 600
        cfg.timeoutIntervalForResource = 24 * 60 * 60
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    private override init() {
        super.init()
        load()
        _ = session   // reconnect to transfers iOS kept running while the app was closed
    }

    // MARK: - Storage

    nonisolated static func downloadsDir() -> URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private static func registryURL() -> URL {
        downloadsDir().appendingPathComponent("registry.json")
    }

    nonisolated static func availableBytes() -> Int64 {
        let v = try? downloadsDir().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage ?? Int64.max
    }

    private nonisolated static func fileSize(_ url: URL) -> Int64 {
        let n = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber
        return n?.int64Value ?? 0
    }

    private static func gb(_ bytes: Int64) -> String {
        String(format: "%.1f GB", Double(bytes) / 1_000_000_000.0)
    }

    // MARK: - Registry

    private func load() {
        guard let data = try? Data(contentsOf: Self.registryURL()),
              let list = try? JSONDecoder().decode([DownloadItem].self, from: data) else { return }
        for var d in list {
            // Left unfinished by an older version of the app, which could not resume.
            if d.inFlight && (d.kind == nil || d.ref == nil) {
                d.status = .failed
                d.message = "Interrupted. Open the title and download it again."
            }
            items[d.id] = d
        }
    }

    private func persist() {
        let list = Array(items.values)
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: Self.registryURL(), options: .atomic)
    }

    // MARK: - Queries

    func localURL(_ id: String) -> URL? {
        guard let it = items[id], it.status == .done else { return nil }
        let f = Self.downloadsDir().appendingPathComponent(it.fileName)
        return (FileManager.default.fileExists(atPath: f.path) && Self.fileSize(f) > 0) ? f : nil
    }

    func isDownloaded(_ id: String) -> Bool { localURL(id) != nil }

    // MARK: - Gateway connection

    /// Called once the app has reached the gateway. Picks up transfers iOS kept alive, and
    /// continues anything that was still in progress.
    func attach(_ c: XtreamClient) {
        client = c
        if adopted {
            continuePending()
            return
        }
        adopted = true
        session.getAllTasks { [weak self] all in
            let live = all.compactMap { $0 as? URLSessionDownloadTask }
            Task { @MainActor in self?.adopt(live) }
        }
    }

    private func adopt(_ live: [URLSessionDownloadTask]) {
        for t in live {
            guard let id = t.taskDescription, let it = items[id], it.inFlight, tasks[id] == nil,
                  t.state == .running || t.state == .suspended else {
                t.cancel()
                continue
            }
            tasks[id] = t
        }
        continuePending()
    }

    private func continuePending() {
        for (id, it) in items where it.inFlight && pollers[id] == nil {
            if it.status == .preparing {
                watchPreparing(id, startJob: tasks[id] == nil)
            } else if tasks[id] == nil {
                begin(id)   // its transfer is gone (the app was force-quit): fetch it again
            }
        }
    }

    // MARK: - Start / retry

    /// Save a title for offline play. No-op if it is already saved or on its way.
    func start(id: String, title: String, poster: String, kind: String, ref: String) {
        if let it = items[id], it.inFlight { return }
        if isDownloaded(id) { return }
        items[id] = DownloadItem(id: id, title: title, poster: poster, container: "mp4", url: "",
                                 fileName: "\(id).mp4", status: .preparing, bytes: 0, total: 0,
                                 message: "", kind: kind, ref: ref, prep: 0)
        persist()
        begin(id)
    }

    /// Try a failed download again.
    func retry(_ id: String) {
        guard let it = items[id], it.status == .failed else { return }
        begin(id)
    }

    private func begin(_ id: String) {
        guard var it = items[id] else { return }
        guard it.kind != nil, it.ref != nil else {
            fail(id, "Open the title and download it again.")
            return
        }
        guard client != nil else {
            fail(id, "Not connected to your gateway. Connect, then retry.")
            return
        }
        it.status = .preparing
        it.message = ""
        it.bytes = 0
        it.prep = 0
        it.fileName = "\(id).mp4"
        items[id] = it
        attempts[id] = 0
        lastBytes[id] = 0
        persist()
        watchPreparing(id, startJob: true)
    }

    private struct Prep {
        var state: String
        var percent: Int
        var size: Int64
        var message: String
    }

    private nonisolated static func fetchPrep(_ url: String) async -> Prep? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = 15
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("NovaStorm IPTV iOS", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return Prep(state: obj["state"] as? String ?? "",
                    percent: (obj["percent"] as? NSNumber)?.intValue ?? 0,
                    size: (obj["size"] as? NSNumber)?.int64Value ?? 0,
                    message: obj["message"] as? String ?? "")
    }

    /// While the gateway makes the file: show its progress, and keep one background request
    /// waiting for the file so the transfer begins by itself even if the app is not open.
    private func watchPreparing(_ id: String, startJob: Bool) {
        pollers[id]?.cancel()
        pollers[id] = Task { @MainActor [weak self] in
            var first = startJob
            var misses = 0
            var launched = false   // later attempts belong to the retry logic, with its back-off
            while !Task.isCancelled {
                guard let self, let c = self.client, let it = self.items[id], it.status == .preparing,
                      let kind = it.kind, let ref = it.ref else { return }
                let st = await Downloads.fetchPrep(c.offlineStatusUrl(kind: kind, streamRef: ref, start: first))
                if Task.isCancelled { return }
                guard var cur = self.items[id], cur.status == .preparing else { return }
                if let st {
                    misses = 0
                    if st.state == "error" {
                        self.stopTransfer(id)
                        self.fail(id, st.message.isEmpty ? "The gateway couldn't prepare this title." : st.message)
                        return
                    } else if st.state == "none" {
                        first = true   // the gateway restarted and forgot it: ask again
                    } else {
                        first = false
                        cur.prep = st.percent
                        if st.size > 0 { cur.total = st.size }
                        let free = Downloads.availableBytes()
                        if st.size > 0 && st.size + Downloads.margin > free {
                            self.items[id] = cur
                            self.stopTransfer(id)
                            Downloads.send("DELETE", c.offlineDeleteUrl(kind: kind, streamRef: ref))
                            self.fail(id, "Not enough space on this device: needs \(Downloads.gb(st.size)), only \(Downloads.gb(free)) free.")
                            return
                        }
                        if !launched, self.tasks[id] == nil,
                           let u = URL(string: c.offlineFileUrl(kind: kind, streamRef: ref, wait: Downloads.holdSeconds)) {
                            launched = true
                            cur.url = u.absoluteString
                            self.items[id] = cur
                            self.persist()
                            self.launch(id: id, url: u, resume: nil)
                        } else {
                            self.items[id] = cur
                        }
                        if st.state == "ready" { return }   // the waiting request now receives the file
                    }
                } else {
                    misses += 1
                    if misses >= 40 {
                        self.stopTransfer(id)
                        self.fail(id, "Can't reach your gateway. Check Wi-Fi or the tunnel, then retry.")
                        return
                    }
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    private func launch(id: String, url: URL?, resume: Data?) {
        let task: URLSessionDownloadTask
        if let rd = resume {
            task = session.downloadTask(withResumeData: rd)
        } else if let u = url {
            var req = URLRequest(url: u)
            req.setValue("NovaStorm IPTV iOS", forHTTPHeaderField: "User-Agent")
            task = session.downloadTask(with: req)
        } else {
            fail(id, "Download failed. Retry.")
            return
        }
        task.taskDescription = id
        tasks[id] = task
        task.resume()
    }

    private func stopTransfer(_ id: String) {
        if let t = tasks.removeValue(forKey: id) { t.cancel() }
    }

    private nonisolated static func send(_ method: String, _ url: String) {
        guard let u = URL(string: url) else { return }
        var req = URLRequest(url: u)
        req.httpMethod = method
        req.timeoutInterval = 15
        URLSession.shared.dataTask(with: req).resume()
    }

    // MARK: - Cancel / delete

    /// Remove a download (stops it if it is running) and delete its file.
    func delete(_ id: String) {
        pollers.removeValue(forKey: id)?.cancel()
        let it = items.removeValue(forKey: id)
        stopTransfer(id)
        if let it {
            try? FileManager.default.removeItem(at: Self.downloadsDir().appendingPathComponent(it.fileName))
            // Still being made on the gateway: tell it to stop, so the provider line is free again.
            if it.status == .preparing, let c = client, let kind = it.kind, let ref = it.ref {
                Self.send("DELETE", c.offlineDeleteUrl(kind: kind, streamRef: ref))
            }
        }
        attempts[id] = nil
        lastBytes[id] = nil
        persist()
    }

    // MARK: - Delegate hand-offs (main actor)

    private func fail(_ id: String, _ message: String) {
        pollers.removeValue(forKey: id)?.cancel()
        guard var d = items[id] else { return }
        d.status = .failed
        d.message = message
        items[id] = d
        persist()
    }

    /// True when `taskId` is the transfer we are waiting on for `id` (or we have lost track of
    /// it because the app was relaunched), and the download is still wanted.
    private func isCurrent(_ id: String, _ taskId: Int) -> Bool {
        if let live = tasks[id], live.taskIdentifier != taskId { return false }
        return items[id]?.inFlight ?? false
    }

    fileprivate func onProgress(id: String, taskId: Int, written: Int64, total: Int64) {
        guard isCurrent(id, taskId), var d = items[id] else { return }
        let before = d.percent
        let wasPreparing = d.status == .preparing
        d.bytes = written
        if total > 0 { d.total = total }
        d.status = .downloading
        if written > (lastBytes[id] ?? 0) { attempts[id] = 0; lastBytes[id] = written }
        if wasPreparing {
            pollers.removeValue(forKey: id)?.cancel()
            items[id] = d
            persist()
        } else if d.percent != before {
            items[id] = d   // publish once per percent, not once per network packet
        }
    }

    fileprivate func onFinishOK(id: String, bytes: Int64) {
        pollers.removeValue(forKey: id)?.cancel()
        tasks.removeValue(forKey: id)
        attempts[id] = nil
        lastBytes[id] = nil
        guard var d = items[id] else {
            // Deleted while the last bytes arrived: do not keep the file.
            try? FileManager.default.removeItem(at: Self.downloadsDir().appendingPathComponent("\(id).mp4"))
            return
        }
        d.bytes = bytes
        d.total = bytes
        d.status = .done
        d.message = ""
        d.container = "mp4"
        d.fileName = "\(id).mp4"
        items[id] = d
        persist()
    }

    /// The gateway answered with something other than the file.
    fileprivate func onHTTPStatus(id: String, taskId: Int, code: Int, body: String, url: URL?) {
        guard isCurrent(id, taskId) else { return }
        tasks.removeValue(forKey: id)
        if code == 503, let u = url {
            // Still being made: put the next waiting request in place.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, self.tasks[id] == nil, self.items[id]?.inFlight == true else { return }
                self.launch(id: id, url: u, resume: nil)
            }
            return
        }
        var reason = "The gateway couldn't provide this title (error \(code))."
        if let data = body.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let detail = obj["detail"] as? String, !detail.isEmpty {
            reason = detail
        }
        fail(id, reason)
    }

    /// The transfer broke off (connection lost, gateway restarted, ...).
    fileprivate func onBroken(id: String, taskId: Int, error: NSError, resume: Data?, url: URL?) {
        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return }
        guard isCurrent(id, taskId) else { return }
        tasks.removeValue(forKey: id)
        let n = (attempts[id] ?? 0) + 1
        attempts[id] = n
        if n > Self.maxStalls {
            let outOfSpace = Self.availableBytes() < Self.margin ||
                error.localizedDescription.localizedCaseInsensitiveContains("space")
            fail(id, outOfSpace
                 ? "Ran out of space. Free up storage or delete other downloads, then retry."
                 : "Download failed (error \(error.code)). Check your connection and retry.")
            return
        }
        // Back off, then continue where it stopped if iOS kept the part already received.
        let delay = Double(min(5, max(1, n)))
        let fallback = url ?? URL(string: items[id]?.url ?? "")
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, self.tasks[id] == nil, self.items[id]?.inFlight == true else { return }
            self.launch(id: id, url: fallback, resume: resume)
        }
    }

    fileprivate func onBackgroundEventsDelivered() {
        // Leave a moment for a follow-up request to be started before iOS suspends the app again.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            let done = self?.backgroundCompletion
            self?.backgroundCompletion = nil
            done?()
        }
    }
}

// MARK: - URLSessionDownloadDelegate

extension Downloads: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        // An error reply ("still preparing") also has a small body: that is not progress.
        guard let id = downloadTask.taskDescription,
              let code = (downloadTask.response as? HTTPURLResponse)?.statusCode,
              code == 200 || code == 206 else { return }
        let tid = downloadTask.taskIdentifier
        Task { @MainActor [weak self] in
            self?.onProgress(id: id, taskId: tid, written: totalBytesWritten, total: totalBytesExpectedToWrite)
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        guard let id = downloadTask.taskDescription else { return }
        let tid = downloadTask.taskIdentifier
        let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        let fm = FileManager.default
        guard code == 200 || code == 206 else {
            let data = (try? Data(contentsOf: location)) ?? Data()
            let body = String(data: data.prefix(800), encoding: .utf8) ?? ""
            let url = downloadTask.originalRequest?.url
            Task { @MainActor [weak self] in
                self?.onHTTPStatus(id: id, taskId: tid, code: code, body: body, url: url)
            }
            return
        }
        // The temp file is removed once this returns, so move it into place right here.
        let dst = Downloads.downloadsDir().appendingPathComponent("\(id).mp4")
        try? fm.removeItem(at: dst)
        do { try fm.moveItem(at: location, to: dst) }
        catch { try? fm.copyItem(at: location, to: dst) }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var d = dst
        try? d.setResourceValues(values)
        let size = Downloads.fileSize(dst)
        Task { @MainActor [weak self] in self?.onFinishOK(id: id, bytes: size) }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Success and HTTP error replies were already handled in didFinishDownloadingTo.
        guard let failure = error, let id = task.taskDescription else { return }
        let err = failure as NSError
        let tid = task.taskIdentifier
        let resume = err.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let url = task.originalRequest?.url
        Task { @MainActor [weak self] in
            self?.onBroken(id: id, taskId: tid, error: err, resume: resume, url: url)
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor [weak self] in self?.onBackgroundEventsDelivered() }
    }
}
