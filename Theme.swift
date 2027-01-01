import SwiftUI
import UIKit

// MARK: - VyseTV Theme Presets & Store

struct VyseThemePreset: Identifiable, Hashable {
    let id: String
    let name: String
    let subtitle: String
    let accentHex: UInt
    let hazeHex: UInt
    let accentHotHex: UInt?

    var accent: Color { Color(hex: accentHex) }
    var haze: Color { Color(hex: hazeHex) }
    var accentUI: UIColor { UIColor(hex: accentHex) }
    var hazeUI: UIColor { UIColor(hex: hazeHex) }

    /// Matches VyseColors.deeper(): shifts hue -10° and lightness -0.08 (or #FF6A00 for Vyse).
    var deeperAccent: Color {
        if let hot = accentHotHex { return Color(hex: hot) }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        accentUI.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        let shiftedHue = (h - (10.0 / 360.0)).truncatingRemainder(dividingBy: 1.0)
        let normalizedHue = shiftedHue < 0 ? shiftedHue + 1.0 : shiftedHue
        return Color(hue: Double(normalizedHue), saturation: min(1, Double(s) * 1.05), brightness: max(0.18, Double(b) - 0.12))
    }

    static let all: [VyseThemePreset] = [
        VyseThemePreset(id: "vyse",    name: "Vyse",    subtitle: "Amber light, violet haze",    accentHex: 0xFFA53A, hazeHex: 0x7A5CFF, accentHotHex: 0xFF6A00),
        VyseThemePreset(id: "crimson", name: "Crimson", subtitle: "Low red glow, like a cinema", accentHex: 0xE5383B, hazeHex: 0xE5383B, accentHotHex: nil),
        VyseThemePreset(id: "abyss",   name: "Abyss",   subtitle: "Deep navy, blue haze",        accentHex: 0x3B82F6, hazeHex: 0x3B82F6, accentHotHex: nil),
        VyseThemePreset(id: "amber",   name: "Amber",   subtitle: "Warm gold undertones",        accentHex: 0xF59E0B, hazeHex: 0xF59E0B, accentHotHex: nil),
        VyseThemePreset(id: "bloom",   name: "Bloom",   subtitle: "Dark rose, soft pink light",  accentHex: 0xEC4899, hazeHex: 0xEC4899, accentHotHex: nil),
        VyseThemePreset(id: "canopy",  name: "Canopy",  subtitle: "Emerald mist",                accentHex: 0x10B981, hazeHex: 0x10B981, accentHotHex: nil),
        VyseThemePreset(id: "glacier", name: "Glacier", subtitle: "Steel blue, cyan frost",      accentHex: 0x06B6D4, hazeHex: 0x06B6D4, accentHotHex: nil),
        VyseThemePreset(id: "violet",  name: "Violet",  subtitle: "Purple dusk",                 accentHex: 0x8B5CF6, hazeHex: 0x8B5CF6, accentHotHex: nil)
    ]

    static func preset(for id: String) -> VyseThemePreset {
        all.first(where: { $0.id == id }) ?? all[0]
    }
}

final class ThemeStore: ObservableObject {
    static let shared = ThemeStore()
    static let scaleSteps: [Int] = [75, 85, 100, 115, 130]

    @Published var selectedId: String {
        didSet {
            UserDefaults.standard.set(selectedId, forKey: "vyseThemeId")
            applyGlobalBarAppearance()
        }
    }

    @Published var uiScalePercent: Int {
        didSet {
            UserDefaults.standard.set(uiScalePercent, forKey: "uiScalePercent")
        }
    }

    var current: VyseThemePreset { VyseThemePreset.preset(for: selectedId) }

    var dynamicTypeSize: DynamicTypeSize {
        switch uiScalePercent {
        case ...75: return .xSmall
        case 76...90: return .small
        case 91...107: return .large
        case 108...122: return .xLarge
        default: return .xxLarge
        }
    }

    var darkBgHexString: String { "#07080F" }
    var darkCardHexString: String { "#0E1020" }

    private init() {
        self.selectedId = UserDefaults.standard.string(forKey: "vyseThemeId") ?? "vyse"
        let savedScale = UserDefaults.standard.integer(forKey: "uiScalePercent")
        self.uiScalePercent = Self.scaleSteps.contains(savedScale) ? savedScale : 100
    }

    func select(_ preset: VyseThemePreset) {
        guard preset.id != selectedId else { return }
        Theme.haptic(.light)
        selectedId = preset.id
    }

