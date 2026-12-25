import SwiftUI
import UIKit

// MARK: - Mornye iOS Material Music Player (1-to-1 Parity)

struct MusicPlayerView: View {
    var onMinimize: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var dragOffset: CGFloat = 0

    private func minimize() {
        controller.isExpanded = false
        if let onMinimize {
            onMinimize()
        } else {
            dismiss()
        }
    }
    @ObservedObject private var controller = MediaController.shared
    @ObservedObject private var themeStore = ThemeStore.shared

    @State private var showLyrics = false
    @State private var showQueue = false
    @State private var fullBleedArt = true
    @State private var scrubValue: Double = 0
    @State private var isScrubbing = false
    @State private var selectedLyricIndex = 0

    private var displayTitle: String {
        let raw = controller.title.isEmpty ? (controller.currentItem?.title ?? "Now Playing") : controller.title
        return (raw as NSString).deletingPathExtension
    }

    private var displayArtist: String {
        controller.artist.isEmpty ? "Router Library" : controller.artist
    }

    private var currentLyricOption: MediaSubtitleOption? {
        guard let list = controller.currentItem?.lyrics, !list.isEmpty else { return nil }
        let idx = min(max(0, selectedLyricIndex), list.count - 1)
        return list[idx]
    }

    @State private var cachedAccent: Color?
    @State private var cachedDarkSurface: Color?

    private var tonalAccent: Color {
        cachedAccent ?? themeStore.current.accent
    }

    private var darkSurface: Color {
        cachedDarkSurface ?? Color(hex: 0x0B0D18)
    }

