import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Browse View

struct BrowseView: View {
    @EnvironmentObject var model: Model
    @EnvironmentObject var store: Store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("grid") private var grid = true
    @State private var sort = "Name"
    @State private var search = ""
    @State private var showSearch = false
    @State private var filter: FileKind = .all
    @State private var selecting = false
    @State private var picked = Set<Item>()
    @State private var doomed: [Item] = []
    @State private var renaming: Item?
    @State private var naming = false
    @State private var text = ""
    @State private var importing = false
    @State private var clash: [URL] = []
    @State private var viewing: Item?
    @State private var searchEverywhere = false
    @State private var shareURL: ShareURL?
    @State private var preparingShare = false

    private var browseFilters: [FileKind] { FileKind.allCases }

    private var shown: [Item] {
        model.items
            .filter { item in
                let full = join(model.path, item.name)
                let matchesSearch = search.isEmpty || item.name.localizedCaseInsensitiveContains(search)
                let matchesFilter = FileKind.matches(name: item.name, isDir: item.isDir, filter: filter, isStarred: store.isStarred(full))
                return matchesSearch && matchesFilter
            }
            .sorted { a, b in
                if a.isDir != b.isDir { return a.isDir }
                if sort == "Size" { return a.size > b.size }
                if sort == "Date" { return a.date > b.date }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
    }

    private var folders: [Item] { shown.filter(\.isDir) }
    private var files: [Item] { shown.filter { !$0.isDir } }

    private var breadcrumbs: [(label: String, path: String)] {
        var result: [(String, String)] = [("Router", "/")]
        let parts = model.path.split(separator: "/").map(String.init)
        var current = ""
        for p in parts {
            current += "/" + p
            result.append((p, current))
        }
        return result
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottomTrailing) {
                VyseAmbientBackground()

                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.cardGap) {
                        breadcrumbBar

                        if showSearch {
                            VStack(spacing: 10) {
                                SearchField(text: $search, prompt: searchEverywhere ? "Search whole router" : "Search this folder")
                                HStack(spacing: 10) {
                                    Picker("Search scope", selection: $searchEverywhere) {
                                        Text("This folder").tag(false)
                                        Text("Everywhere").tag(true)
                                    }
                                    .pickerStyle(.segmented)
                                    if searchEverywhere {
                                        Button {
                                            model.searchEverywhere(search)
                                        } label: {
                                            if model.searchingEverywhere {
                                                ProgressView().tint(Theme.sage)
                                            } else {
                                                Text("Search")
                                                    .font(.subheadline.weight(.semibold))
                                            }
                                        }
                                        .disabled(search.trimmingCharacters(in: .whitespaces).isEmpty || model.searchingEverywhere)
                                        .foregroundColor(Theme.sage)
                                    }
                                }
                            }
                        }

                        if searchEverywhere && showSearch {
                            if model.searchingEverywhere {
                                HStack(spacing: 8) {
                                    ProgressView().tint(Theme.sage)
                                    Text("Searching router… \(model.searchHits.count) found")
                                        .font(.caption)
                                        .foregroundColor(Theme.softText)
                                }
                            }
                            if !model.searchHits.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    Theme.sectionTitle("Search results")
                                    ForEach(Array(model.searchHits.enumerated()), id: \.offset) { _, hit in
                                        Button {
                                            if hit.item.isDir {
                                                model.run(to: join(hit.folder, hit.item.name))
                                            } else {
                                                model.path = hit.folder
                                                model.items = model.visited[hit.folder] ?? [hit.item]
                                                if canView(hit.item.name) { viewing = hit.item }
                                            }
                                        } label: {
                                            HStack(spacing: 12) {
                                                if hit.item.isDir {
                                                    FolderIcon(name: hit.item.name, size: 40)
                                                } else {
                                                    RemoteThumbnailView(folder: hit.folder, item: hit.item, size: 42)
                                                }
                                                VStack(alignment: .leading, spacing: 3) {
                                                    Text(hit.item.name)
                                                        .font(.body.weight(.medium))
                                                        .foregroundColor(Theme.text)
                                                        .lineLimit(1)
                                                    Text(hit.folder)
                                                        .font(.caption)
                                                        .foregroundColor(Theme.softText)
                                                        .lineLimit(1)
                                                }
                                                Spacer()
                                                Image(systemName: "chevron.right")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundColor(Theme.softText)
                                            }
                                            .softCard(padding: 10, cornerRadius: 16)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }

                        filterChips

                        if !model.error.isEmpty {
                            HStack(spacing: 10) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(Theme.rose)
                                Text(model.error)
                                    .font(.subheadline)
                                    .foregroundColor(Theme.text)
                                Spacer()
                                Button("Retry") { model.run() }
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(Theme.peach)
                            }
                            .softCard(padding: 12)
                        }

                        if model.busy && model.items.isEmpty {
                            skeletonGrid
                        } else if shown.isEmpty && !model.busy {
                            EmptyState(
                                icon: filter == .all && search.isEmpty ? "folder" : "magnifyingglass",
                                message: filter == .all && search.isEmpty
                                    ? (model.password.isEmpty ? "Add your router details in Settings to start browsing." : "This folder is empty.")
                                    : "No matching items in this folder.",
                                buttonTitle: filter != .all || !search.isEmpty ? "Reset filters" : (model.password.isEmpty ? nil : "Refresh"),
                                action: {
                                    if filter != .all || !search.isEmpty {
                                        filter = .all
                                        search = ""
                                    } else {
                                        model.run()
                                    }
                                }
                            )
                            .padding(.top, 24)
                        } else {
                            if model.busy {
                                HStack(spacing: 8) {
                                    ProgressView().tint(Theme.sage)
                                    Text("Refreshing folder…")
                                        .font(.caption)
                                        .foregroundColor(Theme.softText)
                                }
                                .padding(.horizontal, 4)
                            }

                            if grid {
                                if !folders.isEmpty {
                                    LazyVGrid(columns: [GridItem(.flexible(), spacing: Theme.cardGap), GridItem(.flexible(), spacing: Theme.cardGap)], spacing: Theme.cardGap) {
                                        ForEach(folders) { folderGridCard($0) }
                                    }
                                }
                                if !files.isEmpty {
                                    LazyVGrid(columns: [GridItem(.flexible(), spacing: Theme.cardGap), GridItem(.flexible(), spacing: Theme.cardGap)], spacing: Theme.cardGap) {
                                        ForEach(files) { fileGridCard($0) }
                                    }
                                }
                            } else {
                                LazyVStack(spacing: 8) {
                                    ForEach(shown) { listRow($0) }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, Theme.screenPadding)
                    .padding(.top, 4)
                    .padding(.bottom, 100)
                }
                .refreshable { model.run() }

                // Floating peach + button (only element with shadow)
                if !selecting && model.moving.isEmpty {
                    Menu {
                        Button {
                            importing = true
                        } label: {
                            Label("Upload files", systemImage: "arrow.up.doc")
                        }
                        Button {
                            renaming = nil
                            text = ""
                            naming = true
                        } label: {
                            Label("New folder", systemImage: "folder.badge.plus")
                        }
                        Divider()
                        Button {
                            model.run()
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        Picker("Sort by", selection: $sort) {
                            ForEach(["Name", "Size", "Date"], id: \.self) { Text($0) }
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.title2.weight(.semibold))
                            .foregroundColor(Color(UIColor(red: 0.11, green: 0.13, blue: 0.11, alpha: 1)))
                            .frame(width: 58, height: 58)
                            .background(Theme.peach, in: Circle())
                            .shadow(color: Color.black.opacity(0.35), radius: 10, x: 0, y: 5)
                    }
                    .padding(.trailing, Theme.screenPadding)
                    .padding(.bottom, 18)
                    .accessibilityLabel("Add files or folder")
                }
            }
            .navigationTitle(model.path == "/" ? "Router" : (model.path as NSString).lastPathComponent)
            .navigationBarTitleDisplayMode(.large)
            .toolbar { bar }
            .safeAreaInset(edge: .bottom) { actions }
        }
        .onAppear {
            if !model.password.isEmpty && model.items.isEmpty && !model.busy {
                model.run()
            }
        }
        .fullScreenCover(item: $viewing) { i in
            ViewerView(folder: model.path, siblings: viewerSiblings(for: i), item: i)
                .environmentObject(model)
                .environmentObject(store)
        }
        .alert(renaming == nil ? "New folder" : "Rename", isPresented: $naming) {
            TextField("Name", text: $text)
            Button("Save") { saveName() }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete \(doomed.count) item(s) from the router? Folders are emptied too.", isPresented: Binding(get: { !doomed.isEmpty }, set: { if !$0 { doomed = [] } })) {
            Button("Delete", role: .destructive) {
                let list = doomed, folder = model.path
                model.run { ftp in for i in list { try ftp.remove(i, in: folder) } }
                finish()
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Some files already exist. Overwrite them?", isPresented: Binding(get: { !clash.isEmpty }, set: { if !$0 { clash = [] } })) {
            Button("Overwrite", role: .destructive) { clash.forEach(upload) }
            Button("Skip", role: .cancel) {}
        }
        .sheet(item: $shareURL) { share in
            ActivityView(items: [share.url])
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            var existing: [URL] = []
            for url in urls {
                let access = url.startAccessingSecurityScopedResource()
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                let copy = dir.appendingPathComponent(url.lastPathComponent)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                do {
                    try FileManager.default.copyItem(at: url, to: copy)
                    if model.items.contains(where: { $0.name == url.lastPathComponent }) { existing.append(copy) }
                    else { upload(copy) }
                } catch { model.error = error.localizedDescription }
                if access { url.stopAccessingSecurityScopedResource() }
            }
            clash = existing
        }
    }

    private func prepareShare(_ item: Item) {
        preparingShare = true
        let remote = join(model.path, item.name)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(item.name)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try? FileManager.default.removeItem(at: destination)
                try model.session { ftp in
                    try ftp.download(remote, to: destination) { _ in }
                }
                DispatchQueue.main.async {
                    preparingShare = false
                    shareURL = ShareURL(url: destination)
                }
            } catch {
                DispatchQueue.main.async {
                    preparingShare = false
                    model.error = error.localizedDescription
                }
            }
        }
    }

    private func viewerSiblings(for item: Item) -> [Item] {
        if FileKind.imageExts.contains(ext(item.name)) {
            return shown.filter { !$0.isDir && FileKind.imageExts.contains(ext($0.name)) }
        }
        if FileKind.videoExts.contains(ext(item.name)) {
            return shown.filter { !$0.isDir && FileKind.videoExts.contains(ext($0.name)) }
        }
        if FileKind.audioExts.contains(ext(item.name)) {
            return shown.filter { !$0.isDir && FileKind.audioExts.contains(ext($0.name)) }
        }
        return [item]
    }

    private var breadcrumbBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                if model.path != "/" {
                    Button {
                        picked = []
                        filter = .all
                        model.run(to: (model.path as NSString).deletingLastPathComponent)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(Theme.sage)
                            .frame(width: 28, height: 28)
                            .background(Theme.card, in: Circle())
                            .overlay(Circle().strokeBorder(Theme.outline, lineWidth: 1))
                    }
                    .padding(.trailing, 4)
                    .accessibilityLabel("Back to parent folder")
                }

                ForEach(Array(breadcrumbs.enumerated()), id: \.offset) { idx, crumb in
                    let isLast = idx == breadcrumbs.count - 1
                    Button {
                        if !isLast {
                            picked = []
                            search = ""
                            filter = .all
                            model.run(to: crumb.path)
                        }
                    } label: {
                        Text(crumb.label)
                            .font(.footnote.weight(isLast ? .semibold : .regular))
                            .foregroundColor(isLast ? Theme.text : Theme.softText)
                            .padding(.vertical, 6)
                            .padding(.horizontal, 4)
                    }
                    .disabled(isLast)
                    if !isLast {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(Theme.softText.opacity(0.6))
                    }
                }
            }
        }
    }

    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(browseFilters) { kind in
                    Chip(title: kind.rawValue, selected: filter == kind) {
                        filter = kind
                    }
                }
            }
        }
    }

    private var skeletonGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Theme.cardGap), count: grid ? 2 : 1), spacing: Theme.cardGap) {
            ForEach(0..<(grid ? 6 : 7), id: \.self) { _ in
                SkeletonCard(isGrid: grid)
            }
        }
    }

    @ToolbarContentBuilder private var bar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigationBarTrailing) {
            Button {
                showSearch.toggle()
                if !showSearch { search = "" }
            } label: {
                Image(systemName: showSearch ? "xmark" : "magnifyingglass")
                    .foregroundColor(Theme.text)
            }
            .accessibilityLabel(showSearch ? "Close search" : "Search folder")

            Button {
                Theme.haptic(.light)
                if reduceMotion {
                    grid.toggle()
                } else {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        grid.toggle()
                    }
                }
            } label: {
                Image(systemName: grid ? "list.bullet" : "square.grid.2x2")
                    .foregroundColor(Theme.text)
            }
            .accessibilityLabel(grid ? "Switch to list view" : "Switch to grid view")

            Button(selecting ? "Done" : "Select") {
                Theme.haptic(.light)
                selecting.toggle()
                picked = []
            }
            .foregroundColor(Theme.sage)
        }
    }

    @ViewBuilder private var actions: some View {
        if !model.moving.isEmpty {
            HStack(spacing: 12) {
                Text("\(model.moving.count) selected")
                    .font(.subheadline)
                    .foregroundColor(Theme.softText)
                Spacer()
                Button("Cancel") { model.moving = [] }
                    .foregroundColor(Theme.softText)
                    .frame(minHeight: 44)
                Button("Move here") { moveHere() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(Color(UIColor(red: 0.11, green: 0.13, blue: 0.11, alpha: 1)))
                    .padding(.horizontal, 16)
                    .frame(minHeight: 40)
                    .background(Theme.sage, in: Capsule())
            }
            .softCard(raised: true, padding: 12)
            .padding(.horizontal, Theme.screenPadding)
            .padding(.bottom, 10)
        } else if selecting {
            HStack(spacing: 14) {
                Button {
                    Theme.haptic(.light)
                    if picked.count == shown.count { picked.removeAll() }
                    else { picked = Set(shown) }
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: picked.count == shown.count && !shown.isEmpty ? "checkmark.circle.fill" : "circle")
                        Text(picked.count == shown.count && !shown.isEmpty ? "None" : "All").font(.caption2)
                    }
                }
                .foregroundColor(Theme.sage)
                .frame(maxWidth: .infinity, minHeight: 44)

                Button {
                    picked.forEach(download)
                    finish()
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "arrow.down.circle")
                        Text("Download").font(.caption2)
                    }
                }
                .disabled(picked.isEmpty)
                .foregroundColor(picked.isEmpty ? Theme.softText.opacity(0.4) : Theme.text)
                .frame(maxWidth: .infinity, minHeight: 44)

                Button {
                    model.moving = picked.map { join(model.path, $0.name) }
                    finish()
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "folder")
                        Text("Move").font(.caption2)
                    }
                }
                .disabled(picked.isEmpty)
                .foregroundColor(picked.isEmpty ? Theme.softText.opacity(0.4) : Theme.text)
                .frame(maxWidth: .infinity, minHeight: 44)

                Button(role: .destructive) {
                    doomed = Array(picked)
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "trash")
                        Text("Delete").font(.caption2)
                    }
                }
                .disabled(picked.isEmpty)
                .foregroundColor(picked.isEmpty ? Theme.softText.opacity(0.4) : Theme.rose)
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .softCard(raised: true, padding: 8, cornerRadius: 24)
            .padding(.horizontal, Theme.screenPadding)
            .padding(.bottom, 10)
        }
    }

    private func folderGridCard(_ item: Item) -> some View {
        let isPicked = picked.contains(item)
        let full = join(model.path, item.name)
        let count = model.folderCount(for: full)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                FolderIcon(name: item.name, size: 46)
                Spacer()
                if selecting {
                    Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundColor(isPicked ? Theme.sage : Theme.softText)
                } else {
                    itemMenu(item)
                }
            }
            Text(item.name)
                .font(.subheadline.weight(.medium))
                .foregroundColor(Theme.text)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(count.map { "\($0) items" } ?? (item.date.isEmpty ? "Folder" : item.date))
                .font(.caption)
                .foregroundColor(Theme.softText)
                .lineLimit(1)
        }
        .softCard(raised: isPicked, padding: 12)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(isPicked ? Theme.sage : Color.clear, lineWidth: 1.5)
        )
        .contentShape(Rectangle())
        .onTapGesture { tap(item) }
        .contextMenu { itemMenuItems(item) }
    }

    private func fileGridCard(_ item: Item) -> some View {
        let isPicked = picked.contains(item)
        let full = join(model.path, item.name)
        let starred = store.isStarred(full)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                RemoteThumbnailView(folder: model.path, item: item, size: 52)
                Spacer()
                if selecting {
                    Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundColor(isPicked ? Theme.sage : Theme.softText)
                } else {
                    HStack(spacing: 2) {
                        if starred {
                            Image(systemName: "star.fill")
                                .font(.caption)
                                .foregroundColor(Theme.butter)
                        }
                        itemMenu(item)
                    }
                }
            }
            Text(item.name)
                .font(.subheadline.weight(.medium))
                .foregroundColor(Theme.text)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(bytes(item.size) + (item.date.isEmpty ? "" : " · \(item.date)"))
                .font(.caption)
                .foregroundColor(Theme.softText)
                .lineLimit(1)
        }
        .softCard(raised: isPicked, padding: 12)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(isPicked ? Theme.sage : Color.clear, lineWidth: 1.5)
        )
        .contentShape(Rectangle())
        .onTapGesture { tap(item) }
        .contextMenu { itemMenuItems(item) }
    }

    private func listRow(_ item: Item) -> some View {
        let isPicked = picked.contains(item)
        let full = join(model.path, item.name)
        let count = item.isDir ? model.folderCount(for: full) : nil
        let starred = !item.isDir && store.isStarred(full)
        let pinned = item.isDir && store.isPinned(full)
        return HStack(spacing: 12) {
            if selecting {
                Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundColor(isPicked ? Theme.sage : Theme.softText)
                    .frame(width: 28)
            }
            if item.isDir {
                FolderIcon(name: item.name, size: 40)
            } else {
                RemoteThumbnailView(folder: model.path, item: item, size: 46)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(item.name)
                        .font(.body.weight(.medium))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    if pinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundColor(Theme.peach)
                    } else if starred {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundColor(Theme.butter)
                    }
                }
                if item.isDir {
                    Text(count.map { "\($0) items" } ?? (item.date.isEmpty ? "Folder" : item.date))
                        .font(.caption)
                        .foregroundColor(Theme.softText)
                } else {
                    Text("\(bytes(item.size))" + (item.date.isEmpty ? "" : " · \(item.date)"))
                        .font(.caption)
                        .foregroundColor(Theme.softText)
                }
            }
            Spacer()
            if !selecting {
                itemMenu(item)
            }
        }
        .softCard(raised: isPicked, padding: 10, cornerRadius: 16)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(isPicked ? Theme.sage : Color.clear, lineWidth: 1.5)
        )
        .contentShape(Rectangle())
        .onTapGesture { tap(item) }
        .contextMenu { itemMenuItems(item) }
    }

    @ViewBuilder
    private func itemMenuItems(_ item: Item) -> some View {
        let full = join(model.path, item.name)
        if item.isDir {
            Button {
                store.togglePin(item, in: model.path)
            } label: {
                Label(store.isPinned(full) ? "Unpin" : "Pin to Home",
                      systemImage: store.isPinned(full) ? "pin.slash" : "pin")
            }
            Button { download(item) } label: { Label("Download folder", systemImage: "arrow.down.circle") }
        } else {
            Button {
                store.toggleStar(item, in: model.path)
            } label: {
                Label(store.isStarred(full) ? "Unstar" : "Star",
                      systemImage: store.isStarred(full) ? "star.slash" : "star")
            }
            Button { download(item) } label: { Label("Download", systemImage: "arrow.down.circle") }
            Button { model.copyItem(item, in: model.path) } label: { Label("Duplicate", systemImage: "doc.on.doc") }
            Button { prepareShare(item) } label: { Label(preparingShare ? "Preparing share…" : "Share / Open in…", systemImage: "square.and.arrow.up") }
        }
        Button {
            renaming = item
            text = item.name
            naming = true
        } label: { Label("Rename", systemImage: "pencil") }
        Button {
            model.moving = [full]
        } label: { Label("Move", systemImage: "folder") }
        Divider()
        Button(role: .destructive) {
            doomed = [item]
        } label: { Label("Delete", systemImage: "trash") }
    }

    private func itemMenu(_ item: Item) -> some View {
        Menu {
            itemMenuItems(item)
        } label: {
            Image(systemName: "ellipsis")
                .foregroundColor(Theme.softText)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Options for \(item.name)")
    }

    private func tap(_ item: Item) {
        if selecting {
            Theme.haptic(.light)
            if picked.remove(item) == nil { picked.insert(item) }
        } else if item.isDir {
            search = ""
            filter = .all
            model.run(to: join(model.path, item.name))
        } else if canView(item.name) {
            viewing = item
        }
    }

    private func finish() { selecting = false; picked = [] }

    private func download(_ i: Item) {
        if i.isDir {
            model.downloadFolder(i, in: model.path)
        } else {
            model.enqueue(Job(upload: false, remote: join(model.path, i.name), local: downloads, total: i.size))
        }
    }

    private func upload(_ url: URL) {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        model.enqueue(Job(upload: true, remote: join(model.path, url.lastPathComponent), local: url, total: Int64(size)))
    }

    private func saveName() {
        let name = text.trimmingCharacters(in: .whitespaces)
        if let r = renaming, name == r.name { return }
        let hasControl = name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
        if name.isEmpty || name == "." || name == ".." || name.contains("/") || hasControl || model.items.contains(where: { $0.name == name }) {
            model.error = "That name is empty, invalid or already used."
            return
        }
        let old = renaming.map { join(model.path, $0.name) }
        let new = join(model.path, name)
        let s = store
        model.run { ftp in
            if let old = old {
                try ftp.simple("RNFR \(old)", [350])
                try ftp.simple("RNTO \(new)", [250])
                DispatchQueue.main.async {
                    s.removePin(old)
                    s.removeStar(old)
                    s.removeRecent(old)
                }
            } else {
                try ftp.simple("MKD \(new)", [257])
            }
        }
    }

    private func moveHere() {
        let list = model.moving, folder = model.path, used = Set(model.items.map { $0.name })
        var remaining: [String] = []
        var valid: [String] = []
        for old in list {
            let name = (old as NSString).lastPathComponent
            let dest = join(folder, name)
            if folder == old || folder.hasPrefix(old + "/") || old == dest {
                model.error = "Cannot move \"\(name)\" into itself."
                remaining.append(old)
            } else if used.contains(name) {
                model.error = "\(name) already exists here."
                remaining.append(old)
            } else {
                valid.append(old)
            }
        }
        guard !valid.isEmpty else {
            model.moving = remaining
            return
        }
        model.moving = remaining
        model.run { ftp in
            for old in valid {
                let name = (old as NSString).lastPathComponent
                try ftp.simple("RNFR \(old)", [350])
                try ftp.simple("RNTO \(join(folder, name))", [250])
            }
        }
    }
}

