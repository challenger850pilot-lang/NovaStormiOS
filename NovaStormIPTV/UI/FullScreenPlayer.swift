import SwiftUI
import AVKit
import UIKit

/// The standard full-screen iOS video player, presented over whatever is on screen. Its title,
/// scrubber and buttons fade out a few seconds after playback starts and return on a tap, so
/// nothing sits on top of the picture while watching. Movies and episodes resume where they
/// were left.
@MainActor
final class FullScreenPlayer: NSObject, AVPlayerViewControllerDelegate {
    private static var current: FullScreenPlayer?

    private let controller = AVPlayerViewController()
    private let player: AVPlayer
    private var resume: WatchItem?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var watcher: Task<Void, Never>?
    private var finished = false

    /// Open the player. `url` is a gateway stream or a downloaded file's `file://` address.
    static func present(title: String, url: String, resume: WatchItem?) {
        guard current == nil, let host = topViewController() else { return }
        guard let u = URL(string: url) else {
            let alert = UIAlertController(title: "Can't play this", message: "The stream address is not valid.",
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            host.present(alert, animated: true)
            return
        }
        let p = FullScreenPlayer(title: title, url: u, resume: resume)
        current = p
        host.present(p.controller, animated: true) {
            p.player.play()
            p.watchForDismissal(every: 1.0, tries: nil)
        }
    }

    private init(title: String, url: URL, resume: WatchItem?) {
        let item = AVPlayerItem(url: url)
        // Shown by the player next to its controls, and hidden together with them.
        let name = AVMutableMetadataItem()
        name.identifier = .commonIdentifierTitle
        name.value = title as NSString
        name.extendedLanguageTag = "und"
        item.externalMetadata = [name]
        player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = true
        self.resume = resume
        super.init()

        controller.player = player
        controller.delegate = self
        controller.modalPresentationStyle = .fullScreen

        if let r = resume {
            let pos = History.position(kind: r.kind, id: r.id)
            if pos > 15_000 { player.seek(to: CMTime(value: pos, timescale: 1000)) }
            // Save progress every 5 s so the position survives the app being closed.
            timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 5, preferredTimescale: 1), queue: .main) { [weak self] _ in
                Task { @MainActor in self?.save() }
            }
        }
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            guard observed.status == .failed else { return }
            let reason = observed.error?.localizedDescription ?? "The stream could not be opened."
            Task { @MainActor in self?.showFailure(reason) }
        }
    }

    // MARK: - Closing

    /// The player stays up while Picture in Picture runs, so closing it is always the user's tap.
    nonisolated func playerViewControllerShouldAutomaticallyDismissAtPictureInPictureStart(
        _ playerViewController: AVPlayerViewController) -> Bool {
        false
    }

    nonisolated func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
        // The close animation has begun: check often so sound stops as soon as it is gone.
        Task { @MainActor in self.watchForDismissal(every: 0.1, tries: 50) }
    }

    /// Ends playback once the player is no longer on screen. A slow check runs for as long as it
    /// is presented; a fast one takes over while it is being closed.
    private func watchForDismissal(every seconds: Double, tries: Int?) {
        watcher?.cancel()
        watcher = Task { @MainActor [weak self] in
            var left = tries
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                guard let self, !self.finished else { return }
                if self.controller.presentingViewController == nil && !self.controller.isBeingPresented {
                    self.finish()
                    return
                }
                if let n = left {
                    if n <= 1 {
                        // The close was cancelled (a swipe that sprang back): go back to the slow check.
                        self.watchForDismissal(every: 1.0, tries: nil)
                        return
                    }
                    left = n - 1
                }
            }
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        watcher?.cancel()
        save()
        if let o = timeObserver { player.removeTimeObserver(o) }
        timeObserver = nil
        statusObservation?.invalidate()
        statusObservation = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        controller.player = nil
        if FullScreenPlayer.current === self { FullScreenPlayer.current = nil }
    }

    // MARK: - Progress and errors

    private func save() {
        guard var r = resume, let item = player.currentItem else { return }
        let dur = item.duration
        guard dur.isNumeric, dur.seconds.isFinite, dur.seconds > 0 else { return }
        r.positionMs = Int64(player.currentTime().seconds * 1000)
        r.durationMs = Int64(dur.seconds * 1000)
        r.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
        History.record(r)
    }

    private func showFailure(_ reason: String) {
        guard !finished, let overlay = controller.contentOverlayView else { return }
        let label = UILabel()
        label.text = "Can't play this.\n\(reason)"
        label.textColor = .white
        label.numberOfLines = 0
        label.textAlignment = .center
        label.font = .preferredFont(forTextStyle: .body)
        label.translatesAutoresizingMaskIntoConstraints = false
        overlay.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: overlay.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: overlay.leadingAnchor, constant: 32),
            label.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -32),
        ])
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        var top = (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}

/// A button that opens the full-screen player. Use it wherever something is played.
struct PlayLink<Label: View>: View {
    let title: String
    let url: String
    let resume: WatchItem?
    @ViewBuilder var label: () -> Label

    var body: some View {
        Button {
            FullScreenPlayer.present(title: title, url: url, resume: resume)
        } label: {
            label().contentShape(Rectangle())
        }
    }
}