    private func updateArtworkColors(_ image: UIImage?) {
        guard let image else {
            cachedAccent = nil
            cachedDarkSurface = nil
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let avg = image.averageColor
            let dark = image.darkDominantColor
            DispatchQueue.main.async {
                guard controller.artwork === image else { return }
                cachedAccent = avg.map { Color(uiColor: $0) }
                cachedDarkSurface = dark.map { Color(uiColor: $0) }
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            let safeTop = geo.safeAreaInsets.top
            let safeBottom = geo.safeAreaInsets.bottom

            ZStack {
                // Edge-to-edge Mornye Material Player Backdrop
                MaterialPlayerBackdrop(
                    artwork: controller.artwork,
                    darkSurface: darkSurface,
                    accent: tonalAccent,
                    fullBleed: fullBleedArt && !showLyrics,
                    blurredForLyrics: showLyrics,
                    screenSize: geo.size
                )
                .drawingGroup()
                .ignoresSafeArea()

                VStack(spacing: 0) {
                    if showLyrics {
                        // Immersive Lyrics Header (Mornye PlayerCompactBar)
                        PlayerCompactBar(
                            artwork: controller.artwork,
                            title: displayTitle,
                            artist: displayArtist,
                            isPlaying: controller.isPlaying,
                            accent: tonalAccent,
                            onTogglePlay: {
                                Theme.haptic(.light)
                                controller.toggle()
                            },
                            onCloseLyrics: {
                                withAnimation(.spring(response: 0.36, dampingFraction: 0.85)) {
                                    showLyrics = false
                                }
                            }
                        )
                        .padding(.top, max(safeTop, 16) + 4)
                        .padding(.horizontal, 16)

                        // Word-by-word Synced Lyrics
                        SyncedLyricsView(option: currentLyricOption)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))

                        // Compact Seek + Footer under Lyrics
                        VStack(spacing: 12) {
                            ExpressiveSeekTrack(
                                current: isScrubbing ? scrubValue : controller.current,
                                duration: controller.duration,
                                isPlaying: controller.isPlaying,
                                accent: tonalAccent,
                                onScrubChange: { val in
                                    isScrubbing = true
                                    scrubValue = val
                                },
                                onScrubCommit: { val in
                                    controller.seek(to: val)
                                    isScrubbing = false
                                }
                            )
                            .padding(.horizontal, 24)

                            mornyeFooterRow
                                .padding(.horizontal, 20)
                        }
                        .padding(.top, 6)
                        .padding(.bottom, max(safeBottom, 16) + 8)
                        .background(
                            LinearGradient(
                                colors: [.clear, darkSurface.opacity(0.92), darkSurface],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .ignoresSafeArea(edges: .bottom)
                        )
                    } else {
                        // Main Mornye Material Player Layout
                        topBar
                            .padding(.top, max(safeTop, 16) + 4)
                            .padding(.horizontal, 18)

                        if fullBleedArt {
                            Spacer(minLength: geo.size.height * 0.30)
                        } else {
                            Spacer(minLength: 10)
                            mornyeArtworkCard(size: min(geo.size.width - 56, geo.size.height * 0.37))
                            Spacer(minLength: 12)
                        }

                        // Track Metadata + Format Pill + Lyric Preview
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .center, spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(displayTitle)
                                        .font(.system(size: 23, weight: .bold, design: .rounded))
                                        .foregroundColor(.white)
                                        .lineLimit(1)
                                    Text(displayArtist)
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundColor(.white.opacity(0.72))
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 8)

                                // Audio Format Badge
                                HStack(spacing: 4) {
                                    if controller.isLosslessAudio {
                                        Image(systemName: "waveform")
                                            .font(.system(size: 10, weight: .bold))
                                    }
                                    Text(controller.audioFormatLabel)
                                        .font(.system(size: 11, weight: .bold, design: .rounded))
                                }
                                .foregroundColor(tonalAccent)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(tonalAccent.opacity(0.18), in: Capsule())
                                .overlay(Capsule().strokeBorder(tonalAccent.opacity(0.32), lineWidth: 0.8))
                            }

                            // Mornye PlayerLyricPreview Strip
                            if currentLyricOption != nil {
                                PlayerLyricPreviewView(option: currentLyricOption) {
                                    Theme.haptic(.light)
                                    withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                                        showLyrics = true
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 24)
                        .padding(.bottom, 14)

                        // Material 3 Expressive Wavy Seek Bar
                        ExpressiveSeekTrack(
                            current: isScrubbing ? scrubValue : controller.current,
                            duration: controller.duration,
                            isPlaying: controller.isPlaying,
                            accent: tonalAccent,
                            onScrubChange: { val in
                                isScrubbing = true
                                scrubValue = val
                            },
                            onScrubCommit: { val in
                                controller.seek(to: val)
                                isScrubbing = false
                            }
                        )
                        .padding(.horizontal, 24)
                        .padding(.bottom, 18)

                        // Mornye Tonal Playback Controls
                        mornyeTransportControls
                            .padding(.horizontal, 24)
                            .padding(.bottom, 22)

                        // Mornye Footer Utility Row
                        mornyeFooterRow
                            .padding(.horizontal, 20)
                            .padding(.bottom, max(safeBottom, 16) + 10)
                    }
                }

                if controller.isBuffering && !controller.isPlaying && controller.error.isEmpty {
                    ProgressView()
                        .tint(.white)
                        .controlSize(.large)
                }
            }
        }
        .offset(y: dragOffset)
        .simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onChanged { value in
                    let dy = value.translation.height
                    let dx = abs(value.translation.width)
                    if dy > 0 && dy > dx * 1.6 {
                        dragOffset = min(dy * 0.55, 220)
                    }
                }
                .onEnded { value in
                    let dy = value.translation.height
                    let dx = abs(value.translation.width)
                    if dy > 90 && dy > dx * 1.6 {
                        Theme.haptic(.light)
                        minimize()
                    }
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                        dragOffset = 0
                    }
                }
        )
        .ignoresSafeArea(.all)
        .sheet(isPresented: $showQueue) {
            MusicQueueSheet(accent: tonalAccent, darkSurface: darkSurface)
        }
        .onChange(of: controller.current) { val in
            if !isScrubbing { scrubValue = val }
        }
        .onChange(of: controller.queueIndex) { _ in
            selectedLyricIndex = 0
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                Theme.haptic(.light)
                minimize()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 48, height: 48)
                    .background(Color.white.opacity(0.16), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)

            Spacer()

            if controller.queue.count > 1 {
                Text("\(controller.queueIndex + 1) / \(controller.queue.count)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundColor(.white.opacity(0.78))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.28), in: Capsule())
            }

            Spacer()

            Button {
                Theme.haptic(.light)
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    fullBleedArt.toggle()
                }
            } label: {
                Image(systemName: fullBleedArt ? "rectangle.inset.filled" : "rectangle.arrowtriangle.2.outward")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 40, height: 40)
                    .background(Color.white.opacity(0.16), in: Circle())
            }
            .accessibilityLabel("Toggle cover style")
        }
    }

    // MARK: - Resting / Playing Morphing Artwork Card (Mornye Spec)

    private func mornyeArtworkCard(size: CGFloat) -> some View {
        let corner: CGFloat = controller.isPlaying ? 20 : 40
        let scale: CGFloat = controller.isPlaying ? 1.0 : 0.90

        return ZStack {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(Color.white.opacity(0.08))
            if let artwork = controller.artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: 64, weight: .light))
                    .foregroundColor(tonalAccent.opacity(0.75))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .shadow(color: Color.black.opacity(0.45), radius: controller.isPlaying ? 28 : 14, x: 0, y: 14)
        .scaleEffect(scale)
        .animation(.spring(response: 0.45, dampingFraction: 0.78), value: controller.isPlaying)
        .onTapGesture {
            Theme.haptic(.light)
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                fullBleedArt.toggle()
            }
        }
    }

    // MARK: - Mornye Tonal Playback Controls

    private var mornyeTransportControls: some View {
        let playCorner: CGFloat = controller.isPlaying ? 24 : 38

        return HStack(spacing: 18) {
            Button {
                Theme.haptic(.light)
                controller.previous()
            } label: {
                Image(systemName: "backward.end.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 60, height: 60)
                    .background(Color.white.opacity(0.16), in: Circle())
            }
            .disabled(!controller.canPrevious)
            .opacity(controller.canPrevious ? 1 : 0.38)

            Button {
                Theme.haptic(.medium)
                controller.toggle()
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: playCorner, style: .continuous)
                        .fill(tonalAccent)
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundColor(.black.opacity(0.88))
                        .offset(x: controller.isPlaying ? 0 : 2)
                }
                .frame(width: 112, height: 74)
                .shadow(color: tonalAccent.opacity(0.35), radius: 18, x: 0, y: 8)
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.78), value: controller.isPlaying)

            Button {
                Theme.haptic(.light)
                controller.next()
            } label: {
                Image(systemName: "forward.end.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 60, height: 60)
                    .background(Color.white.opacity(0.16), in: Circle())
            }
            .disabled(!controller.canNext)
            .opacity(controller.canNext ? 1 : 0.38)
        }
    }

    // MARK: - Mornye Phone Footer Bar

    private var mornyeFooterRow: some View {
        HStack(spacing: 10) {
            // Shuffle
            footerPill(
                icon: "shuffle",
                active: controller.shuffle
            ) {
                Theme.haptic(.light)
                controller.shuffle.toggle()
            }

            // Repeat
            footerPill(
                icon: controller.repeatMode == .one ? "repeat.1" : "repeat",
                active: controller.repeatMode != .off
            ) {
                Theme.haptic(.light)
                switch controller.repeatMode {
                case .off: controller.repeatMode = .all
                case .all: controller.repeatMode = .one
                case .one: controller.repeatMode = .off
                }
            }

            // Speed menu
            Menu {
                ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0], id: \.self) { speed in
                    Button {
                        controller.setRate(speed)
                    } label: {
                        HStack {
                            Text(MediaPlayerHelper.speedText(speed))
                            if abs(controller.rate - speed) < 0.01 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Text(MediaPlayerHelper.speedText(controller.rate))
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundColor(abs(controller.rate - 1.0) > 0.01 ? tonalAccent : .white.opacity(0.88))
                    .frame(height: 42)
                    .padding(.horizontal, 12)
                    .background(
                        (abs(controller.rate - 1.0) > 0.01 ? tonalAccent.opacity(0.40) : Color.white.opacity(0.16)),
                        in: Capsule()
                    )
            }

            // AirPlay Picker
            AirPlayRoutePickerView(tintColor: .white, activeTintColor: UIColor(tonalAccent))
                .frame(width: 42, height: 42)
                .background(Color.white.opacity(0.16), in: Circle())

            // Lyrics Toggle (Mornye tonal pill)
            footerPill(
                icon: "quote.bubble.fill",
                active: showLyrics,
                badge: currentLyricOption != nil && !showLyrics
            ) {
                Theme.haptic(.light)
                withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                    showLyrics.toggle()
                }
            }

            // Queue Button
            footerPill(
                icon: "list.bullet",
                active: false
            ) {
                Theme.haptic(.light)
                showQueue = true
            }
        }
    }

    private func footerPill(icon: String, active: Bool, badge: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(active ? .white : .white.opacity(0.86))
                    .frame(width: 42, height: 42)
                    .background(active ? tonalAccent.opacity(0.40) : Color.white.opacity(0.16), in: Circle())
                    .overlay(
                        Circle().strokeBorder(active ? tonalAccent.opacity(0.75) : .clear, lineWidth: 1)
                    )
                if badge {
                    Circle()
                        .fill(tonalAccent)
                        .frame(width: 7, height: 7)
                        .offset(x: -2, y: 2)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Mornye Material Player Backdrop (fadeStart = 0.72)

private struct MaterialPlayerBackdrop: View {
    let artwork: UIImage?
    let darkSurface: Color
    let accent: Color
    let fullBleed: Bool
    let blurredForLyrics: Bool
    let screenSize: CGSize

    var body: some View {
        ZStack(alignment: .top) {
            darkSurface

            if blurredForLyrics {
                if let artwork {
                    Image(uiImage: artwork)
                        .resizable()
                        .scaledToFill()
                        .frame(width: screenSize.width, height: screenSize.height)
                        .blur(radius: 24)
                        .saturation(1.3)
                        .opacity(0.45)
                        .clipped()
                }
                LinearGradient(
                    colors: [darkSurface.opacity(0.42), darkSurface.opacity(0.72), darkSurface.opacity(0.94)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else if fullBleed {
                let heroHeight = screenSize.height * 0.58
                if let artwork {
                    Image(uiImage: artwork)
                        .resizable()
                        .scaledToFill()
                        .frame(width: screenSize.width, height: heroHeight)
                        .clipped()
                        .mask(
                            LinearGradient(
                                stops: [
                                    .init(color: .white, location: 0.0),
                                    .init(color: .white, location: 0.72),
                                    .init(color: .clear, location: 1.0)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .overlay(
                            LinearGradient(
                                colors: [Color.black.opacity(0.35), .clear, darkSurface.opacity(0.85)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                } else {
                    RadialGradient(
                        colors: [accent.opacity(0.40), darkSurface],
                        center: .init(x: 0.5, y: 0.25),
                        startRadius: 20,
                        endRadius: screenSize.height * 0.55
                    )
                }
            } else {
                // Card mode blurred ambient aura
                if let artwork {
                    Image(uiImage: artwork)
                        .resizable()
                        .scaledToFill()
                        .frame(width: screenSize.width, height: screenSize.height)
                        .blur(radius: 24)
                        .opacity(0.36)
                        .clipped()
                }
                RadialGradient(
                    colors: [accent.opacity(0.24), darkSurface.opacity(0.95)],
                    center: .top,
                    startRadius: 20,
                    endRadius: screenSize.height * 0.75
                )
            }
        }
    }
}

// MARK: - Mornye PlayerCompactBar (Immersive Lyrics Header)

private struct PlayerCompactBar: View {
    let artwork: UIImage?
    let title: String
    let artist: String
    let isPlaying: Bool
    let accent: Color
    let onTogglePlay: () -> Void
    let onCloseLyrics: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.12))
                if let artwork {
                    Image(uiImage: artwork).resizable().scaledToFill()
                } else {
                    Image(systemName: "music.note").foregroundColor(accent)
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Text(artist)
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.72))
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button(action: onTogglePlay) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 38, height: 38)
                    .background(Color.white.opacity(0.16), in: Circle())
            }

            Button(action: onCloseLyrics) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 38, height: 38)
                    .background(accent.opacity(0.38), in: Circle())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
        )
    }
}

// MARK: - Material 3 Expressive Wavy Seek Track (Mornye Parity)

struct ExpressiveSeekTrack: View {
    let current: Double
    let duration: Double
    let isPlaying: Bool
    let accent: Color
    let onScrubChange: (Double) -> Void
    let onScrubCommit: (Double) -> Void

    @State private var isDragging = false

    private var progress: Double {
        guard duration > 0 else { return 0 }
        return min(1, max(0, current / duration))
    }

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let handleX = CGFloat(progress) * width
                let trackHeight: CGFloat = isDragging ? 8 : 4
                let handleHeight: CGFloat = isDragging ? 32 : 24
                let handleGap: CGFloat = 6

                TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !isPlaying || isDragging)) { timeline in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                    // 1800ms wave period matching Mornye's expressive_seek_track.dart
                    let phase = CGFloat((t.truncatingRemainder(dividingBy: 1.8) / 1.8) * 2.0 * .pi)
                    let amplitude: CGFloat = (isPlaying && !isDragging) ? 2.6 : 0.0

                    Canvas { context, size in
                        let midY = size.height / 2
                        let activeEnd = max(0, handleX - handleGap)
                        let inactiveStart = min(size.width, handleX + handleGap)

                        // Inactive track (straight rounded line)
                        if inactiveStart < size.width {
                            var inactivePath = Path()
                            inactivePath.move(to: CGPoint(x: inactiveStart, y: midY))
                            inactivePath.addLine(to: CGPoint(x: size.width, y: midY))
                            context.stroke(
                                inactivePath,
                                with: .color(Color.white.opacity(0.24)),
                                style: StrokeStyle(lineWidth: trackHeight, lineCap: .round)
                            )
                        }

                        // Active track (expressive animated sine wave when playing)
                        if activeEnd > 0 {
                            var activePath = Path()
                            let step: CGFloat = 4.0
                            let wavelength: CGFloat = 28.0
                            var x: CGFloat = 0
                            var first = true
                            while x <= activeEnd {
                                // Smoothly taper amplitude near start and thumb
                                let edgeFade = min(1.0, min(x / 10.0, (activeEnd - x) / 10.0))
                                let y = midY + sin((x / wavelength) * 2.0 * .pi - phase) * amplitude * max(0, edgeFade)
                                if first {
                                    activePath.move(to: CGPoint(x: x, y: y))
                                    first = false
                                } else {
                                    activePath.addLine(to: CGPoint(x: x, y: y))
                                }
                                x += step
                            }
                            context.stroke(
                                activePath,
                                with: .color(accent),
                                style: StrokeStyle(lineWidth: trackHeight, lineCap: .round, lineJoin: .round)
                            )
                        }

                        // Vertical pill handle (4x24 rest -> 4x32 held)
                        let pillRect = CGRect(
                            x: min(max(2, handleX), size.width - 2) - 2,
                            y: midY - handleHeight / 2,
                            width: 4,
                            height: handleHeight
                        )
                        context.fill(
                            Path(roundedRect: pillRect, cornerRadius: 2),
                            with: .color(accent)
                        )
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !isDragging {
                                isDragging = true
                                Theme.haptic(.light)
                            }
                            let frac = min(1, max(0, Double(value.location.x / width)))
                            onScrubChange(frac * max(0, duration))
                        }
                        .onEnded { value in
                            let frac = min(1, max(0, Double(value.location.x / width)))
                            onScrubCommit(frac * max(0, duration))
                            isDragging = false
                        }
                )
            }
            .frame(height: 36)
            .animation(.spring(response: 0.25, dampingFraction: 0.8), value: isDragging)

            HStack {
                Text(MediaPlayerHelper.timeText(current))
                Spacer()
                Text(duration > 0 ? "-\(MediaPlayerHelper.timeText(max(0, duration - current)))" : "0:00")
            }
            .font(.caption.monospacedDigit())
            .foregroundColor(.white.opacity(0.68))
        }
    }
}

// MARK: - Music Queue Sheet

private struct MusicQueueSheet: View {
    let accent: Color
    let darkSurface: Color
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var controller = MediaController.shared

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(controller.queue.enumerated()), id: \.element.id) { index, item in
                    Button {
                        controller.playQueueItem(at: index)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: index == controller.queueIndex ? "waveform" : "music.note")
                                .foregroundColor(index == controller.queueIndex ? accent : Theme.softText)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text((item.title as NSString).deletingPathExtension)
                                    .font(.subheadline.weight(index == controller.queueIndex ? .bold : .regular))
                                    .foregroundColor(index == controller.queueIndex ? accent : Theme.text)
                                    .lineLimit(1)
                                if !item.lyrics.isEmpty {
                                    Text("Synced Lyrics Available")
                                        .font(.caption2)
                                        .foregroundColor(Theme.softText)
                                }
                            }
                            Spacer()
                        }
                    }
                    .listRowBackground(Theme.card)
                }
            }
            .scrollContentBackground(.hidden)
            .background(VyseAmbientBackground())
            .navigationTitle("Up Next (\(controller.queue.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundColor(accent)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}