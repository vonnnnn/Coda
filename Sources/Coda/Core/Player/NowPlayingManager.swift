import Combine
import Foundation
import MediaPlayer

/// System Now Playing integration: media keys, Control Center, lock-screen metadata.
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var artworkTask: Task<Void, Never>?
    /// Warms preview+video files for the current and next tracks so a
    /// track change publishes animated artwork from local cache instantly.
    private var artworkWarmTask: Task<Void, Never>?
    /// In-flight animated-video downloads keyed by artwork ID, so the
    /// system handler and the warmer share one download/synthesis.
    private var videoFetchTasks: [String: Task<URL?, Never>] = [:]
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
                self.refreshLyricLine(lyrics: player.lyrics, index: index)
            }
            .store(in: &playbackStateCancellables)

        // Lyrics can arrive, reload, or switch source while `activeIndex`
        // stays the same number; the index publisher above then never
        // fires and the lock screen / Dynamic Island keep the plain song
        // title (coda20 "锁屏好像没有歌词"). Recompute from the incoming
        // lyrics value (@Published delivers before the store, so use the
        // argument, not `player.lyrics`).
        player.$lyrics
            .sink { [weak self, weak player] lyrics in
                guard let self, let player else { return }
                self.refreshLyricLine(lyrics: lyrics,
                                      index: player.lyricsCursor.activeIndex)
            }
            .store(in: &playbackStateCancellables)
    }

    private func refreshLyricLine(lyrics: ParsedLyrics?, index: Int?) {
        let line = index.flatMap { idx -> String? in
            let lines = lyrics?.synchronizedLines ?? []
            guard lines.indices.contains(idx) else { return nil }
            let text = lines[idx].text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        guard line != currentLyricLine else { return }
        currentLyricLine = line
        PlaybackDiagnostics.note(
            "锁屏歌词：\(line == nil ? "无当前行，回退歌名" : "已更新当前行")")
        applyTitleAndSubtitle()
    }

    /// Title = current lyric line, subtitle = "artist / song"; falls back to
    /// the plain song title/artist before the first line, between tracks, or
    /// when the track has no timed lyrics.
    /// Stamps the lyric-line title/subtitle into `info` without publishing.
    /// Every publish path (artwork, animated artwork, elapsed updates)
    /// calls this first, so a metadata/artwork refresh can never leave
    /// the plain song title on the lock screen or Dynamic Island while a
    /// lyric line is active.
    private func stampTitleAndSubtitle() {
        guard let track = metadataTrack, !info.isEmpty else { return }
        if let line = currentLyricLine {
            info[MPMediaItemPropertyTitle] = line
            info[MPMediaItemPropertyArtist] = "\(track.artistNames) / \(track.name)"
        } else {
            info[MPMediaItemPropertyTitle] = track.name
            info[MPMediaItemPropertyArtist] = track.artistNames
        }
    }

    private func applyTitleAndSubtitle() {
        stampTitleAndSubtitle()
        guard !info.isEmpty else { return }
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
        // A same-track metadata refresh (quality switch) keeps the lyric
        // line; recompute anyway in case it was cleared by an earlier
        // metadata update while the cursor index never changed.
        if let player {
            refreshLyricLine(lyrics: player.lyrics,
                             index: player.lyricsCursor.activeIndex)
        }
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
            // Square download runs concurrently with the animated publish:
            // a locally cached or server-cached preview needs no square at
            // all, so the lock screen goes full-screen without waiting for
            // the 1500px cover. The square is only awaited on a preview
            // cache miss (it is the upload payload for synthesis).
            let squareTask = Task<PlatformImage?, Never> {
                guard let url = track.album.picUrl?.resizedImageURL(1500),
                      let image = await ImageCache.shared.image(for: url, onCachedImage: applySquare)
                else { return nil }
                applySquare(image)
                return image
            }
            #if os(iOS)
            if useAnimated, let coverSource,
               !Task.isCancelled, self?.metadataTrack?.id == track.id,
               await self?.publishAnimatedArtwork(for: track, coverSource: coverSource,
                                                  squareTask: squareTask) == true {
                self?.warmUpcomingArtwork(currentCover: coverSource)
                return
            }
            #endif
            let squareImage = await squareTask.value
            #if os(macOS)
            _ = squareImage
            #endif
            #if os(iOS)
            // Animated artwork is supported but publishing failed even
            // after retries: keep the square cover. Publishing the static
            // portrait here is what left the lock screen as a big card
            // that never went full-screen (coda19); a square card at
            // least matches the fallback the system expects.
            if useAnimated { return }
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
        stampTitleAndSubtitle()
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
    /// (answered synchronously from local cache when warmed) plus a looping
    /// MP4 the system requests on demand. Preview resolution order: local
    /// file → server GET cache → POST square for synthesis (only then is
    /// the square download awaited). Returns false when the preview cannot
    /// be obtained, so the caller falls back to the still.
    private func publishAnimatedArtwork(for track: Track, coverSource: URL,
                                        squareTask: Task<PlatformImage?, Never>) async -> Bool {
        guard #available(iOS 26.0, *),
              let previewURL = Self.coverServiceURL(for: coverSource, path: "/cover/preview"),
              Self.coverServiceURL(for: coverSource, path: "/cover/video") != nil
        else { return false }
        let artworkID = Self.artworkID(for: coverSource)
        // Start the MP4 download/synthesis now, in parallel with preview
        // resolution. Publishing waits for it below: a handler that
        // answers late (or nil once) leaves the lock screen on the card
        // instead of full-screen, and the system does not retry for the
        // same artworkID. The square cover shows meanwhile.
        let videoTask = Task { [weak self] in
            await self?.animatedVideoFile(coverSource: coverSource, squareTask: squareTask)
        }
        // Preview resolution with retries: a single timed-out POST (the
        // service was busy encoding 60fps videos) used to fail the whole
        // publish and fall back to the static portrait card (coda19).
        var previewData = Self.cachedPreviewData(for: artworkID)
        for attempt in 0..<4 {
            if previewData != nil { break }
            if Task.isCancelled || metadataTrack?.id != track.id { return false }
            if attempt > 0 { try? await Task.sleep(for: .seconds(2 * attempt)) }
            previewData = await Self.getCoverAsset(previewURL)
            if previewData == nil, let square = await squareTask.value,
               let squareJPEG = square.jpegData(compressionQuality: 0.8) {
                previewData = await Self.postCoverAsset(previewURL, squareJPEG: squareJPEG)
            }
            if let previewData { Self.storePreviewData(previewData, for: artworkID) }
        }
        guard let previewData, let preview = PlatformImage(data: previewData),
              preview.size.height > preview.size.width,
              metadataTrack?.id == track.id
        else {
            PlaybackDiagnostics.note("锁屏封面：动态预览失败，保留方形")
            return false
        }
        // Wait until the MP4 is a local file before publishing, so the
        // system handler answers instantly with a valid file. Prefetched
        // tracks are already local and publish with no wait.
        let videoFile = await videoTask.value
        guard metadataTrack?.id == track.id, !Task.isCancelled else { return false }
        PlaybackDiagnostics.note(
            "锁屏封面：动态视频\(videoFile == nil ? "未就绪仍发布" : "已就绪，发布")")
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: artworkID,
            previewImageRequestHandler: { size in
                PlaybackDiagnostics.note(
                    "锁屏封面：系统请求动态预览 \(Int(size.width))x\(Int(size.height))")
                return preview
            },
            videoAssetFileURLRequestHandler: { [weak self] size in
                PlaybackDiagnostics.note(
                    "锁屏封面：系统请求动态视频 \(Int(size.width))x\(Int(size.height))")
                guard let self else { return nil }
                let file = await self.animatedVideoFile(coverSource: coverSource,
                                                        squareTask: squareTask)
                PlaybackDiagnostics.note(
                    "锁屏封面：动态视频\(file == nil ? "返回空" : "已返回本地文件")")
                return file
            })
        // Static artwork stays the square cover (Apple: animated artwork
        // extends the static artwork); the 3:4 preview is only for the
        // animated variant. A late square-cover load must not overwrite
        // this publish.
        verticalArtworkTrackID = track.id
        if let square = await squareTask.value {
            info[MPMediaItemPropertyArtwork] =
                MPMediaItemArtwork(boundsSize: square.size) { _ in square }
        } else {
            info[MPMediaItemPropertyArtwork] =
                MPMediaItemArtwork(boundsSize: preview.size) { _ in preview }
        }
        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = artwork
        stampTitleAndSubtitle()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        PlaybackDiagnostics.note("锁屏封面：动态封面已发布")
        return true
    }

    /// Local MP4 for a cover, downloading/synthesizing once (shared between
    /// the system handler and the warmer via `videoFetchTasks`). A server
    /// GET hit needs no square; the square is only awaited for the POST
    /// synthesis upload on a full cache miss.
    private func animatedVideoFile(coverSource: URL,
                                   squareTask: Task<PlatformImage?, Never>?) async -> URL? {
        let artworkID = Self.artworkID(for: coverSource)
        let destination = Self.animatedArtworkFileURL(for: artworkID, ext: "mp4")
        if FileManager.default.fileExists(atPath: destination.path) { return destination }
        if let existing = videoFetchTasks[artworkID] { return await existing.value }
        guard let videoURL = Self.coverServiceURL(for: coverSource, path: "/cover/video")
        else { return nil }
        let task = Task<URL?, Never> {
            var data = await Self.getCoverAsset(videoURL)
            if data == nil {
                var squareJPEG: Data?
                if let squareTask, let square = await squareTask.value {
                    squareJPEG = square.jpegData(compressionQuality: 0.8)
                } else if let image = await ImageCache.shared.image(for: coverSource) {
                    squareJPEG = image.jpegData(compressionQuality: 0.8)
                }
                if let squareJPEG {
                    data = await Self.postCoverAsset(videoURL, squareJPEG: squareJPEG)
                }
            }
            if data == nil {
                // Never answer the system handler with a quick nil if a
                // background synthesis is about to land; one delayed retry.
                try? await Task.sleep(for: .seconds(2))
                data = await Self.getCoverAsset(videoURL)
            }
            guard let data, (try? data.write(to: destination, options: .atomic)) != nil
            else {
                PlaybackDiagnostics.note("锁屏封面：动态视频下载失败")
                return nil
            }
            PlaybackDiagnostics.note("锁屏封面：动态视频已下载 \(data.count / 1024)KB")
            return destination
        }
        videoFetchTasks[artworkID] = task
        let result = await task.value
        videoFetchTasks[artworkID] = nil
        return result
    }

    /// After publishing the current track: warm its MP4 immediately (don't
    /// wait for the system to ask), then prefetch preview+MP4 for the next
    /// three distinct covers so skipping publishes from local cache with no
    /// network/synthesis wait. Sequential and low priority to stay clear
    /// of stream resolution.
    private func warmUpcomingArtwork(currentCover: URL) {
        guard #available(iOS 26.0, *), Self.animatedArtworkSupported else { return }
        artworkWarmTask?.cancel()
        var seen: Set<String> = [currentCover.imageSourceURL.absoluteString]
        var upcoming: [URL] = []
        for track in player?.upcomingTracks ?? [] {
            guard upcoming.count < 3,
                  let cover = track.album.picUrl?.resizedImageURL(1200),
                  seen.insert(cover.imageSourceURL.absoluteString).inserted
            else { continue }
            upcoming.append(cover)
        }
        artworkWarmTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            _ = await self.animatedVideoFile(coverSource: currentCover, squareTask: nil)
            for cover in upcoming {
                if Task.isCancelled { return }
                await self.prefetchArtwork(coverSource: cover)
            }
        }
    }

    /// Downloads preview + MP4 for one upcoming cover into local cache.
    private func prefetchArtwork(coverSource: URL) async {
        let artworkID = Self.artworkID(for: coverSource)
        let videoFile = Self.animatedArtworkFileURL(for: artworkID, ext: "mp4")
        let previewCached = Self.cachedPreviewData(for: artworkID) != nil
        let videoCached = FileManager.default.fileExists(atPath: videoFile.path)
        if previewCached && videoCached { return }
        guard let previewURL = Self.coverServiceURL(for: coverSource, path: "/cover/preview")
        else { return }
        if !previewCached {
            var data = await Self.getCoverAsset(previewURL)
            if data == nil, let square = await ImageCache.shared.image(for: coverSource),
               let squareJPEG = square.jpegData(compressionQuality: 0.8) {
                // POST also makes the service pre-generate the MP4.
                data = await Self.postCoverAsset(previewURL, squareJPEG: squareJPEG)
            }
            if let data { Self.storePreviewData(data, for: artworkID) }
        }
        if !Task.isCancelled {
            _ = await animatedVideoFile(coverSource: coverSource, squareTask: nil)
            PlaybackDiagnostics.note("锁屏封面：下一首动态封面已预取")
        }
    }

    /// GET a cover-service asset (server cache hit only).
    private static func getCoverAsset(_ url: URL) async -> Data? {
        guard let (body, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200, !body.isEmpty
        else { return nil }
        return body
    }

    /// POST the square cover so the service synthesizes, caches, and
    /// returns the asset.
    private static func postCoverAsset(_ url: URL, squareJPEG: Data) async -> Data? {
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.httpMethod = "POST"
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        guard let (body, response) = try? await URLSession.shared.upload(for: request, from: squareJPEG),
              (response as? HTTPURLResponse)?.statusCode == 200, !body.isEmpty
        else { return nil }
        return body
    }

    /// Animated-artwork identity. The v6 prefix is the synthesis version
    /// (average-color gradient, 60fps bt709 video, publish-after-local);
    /// Apple requires the ID to change whenever the preview/video assets
    /// change, or the system keeps the old ones (including a cached
    /// failure that left the lock screen as a card).
    private static func artworkID(for coverSource: URL) -> String {
        "v6:" + coverSource.imageSourceURL.absoluteString
    }

    private static func animatedArtworkFileURL(for artworkID: String, ext: String) -> URL {
        // Stable FNV-1a name so repeat plays reuse downloaded assets.
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in artworkID.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("animated-artwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(String(hash, radix: 16) + "." + ext)
    }

    private static func cachedPreviewData(for artworkID: String) -> Data? {
        let file = animatedArtworkFileURL(for: artworkID, ext: "jpg")
        guard let data = try? Data(contentsOf: file), !data.isEmpty else { return nil }
        return data
    }

    private static func storePreviewData(_ data: Data, for artworkID: String) {
        let file = animatedArtworkFileURL(for: artworkID, ext: "jpg")
        try? data.write(to: file, options: .atomic)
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
        stampTitleAndSubtitle()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
    }

    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        artworkWarmTask?.cancel()
        artworkWarmTask = nil
        info = [:]
        metadataTrack = nil
        currentLyricLine = nil
        verticalArtworkTrackID = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }
}
