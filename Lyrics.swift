import SwiftUI
import CryptoKit

// MARK: - Word-Synced Lyrics Data Model (Mornye-compatible TTML / ELRC / LRC)

struct LyricWord: Identifiable, Hashable {
    let id: Int
    let text: String
    let start: Double
    let end: Double
    let appendSpace: Bool
}

struct LyricLine: Identifiable, Hashable {
    let id: Int
    let start: Double
    let end: Double
    let text: String
    let words: [LyricWord]
    let voice: String?
    let isBackground: Bool
    let translation: String?
    let isGap: Bool

    var hasWordTimings: Bool {
        words.count > 1 && words.contains { abs($0.start - start) > 0.01 || abs($0.end - end) > 0.01 }
    }
}

// MARK: - Parser (XMLParser for TTML + Enhanced ELRC / LRC)

enum LyricsParser {
    static func parse(_ data: Data, filename: String) -> [LyricLine] {
        let text = String(decoding: data, as: UTF8.self)
        let ext = (filename as NSString).pathExtension.lowercased()
        let raw: [LyricLine]
        if ext == "ttml" || text.contains("<?xml") || text.contains("<tt ") || text.contains("<tt>") || text.contains("<tt\n") || text.contains("http://www.w3.org/ns/ttml") {
            raw = TTMLParser().parse(data: data)
        } else {
            raw = parseLRC(text)
        }
        return insertGapIndicators(in: raw)
    }

