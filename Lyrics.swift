import SwiftUI

struct LyricWord: Identifiable, Hashable {
    var id: String { "\(start)-\(text)" }
    let text: String
    let start: Double
    let end: Double
}

struct LyricLine: Identifiable, Hashable {
    var id: String { "\(start)-\(text)" }
    let start: Double
    let end: Double
    let text: String
    let words: [LyricWord]
}

enum LyricsParser {
    static func parse(_ data: Data, filename: String) -> [LyricLine] {
        let text = String(decoding: data, as: UTF8.self)
        let ext = (filename as NSString).pathExtension.lowercased()
        if ext == "ttml" || text.contains("<tt") {
            return parseTTML(text)
        }
        return parseLRC(text)
    }

    private static func seconds(_ value: String) -> Double? {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        if clean.hasSuffix("s"), let number = Double(clean.dropLast()) {
            return number
        }
        let parts = clean.split(separator: ":").map(String.init)
        if parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) {
            return h * 3600 + m * 60 + s
        }
        if parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) {
            return m * 60 + s
        }
        return Double(clean)
    }

    private static func matches(_ pattern: String, in text: String) -> [NSTextCheckingResult] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func group(_ result: NSTextCheckingResult, _ index: Int, in text: String) -> String {
        guard index < result.numberOfRanges, let range = Range(result.range(at: index), in: text) else { return "" }
        return String(text[range])
    }

    private static func stripTags(_ text: String) -> String {
        text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseTTML(_ text: String) -> [LyricLine] {
        var lines: [LyricLine] = []
        for match in matches(#"<p\b([^>]*)>(.*?)</p>"#, in: text) {
            let attrs = group(match, 1, in: text)
            let body = group(match, 2, in: text)
            func attr(_ name: String) -> Double? {
                guard let found = matches(name + #"="([^"]+)""#, in: attrs).first else { return nil }
                return seconds(group(found, 1, in: attrs))
            }
            let lineStart = attr("begin") ?? lines.last?.end ?? 0
            let lineEnd = attr("end") ?? (lineStart + 4)
            var words: [LyricWord] = []
            for span in matches(#"<span\b([^>]*)>(.*?)</span>"#, in: body) {
                let spanAttrs = group(span, 1, in: body)
                let wordText = stripTags(group(span, 2, in: body))
                guard !wordText.isEmpty else { continue }
                func spanAttr(_ name: String) -> Double? {
                    guard let found = matches(name + #"="([^"]+)""#, in: spanAttrs).first else { return nil }
                    return seconds(group(found, 1, in: spanAttrs))
                }
                let start = spanAttr("begin") ?? lineStart
                let end = spanAttr("end") ?? lineEnd
                for piece in wordText.split(separator: " ") {
                    words.append(LyricWord(text: String(piece), start: start, end: max(end, start + 0.05)))
                }
            }
            let plain = stripTags(body.replacingOccurrences(of: "</span>", with: " "))
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !plain.isEmpty else { continue }
            if words.isEmpty {
                words = plain.split(separator: " ").map {
                    LyricWord(text: String($0), start: lineStart, end: lineEnd)
                }
            }
            lines.append(LyricLine(start: lineStart, end: max(lineEnd, lineStart + 0.1), text: plain, words: words))
        }
        return lines.sorted { $0.start < $1.start }
    }

    private static func parseLRC(_ text: String) -> [LyricLine] {
        var raw: [(start: Double, body: String)] = []
        for row in text.components(separatedBy: .newlines) {
            let stamps = matches(#"\[(\d+:\d+(?:[.:]\d+)?)\]"#, in: row)
            guard !stamps.isEmpty else { continue }
            let body = row.replacingOccurrences(of: #"\[[^\]]+\]"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { continue }
            for stamp in stamps {
                if let start = seconds(group(stamp, 1, in: row)) {
                    raw.append((start, body))
                }
            }
        }
        raw.sort { $0.start < $1.start }
        return raw.enumerated().map { index, item in
            let end = index + 1 < raw.count ? raw[index + 1].start : item.start + 5
            var words: [LyricWord] = []
            let wordMatches = matches(#"<(\d+:\d+(?:[.:]\d+)?)>([^<]*)"#, in: item.body)
            if !wordMatches.isEmpty {
                for (wordIndex, match) in wordMatches.enumerated() {
                    let start = seconds(group(match, 1, in: item.body)) ?? item.start
                    let nextStart = wordIndex + 1 < wordMatches.count
                        ? seconds(group(wordMatches[wordIndex + 1], 1, in: item.body)) ?? end
                        : end
                    let chunk = group(match, 2, in: item.body).trimmingCharacters(in: .whitespaces)
                    for piece in chunk.split(separator: " ") {
                        words.append(LyricWord(text: String(piece), start: start, end: max(nextStart, start + 0.05)))
                    }
                }
            }
            let plain = item.body.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if words.isEmpty {
                words = plain.split(separator: " ").map {
                    LyricWord(text: String($0), start: item.start, end: end)
                }
            }
            return LyricLine(start: item.start, end: max(end, item.start + 0.1), text: plain, words: words)
        }
    }
}

struct SyncedLyricsView: View {
    let option: MediaSubtitleOption?
    @ObservedObject private var controller = MediaController.shared
    @State private var lines: [LyricLine] = []
    @State private var loading = false
    @State private var failed = false

    private var activeIndex: Int? {
        lines.lastIndex { controller.current >= $0.start }
    }

    var body: some View {
        Group {
            if loading {
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text("Loading lyrics…")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white.opacity(0.75))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if lines.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 44))
                        .foregroundColor(.white.opacity(0.55))
                    Text(failed ? "Couldn’t load the lyrics file" : "No synced lyrics beside this song")
                        .font(.headline)
                        .foregroundColor(.white.opacity(0.8))
                    Text("TTML, ELRC and LRC files with the same name are picked up automatically.")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                }
                .padding(28)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 26) {
                            Color.clear.frame(height: 90)
                            ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                                lyricLine(line, active: index == activeIndex)
                                    .id(index)
                                    .onTapGesture {
                                        controller.seek(to: line.start)
                                        controller.play()
                                    }
                            }
                            Color.clear.frame(height: 120)
                        }
                        .padding(.horizontal, 28)
                    }
                    .onChange(of: activeIndex) { index in
                        guard let index else { return }
                        withAnimation(.easeInOut(duration: 0.45)) {
                            proxy.scrollTo(index, anchor: .center)
                        }
                    }
                }
            }
        }
        .task(id: option?.url.absoluteString ?? "none") {
            await load()
        }
    }

    @ViewBuilder
    private func lyricLine(_ line: LyricLine, active: Bool) -> some View {
        if active {
            TimelineView(.periodic(from: .now, by: 0.05)) { _ in
                wordSweep(line)
            }
        } else {
            Text(line.text)
                .font(.system(size: 27, weight: .bold, design: .rounded))
                .foregroundColor(.white.opacity(0.32))
                .lineSpacing(4)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func wordSweep(_ line: LyricLine) -> some View {
        let now = controller.current
        var result = AttributedString()
        for (index, word) in line.words.enumerated() {
            var piece = AttributedString(word.text + (index == line.words.count - 1 ? "" : " "))
            let progress: Double
            if now >= word.end {
                progress = 1
            } else if now <= word.start {
                progress = 0
            } else {
                progress = (now - word.start) / max(0.05, word.end - word.start)
            }
            piece.foregroundColor = .white.opacity(0.38 + 0.62 * progress)
            if progress > 0 && progress < 1 {
                piece.backgroundColor = .white.opacity(0.16)
            }
            result += piece
        }
        return Text(result)
            .font(.system(size: 31, weight: .heavy, design: .rounded))
            .lineSpacing(5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .shadow(color: .white.opacity(0.25), radius: 12)
    }

    private func load() async {
        lines = []
        failed = false
        guard let option else { return }
        loading = true
        defer { loading = false }
        do {
            let data: Data
            if option.url.isFileURL {
                data = try Data(contentsOf: option.url)
            } else {
                data = try await URLSession.shared.data(from: option.url).0
            }
            let parsed = LyricsParser.parse(data, filename: option.name)
            lines = parsed
            failed = parsed.isEmpty
        } catch {
            failed = true
        }
    }
}