    func setScale(_ percent: Int) {
        guard Self.scaleSteps.contains(percent), percent != uiScalePercent else { return }
        Theme.haptic(.light)
        uiScalePercent = percent
    }

    func applyGlobalBarAppearance() {
        let nav = UINavigationBarAppearance()
        nav.configureWithTransparentBackground()
        let titleColor = UIColor { t in
            t.userInterfaceStyle == .dark ? UIColor(hex: 0xF5F6FA) : UIColor(hex: 0x161824)
        }
        let serifDesc = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .largeTitle).withDesign(.serif)
            ?? UIFontDescriptor.preferredFontDescriptor(withTextStyle: .largeTitle)
        nav.largeTitleTextAttributes = [
            .font: UIFont(descriptor: serifDesc, size: 0),
            .foregroundColor: titleColor
        ]
        nav.titleTextAttributes = [.foregroundColor: titleColor]
        UINavigationBar.appearance().standardAppearance = nav
        UINavigationBar.appearance().scrollEdgeAppearance = nav

        let tabBar = UITabBarAppearance()
        tabBar.configureWithOpaqueBackground()
        tabBar.backgroundColor = UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor(hex: 0x07080F).withAlphaComponent(0.96)
                : UIColor(hex: 0xF5F6FA).withAlphaComponent(0.96)
        }
        let accent = current.accentUI
        tabBar.stackedLayoutAppearance.selected.iconColor = accent
        tabBar.stackedLayoutAppearance.selected.titleTextAttributes = [.foregroundColor: accent]
        tabBar.inlineLayoutAppearance.selected.iconColor = accent
        tabBar.inlineLayoutAppearance.selected.titleTextAttributes = [.foregroundColor: accent]
        tabBar.compactInlineLayoutAppearance.selected.iconColor = accent
        tabBar.compactInlineLayoutAppearance.selected.titleTextAttributes = [.foregroundColor: accent]
        UITabBar.appearance().standardAppearance = tabBar
        UITabBar.appearance().scrollEdgeAppearance = tabBar
    }
}

extension Color {
    init(hex: UInt, alpha: Double = 1.0) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: alpha
        )
    }
}

extension UIColor {
    convenience init(hex: UInt, alpha: CGFloat = 1.0) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: alpha
        )
    }
}

// MARK: - Vyse Ambient Haze Background

struct VyseAmbientBackground: View {
    @ObservedObject private var store = ThemeStore.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            Theme.background
            if colorScheme == .dark {
                RadialGradient(
                    colors: [
                        store.current.haze.opacity(0.24),
                        store.current.haze.opacity(0.08),
                        Color.clear
                    ],
                    center: UnitPoint(x: 0.5, y: 0.02),
                    startRadius: 10,
                    endRadius: 420
                )
            }
        }
        .ignoresSafeArea()
    }
}

// MARK: - VyseTV Scale & Theme Picker Components

struct VyseScalePickerView: View {
    @ObservedObject private var store = ThemeStore.shared