struct ShareURL: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: - Transfers View

struct TransfersView: View {
    @EnvironmentObject var model: Model
    @ObservedObject private var driveDownloads = DriveDownloadManager.shared

    private var activeJobs: [Job] { model.jobs.reversed().filter(\.isActive) }
    private var failedJobs: [Job] { model.jobs.reversed().filter(\.isFailed) }
    private var doneJobs: [Job] { model.jobs.reversed().filter(\.isDone) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.sectionGap) {
                    if model.jobs.isEmpty && driveDownloads.records.isEmpty {
                        EmptyState(
                            icon: "arrow.up.arrow.down",
                            message: "Uploads and downloads will appear here."
                        )
                        .padding(.top, 40)
                    } else {
                        if !driveDownloads.records.isEmpty {
                            driveSection
                        }
                        if !activeJobs.isEmpty {
                            section("Active", jobs: activeJobs)
                        }
                        if !failedJobs.isEmpty {
                            section("Failed", jobs: failedJobs)
                        }
                        if !doneJobs.isEmpty {
                            section("Done", jobs: doneJobs)
                        }
                    }
                }
                .padding(.horizontal, Theme.screenPadding)
                .padding(.vertical, 12)
            }
            .background(VyseAmbientBackground())
            .navigationTitle("Transfers")
            .toolbar {
                if !doneJobs.isEmpty || driveDownloads.records.contains(where: \.isDone) {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Clear finished") {
                            Theme.haptic(.light)
                            model.clearFinished()
                            driveDownloads.clearFinished()
                        }
                        .foregroundColor(Theme.peach)
                    }
                }
            }
        }
    }

    private var driveSection: some View {
        VStack(alignment: .leading, spacing: Theme.cardGap) {
            Theme.sectionTitle("Google Drive (\(driveDownloads.records.count))")
            ForEach(driveDownloads.records) { record in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        FileBadge(name: record.name, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(record.name)
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(Theme.text)
                                .lineLimit(1)
                            Text("Drive download · \(record.state)")
                                .font(.caption)
                                .foregroundColor(record.isFailed ? Theme.rose : (record.isDone ? Theme.sage : Theme.softText))
                                .lineLimit(1)
                        }
                        Spacer()
                        if record.isActive {
                            Button("Pause") { driveDownloads.pause(record.id) }
                                .font(.caption.weight(.semibold))
                                .foregroundColor(Theme.peach)
                                .frame(minHeight: 36)
                        } else if record.isPaused || record.isFailed {
                            Button("Resume") { driveDownloads.resume(record.id) }
                                .font(.caption.weight(.semibold))
                                .foregroundColor(Theme.sage)
                                .frame(minHeight: 36)
                        }
                        if !record.isDone {
                            Button("Cancel") { driveDownloads.cancel(record.id) }
                                .font(.caption.weight(.semibold))
                                .foregroundColor(Theme.rose)
                                .frame(minHeight: 36)
                        }
                    }
                    if !record.isDone {
                        ProgressView(value: record.fraction)
                            .tint(record.isFailed ? Theme.rose : Theme.sage)
                    }
                    HStack {
                        Text(record.isDone
                             ? "Saved to Downloads · \(bytes(record.total))"
                             : "\(bytes(record.done)) of \(bytes(record.total)) · \(Int(record.fraction * 100))%")
                            .font(.caption)
                            .foregroundColor(Theme.softText)
                        Spacer()
                        if record.isActive, let speed = driveDownloads.speeds[record.id], speed > 0 {
                            Text("\(bytes(Int64(speed)))/s")
                                .font(.caption)
                                .foregroundColor(Theme.sage)
                        }
                    }
                }
                .softCard()
            }
        }
    }

    private func section(_ title: String, jobs: [Job]) -> some View {
        VStack(alignment: .leading, spacing: Theme.cardGap) {
            Theme.sectionTitle("\(title) (\(jobs.count))")
            ForEach(jobs) { job in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        FileBadge(name: job.name, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(job.name)
                                .font(.subheadline.weight(.medium))
                                .foregroundColor(Theme.text)
                                .lineLimit(1)
                            Text((job.upload ? "Upload" : "Download") + " · \(job.state)")
                                .font(.caption)
                                .foregroundColor(job.isFailed ? Theme.rose : (job.isDone ? Theme.sage : Theme.softText))
                                .lineLimit(1)
                        }
                        Spacer()
                        if job.isActive {
                            Button("Cancel") {
                                Theme.haptic(.light)
                                model.cancel(job.id)
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundColor(Theme.rose)
                            .frame(minHeight: 36)
                        } else if job.isFailed {
                            Button("Retry") {
                                Theme.haptic(.light)
                                model.start(job.id)
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundColor(Theme.peach)
                            .frame(minHeight: 36)
                        }
                    }
                    if !job.isDone {
                        ProgressView(value: min(Double(job.done), Double(job.total)), total: max(Double(job.total), 1))
                            .tint(job.isFailed ? Theme.rose : Theme.sage)
                    }
                    HStack {
                        Text(job.isDone ? bytes(job.total) : "\(bytes(job.done)) of \(bytes(job.total))")
                            .font(.caption)
                            .foregroundColor(Theme.softText)
                        Spacer()
                        if job.speed > 0 && job.isActive {
                            Text("\(bytes(Int64(job.speed)))/s")
                                .font(.caption)
                                .foregroundColor(Theme.sage)
                        }
                    }
                }
                .softCard()
            }
        }
    }
}

