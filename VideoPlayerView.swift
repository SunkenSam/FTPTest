import SwiftUI
import UIKit

// MARK: - VyseTV Video Player (1-to-1 UI Trimmed for Router Files)

private enum VyseDeckSheet: Equatable {
    case speed
    case tracks
    case shape
    case playlist
}

private enum SeekBurstSide {
    case left
    case right
}

struct VideoPlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var controller = MediaController.shared
    @ObservedObject private var themeStore = ThemeStore.shared

    @State private var showControls = true
    @State private var locked = false
    @State private var isLandscape = true
    @State private var activeDeck: VyseDeckSheet? = nil
    @State private var hideTask: Task<Void, Never>?

    // Scrubbing
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0

    // Double-tap SeekBurst ripple
    @State private var burstSide: SeekBurstSide? = nil
    @State private var burstSeconds = 0
    @State private var burstTask: Task<Void, Never>?

    // Long-press 2x boost
    @State private var isBoosting2x = false
    @State private var preBoostRate: Float = 1.0
    @State private var boostTask: Task<Void, Never>?

    // Brightness / Volume vertical HUD pills
    @State private var hudMode: String? = nil // "brightness" or "volume"
    @State private var hudLevel: Float = 0.5
    @State private var hudHideTask: Task<Void, Never>?
    @State private var dragStartBrightness: Float? = nil
    @State private var dragStartVolume: Float? = nil

    private var accent: Color { themeStore.current.accent }
    private var displayTitle: String {
        let raw = controller.currentItem?.title ?? controller.title
        return (raw as NSString).deletingPathExtension
    }

    var body: some View {
        GeometryReader { geo in
            let safeTop = geo.safeAreaInsets.top
            let safeBottom = geo.safeAreaInsets.bottom
            let safeLeading = geo.safeAreaInsets.leading
            let safeTrailing = geo.safeAreaInsets.trailing

            ZStack {
                // Edge-to-edge VLC video surface (zero top/edge black bars)
                VLCVideoView(controller: controller)
                    .ignoresSafeArea()
                    .onAppear {
                        controller.applyPictureShape(controller.pictureShape, viewportSize: geo.size)
                    }
                    .onChange(of: geo.size) { newSize in
                        controller.applyPictureShape(controller.pictureShape, viewportSize: newSize)
                    }

                // Gesture Canvas (Tap, Double-Tap SeekBurst, Vertical Brightness/Volume, Long-Press 2x)
                if activeDeck == nil {
                    gestureLayer(in: geo.size)
                }

                // SeekBurst Ripple Feedback
                if let side = burstSide {
                    VyseSeekBurstOverlay(side: side, seconds: burstSeconds, accent: accent)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }

                // Long-Press 2x Speed Pill
                if isBoosting2x {
                    VStack {
                        HStack(spacing: 6) {
                            Image(systemName: "forward.fill")
                                .font(.caption.weight(.bold))
                            Text("2× Speed")
                                .font(.subheadline.weight(.bold))
                        }
                        .foregroundColor(.black)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(accent, in: Capsule())
                        .shadow(color: accent.opacity(0.45), radius: 12)
                        .padding(.top, max(safeTop, 16) + 10)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }

                // Brightness / Volume Vertical Pill HUD
                if let hudMode {
                    VyseVerticalHudPill(
                        icon: hudMode == "brightness" ? "sun.max.fill" : (hudLevel < 0.02 ? "speaker.slash.fill" : "speaker.wave.2.fill"),
                        value: hudLevel,
                        accent: accent
                    )
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                // Buffering Spinner
                if controller.isBuffering && !controller.isPlaying && controller.error.isEmpty {
                    ProgressView()
                        .tint(accent)
                        .controlSize(.large)
                }

                // VyseTV Stage Chrome (StageTop + PlayKey + StageRail + PhoneTools)
                if showControls && activeDeck == nil {
                    stageChrome(
                        safeTop: safeTop,
                        safeBottom: safeBottom,
                        safeLeading: safeLeading,
                        safeTrailing: safeTrailing
                    )
                    .transition(.opacity)
                }

                // Rising DeckShade + DeckFrame Overlays (Speed / Tracks / PictureShape / Playlist)
                if let deck = activeDeck {
                    VyseDeckOverlay(
                        deck: deck,
                        accent: accent,
                        safeBottom: safeBottom,
                        safeLeading: safeLeading,
                        safeTrailing: safeTrailing,
                        viewportSize: geo.size,
                        onClose: {
                            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                                activeDeck = nil
                            }
                            scheduleHide()
                        }
                    )
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
        }
        .statusBarHidden(!showControls)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            scheduleHide()
        }
        .onDisappear {
            hideTask?.cancel()
            burstTask?.cancel()
            hudHideTask?.cancel()
            boostTask?.cancel()
            if isBoosting2x {
                controller.setRate(preBoostRate)
                isBoosting2x = false
            }
        }
        .onChange(of: controller.current) { val in
            if !isScrubbing { scrubValue = val }
        }
    }

    // MARK: - Gesture Layer

    private func gestureLayer(in size: CGSize) -> some View {
        ZStack {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { location in
                    guard !locked else { return }
                    let isLeft = location.x < size.width * 0.5
                    triggerSeekBurst(side: isLeft ? .left : .right)
                }
                .onTapGesture(count: 1) {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        showControls.toggle()
                    }
                    if showControls { scheduleHide() }
                }
                .onLongPressGesture(minimumDuration: 0.38, pressing: { pressing in
                    guard !locked else { return }
                    if pressing {
                        boostTask?.cancel()
                        boostTask = Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 380_000_000)
                            guard !Task.isCancelled, !isBoosting2x, !locked else { return }
                            preBoostRate = controller.rate
                            controller.setRate(2.0)
                            Theme.haptic(.light)
                            withAnimation(.easeOut(duration: 0.16)) { isBoosting2x = true }
                        }
                    } else {
                        boostTask?.cancel()
                        boostTask = nil
                        if isBoosting2x {
                            controller.setRate(preBoostRate)
                            withAnimation(.easeOut(duration: 0.16)) { isBoosting2x = false }
                        }
                    }
                }, perform: {})
                .gesture(
                    DragGesture(minimumDistance: 16)
                        .onChanged { value in
                            guard !locked else { return }
                            guard abs(value.translation.height) > abs(value.translation.width) else { return }
                            let travel = Float(max(200, size.height * 0.65))
                            let totalDelta = Float(-value.translation.height) / travel
                            if value.startLocation.x < size.width * 0.42 {
                                let base = dragStartBrightness ?? Float(UIScreen.main.brightness)
                                if dragStartBrightness == nil { dragStartBrightness = base }
                                let nextBright = min(1, max(0, base + totalDelta))
                                UIScreen.main.brightness = CGFloat(nextBright)
                                showHud(mode: "brightness", level: nextBright)
                            } else if value.startLocation.x > size.width * 0.58 {
                                let base = dragStartVolume ?? SystemVolumeBridge.shared.currentVolume
                                if dragStartVolume == nil { dragStartVolume = base }
                                let nextVol = min(1, max(0, base + totalDelta))
                                SystemVolumeBridge.shared.setVolume(nextVol)
                                showHud(mode: "volume", level: nextVol)
                            }
                        }
                        .onEnded { _ in
                            dragStartBrightness = nil
                            dragStartVolume = nil
                        }
                )
        }
    }

    private func triggerSeekBurst(side: SeekBurstSide) {
        let delta: Double = side == .left ? -10 : 10
        controller.skip(delta)
        Theme.haptic(.light)
        if burstSide == side {
            burstSeconds += 10
        } else {
            burstSide = side
            burstSeconds = 10
        }
        burstTask?.cancel()
        burstTask = Task {
            try? await Task.sleep(nanoseconds: 750_000_000)
            if !Task.isCancelled {
                await MainActor.run {
                    withAnimation(.easeOut(duration: 0.2)) {
                        burstSide = nil
                        burstSeconds = 0
                    }
                }
            }
        }
    }

    private func showHud(mode: String, level: Float) {
        hudMode = mode
        hudLevel = level
        hudHideTask?.cancel()
        hudHideTask = Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            if !Task.isCancelled {
                await MainActor.run {
                    withAnimation(.easeOut(duration: 0.22)) {
                        hudMode = nil
                    }
                }
            }
        }
    }

    // MARK: - VyseTV Stage Chrome

    private func stageChrome(
        safeTop: CGFloat,
        safeBottom: CGFloat,
        safeLeading: CGFloat,
        safeTrailing: CGFloat
    ) -> some View {
        let hPadLeading = max(safeLeading, 18)
        let hPadTrailing = max(safeTrailing, 18)

        return ZStack {
            // Subtle top & bottom stage scrims
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [Color.black.opacity(0.76), Color.black.opacity(0.28), .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 110)
                Spacer()
                LinearGradient(
                    colors: [.clear, Color.black.opacity(0.35), Color.black.opacity(0.84)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 160)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                // StageTop
                HStack(spacing: 12) {
                    if !locked {
                        Button {
                            controller.isExpanded = false
                            dismiss()
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 40, height: 40)
                                .background(Color.black.opacity(0.42), in: Circle())
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(displayTitle)
                                .font(.system(size: 16, weight: .bold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                            HStack(spacing: 8) {
                                Text(controller.pictureShape.rawValue)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundColor(accent)
                                if abs(controller.rate - 1.0) > 0.01 {
                                    Text(MediaPlayerHelper.speedText(controller.rate))
                                        .font(.caption2.weight(.bold))
                                        .foregroundColor(.white.opacity(0.82))
                                }
                                if controller.queue.count > 1 {
                                    Text("\(controller.queueIndex + 1) / \(controller.queue.count)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundColor(.white.opacity(0.68))
                                }
                            }
                        }
                    }

                    Spacer()

                    if !locked {
                        Button {
                            Theme.haptic(.light)
                            isLandscape.toggle()
                            MediaPlayerHelper.setOrientation(isLandscape ? .landscape : .portrait)
                            scheduleHide()
                        } label: {
                            Image(systemName: "rotate.right")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 40, height: 40)
                                .background(Color.black.opacity(0.42), in: Circle())
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
                        }
                    }

                    Button {
                        Theme.haptic(.light)
                        withAnimation(.easeInOut(duration: 0.2)) {
                            locked.toggle()
                        }
                        scheduleHide()
                    } label: {
                        Image(systemName: locked ? "lock.fill" : "lock.open")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(locked ? .black : .white)
                            .frame(width: 40, height: 40)
                            .background(locked ? accent : Color.black.opacity(0.42), in: Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(locked ? 0 : 0.14), lineWidth: 0.8))
                    }
                }
                .padding(.top, max(safeTop, 14) + 2)
                .padding(.leading, hPadLeading)
                .padding(.trailing, hPadTrailing)

                Spacer()

                // Center PlayKey + ±10s Transport
                if !locked {
                    HStack(spacing: 42) {
                        Button {
                            triggerSeekBurst(side: .left)
                            scheduleHide()
                        } label: {
                            Image(systemName: "gobackward.10")
                                .font(.system(size: 26, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 54, height: 54)
                                .background(Color.black.opacity(0.38), in: Circle())
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
                        }

                        // VyseTV PlayKey
                        Button {
                            Theme.haptic(.medium)
                            controller.toggle()
                            scheduleHide()
                        } label: {
                            Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 30, weight: .bold))
                                .foregroundColor(.white)
                                .offset(x: controller.isPlaying ? 0 : 2)
                                .frame(width: 72, height: 72)
                                .background(.ultraThinMaterial, in: Circle())
                                .background(accent.opacity(0.28), in: Circle())
                                .overlay(Circle().strokeBorder(accent.opacity(0.65), lineWidth: 1.5))
                                .shadow(color: Color.black.opacity(0.45), radius: 16)
                        }

                        Button {
                            triggerSeekBurst(side: .right)
                            scheduleHide()
                        } label: {
                            Image(systemName: "goforward.10")
                                .font(.system(size: 26, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 54, height: 54)
                                .background(Color.black.opacity(0.38), in: Circle())
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
                        }
                    }
                }

                Spacer()

                // StageRail + PhoneTools
                if !locked {
                    VStack(spacing: 12) {
                        VysePlayerRail(
                            current: isScrubbing ? scrubValue : controller.current,
                            duration: controller.duration,
                            chapters: controller.chapters,
                            accent: accent,
                            onScrubChange: { val in
                                isScrubbing = true
                                scrubValue = val
                                hideTask?.cancel()
                            },
                            onScrubCommit: { val in
                                controller.seek(to: val)
                                isScrubbing = false
                                scheduleHide()
                            }
                        )

                        // VyseTV PhoneTools (Trimmed cleanly for Router Files)
                        HStack(spacing: 10) {
                            toolChip(
                                icon: "speedometer",
                                label: MediaPlayerHelper.speedText(controller.rate),
                                highlighted: abs(controller.rate - 1.0) > 0.01
                            ) {
                                openDeck(.speed)
                            }

                            toolChip(
                                icon: "captions.bubble",
                                label: "Audio & Subs",
                                highlighted: controller.currentSubtitleTrack >= 0
                            ) {
                                openDeck(.tracks)
                            }

                            toolChip(
                                icon: controller.pictureShape.icon,
                                label: controller.pictureShape.rawValue,
                                highlighted: controller.pictureShape != .fit
                            ) {
                                openDeck(.shape)
                            }

                            if controller.queue.count > 1 {
                                toolChip(
                                    icon: "list.bullet.rectangle",
                                    label: "Folder",
                                    highlighted: false
                                ) {
                                    openDeck(.playlist)
                                }
                            }

                            Spacer(minLength: 0)

                            if controller.canPrevious {
                                Button {
                                    controller.previous()
                                    scheduleHide()
                                } label: {
                                    Image(systemName: "backward.end.fill")
                                        .font(.subheadline)
                                        .foregroundColor(.white)
                                        .frame(width: 34, height: 34)
                                        .background(Color.white.opacity(0.14), in: Circle())
                                }
                            }
                            if controller.canNext {
                                Button {
                                    controller.next()
                                    scheduleHide()
                                } label: {
                                    Image(systemName: "forward.end.fill")
                                        .font(.subheadline)
                                        .foregroundColor(.white)
                                        .frame(width: 34, height: 34)
                                        .background(Color.white.opacity(0.14), in: Circle())
                                }
                            }
                        }
                    }
                    .padding(.leading, hPadLeading)
                    .padding(.trailing, hPadTrailing)
                    .padding(.bottom, max(safeBottom, 12) + 6)
                }
            }
        }
    }

    private func toolChip(icon: String, label: String, highlighted: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                Text(label)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundColor(highlighted ? .black : .white)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(highlighted ? accent : Color.white.opacity(0.14), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(highlighted ? 0 : 0.16), lineWidth: 0.8))
        }
        .buttonStyle(.plain)
    }

    private func openDeck(_ deck: VyseDeckSheet) {
        Theme.haptic(.light)
        hideTask?.cancel()
        withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
            activeDeck = deck
        }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard showControls, !locked, activeDeck == nil else { return }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if !Task.isCancelled {
                await MainActor.run {
                    withAnimation(.easeInOut(duration: 0.24)) { showControls = false }
                }
            }
        }
    }
}

