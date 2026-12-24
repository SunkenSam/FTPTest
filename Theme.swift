import SwiftUI
import UIKit

// MARK: - Design System

enum Theme {
    // Dynamic palette: warm green-black dark (default), warm cream light
    static let background = color(light: 0xF5F1E8, dark: 0x1B211D)
    static let card       = color(light: 0xFFFFFF, dark: 0x252C27)
    static let raisedCard = color(light: 0xECE7DB, dark: 0x2E3630)
    static let outline    = color(light: 0xDCD6C8, dark: 0x3A433C)
    static let text       = color(light: 0x242A25, dark: 0xEDE8DD)
    static let softText   = color(light: 0x6A726B, dark: 0x9AA39B)

    static let sage   = color(light: 0x5B7458, dark: 0xA3BC9C)
    static let peach  = color(light: 0xC47759, dark: 0xE5AD8E)
    static let rose   = color(light: 0xB36555, dark: 0xC98B7A)
    static let sky    = color(light: 0x5B7E96, dark: 0x8FAFC4)
    static let butter = color(light: 0xB5964E, dark: 0xD9C28A)

    // Radii & spacing
    static let cardRadius: CGFloat = 18
    static let thumbRadius: CGFloat = 12
    static let screenPadding: CGFloat = 16
    static let cardGap: CGFloat = 12
    static let sectionGap: CGFloat = 24

    static func color(light: UInt, dark: UInt) -> Color {
        Color(UIColor { t in
            let h = t.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((h >> 16) & 0xFF) / 255,
                green: CGFloat((h >> 8) & 0xFF) / 255,
                blue: CGFloat(h & 0xFF) / 255,
                alpha: 1
            )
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
        let palette: [Color] = [sage, sky, butter, peach, rose]
        let idx = Int(stableHash(name.lowercased()) % UInt64(palette.count))
        return palette[idx]
    }
}

// Compatibility aliases for Viewer.swift until Stage B updates it
let paper = Theme.background
let card = Theme.card
let sage = Theme.sage
let peach = Theme.peach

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
            .foregroundColor(selected ? Color(UIColor(red: 0.11, green: 0.13, blue: 0.11, alpha: 1)) : Theme.text)
            .background(selected ? Theme.sage : Theme.card, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(selected ? Theme.sage : Theme.outline, lineWidth: 1)
            )
        }
        .buttonStyle(PressableCardStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct FolderIcon: View {
    let name: String
    var size: CGFloat = 48

    var body: some View {
        let base = Theme.folderColor(for: name)
        ZStack(alignment: .bottom) {
            // Back tab
            RoundedRectangle(cornerRadius: size * 0.14, style: .continuous)
                .fill(base.opacity(0.68))
                .frame(width: size * 0.44, height: size * 0.22)
                .offset(x: -size * 0.22, y: -size * 0.56)

            // Back plate
            RoundedRectangle(cornerRadius: size * 0.16, style: .continuous)
                .fill(base.opacity(0.75))
                .frame(width: size, height: size * 0.72)

            // Peeking paper sheet
            RoundedRectangle(cornerRadius: size * 0.08, style: .continuous)
                .fill(Theme.text.opacity(0.92))
                .frame(width: size * 0.76, height: size * 0.46)
                .offset(y: -size * 0.20)

            // Front flap
            RoundedRectangle(cornerRadius: size * 0.16, style: .continuous)
                .fill(base)
                .frame(width: size, height: size * 0.58)
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.16, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
                )
        }
        .frame(width: size, height: size * 0.82)
        .accessibilityHidden(true)
    }
}

struct FileBadge: View {
    let name: String
    var size: CGFloat = 44
    var thumbnail: UIImage? = nil

    private var spec: (symbol: String, tint: Color) {
        let e = (name as NSString).pathExtension.lowercased()
        switch e {
        case "pdf":
            return ("doc.richtext.fill", Theme.rose)
        case "sdocx":
            return ("note.text", Theme.butter)
        case "jpg", "jpeg", "png", "heic", "gif", "webp":
            return ("photo.fill", Theme.sky)
        case "mp4", "mov", "m4v", "3gp", "3gpp", "mkv", "webm", "avi", "wmv", "flv", "ts", "m2ts", "mts", "mpg", "mpeg", "ogv", "divx", "vob", "rm", "rmvb", "asf", "f4v":
            return ("play.rectangle.fill", Theme.peach)
        case "mp3", "m4a", "aac", "wav", "wave", "flac", "aif", "aiff", "caf", "alac", "ogg", "oga", "opus", "wma", "mka", "ape", "mp2", "amr", "awb", "dts", "ac3", "eac3", "m4b", "aax":
            return ("music.note", Theme.sage)
        case "zip", "rar", "7z", "tar", "gz":
            return ("shippingbox.fill", Theme.peach)
        case "txt", "md", "rtf":
            return ("doc.text.fill", Theme.sage)
        default:
            return ("doc.fill", Theme.softText)
        }
    }

    var body: some View {
        let s = spec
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
                ZStack {
                    RoundedRectangle(cornerRadius: Theme.thumbRadius, style: .continuous)
                        .fill(s.tint.opacity(0.18))
                    RoundedRectangle(cornerRadius: Theme.thumbRadius, style: .continuous)
                        .strokeBorder(s.tint.opacity(0.35), lineWidth: 1)
                    Image(systemName: s.symbol)
                        .font(.system(size: size * 0.42, weight: .medium))
                        .foregroundColor(s.tint)
                }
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
                .foregroundColor(Theme.sage)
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
                        .foregroundColor(Color(UIColor(red: 0.11, green: 0.13, blue: 0.11, alpha: 1)))
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .frame(minHeight: 44)
                        .background(Theme.sage, in: Capsule())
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
