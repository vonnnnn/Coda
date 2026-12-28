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
    /// Monotonic token so rapid track switches never stack up several
    /// immersive-canvas compositions at once (memory spike / jetsam).
    private var artworkGeneration = 0
    /// Borrowed NetEase vertical-cover URL per track id; a stored nil is a
    /// remembered miss, so a track with no NetEase match is searched once
    /// per session, not on every metadata refresh.
    private var borrowedCoverCache: [Int: URL?] = [:]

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
        artworkTask = Task { [weak self] in
            #if os(iOS)
            // Square cover first, immediately and small: the lock screen
            // has art right away, and nothing tall is decoded or composed
            // during the track-start resolve storm. Playing a Qishui
            // track （老街） restarted the app ~1.7s in on 0.1.15–0.1.17,
            // exactly when borrowing/composing raced source resolution;
            // the immersive upgrade now waits that storm out (below)
            // and only then replaces the square art.
            if let squareURL = track.album.picUrl?.resizedImageURL(600),
               let square = await ImageCache.shared.image(for: squareURL) {
                guard let self, !Task.isCancelled, self.metadataTrack?.id == track.id else { return }
                let artwork = MPMediaItemArtwork(boundsSize: square.size) { _ in square }
                self.info[MPMediaItemPropertyArtwork] = artwork
                MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
                RunLog.info(.app, "锁屏封面：方形已发布 \(Int(square.size.width))x\(Int(square.size.height))")
            }
            // Let playback resolution settle before any tall-cover work.
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled, self.metadataTrack?.id == track.id else { return }
            // Like the NetEase app: prefer a tall cover cropped by
            // NetEase's image CDN (its own track's cover, or the same
            // recording borrowed from NetEase for other platforms).
            // Only when no tall cover is available do we compose the
            // immersive canvas on-device from the square cover.
            RunLog.info(.app, "锁屏封面：开始借图/合成")
            if let borrowed = await self.borrowedVerticalCover(for: track),
               let image = await ImageCache.shared.image(for: borrowed),
               image.size.height > image.size.width * 1.5 {
                guard !Task.isCancelled, self.metadataTrack?.id == track.id else { return }
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self.info[MPMediaItemPropertyArtwork] = artwork
                MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
                RunLog.info(.app, "锁屏封面：借图已发布 \(Int(image.size.width))x\(Int(image.size.height))")
                return
            }
            guard !Task.isCancelled else { return }
            #endif
            // 900px source for the composed canvas (645 wide): decoding
            // 1500px just to shrink it was pure memory spike.
            guard let url = track.album.picUrl?.resizedImageURL(900) else { return }
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled else { return }
                #if os(iOS)
                // Compose the tall immersive canvas off the main actor
                // (full-screen blur is not free), then publish it only if
                // this track is still the one being described.
                let trackID = track.id
                self.artworkGeneration += 1
                let generation = self.artworkGeneration
                Task.detached(priority: .utility) { [weak self] in
                    // A newer track superseded this one before composition
                    // even started: skip the expensive work entirely.
                    let stillCurrent = await MainActor.run { [weak self] in
                        self?.artworkGeneration == generation
                    }
                    guard stillCurrent else { return }
                    let composed = autoreleasepool { Self.immersiveArtwork(from: image) }
                    await MainActor.run { [weak self] in
                        guard let self, self.metadataTrack?.id == trackID else { return }
                        let artwork = MPMediaItemArtwork(boundsSize: composed.size) { _ in composed }
                        self.info[MPMediaItemPropertyArtwork] = artwork
                        MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
                        RunLog.info(.app, "锁屏封面：合成已发布 \(Int(composed.size.width))x\(Int(composed.size.height))")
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

    #if os(iOS)
    /// Tall lock-screen cover served by NetEase's CDN: the track's own
    /// cover for NetEase tracks, otherwise the same recording found by
    /// searching the NetEase plugin with title + artist and matched by
    /// metadata (the lyrics matcher's ranking, so a different recording
    /// of the same title does not lend its cover). Nil when NetEase has
    /// no match or its plugin cannot search — the caller then composes
    /// the canvas locally.
    private func borrowedVerticalCover(for track: Track) async -> URL? {
        if track.provider == .netease {
            return track.album.picUrl?.neteaseVerticalCoverURL()
        }
        if let cached = borrowedCoverCache[track.id] { return cached }
        var borrowed: URL?
        if PluginManager.shared.canSearchSongs(provider: .netease) {
            let cleaned = RecordingTitle.searchKeyword(for: track)
            let keyword = cleaned.isEmpty
                ? ([track.name] + track.artists.prefix(1).map(\.name)).joined(separator: " ")
                : cleaned
            if let songs = try? await PluginManager.shared.searchSongs(
                provider: .netease, keyword: keyword, limit: 15) {
                let matches = await AlternativeLyricsAPI.rankedHits(songs, track: track) { song in
                    let artists = song.artists
                        .components(separatedBy: " / ")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    return (
                        song.name,
                        artists.isEmpty ? [song.artists] : artists,
                        song.album.isEmpty ? nil : song.album,
                        song.duration > 0 ? song.duration : nil
                    )
                }
                borrowed = matches.lazy
                    .compactMap { $0.coverURL?.absoluteString.neteaseVerticalCoverURL() }
                    .first
            }
        }
        borrowedCoverCache[track.id] = borrowed
        return borrowed
    }
    #endif

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
    }

    #if os(iOS)
    /// Tall lock-screen canvas (645×1398, iPhone Pro Max ratio) so iOS
    /// presents the artwork immersively, edge to edge, instead of as a
    /// square card. The sharp cover spans the full width; above and below
    /// it a blurred, slightly darkened enlargement of the same cover fills
    /// the rest of the screen. The cover's top and bottom edges are
    /// feathered with a gradient mask so they melt into that blur rather
    /// than ending in a hard line. A gentle dark gradient at the very
    /// bottom keeps the system controls legible over bright covers.
    private nonisolated static func immersiveArtwork(from image: UIImage) -> UIImage {
        // Half the Pro Max pixel size: same ratio (what triggers the
        // immersive presentation), ~75% less bitmap memory than
        // 1290×2796. Even 860×1864 raced track-start resolution and
        // the app restarted playing Qishui tracks (0.1.15–0.1.17), so
        // composition is also delayed until playback settles.
        let canvas = CGSize(width: 645, height: 1398)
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
                y: (canvas.height - coverHeight) / 2 - 70,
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
        // Blur a thumbnail, not the full cover: at radius ~28 on a
        // 288×624 image the result is indistinguishable once stretched
        // over the canvas, but the intermediate bitmaps are ~30× smaller
        // than blurring the 1500px cover scaled past canvas height.
        let thumb = CGSize(width: 288, height: 624)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let filled = UIGraphicsImageRenderer(size: thumb, format: format).image { _ in
            // Aspect-fill, overscaled a little so the blur never pulls
            // transparent edges in.
            let scale = max(thumb.width / image.size.width,
                            thumb.height / image.size.height) * 1.15
            let size = CGSize(width: image.size.width * scale,
                              height: image.size.height * scale)
            image.draw(in: CGRect(x: (thumb.width - size.width) / 2,
                                  y: (thumb.height - size.height) / 2,
                                  width: size.width, height: size.height))
        }
        guard let cgImage = filled.cgImage else { return nil }
        let blurred = CIImage(cgImage: cgImage)
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 28.0])
            .applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 1.25,
                kCIInputBrightnessKey: -0.08,
            ])
            .cropped(to: CGRect(origin: .zero, size: thumb))
        let context = CIContext(options: [.cacheIntermediates: false])
        guard let output = context.createCGImage(blurred, from: blurred.extent) else { return nil }
        return UIImage(cgImage: output)
    }

    /// Alpha mask that is transparent at the top and bottom edges and
    /// opaque through the middle, so the sharp cover feathers into the
    /// blurred extension over ~110px at each end instead of a hard edge.
    private nonisolated static func featherMask(size: CGSize) -> CGImage? {
        // The gradient only varies vertically; a 1px-wide mask stretched
        // by clip(to:mask:) is identical and ~860× smaller.
        let width = 1
        let height = max(1, Int(size.height.rounded()))
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let feather = min(110 / size.height, 0.45)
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