// MARK: - VysePlayerRail (Thickening Bar + Chapter Ticks + Ends HH:MM + Scrub Bubble)

private struct VysePlayerRail: View {
    let current: Double
    let duration: Double
    let chapters: [VideoChapter]
    let accent: Color
    let onScrubChange: (Double) -> Void
    let onScrubCommit: (Double) -> Void

    @State private var dragging = false

    private var progress: Double {
        guard duration > 0 else { return 0 }
        return min(1, max(0, current / duration))
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text(MediaPlayerHelper.timeText(current))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundColor(.white)

                Spacer()

                let endsText = MediaPlayerHelper.endsAtText(remaining: max(0, duration - current))
                if !endsText.isEmpty {
                    Text(endsText)
                        .font(.caption2.weight(.medium))
                        .foregroundColor(.white.opacity(0.68))
                }

                Spacer()

                Text(MediaPlayerHelper.timeText(duration))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundColor(.white.opacity(0.78))
            }

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let fillW = CGFloat(progress) * width
                let barH: CGFloat = dragging ? 8 : 4.5

                ZStack(alignment: .leading) {
                    // Track background
                    Capsule()
                        .fill(Color.white.opacity(0.22))
                        .frame(height: barH)

                    // Active fill
                    Capsule()
                        .fill(accent)
                        .frame(width: max(0, fillW), height: barH)

                    // Chapter tick marks
                    if duration > 0 {
                        ForEach(chapters) { ch in
                            let x = CGFloat(min(1, max(0, ch.start / duration))) * width
                            Rectangle()
                                .fill(Color.black.opacity(0.75))
                                .frame(width: 2, height: barH + 2)
                                .offset(x: x)
                        }
                    }

                    // Thumb knob
                    Circle()
                        .fill(.white)
                        .frame(width: dragging ? 18 : 12, height: dragging ? 18 : 12)
                        .shadow(color: Color.black.opacity(0.45), radius: 4)
                        .offset(x: min(max(0, fillW - (dragging ? 9 : 6)), width - (dragging ? 18 : 12)))

                    // Floating scrub time bubble
                    if dragging {
                        Text(MediaPlayerHelper.timeText(current))
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundColor(.black)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(accent, in: Capsule())
                            .offset(
                                x: min(max(0, fillW - 30), max(0, width - 64)),
                                y: -30
                            )
                    }
                }
                .frame(height: 26)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !dragging {
                                dragging = true
                                Theme.haptic(.light)
                            }
                            let frac = min(1, max(0, Double(value.location.x / width)))
                            onScrubChange(frac * max(0, duration))
                        }
                        .onEnded { value in
                            let frac = min(1, max(0, Double(value.location.x / width)))
                            onScrubCommit(frac * max(0, duration))
                            dragging = false
                        }
                )
            }
            .frame(height: 26)
            .animation(.spring(response: 0.22, dampingFraction: 0.8), value: dragging)
        }
    }
}

