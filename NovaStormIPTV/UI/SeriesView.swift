import SwiftUI

struct SeriesView: View {
    let catalog: Catalog
    @State private var countries: [VodCountry] = []
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if let e = error {
                    ErrorRetry(message: e) { Task { await load() } }
                } else if countries.isEmpty {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(countries) { country in
                        NavigationLink {
                            VodCategoryListView(catalog: catalog, country: country, kind: .series)
                        } label: {
                            CountryRow(country: country)
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Series")
            .screenBackground()
        }
        .task { await load() }
    }

    private func load() async {
        error = nil
        do {
            try await catalog.loadSeriesCategories()
            countries = catalog.seriesCategories.groupByCountry()
        } catch {
            self.error = "Couldn't load series: \(error.localizedDescription)"
        }
    }
}

struct SeriesGridView: View {
    let catalog: Catalog
    let category: Category
    let title: String
    @State private var items: [Series] = []
    @State private var error: String?

    var body: some View {
        ScrollView {
            if let e = error {
                ErrorRetry(message: e) { Task { await load() } }
            } else if items.isEmpty {
                ProgressView().padding(40)
            } else {
                PosterGrid(items: items,
                           title: { stripVodCode($0.name) },
                           poster: { $0.poster },
                           badge: { vodLangCode($0.name) }) { s in
                    SeriesDetailView(catalog: catalog, series: s)
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .screenBackground()
        .task { await load() }
    }

    private func load() async {
        error = nil
        do {
            items = try await catalog.seriesList(category.id)
        } catch {
            self.error = "Couldn't load \(title): \(error.localizedDescription)"
        }
    }
}

struct SeriesDetailView: View {
    let catalog: Catalog
    let series: Series
    @State private var seasons: [Int: [Episode]] = [:]
    @State private var season: Int = 0
    @State private var error: String?

    private var title: String { stripVodCode(series.name) }
    private var seasonNumbers: [Int] { seasons.keys.sorted() }
    private var episodes: [Episode] { seasons[season] ?? [] }

    var body: some View {
        List {
            if !series.plot.isBlank {
                Text(series.plot).font(.body).foregroundStyle(Theme.muted)
            }
            if seasonNumbers.count > 1 {
                Picker("Season", selection: $season) {
                    ForEach(seasonNumbers, id: \.self) { n in
                        Text("Season \(n)").tag(n)
                    }
                }
                .pickerStyle(.menu)
            }
            if let e = error {
                ErrorRetry(message: e) { Task { await load() } }
            } else if seasons.isEmpty {
                ProgressView()
            } else {
                ForEach(episodes) { ep in
                    EpisodeRow(catalog: catalog, series: series, episode: ep, title: title)
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .screenBackground()
        .task { await load() }
    }

    private func load() async {
        error = nil
        do {
            seasons = try await catalog.episodes(series.seriesId)
            season = seasonNumbers.first ?? 0
        } catch {
            self.error = "Couldn't load episodes: \(error.localizedDescription)"
        }
    }
}

/// One episode: tap the row to play it (from the device when it has been saved, else from the
/// gateway); the button on the right saves it for offline play.
struct EpisodeRow: View {
    let catalog: Catalog
    let series: Series
    let episode: Episode
    let title: String
    @ObservedObject private var downloads = Downloads.shared

    private var downloadId: String { "e\(episode.id)" }
    private var playTitle: String { "\(title) · S\(episode.season)E\(episode.episodeNum)" }
    private var poster: String { episode.icon.ifBlank(series.poster) }

    var body: some View {
        let url = downloads.localURL(downloadId)?.absoluteString ?? catalog.client.playbackUrl(episode: episode)
        let item = WatchItem(kind: "episode", id: episode.id, title: episode.title,
                             poster: poster, container: episode.container,
                             url: url, positionMs: 0, durationMs: 0, updatedAt: 0)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                PlayLink(title: playTitle, url: url, resume: item) {
                    HStack {
                        Text("E\(episode.episodeNum)")
                            .foregroundStyle(Theme.accent)
                            .frame(width: 44, alignment: .leading)
                        Text(episode.title).lineLimit(2)
                        Spacer(minLength: 0)
                    }
                }
                .buttonStyle(.plain)
                DownloadControl(id: downloadId, title: playTitle, poster: poster, kind: "series",
                                ref: "\(episode.id).\(episode.container.ifBlank("mp4"))")
            }
            DownloadStatusLine(id: downloadId)
        }
    }
}