    static func parseTimestamp(_ value: String) -> Double? {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        let result: Double?
        if clean.hasSuffix("ms"), let number = Double(clean.dropLast(2)) {
            result = number / 1000.0
        } else if clean.hasSuffix("s"), let number = Double(clean.dropLast()) {
            result = number
        } else {
            let parts = clean.split(separator: ":").map(String.init)
            if parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) {
                result = h * 3600 + m * 60 + s
            } else if parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]) {
                result = m * 60 + s
            } else {
                result = Double(clean)
            }
        }
        guard let v = result, v.isFinite, v >= 0 else { return nil }
        return v
    }

    private static func insertGapIndicators(in lines: [LyricLine]) -> [LyricLine] {
        guard !lines.isEmpty else { return [] }
        var output: [LyricLine] = []
        var nextId = 100_000
        if let first = lines.first, first.start >= 5.0 {
            output.append(LyricLine(
                id: nextId, start: 0, end: first.start, text: "",
                words: [], voice: nil, isBackground: false, translation: nil, isGap: true
            ))
            nextId += 1
        }
        var runningMaxEnd: Double = 0
        for (idx, line) in lines.enumerated() {
            output.append(line)
            runningMaxEnd = max(runningMaxEnd, line.end)
            if idx + 1 < lines.count {
                let nextLine = lines[idx + 1]
                let gap = nextLine.start - runningMaxEnd
                if gap >= 5.5 {
                    output.append(LyricLine(
                        id: nextId, start: runningMaxEnd, end: nextLine.start, text: "",
                        words: [], voice: nil, isBackground: false, translation: nil, isGap: true
                    ))
                    nextId += 1
                }
            }
        }
        return output
    }

    // MARK: - LRC / ELRC Parser

    private static func matches(_ pattern: String, in text: String) -> [NSTextCheckingResult] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func group(_ result: NSTextCheckingResult, _ index: Int, in text: String) -> String {
        guard index < result.numberOfRanges, let range = Range(result.range(at: index), in: text) else { return "" }
        return String(text[range])
    }

    private static func parseLRC(_ text: String) -> [LyricLine] {
        var offsetSeconds: Double = 0
        var rawEntries: [(start: Double, body: String, isBg: Bool)] = []
        let rows = text.components(separatedBy: .newlines)

        // Pre-pass for [offset:±ms] so line and word timestamps always share the same offset.
        for rawRow in rows {
            let trimmed = rawRow.trimmingCharacters(in: .whitespacesAndNewlines)
            if let offsetMatch = matches(#"^\[offset:\s*([+-]?\d+)\s*\]$"#, in: trimmed).first,
               let ms = Double(group(offsetMatch, 1, in: trimmed)) {
                offsetSeconds = ms / 1000.0
            }
        }

        for rawRow in rows {
            let trimmed = rawRow.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !matches(#"^\[offset:\s*([+-]?\d+)\s*\]$"#, in: trimmed).isEmpty { continue }

            // Skip metadata tags like [ti:...], [ar:...], [al:...]
            if !matches(#"^\[(ti|ar|al|by|length|re|ve|tool|au|la|encoder):.*\]$"#, in: trimmed).isEmpty {
                continue
            }

            var line = trimmed
            var isBg = false
            if let bgMatch = matches(#"\[bg:(.*)\]$"#, in: line).first {
                isBg = true
                let content = group(bgMatch, 1, in: line).trimmingCharacters(in: .whitespaces)
                if let range = Range(bgMatch.range, in: line) {
                    line.replaceSubrange(range, with: content)
                }
            }

            let stamps = matches(#"\[(\d+:\d+(?:[.:]\d+)?)\]"#, in: line)
            guard !stamps.isEmpty else { continue }
            let body = line.replacingOccurrences(of: #"\[\d+:\d+(?:[.:]\d+)?\]"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { continue }

            for stamp in stamps {
                if let start = parseTimestamp(group(stamp, 1, in: line)) {
                    rawEntries.append((max(0, start + offsetSeconds), body, isBg))
                }
            }
        }

        rawEntries.sort { $0.start < $1.start }

        var result: [LyricLine] = []
        for (idx, entry) in rawEntries.enumerated() {
            var body = entry.body
            var voice: String? = nil

            // Strip v1: / v2: / v1000: voice prefixes
            if let vMatch = matches(#"^(v\d+|F|M|D):\s*"#, in: body).first {
                voice = group(vMatch, 1, in: body).lowercased()
                if let range = Range(vMatch.range, in: body) {
                    body.removeSubrange(range)
                }
            }

            // Use next entry with a strictly greater start timestamp so duet lines don't collapse to 0.1s.
            let nextDistinct = rawEntries[(idx + 1)...].first { $0.start > entry.start + 0.05 }?.start
            let fallbackEnd = nextDistinct ?? (entry.start + 4.5)
            let wordMatches = matches(#"<(\d+:\d+(?:[.:]\d+)?)>([^<]*)"#, in: body)
            var words: [LyricWord] = []
            var lineEnd = fallbackEnd

            if !wordMatches.isEmpty {
                // Capture any leading text between [mm:ss.xx] and the first <mm:ss.xx> tag.
                if let firstRange = Range(wordMatches[0].range, in: body), firstRange.lowerBound > body.startIndex {
                    let leadRaw = String(body[..<firstRange.lowerBound])
                    let leadTrimmed = leadRaw.trimmingCharacters(in: .whitespaces)
                    if !leadTrimmed.isEmpty {
                        let firstWStart = max(entry.start + 0.05, (parseTimestamp(group(wordMatches[0], 1, in: body)) ?? fallbackEnd) + offsetSeconds)
                        let pieces = leadTrimmed.split(separator: " ").map(String.init)
                        for (pIdx, piece) in pieces.enumerated() {
                            let fracStart = entry.start + (firstWStart - entry.start) * (Double(pIdx) / Double(max(1, pieces.count)))
                            let fracEnd = entry.start + (firstWStart - entry.start) * (Double(pIdx + 1) / Double(max(1, pieces.count)))
                            let spaceAfter = (pIdx < pieces.count - 1) || leadRaw.hasSuffix(" ")
                            words.append(LyricWord(id: idx * 1000 + words.count, text: piece, start: fracStart, end: max(fracEnd, fracStart + 0.05), appendSpace: spaceAfter))
                        }
                    }
                }
                for (wIdx, match) in wordMatches.enumerated() {
                    let wStart = max(0, (parseTimestamp(group(match, 1, in: body)) ?? entry.start) + offsetSeconds)
                    let rawChunk = group(match, 2, in: body)
                    let nextStart: Double
                    if wIdx + 1 < wordMatches.count {
                        nextStart = max(wStart + 0.05, (parseTimestamp(group(wordMatches[wIdx + 1], 1, in: body)) ?? fallbackEnd) + offsetSeconds)
                    } else {
                        nextStart = max(wStart + 0.05, fallbackEnd)
                    }
                    // If whitespace led this chunk, mark appendSpace on previous word.
                    if rawChunk.hasPrefix(" "), let last = words.popLast() {
                        words.append(LyricWord(id: last.id, text: last.text, start: last.start, end: last.end, appendSpace: true))
                    }
                    let trimmedChunk = rawChunk.trimmingCharacters(in: .whitespaces)
                    if trimmedChunk.isEmpty {
                        if wIdx == wordMatches.count - 1 {
                            lineEnd = max(entry.start + 0.1, wStart)
                        }
                        continue
                    }
                    let trailingSpace = rawChunk.hasSuffix(" ")
                    let pieces = trimmedChunk.split(separator: " ").map(String.init)
                    for (pIdx, piece) in pieces.enumerated() {
                        let fracStart = wStart + (nextStart - wStart) * (Double(pIdx) / Double(max(1, pieces.count)))
                        let fracEnd = wStart + (nextStart - wStart) * (Double(pIdx + 1) / Double(max(1, pieces.count)))
                        let spaceAfter = (pIdx < pieces.count - 1) || trailingSpace
                        words.append(LyricWord(
                            id: idx * 1000 + words.count,
                            text: piece,
                            start: fracStart,
                            end: max(fracEnd, fracStart + 0.05),
                            appendSpace: spaceAfter
                        ))
                    }
                }
            }

            let plain = body.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !plain.isEmpty else { continue }

            if words.isEmpty {
                let pieces = plain.split(separator: " ").map(String.init)
                words = pieces.enumerated().map { pIdx, piece in
                    LyricWord(
                        id: idx * 1000 + pIdx,
                        text: piece,
                        start: entry.start,
                        end: max(lineEnd, entry.start + 0.1),
                        appendSpace: pIdx < pieces.count - 1
                    )
                }
            }

            result.append(LyricLine(
                id: idx,
                start: entry.start,
                end: max(lineEnd, words.last?.end ?? (entry.start + 0.1)),
                text: plain,
                words: words,
                voice: voice,
                isBackground: entry.isBg,
                translation: nil,
                isGap: false
            ))
        }
        return result
    }
}

// MARK: - Proper XMLParser for Apple Music / iTunes TTML

private final class TTMLParser: NSObject, XMLParserDelegate {
    private var lines: [LyricLine] = []
    private var inParagraph = false
    private var pStart: Double = 0
    private var pEnd: Double = 0
    private var pVoice: String?
    private var pWords: [LyricWord] = []
    private var pBgWords: [LyricWord] = []
    private var pTranslation = ""
    private var pRawText = ""

    private struct SpanFrame {
        let start: Double?
        let end: Double?
        let role: String?
        var text: String = ""
    }
    private var spanStack: [SpanFrame] = []
    private var nextLineId = 0

    func parse(data: Data) -> [LyricLine] {
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = self
        parser.parse()
        return lines.sorted { $0.start < $1.start }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let tag = (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased()
        if tag == "p" {
            inParagraph = true
            pStart = attributeDict["begin"].flatMap(LyricsParser.parseTimestamp) ?? lines.last?.end ?? 0
            pEnd = attributeDict["end"].flatMap(LyricsParser.parseTimestamp) ?? (pStart + 4.0)
            pVoice = attributeDict["ttm:agent"] ?? attributeDict["agent"]
            pWords = []
            pBgWords = []
            pTranslation = ""
            pRawText = ""
            spanStack = []
        } else if tag == "span", inParagraph {
            let s = attributeDict["begin"].flatMap(LyricsParser.parseTimestamp)
            let e = attributeDict["end"].flatMap(LyricsParser.parseTimestamp)
            let role = attributeDict["ttm:role"] ?? attributeDict["role"]
            spanStack.append(SpanFrame(start: s, end: e, role: role))
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inParagraph else { return }
        if !spanStack.isEmpty {
            if string.first?.isWhitespace == true || string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let insideBg = spanStack.contains { $0.role?.lowercased() == "x-bg" }
                if insideBg, let last = pBgWords.popLast(), !last.appendSpace {
                    pBgWords.append(LyricWord(id: last.id, text: last.text, start: last.start, end: last.end, appendSpace: true))
                }
            }
            spanStack[spanStack.count - 1].text += string
        } else {
            if string.contains(where: \.isWhitespace) {
                if let last = pWords.popLast() {
                    pWords.append(LyricWord(id: last.id, text: last.text, start: last.start, end: last.end, appendSpace: true))
                }
            }
            pRawText += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let tag = (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased()
        if tag == "span", inParagraph, let frame = spanStack.popLast() {
            let role = frame.role?.lowercased()
            let ancestorRoles = spanStack.compactMap { $0.role?.lowercased() }
            let insideTranslation = role == "x-translation" || ancestorRoles.contains("x-translation")
            let insideRoman = role == "x-roman" || ancestorRoles.contains("x-roman")
            if insideTranslation {
                let t = frame.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty {
                    pTranslation += (pTranslation.isEmpty ? "" : " ") + t
                }
                return
            }
            if insideRoman { return }
            let insideBg = role == "x-bg" || ancestorRoles.contains("x-bg")
            let raw = frame.text
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                if raw.contains(" ") {
                    if insideBg, let last = pBgWords.popLast() {
                        pBgWords.append(LyricWord(id: last.id, text: last.text, start: last.start, end: last.end, appendSpace: true))
                    } else if let last = pWords.popLast() {
                        pWords.append(LyricWord(id: last.id, text: last.text, start: last.start, end: last.end, appendSpace: true))
                    }
                }
                return
            }
            let wStart = frame.start ?? pStart
            let wEnd = max(frame.end ?? pEnd, wStart + 0.05)
            let hasTrailingSpace = raw.hasSuffix(" ")
            let pieces = trimmed.split(separator: " ").map(String.init)
            for (i, piece) in pieces.enumerated() {
                let fStart = wStart + (wEnd - wStart) * (Double(i) / Double(max(1, pieces.count)))
                let fEnd = wStart + (wEnd - wStart) * (Double(i + 1) / Double(max(1, pieces.count)))
                let space = (i < pieces.count - 1) || hasTrailingSpace
                let word = LyricWord(
                    id: nextLineId * 1000 + (insideBg ? 500 + pBgWords.count : pWords.count),
                    text: piece,
                    start: fStart,
                    end: max(fEnd, fStart + 0.05),
                    appendSpace: space
                )
                if insideBg { pBgWords.append(word) } else { pWords.append(word) }
            }
            if !insideBg { pRawText += raw }
        } else if tag == "p", inParagraph {
            inParagraph = false
            let mainText: String
            if !pWords.isEmpty {
                mainText = pWords.map { $0.text + ($0.appendSpace ? " " : "") }.joined().trimmingCharacters(in: .whitespaces)
            } else {
                mainText = pRawText.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }

            if !mainText.isEmpty {
                var finalWords = pWords
                if finalWords.isEmpty {
                    let pieces = mainText.split(separator: " ").map(String.init)
                    finalWords = pieces.enumerated().map { i, piece in
                        LyricWord(id: nextLineId * 1000 + i, text: piece, start: pStart, end: max(pEnd, pStart + 0.1), appendSpace: i < pieces.count - 1)
                    }
                }
                lines.append(LyricLine(
                    id: nextLineId,
                    start: pStart,
                    end: max(pEnd, pStart + 0.1),
                    text: mainText,
                    words: finalWords,
                    voice: pVoice,
                    isBackground: false,
                    translation: pTranslation.isEmpty ? nil : pTranslation,
                    isGap: false
                ))
                nextLineId += 1
            }

            if !pBgWords.isEmpty {
                let bgText = pBgWords.map { $0.text + ($0.appendSpace ? " " : "") }.joined().trimmingCharacters(in: .whitespaces)
                let bgStart = pBgWords.first?.start ?? pStart
                let bgEnd = pBgWords.last?.end ?? pEnd
                lines.append(LyricLine(
                    id: nextLineId,
                    start: bgStart,
                    end: max(bgEnd, bgStart + 0.1),
                    text: bgText,
                    words: pBgWords,
                    voice: pVoice,
                    isBackground: true,
                    translation: nil,
                    isGap: false
                ))
                nextLineId += 1
            }
        }
    }
}

// MARK: - Lyrics Loader + Disk Cache

final class LyricsLoader: ObservableObject {
    @Published var lines: [LyricLine] = []
    @Published var loading = false
    @Published var failed = false
    private var loadedURL: String?

    private var loadTask: Task<Void, Never>?

    func load(option: MediaSubtitleOption?) async {
        let targetKey = option?.name ?? "none"
        let fullKey = option.map { "\($0.name)|\($0.url.lastPathComponent)" } ?? "none"
        if loadedURL == fullKey && (!lines.isEmpty || failed) { return }
        await MainActor.run {
            loadedURL = fullKey
            lines = []
            failed = false
            loading = option != nil
        }
        guard let option else { return }

        // Key by URL path component (excluding rotating proxy token) + filename to avoid cross-folder collisions.
        let stableKey = option.url.isFileURL
            ? option.url.path
            : "\(option.url.path.split(separator: "/").dropFirst().joined(separator: "/"))|\(option.name)"
        let hash = SHA256.hash(data: Data(stableKey.utf8)).map { String(format: "%02x", $0) }.joined()
        let lyricsCacheDir = cacheDir.appendingPathComponent("lyrics")
        let cachedFile = lyricsCacheDir.appendingPathComponent(hash + "." + ext(option.name))

        do {
            let data: Data
            var shouldCache = false
            if option.url.isFileURL {
                data = try Data(contentsOf: option.url)
            } else if let cached = try? Data(contentsOf: cachedFile), !cached.isEmpty {
                data = cached
            } else {
                let (fetched, response) = try await URLSession.shared.data(from: option.url)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    throw URLError(.badServerResponse)
                }
                data = fetched
                shouldCache = true
            }
            let parsed = LyricsParser.parse(data, filename: option.name)
            if shouldCache && !parsed.isEmpty {
                try? FileManager.default.createDirectory(at: lyricsCacheDir, withIntermediateDirectories: true)
                try? data.write(to: cachedFile, options: .atomic)
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self.loadedURL == fullKey else { return }
                self.lines = parsed
                self.failed = parsed.isEmpty
                self.loading = false
            }
        } catch {
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self.loadedURL == fullKey else { return }
                self.failed = true
                self.loading = false
            }
        }
        _ = targetKey
    }
}

// MARK: - Wrapping Word Flow Layout (iOS 16 Native Layout Protocol)

struct LyricWordFlowLayout: Layout {
    var lineSpacing: CGFloat = 6
    var alignment: HorizontalAlignment = .leading

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let rows = computeRows(maxWidth: maxWidth, subviews: subviews)
        let totalHeight = rows.reduce(CGFloat(0)) { $0 + $1.height } + CGFloat(max(0, rows.count - 1)) * lineSpacing
        return CGSize(width: maxWidth.isFinite ? maxWidth : (rows.map(\.width).max() ?? 0), height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = computeRows(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            let startX: CGFloat
            switch alignment {
            case .trailing: startX = bounds.maxX - row.width
            case .center: startX = bounds.midX - row.width / 2
            default: startX = bounds.minX
            }
            var x = startX
            for item in row.items {
                let size = item.size
                subviews[item.index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width
            }
            y += row.height + lineSpacing
        }
    }

    private struct RowItem { let index: Int; let size: CGSize }
    private struct Row { var items: [RowItem] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func computeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for (i, sub) in subviews.enumerated() {
            let size = sub.sizeThatFits(.unspecified)
            if current.width + size.width > maxWidth && !current.items.isEmpty {
                rows.append(current)
                current = Row()
            }
            current.items.append(RowItem(index: i, size: size))
            current.width += size.width
            current.height = max(current.height, size.height)
        }
        if !current.items.isEmpty { rows.append(current) }
        return rows
    }
}

// MARK: - Single Word Horizontal Sweep + Lift + Held Glow (Mornye _TimedLyricSweepPainter)

private struct SweepingWordView: View {
    let word: LyricWord
    let now: Double
    let fontSize: CGFloat
    let weight: Font.Weight

    var body: some View {
        let duration = max(0.05, word.end - word.start)
        let progress = min(1.0, max(0.0, (now - word.start) / duration))
        let display = word.text + (word.appendSpace ? " " : "")

        // Subtle lift matching Mornye (fontSize * 0.05 quantized to 0.25pt)
        let rawLift: Double = progress > 0 ? sin(min(1.0, progress * 1.15) * .pi * 0.5) * Double(fontSize) * 0.05 : 0
        let lift = -CGFloat((rawLift * 4.0).rounded() / 4.0)

        // Held-word glow (Mornye glowSigma = fontSize * 0.2, fades 500ms after word end)
        let isHeld = duration >= 0.55 && progress > 0.05
        let afterEnd = max(0.0, now - word.end)
        let glowAlpha: Double = isHeld ? max(0.0, 1.0 - afterEnd / 0.5) * min(1.0, progress * 2.0) : 0

        let textView = Text(display)
            .font(.system(size: fontSize, weight: weight, design: .rounded))

        ZStack(alignment: .leading) {
            textView.foregroundColor(.white.opacity(0.32))
            if progress > 0 {
                textView
                    .foregroundColor(.white)
                    .shadow(color: glowAlpha > 0.02 ? .white.opacity(0.45 * glowAlpha) : .clear, radius: fontSize * 0.2)
                    .mask(
                        GeometryReader { geo in
                            let feather = 0.12
                            let p = progress * (1.0 + feather)
                            LinearGradient(
                                stops: [
                                    .init(color: .white, location: max(0, min(1, p - feather))),
                                    .init(color: .clear, location: max(0, min(1, p)))
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: geo.size.width, height: geo.size.height)
                        }
                    )
            }
        }
        .offset(y: lift)
    }
}

// MARK: - Gap Indicator Dots (Mornye LyricGapIndicator)

private struct LyricGapDotsView: View {
    let start: Double
    let end: Double
    let now: Double

    var body: some View {
        let progress = min(1.0, max(0.0, (now - start) / max(0.5, end - start)))
        HStack(spacing: 10) {
            ForEach(0..<3, id: \.self) { i in
                let threshold = Double(i) / 3.0
                let local = min(1.0, max(0.0, (progress - threshold) * 3.0))
                Circle()
                    .fill(Color.white.opacity(0.25 + 0.70 * local))
                    .frame(width: 9, height: 9)
                    .scaleEffect(0.82 + 0.26 * local)
            }
        }
        .padding(.vertical, 8)
    }
}

// MARK: - Full Synced Lyrics View (Mornye Style)

struct SyncedLyricsView: View {
    let option: MediaSubtitleOption?
    @ObservedObject private var controller = MediaController.shared
    @StateObject private var loader = LyricsLoader()
    @State private var userScrolling = false
    @State private var resumeScrollTask: Task<Void, Never>?

    private func activeIndex(at now: Double) -> Int? {
        loader.lines.lastIndex { now >= $0.start }
    }

    var body: some View {
        Group {
            if loader.loading {
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text("Loading lyrics…")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white.opacity(0.75))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if loader.lines.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 44))
                        .foregroundColor(.white.opacity(0.5))
                    Text(loader.failed ? "Couldn’t load the lyrics file" : "No synced lyrics beside this song")
                        .font(.headline)
                        .foregroundColor(.white.opacity(0.85))
                    Text("Place a matching .ttml, .elrc, or .lrc file in the same router folder.")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                }
                .padding(28)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !controller.isPlaying)) { _ in
                    let now = controller.interpolatedTime()
                    let currentIdx = activeIndex(at: now)
                    ScrollViewReader { proxy in
                        ScrollView(showsIndicators: false) {
                            LazyVStack(alignment: .leading, spacing: 26) {
                                Color.clear.frame(height: 80)
                                ForEach(Array(loader.lines.enumerated()), id: \.element.id) { index, line in
                                    let isActive = index == currentIdx
                                    let distance = currentIdx.map { abs(index - $0) } ?? 0
                                    lyricRow(line: line, now: now, isActive: isActive, distance: distance)
                                        .id(index)
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            guard !line.isGap else { return }
                                            userScrolling = false
                                            resumeScrollTask?.cancel()
                                            Theme.haptic(.light)
                                            controller.seek(to: line.start)
                                            controller.play()
                                        }
                                }
                                Color.clear.frame(height: 160)
                            }
                            .padding(.horizontal, 26)
                        }
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 8)
                                .onChanged { _ in
                                    userScrolling = true
                                    resumeScrollTask?.cancel()
                                }
                                .onEnded { _ in
                                    resumeScrollTask?.cancel()
                                    resumeScrollTask = Task {
                                        try? await Task.sleep(nanoseconds: 3_500_000_000)
                                        if !Task.isCancelled {
                                            await MainActor.run { userScrolling = false }
                                        }
                                    }
                                }
                        )
                        .onChange(of: currentIdx) { idx in
                            guard let idx, !userScrolling else { return }
                            withAnimation(.spring(response: 0.52, dampingFraction: 0.86)) {
                                proxy.scrollTo(idx, anchor: UnitPoint(x: 0.5, y: 0.34))
                            }
                        }
                        .onAppear {
                            if let idx = currentIdx {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                                    proxy.scrollTo(idx, anchor: UnitPoint(x: 0.5, y: 0.34))
                                }
                            }
                        }
                    }
                }
            }
        }
        .task(id: option?.url.absoluteString ?? "none") {
            await loader.load(option: option)
        }
    }

    @ViewBuilder
    private func lyricRow(line: LyricLine, now: Double, isActive: Bool, distance: Int) -> some View {
        let isRightVoice = line.voice == "v2" || line.voice == "f"
        let hAlign: HorizontalAlignment = isRightVoice ? .trailing : .leading
        let frameAlign: Alignment = isRightVoice ? .trailing : .leading
        let blurRadius: CGFloat = (isActive || userScrolling) ? 0 : min(4.2, CGFloat(distance) * 1.15)
        let fontSize: CGFloat = line.isBackground ? 20 : (isActive ? 29 : 26)

        if line.isGap {
            if isActive {
                LyricGapDotsView(start: line.start, end: line.end, now: now)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
            } else {
                Color.clear.frame(height: 6)
            }
        } else {
            VStack(alignment: hAlign, spacing: 6) {
                if isActive {
                    LyricWordFlowLayout(lineSpacing: 5, alignment: hAlign) {
                        ForEach(line.words) { word in
                            SweepingWordView(
                                word: word,
                                now: now,
                                fontSize: fontSize,
                                weight: line.isBackground ? .semibold : .bold
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: frameAlign)
                } else {
                    Text(line.text)
                        .font(.system(size: fontSize, weight: line.isBackground ? .semibold : .bold, design: .rounded))
                        .foregroundColor(.white.opacity(line.isBackground ? 0.24 : 0.34))
                        .multilineTextAlignment(isRightVoice ? .trailing : .leading)
                        .lineSpacing(4)
                        .frame(maxWidth: .infinity, alignment: frameAlign)
                }

                if let translation = line.translation {
                    Text(translation)
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.white.opacity(isActive ? 0.68 : 0.32))
                        .multilineTextAlignment(isRightVoice ? .trailing : .leading)
                }
            }
            .blur(radius: blurRadius)
            .opacity(isActive ? 1.0 : (userScrolling ? 0.65 : 0.85))
            .animation(.easeOut(duration: 0.28), value: isActive)
        }
    }
}

// MARK: - Single-Line Live Lyric Preview Strip (Mornye PlayerLyricPreview)

struct PlayerLyricPreviewView: View {
    let option: MediaSubtitleOption?
    let onTap: () -> Void
    @ObservedObject private var controller = MediaController.shared
    @StateObject private var loader = LyricsLoader()

    var body: some View {
        Group {
            if !loader.lines.isEmpty {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !controller.isPlaying)) { _ in
                    let now = controller.interpolatedTime()
                    let active = loader.lines.last { now >= $0.start && !$0.isGap }
                    Button(action: onTap) {
                        HStack(spacing: 8) {
                            Image(systemName: "quote.bubble.fill")
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.65))
                            if let line = active {
                                Text(line.text)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(.white.opacity(0.92))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            } else {
                                Text("Synced lyrics available")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundColor(.white.opacity(0.65))
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .task(id: option?.url.absoluteString ?? "none") {
            await loader.load(option: option)
        }
    }
}