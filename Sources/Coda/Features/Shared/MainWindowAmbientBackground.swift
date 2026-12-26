import SwiftUI

/// Apple Music-style ambient backdrop: the current album artwork, enlarged
/// and heavily blurred, washes over the whole interface so every page takes
/// on the playing song's colours. A light/dark wash keeps text readable in
/// both schemes, and track changes crossfade instead of snapping. Layered
/// above opaque system surfaces at low opacity; never intercepts touches.
struct MainWindowAmbientBackground: View {
    let colors: ArtworkColors
    let intensity: Double
    var artwork: PlatformImage? = nil
    var trackID: Int? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var isDark: Bool { colorScheme == .dark }

    /// How strongly the blurred artwork shows through. Light mode gets a
    /// paler wash (preview v3: light frosted cover), dark mode a deeper one.
    private var artworkOpacity: Double {
        (isDark ? 0.42 : 0.34) * intensity
    }

    private var washOpacity: Double {
        isDark ? 0.35 : 0.35
    }

    private var gradientOpacity: Double {
        MainWindowAmbientOpacity.gradient(isDark: isDark, intensity: intensity)
    }

    private var glowOpacity: Double {
        MainWindowAmbientOpacity.glow(isDark: isDark, intensity: intensity)
    }

    var body: some View {
        ZStack {
            if let artwork, !reduceTransparency {
                blurredArtwork(artwork)
                    .id(trackID)
                    .transition(.opacity)
            }

            // Readability wash between the artwork and the interface.
            (isDark ? Color.black : Color.white)
                .opacity(artwork == nil || reduceTransparency ? 0 : washOpacity)

            LinearGradient(
                colors: [colors.primary, colors.secondary],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .opacity(gradientOpacity)

            RadialGradient(
                colors: [colors.primary.opacity(glowOpacity), .clear],
                center: .topTrailing,
                startRadius: 0,
                endRadius: 680
            )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(
            Platform.isReduceMotionEnabled ? nil : .easeInOut(duration: 0.8),
            value: trackID
        )
        .animation(
            Platform.isReduceMotionEnabled ? nil : .easeInOut(duration: 0.6),
            value: colors
        )
        .animation(
            Platform.isReduceMotionEnabled ? nil : .easeInOut(duration: 0.6),
            value: intensity
        )
    }

    private func blurredArtwork(_ artwork: PlatformImage) -> some View {
        GeometryReader { proxy in
            Image(platformImage: artwork)
                .resizable()
                .scaledToFill()
                // Overscan so the blur's soft edges never reveal the page
                // behind at the screen borders.
                .frame(width: proxy.size.width * 1.4, height: proxy.size.height * 1.4)
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                .blur(radius: 60)
                .saturation(1.25)
                .opacity(artworkOpacity)
                // Rasterize once: a full-screen blur must not re-render on
                // every scroll frame.
                .drawingGroup()
        }
    }
}

enum MainWindowAmbientOpacity {
    static func gradient(isDark: Bool, intensity: Double) -> Double {
        (isDark ? 0.14 : 0.08) * intensity
    }

    static func glow(isDark: Bool, intensity: Double) -> Double {
        (isDark ? 0.18 : 0.12) * intensity
    }
}