    var body: some View {
        HStack(spacing: 4) {
            ForEach(ThemeStore.scaleSteps, id: \.self) { step in
                let selected = store.uiScalePercent == step
                Button {
                    store.setScale(step)
                } label: {
                    Text("\(step)%")
                        .font(.subheadline.weight(selected ? .semibold : .medium))
                        .foregroundColor(selected ? Theme.text : Theme.softText)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background(
                            selected ? Theme.raisedCard : Color.clear,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.outline, lineWidth: 1)
        )
    }
}

struct VyseThemePickerView: View {
    @ObservedObject private var store = ThemeStore.shared

    var body: some View {
        VStack(spacing: 12) {
            ForEach(VyseThemePreset.all) { preset in
                let selected = store.selectedId == preset.id
                Button {
                    store.select(preset)
                } label: {
                    HStack(spacing: 16) {
                        ZStack {
                            Circle()
                                .fill(
                                    AngularGradient(
                                        gradient: Gradient(colors: [
                                            Color.black.opacity(0.85),
                                            preset.accent,
                                            preset.deeperAccent,
                                            Color.white.opacity(0.55),
                                            preset.accent.opacity(0.9),
                                            Color.black.opacity(0.85)
                                        ]),
                                        center: .center,
                                        angle: .degrees(-25)
                                    )
                                )
                                .frame(width: 40, height: 40)
                                .overlay(
                                    Circle()
                                        .strokeBorder(Color.white.opacity(selected ? 0.38 : 0.16), lineWidth: 1)
                                )
                            if selected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundColor(.white)
                                    .shadow(color: .black.opacity(0.45), radius: 3)
                            }
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text(preset.name)
                                .font(.headline.weight(.semibold))
                                .foregroundColor(Theme.text)
                            Text(preset.subtitle)
                                .font(.subheadline)
                                .foregroundColor(Theme.softText)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .background(
                        selected ? Theme.raisedCard : Theme.card,
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(selected ? preset.accent : Theme.outline, lineWidth: selected ? 1.75 : 1)
                    )
                    .shadow(color: selected ? preset.accent.opacity(0.32) : .clear, radius: 14, y: 2)
                }
                .buttonStyle(PressableCardStyle())
            }
        }
    }
}

// MARK: - Design System (Backwards-Compatible Theme Facade)

enum Theme {
    // VyseTV dark obsidian-navy base (#07080F / #0E1020 / #171A2E) + clean light mode
    static var background: Color { color(light: 0xF5F6FA, dark: 0x07080F) }
    static var card: Color       { color(light: 0xFFFFFF, dark: 0x0E1020) }
    static var raisedCard: Color { color(light: 0xECEEF5, dark: 0x171A2E) }
    static var outline: Color    { color(light: 0xD9DDE8, dark: 0x252A42) }
    static var text: Color       { color(light: 0x161824, dark: 0xF5F6FA) }
    static var softText: Color   { color(light: 0x626880, dark: 0x9CA3BD) }

    // Primary accent dynamically tracks the active VyseTV theme preset
    static var accent: Color     { ThemeStore.shared.current.accent }
    static var accentHot: Color  { ThemeStore.shared.current.deeperAccent }
    static var haze: Color       { ThemeStore.shared.current.haze }
    static var sage: Color       { ThemeStore.shared.current.accent }

    static let peach  = color(light: 0xD97706, dark: 0xFFA53A)
    static let rose   = color(light: 0xDC2626, dark: 0xFF6B5B)
    static let sky    = color(light: 0x2563EB, dark: 0x3B82F6)
    static let butter = color(light: 0xCA8A04, dark: 0xF59E0B)

    // Radii & spacing
    static let cardRadius: CGFloat = 18
    static let thumbRadius: CGFloat = 12
    static let screenPadding: CGFloat = 16
    static let cardGap: CGFloat = 12
    static let sectionGap: CGFloat = 24

    static func color(light: UInt, dark: UInt) -> Color {
        Color(UIColor { t in
            let h = t.userInterfaceStyle == .dark ? dark : light
            return UIColor(hex: h)
        })
    }

    static func largeTitle(_ text: String) -> Text {
        Text(text)
            .font(.system(.largeTitle, design: .serif).weight(.medium))
            .foregroundColor(Theme.text)
    }

    static func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundColor(Theme.softText)
            .textCase(nil)
            .accessibilityAddTraits(.isHeader)
    }

    static func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }

    // Deterministic FNV-1a hash so folder colors stay identical across launches
    static func stableHash(_ string: String) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for b in string.utf8 {
            hash ^= UInt64(b)
            hash = hash &* 1099511628211
        }
        return hash
    }

    static func folderColor(for name: String) -> Color {
        let palette: [Color] = [accent, sky, butter, peach, rose]
        let idx = Int(stableHash(name.lowercased()) % UInt64(palette.count))
        return palette[idx]
    }
}

// Compatibility aliases
var paper: Color { Theme.background }
var card: Color { Theme.card }
var sage: Color { Theme.sage }
var peach: Color { Theme.peach }

// MARK: - Formatting & File Kind

func bytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, n), countStyle: .file)
}

enum FileKind: String, CaseIterable, Identifiable {
    case all = "All"
    case folders = "Folders"
    case docs = "Docs"
    case images = "Images"
    case videos = "Videos"
    case audio = "Audio"
    case notes = "Notes"
    case starred = "Starred"

    var id: String { rawValue }