// MARK: - Vyse SeekBurst Ripple Overlay

private struct VyseSeekBurstOverlay: View {
    let side: SeekBurstSide
    let seconds: Int
    let accent: Color

    var body: some View {
        HStack {
            if side == .right { Spacer() }
            VStack(spacing: 6) {
                Image(systemName: side == .left ? "gobackward.10" : "goforward.10")
                    .font(.system(size: 28, weight: .bold))
                Text(side == .left ? "-\(seconds)s" : "+\(seconds)s")
                    .font(.subheadline.weight(.bold).monospacedDigit())
            }
            .foregroundColor(.white)
            .frame(width: 112, height: 112)
            .background(accent.opacity(0.32), in: Circle())
            .overlay(Circle().strokeBorder(accent.opacity(0.65), lineWidth: 1.5))
            .padding(.horizontal, 48)
            if side == .left { Spacer() }
        }
    }
}

// MARK: - Vyse Vertical Brightness / Volume HUD Pill

private struct VyseVerticalHudPill: View {
    let icon: String
    let value: Float
    let accent: Color

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.white)

            GeometryReader { g in
                ZStack(alignment: .bottom) {
                    Capsule().fill(Color.white.opacity(0.22))
                    Capsule()
                        .fill(accent)
                        .frame(height: g.size.height * CGFloat(min(1, max(0, value))))
                }
            }
            .frame(width: 6, height: 110)

            Text("\(Int(round(value * 100)))%")
                .font(.caption2.weight(.bold).monospacedDigit())
                .foregroundColor(.white.opacity(0.86))
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 12)
        .background(Color.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
        )
    }
}

