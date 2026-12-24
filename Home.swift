import SwiftUI
import UIKit

struct HomeView: View {
    @EnvironmentObject var model: Model
    @EnvironmentObject var store: Store
    @AppStorage("displayName") private var displayName = ""
    @AppStorage("host") private var host = "192.168.1.1"
    var goToBrowse: () -> Void

    @State private var search = ""
    @State private var filter: FileKind = .all
    @State private var viewing: SavedRecord?
    @State private var missingRecord: SavedRecord?

    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: Date())
        let base = hour < 12 ? "Good morning" : hour < 17 ? "Good afternoon" : "Good evening"
        let name = displayName.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? base : "\(base), \(name)"
    }

    private var searchResults: [SavedRecord] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        var seen = Set<String>()
        var out: [SavedRecord] = []

        func add(_ rec: SavedRecord) {
            guard !seen.contains(rec.fullPath) else { return }
            guard rec.name.localizedCaseInsensitiveContains(q) else { return }
            guard FileKind.matches(name: rec.name, isDir: rec.isDir, filter: filter, isStarred: store.isStarred(rec.fullPath)) else { return }
            seen.insert(rec.fullPath)
            out.append(rec)
        }

        store.pins.forEach(add)
        store.stars.forEach(add)
        store.recents.forEach(add)
        for (folder, list) in model.visited {
            for item in list {
                let full = join(folder, item.name)
                add(SavedRecord(fullPath: full, name: item.name, isDir: item.isDir, size: item.size, date: item.date, stamp: item.stamp, openedAt: Date.distantPast))
            }
        }
        return out
    }

    private var filteredPins: [SavedRecord] {
        store.pins.filter {
            FileKind.matches(name: $0.name, isDir: $0.isDir, filter: filter, isStarred: store.isStarred($0.fullPath))
        }
    }

    private var filteredRecents: [SavedRecord] {
        let source = filter == .starred ? store.stars : store.recents
        return source.filter {
            FileKind.matches(name: $0.name, isDir: $0.isDir, filter: filter, isStarred: store.isStarred($0.fullPath))
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.sectionGap) {
                    // 1. Greeting
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Theme.largeTitle(greeting)
                        Image(systemName: "leaf.fill")
                            .foregroundColor(Theme.sage)
                            .font(.title3)
                            .accessibilityHidden(true)
                    }
                    .padding(.top, 8)

                    // 2. Local search box
                    SearchField(text: $search, prompt: "Search pins, stars, recents & visited")

                    // 3. Connection card
                    connectionCard

                    // 4. Filter chips
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(FileKind.allCases) { kind in
                                Chip(title: kind.rawValue, selected: filter == kind) {
                                    filter = kind
                                }
                            }
                        }
                    }

                    if !search.trimmingCharacters(in: .whitespaces).isEmpty {
                        searchResultsSection
                    } else {
                        // 5. Pinned folders (3 across)
                        pinnedSection

                        // 6. Recent / Starred files sideways row
                        recentsSection
                    }
                }
                .padding(.horizontal, Theme.screenPadding)
                .padding(.bottom, 36)
            }
            .background(Theme.background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .fullScreenCover(item: $viewing) { rec in
                ViewerView(folder: rec.folder, siblings: viewerSiblings(for: rec), item: rec.toItem())
                    .environmentObject(model)
                    .environmentObject(store)
            }
            .alert("Not found", isPresented: Binding(get: { missingRecord != nil }, set: { if !$0 { missingRecord = nil } })) {
                Button("Remove", role: .destructive) {
                    if let r = missingRecord {
                        store.removeRecent(r.fullPath)
                        store.removeStar(r.fullPath)
                        store.removePin(r.fullPath)
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("\"\(missingRecord?.name ?? "")\" may have been renamed or deleted on the router.")
            }
        }
    }

    private var connectionCard: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill((model.connected ? Theme.sage : Theme.rose).opacity(0.2))
                    .frame(width: 40, height: 40)
                Image(systemName: model.connected ? "wifi" : "wifi.slash")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(model.connected ? Theme.sage : Theme.rose)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(host)
                    .font(.headline)
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                if model.busy {
                    Text("Connecting…")
                        .font(.caption)
                        .foregroundColor(Theme.softText)
                } else if model.connected {
                    Text(model.lastConnected.map { "Connected · \(RelativeDateTimeFormatter().localizedString(for: $0, relativeTo: Date()))" } ?? "Connected")
                        .font(.caption)
                        .foregroundColor(Theme.sage)
                } else if !model.error.isEmpty {
                    Text("Disconnected · \(model.error)")
                        .font(.caption)
                        .foregroundColor(Theme.rose)
                        .lineLimit(1)
                } else {
                    Text("Not connected yet")
                        .font(.caption)
                        .foregroundColor(Theme.softText)
                }
            }
            Spacer()
            Button {
                Theme.haptic(.light)
                model.run(to: model.connected ? model.path : "/")
            } label: {
                Text(model.connected ? "Refresh" : "Reconnect")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Color(UIColor(red: 0.11, green: 0.13, blue: 0.11, alpha: 1)))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 36)
                    .background(Theme.sage, in: Capsule())
            }
            .buttonStyle(PressableCardStyle())
        }
        .softCard()
    }

    private var searchResultsSection: some View {
        VStack(alignment: .leading, spacing: Theme.cardGap) {
            Theme.sectionTitle("Search results (\(searchResults.count))")
            if searchResults.isEmpty {
                EmptyState(
                    icon: "magnifyingglass",
                    message: "No matches in your pins, stars, recents, or visited folders."
                )
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(searchResults) { rec in
                        Button {
                            openRecord(rec)
                        } label: {
                            HStack(spacing: 12) {
                                if rec.isDir {
                                    FolderIcon(name: rec.name, size: 38)
                                } else {
                                    FileBadge(
                                        name: rec.name,
                                        size: 40,
                                        thumbnail: cachedImageThumbnail(remote: rec.fullPath, size: rec.size, stamp: rec.stamp, name: rec.name)
                                    )
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(rec.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundColor(Theme.text)
                                        .lineLimit(1)
                                    Text(rec.folder)
                                        .font(.caption)
                                        .foregroundColor(Theme.softText)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if store.isStarred(rec.fullPath) {
                                    Image(systemName: "star.fill")
                                        .font(.caption)
                                        .foregroundColor(Theme.butter)
                                }
                            }
                            .softCard(padding: 10, cornerRadius: 16)
                        }
                        .buttonStyle(PressableCardStyle())
                    }
                }
            }
        }
    }

    private var pinnedSection: some View {
        VStack(alignment: .leading, spacing: Theme.cardGap) {
            HStack {
                Theme.sectionTitle("Pinned folders")
                Spacer()
                Button("Browse") { goToBrowse() }
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Theme.peach)
            }

            if filteredPins.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: "pin")
                        .foregroundColor(Theme.softText)
                    Text("Long-press any folder in Browse and choose Pin to keep it here.")
                        .font(.subheadline)
                        .foregroundColor(Theme.softText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .softCard()
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Theme.cardGap), count: 3), spacing: Theme.cardGap) {
                    ForEach(filteredPins) { pin in
                        Button {
                            openRecord(pin)
                        } label: {
                            VStack(spacing: 8) {
                                FolderIcon(name: pin.name, size: 42)
                                Text(pin.name)
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(Theme.text)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                                if let count = model.folderCount(for: pin.fullPath) {
                                    Text("\(count) items")
                                        .font(.caption2)
                                        .foregroundColor(Theme.softText)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 106)
                            .softCard(padding: 10)
                        }
                        .buttonStyle(PressableCardStyle())
                        .contextMenu {
                            Button(role: .destructive) {
                                store.removePin(pin.fullPath)
                            } label: {
                                Label("Unpin", systemImage: "pin.slash")
                            }
                        }
                    }
                }
            }
        }
    }

    private var recentsSection: some View {
        VStack(alignment: .leading, spacing: Theme.cardGap) {
            Theme.sectionTitle(filter == .starred ? "Starred files" : "Recent files")
            if filteredRecents.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: filter == .starred ? "star" : "clock")
                        .foregroundColor(Theme.softText)
                    Text(filter == .starred
                         ? "Star files from Browse or inside the viewer to find them quickly here."
                         : "Files you open will appear here for quick access.")
                        .font(.subheadline)
                        .foregroundColor(Theme.softText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .softCard()
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.cardGap) {
                        ForEach(filteredRecents) { rec in
                            Button {
                                openRecord(rec)
                            } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(alignment: .top) {
                                        if rec.isDir {
                                            FolderIcon(name: rec.name, size: 42)
                                        } else {
                                            FileBadge(
                                                name: rec.name,
                                                size: 46,
                                                thumbnail: cachedImageThumbnail(remote: rec.fullPath, size: rec.size, stamp: rec.stamp, name: rec.name)
                                            )
                                        }
                                        Spacer()
                                        if store.isStarred(rec.fullPath) {
                                            Image(systemName: "star.fill")
                                                .font(.caption)
                                                .foregroundColor(Theme.butter)
                                        }
                                    }
                                    Text(rec.name)
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(Theme.text)
                                        .lineLimit(2)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(rec.isDir ? "Folder" : bytes(rec.size))
                                        .font(.caption2)
                                        .foregroundColor(Theme.softText)
                                }
                                .frame(width: 136, height: 122, alignment: .topLeading)
                                .softCard(padding: 12)
                            }
                            .buttonStyle(PressableCardStyle())
                            .contextMenu {
                                Button {
                                    store.toggleStar(rec.toItem(), in: rec.folder)
                                } label: {
                                    Label(store.isStarred(rec.fullPath) ? "Unstar" : "Star",
                                          systemImage: store.isStarred(rec.fullPath) ? "star.slash" : "star")
                                }
                                if filter == .starred {
                                    Button(role: .destructive) {
                                        store.removeStar(rec.fullPath)
                                    } label: {
                                        Label("Remove from Starred", systemImage: "star.slash")
                                    }
                                } else {
                                    Button(role: .destructive) {
                                        store.removeRecent(rec.fullPath)
                                    } label: {
                                        Label("Remove from Recents", systemImage: "xmark.circle")
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func viewerSiblings(for rec: SavedRecord) -> [Item] {
        let visited = model.visited[rec.folder] ?? []
        let siblings: [Item]
        if isVideoFile(rec.name) {
            siblings = visited.filter { !$0.isDir && isVideoFile($0.name) }
        } else if isAudioFile(rec.name) {
            siblings = visited.filter { !$0.isDir && isAudioFile($0.name) }
        } else if FileKind.imageExts.contains(ext(rec.name)) {
            siblings = visited.filter { !$0.isDir && FileKind.imageExts.contains(ext($0.name)) }
        } else {
            siblings = []
        }
        return siblings.isEmpty ? [rec.toItem()] : siblings
    }

    private func openRecord(_ rec: SavedRecord) {
        if rec.isDir {
            model.run(to: rec.fullPath)
            goToBrowse()
        } else if canView(rec.name) {
            // If we have already visited this folder and the file is gone, offer to remove it
            if let list = model.visited[rec.folder], !list.contains(where: { $0.name == rec.name }) {
                missingRecord = rec
            } else {
                viewing = rec
            }
        } else {
            model.run(to: rec.folder)
            goToBrowse()
        }
    }
}