    static let docExts: Set<String> = ["pdf", "doc", "docx", "txt", "md", "rtf", "xls", "xlsx", "csv", "ppt", "pptx"]
    static let imageExts: Set<String> = ["jpg", "jpeg", "png", "heic", "gif", "webp"]
    static let videoExts: Set<String> = ["mp4", "mov", "m4v", "3gp", "3gpp", "mkv", "webm", "avi", "wmv", "flv", "ts", "m2ts", "mts", "mpg", "mpeg", "ogv", "divx", "vob", "rm", "rmvb", "asf", "f4v"]
    static let audioExts: Set<String> = ["mp3", "m4a", "aac", "wav", "wave", "flac", "aif", "aiff", "caf", "alac", "ogg", "oga", "opus", "wma", "mka", "ape", "mp2", "amr", "awb", "dts", "ac3", "eac3", "m4b", "aax"]
    static let noteExts: Set<String> = ["sdocx"]

    static func matches(name: String, isDir: Bool, filter: FileKind, isStarred: Bool = false) -> Bool {
        let e = (name as NSString).pathExtension.lowercased()
        switch filter {
        case .all: return true
        case .folders: return isDir
        case .docs: return !isDir && docExts.contains(e)
        case .images: return !isDir && imageExts.contains(e)
        case .videos: return !isDir && videoExts.contains(e)
        case .audio: return !isDir && audioExts.contains(e)
        case .notes: return !isDir && noteExts.contains(e)
        case .starred: return isStarred
        }
    }
}

// MARK: - Reusable Components

struct SoftCardModifier: ViewModifier {
    var raised: Bool = false
    var padding: CGFloat = 14
    var cornerRadius: CGFloat = Theme.cardRadius

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(raised ? Theme.raisedCard : Theme.card, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Theme.outline, lineWidth: 1)
            )
    }
}

extension View {
    func softCard(raised: Bool = false, padding: CGFloat = 14, cornerRadius: CGFloat = Theme.cardRadius) -> some View {
        modifier(SoftCardModifier(raised: raised, padding: padding, cornerRadius: cornerRadius))
    }
}

struct PressableCardStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1.0)
            .animation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.8), value: configuration.isPressed)
    }
}