// MARK: - Offline View

struct LocalViewingItem: Identifiable {
    var id: String { url.path }
    let url: URL
    let size: Int64
}

struct OfflineView: View {
    @EnvironmentObject var model: Model
    @EnvironmentObject var store: Store
    @State private var files: [URL] = []
    @State private var filter: FileKind = .all
    @State private var doomed: URL?
    @State private var viewing: LocalViewingItem?

    private var offlineFilters: [FileKind] { [.all, .docs, .images, .videos, .audio, .notes] }

    private var shownFiles: [URL] {
        files.filter { url in
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return FileKind.matches(name: url.lastPathComponent, isDir: isDir, filter: filter)
        }
    }

    private var totalBytes: Int64 {
        files.reduce(0) { sum, url in
            sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.cardGap) {
                    if !files.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(offlineFilters) { kind in
                                    Chip(title: kind.rawValue, selected: filter == kind) {
                                        filter = kind
                                    }
                                }
                            }
                        }

                        Text("\(shownFiles.count) items · \(bytes(totalBytes)) total")
                            .font(.caption)
                            .foregroundColor(Theme.softText)
                            .padding(.horizontal, 4)
                    }

                    if shownFiles.isEmpty {
                        EmptyState(
                            icon: files.isEmpty ? "arrow.down.circle" : "magnifyingglass",
                            message: files.isEmpty
                                ? "Files you download from your router stay here for offline viewing."
                                : "No offline items match this filter.",
                            buttonTitle: files.isEmpty ? nil : "Show all",
                            action: { filter = .all }
                        )
                        .padding(.top, 40)
                    } else {
                        ForEach(shownFiles, id: \.self) { url in
                            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                            let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                            let thumb = isDir ? nil : downsampledThumbnail(at: url, maxPixel: 120)
                            HStack(spacing: 12) {
                                if isDir {
                                    FolderIcon(name: url.lastPathComponent, size: 40)
                                } else {
                                    FileBadge(name: url.lastPathComponent, size: 44, thumbnail: thumb)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(url.lastPathComponent)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundColor(Theme.text)
                                        .lineLimit(1)
                                    Text(isDir ? "Folder" : bytes(size))
                                        .font(.caption)
                                        .foregroundColor(Theme.softText)
                                }
                                Spacer()
                                ShareLink(item: url) {
                                    Image(systemName: "square.and.arrow.up")
                                        .foregroundColor(Theme.sage)
                                        .frame(width: 40, height: 40)
                                }
                                .accessibilityLabel("Share \(url.lastPathComponent)")
                                Button {
                                    doomed = url
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundColor(Theme.rose)
                                        .frame(width: 40, height: 40)
                                }
                                .accessibilityLabel("Delete \(url.lastPathComponent)")
                            }
                            .softCard(padding: 12)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if !isDir && canView(url.lastPathComponent) {
                                    viewing = LocalViewingItem(url: url, size: size)
                                }
                            }
                            .contextMenu {
                                if !isDir && canView(url.lastPathComponent) {
                                    Button {
                                        viewing = LocalViewingItem(url: url, size: size)
                                    } label: {
                                        Label("Open", systemImage: "eye")
                                    }
                                }
                                ShareLink(item: url) {
                                    Label("Share", systemImage: "square.and.arrow.up")
                                }
                                Button(role: .destructive) {
                                    doomed = url
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, Theme.screenPadding)
                .padding(.vertical, 12)
            }
            .background(VyseAmbientBackground())
            .navigationTitle("Offline")
            .onAppear { load() }
            .fullScreenCover(item: $viewing) { entry in
                ViewerView(
                    folder: "",
                    siblings: localSiblings(for: entry),
                    item: Item(name: entry.url.lastPathComponent, isDir: false, isLink: false, size: entry.size, date: "", stamp: ""),
                    localURL: entry.url,
                    localURLs: localSiblingURLs(for: entry)
                )
                    .environmentObject(model)
                    .environmentObject(store)
            }
            .alert("Delete this copy from your iPhone?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } })) {
                Button("Delete", role: .destructive) {
                    if let u = doomed {
                        try? FileManager.default.removeItem(at: u)
                        try? FileManager.default.removeItem(at: u.appendingPathExtension("svg2"))
                    }
                    load()
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private func localSiblingURLs(for entry: LocalViewingItem) -> [String: URL] {
        let siblingURLs = files.filter { url in
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir { return false }
            if isVideoFile(entry.url.lastPathComponent) { return isVideoFile(url.lastPathComponent) }
            if isAudioFile(entry.url.lastPathComponent) { return isAudioFile(url.lastPathComponent) }
            return url == entry.url
        }
        return Dictionary(uniqueKeysWithValues: siblingURLs.map { ($0.lastPathComponent, $0) })
    }

    private func localSiblings(for entry: LocalViewingItem) -> [Item] {
        let siblings = localSiblingURLs(for: entry).values.map { url in
            Item(
                name: url.lastPathComponent,
                isDir: false,
                isLink: false,
                size: Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0),
                date: "",
                stamp: ""
            )
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if siblings.isEmpty {
            return [Item(name: entry.url.lastPathComponent, isDir: false, isLink: false, size: entry.size, date: "", stamp: "")]
        }
        return siblings
    }

    func load() {
        files = ((try? FileManager.default.contentsOfDirectory(
            at: downloads,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? [])
            .filter { $0.pathExtension.lowercased() != "svg2" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}

// MARK: - Settings View

struct SettingsView: View {
    @EnvironmentObject var model: Model
    @AppStorage("host") private var host = "192.168.1.1"
    @AppStorage("user") private var user = "admin"
    @AppStorage("theme") private var theme = 2
    @AppStorage("displayName") private var displayName = ""
    @AppStorage("ftpPort") private var ftpPort = 0
    @AppStorage("ftpTransferMode") private var ftpTransferMode = "PORT"
    @AppStorage("ftpEncryption") private var ftpEncryption = "None"
    @AppStorage("ftpAllowSelfSigned") private var ftpAllowSelfSigned = true
    @AppStorage("cacheLimitMB") private var cacheLimitMB = 1024
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.sectionGap) {
                    // Connection card
                    VStack(alignment: .leading, spacing: 12) {
                        Theme.sectionTitle("Connection")
                        VStack(spacing: 12) {
                            fieldRow(label: "Router IP") {
                                TextField("192.168.1.1", text: $host)
                                    .keyboardType(.URL)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .foregroundColor(Theme.text)
                            }
                            Divider().background(Theme.outline)
                            fieldRow(label: "Username") {
                                TextField("admin", text: $user)
                                    .textInputAutocapitalization(.never)
                                    .autocorrectionDisabled()
                                    .foregroundColor(Theme.text)
                            }
                            Divider().background(Theme.outline)
                            fieldRow(label: "Password") {
                                SecureField("Password", text: $model.password)
                                    .foregroundColor(Theme.text)
                            }

                            Divider().background(Theme.outline)
                            fieldRow(label: "Port") {
                                TextField("Auto", value: $ftpPort, format: .number.grouping(.never))
                                    .keyboardType(.numberPad)
                                    .foregroundColor(Theme.text)
                                Text(ftpPort == 0 ? (ftpEncryption == "FTPS" ? "990" : "21") : "")
                                    .font(.caption)
                                    .foregroundColor(Theme.softText)
                            }
                            Divider().background(Theme.outline)
                            fieldRow(label: "Transfer") {
                                Picker("Transfer mode", selection: $ftpTransferMode) {
                                    ForEach(FTPTransferMode.allCases) { mode in
                                        Text(mode.label).tag(mode.rawValue)
                                    }
                                }
                                .pickerStyle(.menu)
                                .tint(Theme.sage)
                            }
                            Divider().background(Theme.outline)
                            fieldRow(label: "Encryption") {
                                Picker("Encryption", selection: $ftpEncryption) {
                                    ForEach(FTPEncryption.allCases) { mode in
                                        Text(mode.label).tag(mode.rawValue)
                                    }
                                }
                                .pickerStyle(.menu)
                                .tint(Theme.sage)
                            }
                            if ftpEncryption != "None" {
                                Divider().background(Theme.outline)
                                Toggle("Allow self-signed certificate", isOn: $ftpAllowSelfSigned)
                                    .font(.subheadline)
                                    .foregroundColor(Theme.text)
                                    .tint(Theme.sage)
                            }
                            Divider().background(Theme.outline)
                            Button {
                                Theme.haptic(.light)
                                Keychain.save(model.password)
                                model.run(to: "/")
                            } label: {
                                HStack {
                                    if model.busy { ProgressView().tint(Color.black) }
                                    Text("Save and connect")
                                        .font(.subheadline.weight(.semibold))
                                }
                                .foregroundColor(Color(UIColor(red: 0.11, green: 0.13, blue: 0.11, alpha: 1)))
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(Theme.sage, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(PressableCardStyle())

                            if !model.error.isEmpty {
                                Text(model.error)
                                    .font(.caption)
                                    .foregroundColor(Theme.rose)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else if model.connected {
                                Label("Connected to \(host)", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundColor(Theme.sage)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .softCard()
                    }

                    DriveSettingsCard()

                    // Appearance & VyseTV Theme System
                    VStack(alignment: .leading, spacing: 14) {
                        Theme.sectionTitle("Appearance")
                        VStack(spacing: 12) {
                            fieldRow(label: "Your name") {
                                TextField("Optional (for greeting)", text: $displayName)
                                    .foregroundColor(Theme.text)
                            }
                            Divider().background(Theme.outline)
                            HStack(spacing: 8) {
                                Text("Mode")
                                    .font(.subheadline)
                                    .foregroundColor(Theme.softText)
                                Spacer()
                                Picker("Mode", selection: $theme) {
                                    Text("Dark").tag(2)
                                    Text("Light").tag(1)
                                    Text("System").tag(0)
                                }
                                .pickerStyle(.segmented)
                                .frame(maxWidth: 220)
                            }
                        }
                        .softCard()

                        VyseScalePickerView()
                        VyseThemePickerView()
                    }

                    // Cache card
                    VStack(alignment: .leading, spacing: 12) {
                        Theme.sectionTitle("Cache")
                        VStack(spacing: 12) {
                            CacheRow()
                            Divider().background(Theme.outline)
                            HStack {
                                Text("Cache limit")
                                    .font(.subheadline)
                                    .foregroundColor(Theme.softText)
                                Spacer()
                                Picker("Cache limit", selection: $cacheLimitMB) {
                                    Text("256 MB").tag(256)
                                    Text("512 MB").tag(512)
                                    Text("1 GB").tag(1024)
                                    Text("2 GB").tag(2048)
                                    Text("5 GB").tag(5120)
                                }
                                .pickerStyle(.menu)
                                .tint(Theme.sage)
                            }
                        }
                        .softCard()
                    }

                    // Diagnostics card
                    VStack(alignment: .leading, spacing: 12) {
                        Theme.sectionTitle("Diagnostics")
                        VStack(spacing: 10) {
                            Button {
                                UIPasteboard.general.string = model.log.joined(separator: "\n")
                                copied = true
                                Theme.haptic(.light)
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                            } label: {
                                HStack {
                                    Label(copied ? "Copied FTP log" : "Copy FTP log", systemImage: copied ? "checkmark" : "doc.on.doc")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundColor(Theme.text)
                                    Spacer()
                                    Text("\(model.log.count) lines")
                                        .font(.caption)
                                        .foregroundColor(Theme.softText)
                                }
                                .frame(minHeight: 40)
                            }
                        }
                        .softCard()
                    }
                }
                .padding(.horizontal, Theme.screenPadding)
                .padding(.vertical, 12)
                .padding(.bottom, 32)
            }
            .background(VyseAmbientBackground())
            .navigationTitle("Settings")
        }
    }

    private func fieldRow<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundColor(Theme.softText)
                .frame(width: 84, alignment: .leading)
            content()
        }
        .frame(minHeight: 36)
    }
}

// MARK: - App Entry Point

final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .all
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        AppDelegate.orientationLock
    }
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Reconnect the background download session so in-flight Drive
        // downloads resume/reconcile on every launch.
        _ = DriveDownloadManager.shared
        return true
    }
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == DriveDownloadManager.sessionIdentifier else {
            completionHandler()
            return
        }
        DriveDownloadManager.shared.handleBackgroundEvents(completion: completionHandler)
    }
}

@main
struct RouterFilesApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = Model()
    @ObservedObject private var media = MediaController.shared
    @ObservedObject private var themeStore = ThemeStore.shared
    @StateObject private var store = Store()
    @AppStorage("theme") private var theme = 2
    @State private var tab = 0

    init() {
        ThemeStore.shared.applyGlobalBarAppearance()
    }

    var body: some Scene {
        WindowGroup {
            ZStack(alignment: .bottom) {
                TabView(selection: $tab) {
                    HomeView(goToBrowse: { tab = 1 })
                        .tag(0)
                        .toolbar(.hidden, for: .tabBar)
                    BrowseView()
                        .tag(1)
                        .toolbar(.hidden, for: .tabBar)
                    DriveView()
                        .tag(5)
                        .toolbar(.hidden, for: .tabBar)
                    TransfersView()
                        .tag(2)
                        .toolbar(.hidden, for: .tabBar)
                    OfflineView()
                        .tag(3)
                        .toolbar(.hidden, for: .tabBar)
                    SettingsView()
                        .tag(4)
                        .toolbar(.hidden, for: .tabBar)
                }
                .safeAreaInset(edge: .bottom) {
                    Color.clear.frame(height: 72)
                }
                VStack(spacing: 8) {
                    if media.hasMedia && !media.isExpanded {
                        MiniPlayerView()
                    }
                    GlassPillNavBar(selection: $tab)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            .fullScreenCover(isPresented: $media.isExpanded) {
                MediaPlayerView(queue: media.queue, startIndex: media.queueIndex, sessionOnly: true)
            }
            .environmentObject(model)
            .environmentObject(store)
            .tint(themeStore.current.accent)
            .dynamicTypeSize(themeStore.dynamicTypeSize)
            .preferredColorScheme(theme == 1 ? .light : theme == 2 ? .dark : nil)
            .onChange(of: themeStore.selectedId) { _ in
                themeStore.applyGlobalBarAppearance()
            }
        }
    }
}

// MARK: - Glass Pill Navigation Bar

/// Normal tab bar, restyled as a floating pill with a glass (material)
/// background. Selection tags match the TabView tags above.
struct GlassPillNavBar: View {
    @Binding var selection: Int
    @ObservedObject private var themeStore = ThemeStore.shared
    @ObservedObject private var driveDownloads = DriveDownloadManager.shared

    private let items: [(tag: Int, title: String, icon: String)] = [
        (0, "Home", "house"),
        (1, "Browse", "folder"),
        (5, "Drive", "icloud"),
        (2, "Transfers", "arrow.up.arrow.down"),
        (3, "Offline", "arrow.down.circle"),
        (4, "Settings", "gearshape")
    ]

    private func filledIcon(_ icon: String) -> String {
        switch icon {
        case "house", "folder", "icloud", "arrow.down.circle", "gearshape":
            return icon + ".fill"
        default:
            return icon
        }
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.tag) { item in
                let selected = selection == item.tag
                Button {
                    if selection != item.tag {
                        Theme.haptic(.light)
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                            selection = item.tag
                        }
                    }
                } label: {
                    VStack(spacing: 2) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: selected ? filledIcon(item.icon) : item.icon)
                                .font(.system(size: 19, weight: .medium))
                            if item.tag == 2,
                               driveDownloads.records.contains(where: \.isActive) {
                                Circle()
                                    .fill(themeStore.current.accent)
                                    .frame(width: 7, height: 7)
                                    .offset(x: 6, y: -3)
                            }
                        }
                        Text(item.title)
                            .font(.system(size: 9, weight: selected ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .foregroundColor(selected ? themeStore.current.accent : Theme.softText)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(
                        selected ? themeStore.current.accent.opacity(0.18) : Color.clear,
                        in: Capsule()
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(5)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.35), radius: 18, y: 6)
    }
}

struct DriveSettingsCard: View {
    @ObservedObject private var drive = DriveStore.shared
    @AppStorage("googleClientID") private var clientID = ""
    @AppStorage("googleDriveAuthSite") private var authSite = "https://folio-auth.pages.dev"
    @AppStorage("googleDriveSealedClient") private var sealedClient = ""
    @State private var connectionCode = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Theme.sectionTitle("Google Drive")
            VStack(spacing: 12) {
                TextField("Folio Google OAuth Client ID", text: $clientID)
                    .font(.caption)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .foregroundColor(Theme.text)
                Divider().background(Theme.outline)
                TextField("Auth site", text: $authSite)
                    .font(.caption)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .foregroundColor(Theme.text)
                Divider().background(Theme.outline)
                SecureField("Client secret (or sealed client)", text: $sealedClient)
                    .font(.caption)
                    .foregroundColor(Theme.text)
                Divider().background(Theme.outline)
                if drive.signedIn {
                    HStack {
                        Label(drive.email.isEmpty ? "Signed in" : drive.email, systemImage: "checkmark.circle.fill")
                            .font(.subheadline)
                            .foregroundColor(Theme.sage)
                            .lineLimit(1)
                        Spacer()
                        Button("Sign out", role: .destructive) { drive.signOut() }
                    }
                } else {
                    Button {
                        drive.signIn()
                    } label: {
                        HStack {
                            if drive.busy { ProgressView().tint(Color.black) }
                            Text("Sign in with Google")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundColor(Color(UIColor(red: 0.11, green: 0.13, blue: 0.11, alpha: 1)))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Theme.sage, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .disabled(clientID.trimmingCharacters(in: .whitespaces).isEmpty || drive.busy)
                }
                if !drive.error.isEmpty {
                    Text(drive.error)
                        .font(.caption)
                        .foregroundColor(Theme.rose)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 10) {
                    TextField("Folio connection code", text: $connectionCode)
                        .font(.caption)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .foregroundColor(Theme.text)
                    Button("Apply") {
                        drive.applyConnectionCode(connectionCode)
                        connectionCode = ""
                    }
                    .disabled(connectionCode.trimmingCharacters(in: .whitespaces).isEmpty)
                    .foregroundColor(Theme.sage)
                }
                Text("Paste the same Client ID and client secret as Folio — the secret is sealed automatically before sign-in. Uses the same Folio Auth site and read-only Drive access. Media streams in exact ranges direct from Google Drive, like Folio — no whole-file download fallback.")
                    .font(.caption)
                    .foregroundColor(Theme.softText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .softCard()
        }
    }
}
