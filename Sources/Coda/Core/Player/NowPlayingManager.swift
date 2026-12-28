import Combine
import Foundation
import MediaPlayer
#if os(iOS)
import CoreImage
import UIKit
#endif

/// System Now Playing integration: media keys, Control Center, lock-screen metadata.
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var artworkTask: Task<Void, Never>?
    private var playbackStateCancellables: Set<AnyCancellable> = []
    private var info: [String: Any] = [:]
    /// Track the current `info` describes, so lyric-line updates can rebuild
    /// the title/subtitle pair without a full metadata refresh.
    private var metadataTrack: Track?
    private var currentLyricLine: String?

    private init() {}

    func attach(to player: PlayerService) {
        self.player = player
        playbackStateCancellables.removeAll()
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote play playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if !player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote pause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote togglePlayPause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            player.togglePlayPause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak player] _ in
            player?.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak player] _ in
            player?.previous()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak player] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            player?.seek(to: event.positionTime)
            return .success
        }

        // Like feedback (Control Center long-press / CarPlay; isActive = hearted)
        center.likeCommand.isEnabled = true
        center.likeCommand.localizedTitle = String(localized: "喜欢")
        center.likeCommand.localizedShortTitle = String(localized: "喜欢")
        center.likeCommand.addTarget { [weak player] _ in
            guard let track = player?.currentTrack else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                await AccountStore.shared.toggleLike(trackID: track.id)
                NowPlayingManager.shared.refreshLikeState()
            }
            return .success
        }

        // NB: we deliberately do NOT register skipForward/skipBackward (±15s).
        // Enabling those commands makes iOS show "back 15s / forward 15s" on the
        // lock screen and Dynamic Island *instead of* previous/next track — a
        // podcast-style layout that's wrong for a music player and hid the
        // skip-track buttons (#83, #87). Previous/next above stay the system
        // media buttons everywhere, including CarPlay.

        // Shuffle / Repeat — backs the shuffle and repeat buttons on the CarPlay Now Playing screen.
        center.changeShuffleModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let wantOn = event.shuffleType != .off
            if player.shuffleEnabled != wantOn { player.toggleShuffle() }
            return .success
        }
        center.changeRepeatModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            // MPRepeatType: .off / .one / .all → RepeatMode: .off / .one / .all
            let target: RepeatMode? = switch event.repeatType {
                case .off:  .off
                case .one:  .one
                case .all:  .all
                default:    nil
            }
            if let target, player.repeatMode != target { player.repeatMode = target }
            return .success
        }

        #if os(macOS)
        // Shuffle is one of the queue orders on macOS (`shuffleEnabled` is
        // derived), so observe the order and map it back to on/off.
        player.$queueOrder
            .map { $0 == .shuffled }
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #else
        player.$shuffleEnabled
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #endif

        player.$repeatMode
            .removeDuplicates()
            .sink { mode in
                center.changeRepeatModeCommand.currentRepeatType = switch mode {
                case .off: .off
                case .one: .one
                case .all: .all
                }
            }
            .store(in: &playbackStateCancellables)

        // Lock-screen lyric title (like NetEase/QQ): the Now Playing title
        // shows the current lyric line and refreshes line by line, with
        // "artist / song" demoted to the subtitle. `activeIndex` only
        // publishes on a line change, so this never churns per frame.
        player.lyricsCursor.$activeIndex
            .removeDuplicates()
            .sink { [weak self, weak player] index in
                guard let self, let player else { return }
                let line = index.flatMap { idx -> String? in
                    let lines = player.lyrics?.synchronizedLines ?? []
                    guard lines.indices.contains(idx) else { return nil }
                    let text = lines[idx].text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return text.isEmpty ? nil : text
                }
                guard line != self.currentLyricLine else { return }
                self.currentLyricLine = line
                self.applyTitleAndSubtitle()
            }
            .store(in: &playbackStateCancellables)
    }

    /// Title = current lyric line, subtitle = "artist / song"; falls back to
    /// the plain song title/artist before the first line, between tracks, or
    /// when the track has no timed lyrics.
    private func applyTitleAndSubtitle() {
        guard let track = metadataTrack, !info.isEmpty else { return }
        if let line = currentLyricLine {
            info[MPMediaItemPropertyTitle] = line
            info[MPMediaItemPropertyArtist] = "\(track.artistNames) / \(track.name)"
        } else {
            info[MPMediaItemPropertyTitle] = track.name
            info[MPMediaItemPropertyArtist] = track.artistNames
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Reflects the current track's hearted state on the like command.
    func refreshLikeState() {
        guard let track = player?.currentTrack else {
            MPRemoteCommandCenter.shared().likeCommand.isActive = false
            return
        }
        MPRemoteCommandCenter.shared().likeCommand.isActive =
            AccountStore.shared.isLiked(track.id)
    }

    func updateMetadata(for track: Track, duration: TimeInterval) {
        if metadataTrack?.id != track.id { currentLyricLine = nil }
        metadataTrack = track
        info = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = .playing
        refreshLikeState()
        // A same-track metadata refresh (quality switch) keeps the lyric line.
        applyTitleAndSubtitle()

        artworkTask?.cancel()
        // 1500px: the lock screen's fullscreen artwork presentation needs
        // high-resolution art to engage and stay sharp across the display
        // width; 1500 is also a served QQ tier (see `qqImageTiers`).
        guard let url = track.album.picUrl?.resizedImageURL(1500) else { return }
        artworkTask = Task { [weak self] in
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled else { return }
                #if os(iOS)
                // Compose the tall immersive canvas off the main actor
                // (full-screen blur is not free), then publish it only if
                // this track is still the one being described.
                let trackID = track.id
                Task.detached(priority: .userInitiated) { [weak self] in
                    let composed = Self.immersiveArtwork(from: image)
                    await MainActor.run { [weak self] in
                        guard let self, self.metadataTrack?.id == trackID else { return }
                        let artwork = MPMediaItemArtwork(boundsSize: composed.size) { _ in composed }
                        self.info[MPMediaItemPropertyArtwork] = artwork
                        MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
                    }
                }
                #else
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self.info[MPMediaItemPropertyArtwork] = artwork
                MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
                #endif
            }
            if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                apply(image)
            }
        }
    }

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
    }

    #if os(iOS)
    /// Tall lock-screen canvas (1290×2796, iPhone Pro Max ratio) so iOS
    /// presents the artwork immersively, edge to edge, instead of as a
    /// square card. The sharp cover spans the full width; above and below
    /// it a blurred, slightly darkened enlargement of the same cover fills
    /// the rest of the screen. The cover's top and bottom edges are
    /// feathered with a gradient mask so they melt into that blur rather
    /// than ending in a hard line. A gentle dark gradient at the very
    /// bottom keeps the system controls legible over bright covers.
    private nonisolated static func immersiveArtwork(from image: UIImage) -> UIImage {
        let canvas = CGSize(width: 1290, height: 2796)
        guard image.size.width > 0, image.size.height > 0,
              let background = blurredExtension(of: image, filling: canvas) else {
            return image
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: canvas, format: format).image { renderer in
            background.draw(in: CGRect(origin: .zero, size: canvas))

            // Sharp cover, full width, centred a touch above middle so the
            // clock above and the controls below sit on the blurred part.
            let coverHeight = canvas.width * image.size.height / image.size.width
            let coverRect = CGRect(
                x: 0,
                y: (canvas.height - coverHeight) / 2 - 140,
                width: canvas.width,
                height: coverHeight
            )
            let context = renderer.cgContext
            context.saveGState()
            if let mask = featherMask(size: coverRect.size) {
                context.clip(to: coverRect, mask: mask)
            }
            image.draw(in: coverRect)
            context.restoreGState()

            // Bottom scrim for control legibility.
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: [
                    UIColor.black.withAlphaComponent(0).cgColor,
                    UIColor.black.withAlphaComponent(0.28).cgColor,
                ] as CFArray,
                locations: [0, 1]
            ) {
                context.saveGState()
                context.clip(to: CGRect(x: 0, y: canvas.height * 0.62,
                                        width: canvas.width, height: canvas.height * 0.38))
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: canvas.height * 0.62),
                    end: CGPoint(x: 0, y: canvas.height),
                    options: []
                )
                context.restoreGState()
            }
        }
    }

    /// The cover enlarged to fill `canvas`, heavily blurred and slightly
    /// darkened/saturated — the extension the sharp cover melts into.
    private nonisolated static func blurredExtension(of image: UIImage, filling canvas: CGSize) -> UIImage? {
        guard let cgImage = image.cgImage else { return nil }
        let source = CIImage(cgImage: cgImage)
        // Overscale a little so the blur never pulls in transparent edges.
        let scale = max(canvas.width / source.extent.width,
                        canvas.height / source.extent.height) * 1.15
        let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let centred = scaled.transformed(by: CGAffineTransform(
            translationX: (canvas.width - scaled.extent.width) / 2 - scaled.extent.origin.x,
            y: (canvas.height - scaled.extent.height) / 2 - scaled.extent.origin.y
        ))
        let blurred = centred
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 70.0])
            .applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 1.25,
                kCIInputBrightnessKey: -0.08,
            ])
            .cropped(to: CGRect(origin: .zero, size: canvas))
        let context = CIContext(options: [.cacheIntermediates: false])
        guard let output = context.createCGImage(blurred, from: blurred.extent) else { return nil }
        return UIImage(cgImage: output)
    }

    /// Alpha mask that is transparent at the top and bottom edges and
    /// opaque through the middle, so the sharp cover feathers into the
    /// blurred extension over ~220px at each end instead of a hard edge.
    private nonisolated static func featherMask(size: CGSize) -> CGImage? {
        let width = max(1, Int(size.width.rounded()))
        let height = max(1, Int(size.height.rounded()))
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let feather = min(220 / size.height, 0.45)
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [
                UIColor.white.withAlphaComponent(0).cgColor,
                UIColor.white.cgColor,
                UIColor.white.cgColor,
                UIColor.white.withAlphaComponent(0).cgColor,
            ] as CFArray,
            locations: [0, feather, 1 - feather, 1]
        ) else { return nil }
        context.drawLinearGradient(
            gradient,
            start: CGPoint(x: 0, y: 0),
            end: CGPoint(x: 0, y: size.height),
            options: []
        )
        return context.makeImage()
    }
    #endif

    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        info = [:]
        metadataTrack = nil
        currentLyricLine = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }
}