struct Chip: View {
    let title: String
    var icon: String? = nil
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button {
            Theme.haptic(.light)
            action()
        } label: {
            HStack(spacing: 6) {
                if let icon = icon {
                    Image(systemName: icon)
                        .font(.caption.weight(.semibold))
                }
                Text(title)
                    .font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 36)
            .foregroundColor(selected ? Color.black : Theme.text)
            .background(selected ? Theme.accent : Theme.card, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(selected ? Theme.accent : Theme.outline, lineWidth: 1)
            )
        }
        .buttonStyle(PressableCardStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - iOS-style file & folder icons (SF Symbols, Files-app vibe)

struct FolderIcon: View {
    let name: String
    var size: CGFloat = 48

    var body: some View {
        // iOS Files folder: filled SF Symbol in system blue, palette-rendered
        // so the tab/front get the two-tone depth of the real thing.
        Image(systemName: "folder.fill")
            .font(.system(size: size * 0.92, weight: .regular))
            .symbolRenderingMode(.palette)
            .foregroundStyle(
                Color(red: 0.35, green: 0.65, blue: 1.0),
                Color(red: 0.10, green: 0.45, blue: 0.95)
            )
            .frame(width: size, height: size * 0.82)
            .accessibilityHidden(true)
    }
}

struct FileBadge: View {
    let name: String
    var size: CGFloat = 44
    var thumbnail: UIImage? = nil

    /// SF Symbol + iOS system colour per file type, like the Files app.
    private var spec: (symbol: String, tint: Color) {
        let e = (name as NSString).pathExtension.lowercased()
        switch e {
        case "pdf":
            return ("doc.richtext.fill", .red)
        case "sdocx":
            return ("note.text", .yellow)
        case "jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "tiff", "bmp", "svg":
            return ("photo.fill", .green)
        case "mp4", "mov", "m4v", "3gp", "3gpp", "mkv", "webm", "avi", "wmv", "flv", "ts", "m2ts", "mts", "mpg", "mpeg", "ogv", "divx", "vob", "rm", "rmvb", "asf", "f4v":
            return ("play.rectangle.fill", .blue)
        case "mp3", "m4a", "aac", "wav", "wave", "flac", "aif", "aiff", "caf", "alac", "ogg", "oga", "opus", "wma", "mka", "ape", "mp2", "amr", "awb", "dts", "ac3", "eac3", "m4b", "aax":
            return ("music.note", .pink)
        case "zip", "rar", "7z", "tar", "gz", "bz2", "xz":
            return ("archivebox.fill", .orange)
        case "xls", "xlsx", "csv", "numbers":
            return ("tablecells.fill", .green)
        case "ppt", "pptx", "key":
            return ("rectangle.on.rectangle.fill", .orange)
        case "doc", "docx", "pages", "odt":
            return ("doc.text.fill", .blue)
        case "txt", "md", "rtf", "log":
            return ("doc.plaintext.fill", .gray)
        case "epub", "mobi", "azw", "azw3":
            return ("book.closed.fill", .orange)
        case "srt", "vtt", "ass", "ssa", "ttml", "lrc", "elrc":
            return ("captions.bubble.fill", .teal)
        case "swift", "kt", "java", "c", "cpp", "h", "py", "js", "ts", "html", "css", "json", "xml", "sh", "yml", "yaml":
            return ("chevron.left.forwardslash.chevron.right", .purple)
        case "ipa", "dmg", "pkg", "apk", "exe":
            return ("app.fill", .indigo)
        case "ttf", "otf", "woff", "woff2":
            return ("textformat", .purple)
        case "iso", "img":
            return ("externaldrive.fill", .gray)
        default:
            return ("doc.fill", .gray)
        }
    }

    var body: some View {
        let s = spec
        let ext = (name as NSString).pathExtension.uppercased()
        Group {
            if let thumbnail = thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.thumbRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.thumbRadius, style: .continuous)
                            .strokeBorder(Theme.outline, lineWidth: 1)
                    )
            } else {
                // iOS Files document: white page, coloured glyph, extension tag.
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: size * 0.16, style: .continuous)
                        .fill(Color.white)
                        .overlay(
                            RoundedRectangle(cornerRadius: size * 0.16, style: .continuous)
                                .strokeBorder(Color.black.opacity(0.10), lineWidth: 1)
                        )
                        .shadow(color: Color.black.opacity(0.18), radius: 3, y: 1)
                    Image(systemName: s.symbol)
                        .font(.system(size: size * 0.40, weight: .semibold))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundColor(s.tint)
                        .offset(y: -size * 0.18)
                    if !ext.isEmpty {
                        Text(ext)
                            .font(.system(size: max(7, size * 0.17), weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1.5)
                            .background(s.tint, in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                            .padding(.bottom, size * 0.09)
                    }
                }
                .frame(width: size * 0.82, height: size)
                .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }
}

struct EmptyState: View {
    let icon: String
    let message: String
    var buttonTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 38, weight: .light))
                .symbolRenderingMode(.hierarchical)
                .foregroundColor(Theme.accent)
                .frame(width: 72, height: 72)
                .background(Theme.card, in: Circle())
                .overlay(Circle().strokeBorder(Theme.outline, lineWidth: 1))
                .accessibilityHidden(true)

            Text(message)
                .font(.body)
                .foregroundColor(Theme.softText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if let title = buttonTitle, let action = action {
                Button(action: action) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .frame(minHeight: 44)
                        .background(Theme.accent, in: Capsule())
                }
                .buttonStyle(PressableCardStyle())
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity)
    }
}

struct SkeletonCard: View {
    var isGrid: Bool
    @State private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if isGrid {
                VStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: Theme.thumbRadius, style: .continuous)
                        .fill(Theme.raisedCard)
                        .frame(width: 48, height: 48)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Theme.raisedCard)
                        .frame(height: 12)
                        .padding(.horizontal, 6)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Theme.raisedCard.opacity(0.6))
                        .frame(width: 52, height: 10)
                }
                .frame(maxWidth: .infinity)
                .softCard(padding: 12)
            } else {
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: Theme.thumbRadius, style: .continuous)
                        .fill(Theme.raisedCard)
                        .frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 6) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Theme.raisedCard)
                            .frame(width: 160, height: 13)
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Theme.raisedCard.opacity(0.6))
                            .frame(width: 90, height: 10)
                    }
                    Spacer()
                }
                .softCard(padding: 12)
            }
        }
        .opacity(pulse ? 0.55 : 1.0)
        .onAppear {
            if !reduceMotion {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
        }
        .accessibilityHidden(true)
    }
}

struct SearchField: View {
    @Binding var text: String
    var prompt: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(Theme.softText)
                .font(.subheadline)
            TextField(prompt, text: $text)
                .foregroundColor(Theme.text)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(Theme.softText)
                }
                .frame(minWidth: 32, minHeight: 32)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.outline, lineWidth: 1)
        )
    }
}