// MARK: - Vyse Rising DeckShade + DeckFrame Overlay

private struct VyseDeckOverlay: View {
    let deck: VyseDeckSheet
    let accent: Color
    let safeBottom: CGFloat
    let safeLeading: CGFloat
    let safeTrailing: CGFloat
    let viewportSize: CGSize
    let onClose: () -> Void

    @ObservedObject private var controller = MediaController.shared

    var body: some View {
        ZStack(alignment: .bottom) {
            // DeckShade backdrop
            Color.black.opacity(0.56)
                .ignoresSafeArea()
                .onTapGesture(perform: onClose)

            // DeckFrame glass card
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(deckTitle)
                        .font(.headline.weight(.bold))
                        .foregroundColor(.white)
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundColor(.white.opacity(0.86))
                            .frame(width: 30, height: 30)
                            .background(Color.white.opacity(0.14), in: Circle())
                    }
                }

                ScrollView(showsIndicators: false) {
                    switch deck {
                    case .speed:
                        speedDeckBody
                    case .tracks:
                        tracksDeckBody
                    case .shape:
                        shapeDeckBody
                    case .playlist:
                        playlistDeckBody
                    }
                }
                .frame(maxHeight: min(290, viewportSize.height * 0.58))
            }
            .padding(18)
            .background(Color(hex: 0x0E1020).opacity(0.95), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
            )
            .padding(.leading, max(safeLeading, 16))
            .padding(.trailing, max(safeTrailing, 16))
            .padding(.bottom, max(safeBottom, 12) + 6)
        }
    }

    private var deckTitle: String {
        switch deck {
        case .speed: return "Playback Speed"
        case .tracks: return "Audio & Subtitles"
        case .shape: return "Picture Shape"
        case .playlist: return "Folder Playlist"
        }
    }

    // MARK: Speed DeckCards

    private var speedDeckBody: some View {
        let speeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 10)], spacing: 10) {
            ForEach(speeds, id: \.self) { speed in
                let selected = abs(controller.rate - speed) < 0.01
                Button {
                    Theme.haptic(.light)
                    controller.setRate(speed)
                    onClose()
                } label: {
                    Text(MediaPlayerHelper.speedText(speed))
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(selected ? .black : .white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(selected ? accent : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(selected ? accent : Color.white.opacity(0.12), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Audio & Subtitles + Inline Sync & Size Deck

    private var tracksDeckBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !controller.audioTracks.isEmpty {
                sectionLabel("Audio Tracks")
                ForEach(controller.audioTracks, id: \.index) { track in
                    deckRow(
                        title: track.name,
                        selected: controller.currentAudioTrack == track.index
                    ) {
                        controller.setAudioTrack(track.index)
                    }
                }
            }

            sectionLabel("Subtitles")
            deckRow(title: "Off", selected: controller.currentSubtitleTrack < 0) {
                controller.setSubtitleTrack(-1)
            }
            ForEach(controller.subtitleTracks.filter { $0.index >= 0 }, id: \.index) { track in
                deckRow(
                    title: track.name,
                    selected: controller.currentSubtitleTrack == track.index
                ) {
                    controller.setSubtitleTrack(track.index)
                }
            }

            if let external = controller.currentItem?.subtitles, !external.isEmpty {
                sectionLabel("Sidecar Subtitle Files")
                ForEach(external) { sub in
                    deckRow(title: sub.name, selected: false) {
                        controller.loadExternalSubtitle(sub)
                    }
                }
            }

            // Inline Subtitle Sync (-500 / -50 / Reset / +50 / +500 ms)
            sectionLabel("Subtitle Sync (\(controller.subtitleDelay >= 0 ? "+\(controller.subtitleDelay)" : "\(controller.subtitleDelay)") ms)")
            HStack(spacing: 8) {
                syncButton("-500") { controller.setSubtitleDelay(controller.subtitleDelay - 500) }
                syncButton("-50") { controller.setSubtitleDelay(controller.subtitleDelay - 50) }
                syncButton("Reset") { controller.setSubtitleDelay(0) }
                syncButton("+50") { controller.setSubtitleDelay(controller.subtitleDelay + 50) }
                syncButton("+500") { controller.setSubtitleDelay(controller.subtitleDelay + 500) }
            }

            // Inline Subtitle Size
            sectionLabel("Subtitle Size (\(controller.subtitleScale)%)")
            HStack(spacing: 8) {
                ForEach([75, 100, 125, 150], id: \.self) { size in
                    let selected = controller.subtitleScale == size
                    Button {
                        controller.setSubtitleScale(size)
                    } label: {
                        Text("\(size)%")
                            .font(.caption.weight(.bold))
                            .foregroundColor(selected ? .black : .white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(selected ? accent : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: PictureShape DeckCards

    private var shapeDeckBody: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 10)], spacing: 10) {
            ForEach(PictureShape.allCases) { shape in
                let selected = controller.pictureShape == shape
                Button {
                    Theme.haptic(.light)
                    controller.applyPictureShape(shape, viewportSize: viewportSize)
                    onClose()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: shape.icon)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(selected ? .black : accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(shape.rawValue)
                                .font(.subheadline.weight(.bold))
                                .foregroundColor(selected ? .black : .white)
                            Text(shape.subtitle)
                                .font(.caption2)
                                .foregroundColor(selected ? .black.opacity(0.75) : .white.opacity(0.62))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                    .background(selected ? accent : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(selected ? accent : Color.white.opacity(0.12), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Folder Playlist Deck

    private var playlistDeckBody: some View {
        VStack(spacing: 8) {
            ForEach(Array(controller.queue.enumerated()), id: \.element.id) { idx, item in
                deckRow(
                    title: (item.title as NSString).deletingPathExtension,
                    selected: idx == controller.queueIndex
                ) {
                    controller.playQueueItem(at: idx)
                    onClose()
                }
            }
        }
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption2.weight(.bold))
            .foregroundColor(.white.opacity(0.55))
            .padding(.top, 4)
    }

    private func deckRow(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(selected ? .bold : .medium))
                    .foregroundColor(selected ? .black : .white)
                    .lineLimit(1)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                        .foregroundColor(.black)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(selected ? accent : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func syncButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}