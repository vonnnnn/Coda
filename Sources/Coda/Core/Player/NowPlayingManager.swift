import Combine
import Foundation
import MediaPlayer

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
    /// Track whose immersive vertical artwork is already published, so a
    /// late square-cover load cannot overwrite it back to card style.
    private var verticalArtworkTrackID: Int?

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
        verticalArtworkTrackID = nil
        artworkTask = Task { [weak self] in
            // Square 1500px cover first, so the lock screen is never blank
            // and stays correct if the cover service is unreachable.
            let applySquare: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled, self.metadataTrack?.id == track.id,
                      self.verticalArtworkTrackID != track.id else { return }
                self.publishArtwork(image)
            }
            #if os(iOS)
            // Immersive cover synthesized server-side (cover-color gradient
            // extension, NetEase style): the phone only downloads finished
            // assets, no local synthesis. On iOS 26 the 3:4 animated artwork
            // (preview + looping MP4) is what makes the lock screen go
            // full-screen; a static portrait JPEG only renders as a card.
            // Older systems keep the static portrait still.
            let coverSource = track.album.picUrl?.resizedImageURL(1200)
            let verticalURL = coverSource.flatMap { Self.coverServiceURL(for: $0) }
            let useAnimated = Self.animatedArtworkSupported
            let verticalTask = useAnimated ? nil
                : Task { await Self.fetchVerticalArtwork(verticalURL) }
            #endif
            var squareImage: PlatformImage?
            if let url = track.album.picUrl?.resizedImageURL(1500),
               let image = await ImageCache.shared.image(for: url, onCachedImage: applySquare) {
                squareImage = image
                applySquare(image)
            }
            #if os(macOS)
            _ = squareImage
            #endif
            #if os(iOS)
            if useAnimated, let coverSource, let squareImage,
               !Task.isCancelled, self?.metadataTrack?.id == track.id,
               await self?.publishAnimatedArtwork(for: track, coverSource: coverSource,
                                                  square: squareImage) == true {
                return
            }
            var verticalImage = await verticalTask?.value ?? nil
            if verticalImage == nil, let verticalURL, let squareImage,
               !Task.isCancelled, self?.metadataTrack?.id == track.id {
                // Cache miss on the service: upload the square cover we
                // already have, it synthesizes + caches the portrait and
                // returns it. Later plays hit the GET cache directly.
                verticalImage = await Self.uploadSquareCover(squareImage, to: verticalURL)
            }
            if let image = verticalImage {
                guard let self, !Task.isCancelled, self.metadataTrack?.id == track.id else { return }
                self.verticalArtworkTrackID = track.id
                self.publishArtwork(image)
                PlaybackDiagnostics.note(
                    "锁屏封面：服务器竖版已发布 \(Int(image.size.width))x\(Int(image.size.height))")
            } else if verticalURL != nil, self?.metadataTrack?.id == track.id {
                PlaybackDiagnostics.note("锁屏封面：服务器竖版失败，回退方形")
            }
            #endif
        }
    }

    private func publishArtwork(_ image: PlatformImage) {
        info[MPMediaItemPropertyArtwork] =
            MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    #if os(iOS)
    /// Cover-service endpoint that turns a square cover URL into the
    /// immersive portrait lock-screen image. Nil for non-http(s) covers.
    private static func coverServiceURL(for cover: URL, path: String = "/cover") -> URL? {
        let source = cover.imageSourceURL
        guard let scheme = source.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "opengym.vonnnnn.workers.dev"
        components.path = path
        components.queryItems = [URLQueryItem(name: "url", value: source.absoluteString)]
        return components.url
    }

    /// iOS 26 full-screen lock-screen artwork needs the animated variant;
    /// query the system for the keys it actually uses on this device.
    private static var animatedArtworkSupported: Bool {
        guard #available(iOS 26.0, *) else { return false }
        return MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
            .contains(MPNowPlayingInfoProperty3x4AnimatedArtwork)
    }

    /// Publishes 3:4 animated artwork: server-synthesized preview image
    /// (fetched up front so the handler can answer synchronously) plus a
    /// looping MP4 the system requests on demand. The video handler
    /// downloads to a local file (remote URLs are not supported), POSTing
    /// the square cover on a service cache miss. Returns false when the
    /// preview cannot be obtained, so the caller falls back to the still.
    private func publishAnimatedArtwork(for track: Track, coverSource: URL,
                                        square: PlatformImage) async -> Bool {
        guard #available(iOS 26.0, *),
              let previewURL = Self.coverServiceURL(for: coverSource, path: "/cover/preview"),
              let videoURL = Self.coverServiceURL(for: coverSource, path: "/cover/video"),
              let squareJPEG = square.jpegData(compressionQuality: 0.85)
        else { return false }
        guard let previewData = await Self.fetchCoverAsset(previewURL, squareJPEG: squareJPEG),
              let preview = PlatformImage(data: previewData),
              preview.size.height > preview.size.width,
              metadataTrack?.id == track.id
        else {
            PlaybackDiagnostics.note("锁屏封面：动态预览失败，回退竖版")
            return false
        }
        let artworkID = coverSource.imageSourceURL.absoluteString
        let destination = Self.animatedArtworkFileURL(for: artworkID)
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: artworkID,
            previewImageRequestHandler: { _ in preview },
            videoAssetFileURLRequestHandler: { _ in
                await Self.fetchAnimatedVideo(videoURL, squareJPEG: squareJPEG,
                                              destination: destination)
            })
        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = artwork
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        PlaybackDiagnostics.note("锁屏封面：动态封面已发布")
        return true
    }

    /// GET a cover-service asset; on cache miss (404) POST the square cover
    /// so the service synthesizes, caches, and returns the asset.
    private static func fetchCoverAsset(_ url: URL, squareJPEG: Data) async -> Data? {
        if let (body, response) = try? await URLSession.shared.data(from: url),
           (response as? HTTPURLResponse)?.statusCode == 200, !body.isEmpty {
            return body
        }
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.httpMethod = "POST"
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        guard let (body, response) = try? await URLSession.shared.upload(for: request, from: squareJPEG),
              (response as? HTTPURLResponse)?.statusCode == 200, !body.isEmpty
        else { return nil }
        return body
    }

    private static func animatedArtworkFileURL(for artworkID: String) -> URL {
        // Stable FNV-1a name so repeat plays reuse the downloaded MP4.
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in artworkID.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("animated-artwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(String(hash, radix: 16) + ".mp4")
    }

    private static func fetchAnimatedVideo(_ url: URL, squareJPEG: Data,
                                           destination: URL) async -> URL? {
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        guard let data = await fetchCoverAsset(url, squareJPEG: squareJPEG),
              (try? data.write(to: destination, options: .atomic)) != nil
        else {
            PlaybackDiagnostics.note("锁屏封面：动态视频下载失败")
            return nil
        }
        PlaybackDiagnostics.note("锁屏封面：动态视频已下载 \(data.count / 1024)KB")
        return destination
    }

    /// Downloads the synthesized portrait cover through the shared image
    /// cache (disk-cached, so repeat plays are instant). Only a genuinely
    /// portrait image is accepted; anything else falls back to square.
    private static func fetchVerticalArtwork(_ url: URL?) async -> PlatformImage? {
        guard let url, let image = await ImageCache.shared.image(for: url),
              image.size.height > image.size.width * 1.5 else { return nil }
        return image
    }

    /// Cache-miss fill: POST the square cover bytes to the service, which
    /// synthesizes the immersive portrait, caches it under the cover URL,
    /// and returns the JPEG. The server cannot fetch covers itself (no
    /// unauthenticated egress from the VM), so the phone supplies the image
    /// it already downloaded.
    private static func uploadSquareCover(_ square: PlatformImage, to url: URL) async -> PlatformImage? {
        guard let data = square.jpegData(compressionQuality: 0.85) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        guard let (body, response) = try? await URLSession.shared.upload(for: request, from: data),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let image = PlatformImage(data: body),
              image.size.height > image.size.width * 1.5 else { return nil }
        return image
    }
    #endif

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
    }

    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        info = [:]
        metadataTrack = nil
        currentLyricLine = nil
        verticalArtworkTrackID = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }
}
