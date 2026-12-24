import SwiftUI

/// The save-for-offline button shown next to Play on a movie and on each episode. It reflects
/// the live state of the download for `id` and lets the user start, stop or delete it.
struct DownloadControl: View {
    let id: String
    let title: String
    let poster: String
    let kind: String        // "movie" | "series"
    let ref: String         // "<streamId>.<container>"
    @ObservedObject private var downloads = Downloads.shared
    @State private var confirmDelete = false
    @State private var confirmStop = false

    var body: some View {
        let item = downloads.items[id]
        Group {
            switch item?.status {
            case .some(.done):
                Button(role: .destructive) { confirmDelete = true } label: {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .frame(width: 52, height: 48)
                }
                .buttonStyle(.bordered)
                .tint(.green)
                .accessibilityLabel("Delete download")
                .confirmationDialog("Delete this download?", isPresented: $confirmDelete, titleVisibility: .visible) {
                    Button("Delete download", role: .destructive) { downloads.delete(id) }
                    Button("Cancel", role: .cancel) {}
                }
            case .some(.preparing), .some(.downloading):
                Button { confirmStop = true } label: {
                    ZStack {
                        if item?.status == .downloading {
                            CircularProgress(fraction: Double(item?.percent ?? 0) / 100)
                            Text("\(item?.percent ?? 0)%").font(.system(size: 11, weight: .bold))
                        } else {
                            ProgressView()
                        }
                    }
                    .frame(width: 52, height: 48)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Stop download")
                .confirmationDialog("Stop this download?", isPresented: $confirmStop, titleVisibility: .visible) {
                    Button("Stop download", role: .destructive) { downloads.delete(id) }
                    Button("Keep downloading", role: .cancel) {}
                }
            case .some(.failed):
                Button { downloads.retry(id) } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.title2).frame(width: 52, height: 48)
                }
                .buttonStyle(.bordered)
                .tint(.orange)
                .accessibilityLabel("Retry download")
            default:
                Button {
                    downloads.start(id: id, title: title, poster: poster, kind: kind, ref: ref)
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.title2).frame(width: 52, height: 48)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Download")
            }
        }
    }
}

/// One line that says in words what the download for `id` is doing. Empty when there is none.
struct DownloadStatusLine: View {
    let id: String
    @ObservedObject private var downloads = Downloads.shared

    var body: some View {
        if let d = downloads.items[id] {
            switch d.status {
            case .preparing:
                Text("Getting it ready on your gateway… \(d.prep ?? 0)%")
                    .font(.footnote).foregroundStyle(Theme.muted)
            case .downloading:
                Text("Saving to this device… \(d.percent)%\(sizeSuffix(d.total)). It keeps going if you switch apps.")
                    .font(.footnote).foregroundStyle(Theme.muted)
            case .done:
                Text("Saved on this device. Plays without internet.")
                    .font(.footnote).foregroundStyle(.green)
            case .failed:
                Text(d.message.isBlank ? "Download failed. Tap the orange button to retry." : d.message)
                    .font(.footnote).foregroundStyle(.orange)
            }
        }
    }

    private func sizeSuffix(_ total: Int64) -> String {
        total > 0 ? " of " + ByteCountFormatter.string(fromByteCount: total, countStyle: .file) : ""
    }
}

/// A thin ring that fills clockwise with `fraction` (0…1).
struct CircularProgress: View {
    let fraction: Double
    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.2), lineWidth: 3)
            Circle()
                .trim(from: 0, to: max(0.02, min(1, fraction)))
                .stroke(Theme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 30, height: 30)
    }
}

/// The list of saved (and in-progress) movies and episodes. Plays the local file, so it works
/// with no network.
struct DownloadsView: View {
    @ObservedObject private var downloads = Downloads.shared

    private var sorted: [DownloadItem] {
        downloads.items.values.sorted {
            if rank($0.status) != rank($1.status) { return rank($0.status) < rank($1.status) }
            return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
    }

    // In progress first, then saved, then failed.
    private func rank(_ s: DownloadStatus) -> Int {
        switch s {
        case .preparing, .downloading: return 0
        case .done: return 1
        case .failed: return 2
        }
    }

    var body: some View {
        Group {
            if downloads.items.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "arrow.down.circle").font(.system(size: 48)).foregroundStyle(Theme.muted)
                    Text("No downloads yet").font(.headline)
                    Text("Tap the download button on any movie or episode to save it here for offline play.")
                        .font(.subheadline).foregroundStyle(Theme.muted)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(32)
            } else {
                List {
                    ForEach(sorted) { item in
                        DownloadRow(item: item)
                            .listRowBackground(Color.clear)
                    }
                    .onDelete { idx in
                        idx.map { sorted[$0].id }.forEach { downloads.delete($0) }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .navigationTitle("Downloads")
        .navigationBarTitleDisplayMode(.inline)
        .screenBackground()
    }
}

private struct DownloadRow: View {
    let item: DownloadItem
    @ObservedObject private var downloads = Downloads.shared

    private var playUrl: String { downloads.localURL(item.id)?.absoluteString ?? "" }

    private var resume: WatchItem {
        WatchItem(kind: item.kind == "series" ? "episode" : "movie", id: item.historyId,
                  title: item.title, poster: item.poster, container: item.container,
                  url: playUrl, positionMs: 0, durationMs: 0, updatedAt: 0)
    }

    var body: some View {
        HStack(spacing: 12) {
            Color.black.opacity(0.25)
                .frame(width: 46, height: 66)
                .overlay {
                    if let u = URL(string: item.poster), !item.poster.isBlank {
                        AsyncImage(url: u) { p in
                            if let img = p.image { img.resizable().scaledToFill() } else { Color.clear }
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).lineLimit(2)
                switch item.status {
                case .done:
                    Label(sizeText, systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(.green)
                case .preparing:
                    ProgressView(value: Double(item.prep ?? 0), total: 100).tint(Theme.muted)
                    Text("Getting it ready on your gateway  ·  \(item.prep ?? 0)%")
                        .font(.caption).foregroundStyle(Theme.muted)
                case .downloading:
                    ProgressView(value: Double(item.percent), total: 100).tint(Theme.accent)
                    Text("Saving  ·  \(item.percent)%  ·  \(sizeText)").font(.caption).foregroundStyle(Theme.muted)
                case .failed:
                    Text(item.message.isBlank ? "Failed. Tap retry." : item.message)
                        .font(.caption).foregroundStyle(.orange).lineLimit(3)
                }
            }
            Spacer()

            if item.status == .done {
                PlayLink(title: item.title, url: playUrl, resume: resume) {
                    Image(systemName: "play.circle.fill").font(.title).foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play download")
            } else if item.status == .failed {
                Button { downloads.retry(item.id) } label: {
                    Image(systemName: "arrow.clockwise.circle.fill").font(.title).foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Retry download")
            }
        }
        .padding(.vertical, 4)
    }

    private var sizeText: String {
        let bytes = item.status == .downloading ? item.bytes : item.total
        if bytes <= 0 { return "" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
