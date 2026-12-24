import SwiftUI

struct RootView: View {
    @EnvironmentObject private var session: Session

    var body: some View {
        Group {
            if case .ready(let catalog) = session.state {
                TabView {
                    LiveView(catalog: catalog)
                        .tabItem { Label("Live TV", systemImage: "tv") }
                    MoviesView(catalog: catalog)
                        .tabItem { Label("Movies", systemImage: "film") }
                    SeriesView(catalog: catalog)
                        .tabItem { Label("Series", systemImage: "play.rectangle.on.rectangle") }
                    SearchView(catalog: catalog)
                        .tabItem { Label("Search", systemImage: "magnifyingglass") }
                    RadioView()
                        .tabItem { Label("Radio", systemImage: "dot.radiowaves.left.and.right") }
                    AdultView(catalog: catalog)
                        .tabItem { Label("Adult", systemImage: "lock.shield") }
                    VersionView()
                        .tabItem { Label("Version", systemImage: "info.circle") }
                }
            } else {
                GatewayWaitView()
            }
        }
        .task {
            if case .connecting = session.state { await session.connect() }
        }
    }
}

/// Shown until the gateway answers, and when it cannot be reached (on a plane, for example).
/// Saved movies do not need the gateway, so they can be opened from here.
private struct GatewayWaitView: View {
    @EnvironmentObject private var session: Session
    @ObservedObject private var downloads = Downloads.shared

    private var saved: Int { downloads.items.values.filter { $0.status == .done }.count }

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Text("NovaStorm IPTV").font(.title.bold())
                if case .failed(let message) = session.state {
                    Text(message).multilineTextAlignment(.center).foregroundStyle(Theme.muted)
                    Button("Try again") { Task { await session.connect() } }
                        .buttonStyle(.borderedProminent)
                } else {
                    ProgressView().tint(Theme.accent)
                    Text("Connecting to your gateway…").foregroundStyle(Theme.muted)
                }
                if !downloads.items.isEmpty {
                    NavigationLink {
                        DownloadsView()
                    } label: {
                        Label(saved == 1 ? "Watch your download" : "Watch your downloads (\(saved))",
                              systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(.bordered)
                    .padding(.top, 8)
                }
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .screenBackground()
        }
    }
}
