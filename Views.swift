import SwiftUI
import UIKit
import UniformTypeIdentifiers

func tone(_ light: UInt, _ dark: UInt) -> Color {
    Color(UIColor { t in
        let h = t.userInterfaceStyle == .dark ? dark : light
        return UIColor(red: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1)
    })
}
let paper = tone(0xF8F5EE, 0x1B211D), card = tone(0xFFFFFF, 0x262D28)
let sage = tone(0x6F876B, 0xA3BC9C), peach = tone(0xC77F62, 0xE5AD8E)

func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

func icon(_ name: String, _ dir: Bool) -> String {
    if dir { return "folder.fill" }
    switch (name as NSString).pathExtension.lowercased() {
    case "mp3", "m4a", "flac", "wav", "m4b": return "music.note"
    case "jpg", "jpeg", "png", "heic": return "photo"
    case "mp4", "mkv", "mov": return "film"
    case "zip", "rar", "7z", "apk": return "shippingbox"
    default: return "doc.text"
    }
}

struct BrowseView: View {
    @EnvironmentObject var model: Model
    @AppStorage("grid") private var grid = false
    @State private var sort = "Name"
    @State private var search = ""
    @State private var selecting = false
    @State private var picked = Set<Item>()
    @State private var doomed: [Item] = []
    @State private var renaming: Item?
    @State private var naming = false
    @State private var text = ""
    @State private var importing = false
    @State private var clash: [URL] = []
    @State private var viewing: Item?

    var shown: [Item] {
        model.items.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            if sort == "Size" { return a.size > b.size }
            if sort == "Date" { return a.date > b.date }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if !model.error.isEmpty { Text(model.error).foregroundColor(.red).padding() }
                Text(model.path).font(.footnote).foregroundColor(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: grid ? 3 : 1), spacing: 8) {
                    ForEach(shown) { cell($0) }
                }
            }
            .padding(.horizontal)
            .background(paper)
            .refreshable { model.run() }
            .searchable(text: $search, prompt: "Search this folder")
            .navigationTitle(model.path == "/" ? "Router" : (model.path as NSString).lastPathComponent)
            .toolbar { bar }
            .safeAreaInset(edge: .bottom) { actions }
            .overlay { if model.busy { ProgressView().controlSize(.large) } }
            .disabled(model.busy)
        }
        .onAppear { if !model.password.isEmpty && model.items.isEmpty { model.run() } }
        .fullScreenCover(item: $viewing) { i in
            ViewerView(folder: model.path, siblings: photoTypes.contains(ext(i.name)) ? shown.filter { !$0.isDir && photoTypes.contains(ext($0.name)) } : [i], item: i)
                .environmentObject(model)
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
                    if model.items.contains(where: { $0.name == url.lastPathComponent }) { existing.append(copy) } else { upload(copy) }
                } catch { model.error = error.localizedDescription }
                if access { url.stopAccessingSecurityScopedResource() }
            }
            clash = existing
        }
    }

    @ToolbarContentBuilder var bar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            if model.path != "/" {
                Button { picked = []; model.run(to: (model.path as NSString).deletingLastPathComponent) } label: { Image(systemName: "chevron.left") }
            }
        }
        ToolbarItemGroup(placement: .navigationBarTrailing) {
            Button(selecting ? "Done" : "Select") { selecting.toggle(); picked = [] }
            Menu {
                Button("Upload files") { importing = true }
                Button("New folder") { renaming = nil; text = ""; naming = true }
                Button("Refresh") { model.run() }
                Toggle("Grid view", isOn: $grid)
                Picker("Sort by", selection: $sort) { ForEach(["Name", "Size", "Date"], id: \.self) { Text($0) } }
            } label: { Image(systemName: "plus.circle.fill") }
        }
    }

    @ViewBuilder var actions: some View {
        if !model.moving.isEmpty {
            HStack {
                Button("Move \(model.moving.count) here") { moveHere() }.buttonStyle(.borderedProminent)
                Button("Cancel") { model.moving = [] }
            }.padding()
        } else if selecting && !picked.isEmpty {
            HStack(spacing: 24) {
                Button("Download") { picked.forEach(download); finish() }
                Button("Move") { model.moving = picked.map { join(model.path, $0.name) }; finish() }
                Button("Delete", role: .destructive) { doomed = Array(picked) }
            }.padding().background(card, in: Capsule())
        }
    }

    func cell(_ item: Item) -> some View {
        let layout = grid ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Image(systemName: selecting ? (picked.contains(item) ? "checkmark.circle.fill" : "circle") : icon(item.name, item.isDir))
                .font(grid ? .largeTitle : .title3).foregroundColor(item.isDir ? sage : peach).frame(minWidth: 32)
            VStack(alignment: grid ? .center : .leading) {
                Text(item.name).lineLimit(2)
                Text(item.isDir ? item.date : "\(bytes(item.size))  \(item.date)").font(.caption).foregroundColor(.secondary)
            }
            if !grid { Spacer() }
            Menu {
                if !item.isDir { Button("Download") { download(item) } }
                Button("Rename") { renaming = item; text = item.name; naming = true }
                Button("Move") { model.moving = [join(model.path, item.name)] }
                Button("Delete", role: .destructive) { doomed = [item] }
            } label: { Image(systemName: "ellipsis").padding(8) }
        }
        .padding(12).frame(maxWidth: .infinity).background(card, in: RoundedRectangle(cornerRadius: 14))
        .contentShape(Rectangle())
        .onTapGesture {
            if selecting { if picked.remove(item) == nil { picked.insert(item) } }
            else if item.isDir { search = ""; model.run(to: join(model.path, item.name)) }
            else if canView(item.name) { viewing = item }
        }
    }

    func finish() { selecting = false; picked = [] }

    func download(_ i: Item) {
        if i.isDir { return }
        model.enqueue(Job(upload: false, remote: join(model.path, i.name), local: downloads, total: i.size))
    }

    func upload(_ url: URL) {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        model.enqueue(Job(upload: true, remote: join(model.path, url.lastPathComponent), local: url, total: Int64(size)))
    }

    func saveName() {
        let name = text, old = renaming.map { join(model.path, $0.name) }
        if name.isEmpty || name.contains("/") || model.items.contains(where: { $0.name == name }) {
            model.error = "That name is empty, invalid or already used."
            return
        }
        let new = join(model.path, name)
        model.run { ftp in
            if let old = old { try ftp.simple("RNFR \(old)", [350]); try ftp.simple("RNTO \(new)", [250]) }
            else { try ftp.simple("MKD \(new)", [257]) }
        }
    }

    func moveHere() {
        let list = model.moving, folder = model.path, used = Set(model.items.map { $0.name })
        model.moving = []
        model.run { ftp in
            for old in list {
                let name = (old as NSString).lastPathComponent
                if used.contains(name) { throw FTPError(text: "\(name) already exists here") }
                try ftp.simple("RNFR \(old)", [350])
                try ftp.simple("RNTO \(join(folder, name))", [250])
            }
        }
    }
}

struct TransfersView: View {
    @EnvironmentObject var model: Model
    var body: some View {
        NavigationStack {
            List(model.jobs.reversed()) { job in
                VStack(alignment: .leading, spacing: 4) {
                    Label(job.name, systemImage: job.upload ? "arrow.up.circle" : "arrow.down.circle")
                    ProgressView(value: min(Double(job.done), Double(job.total)), total: max(Double(job.total), 1))
                    HStack {
                        Text("\(job.state)  \(bytes(job.done)) of \(bytes(job.total))").font(.caption)
                        Spacer()
                        if job.state == "Waiting" || job.state == "Running" { Button("Cancel") { model.cancel(job.id) } }
                        else if job.state != "Done" { Button("Retry") { model.start(job.id) } }
                    }
                }.buttonStyle(.borderless).listRowBackground(card)
            }
            .scrollContentBackground(.hidden).background(paper)
            .navigationTitle("Transfers")
        }
    }
}

struct OfflineView: View {
    @State private var files: [URL] = []
    @State private var doomed: URL?
    var body: some View {
        NavigationStack {
            List(files, id: \.self) { url in
                HStack {
                    Label(url.lastPathComponent, systemImage: icon(url.lastPathComponent, false))
                    Spacer()
                    ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                    Button { doomed = url } label: { Image(systemName: "trash") }
                }.buttonStyle(.borderless).listRowBackground(card)
            }
            .scrollContentBackground(.hidden).background(paper)
            .navigationTitle("Offline")
            .onAppear { load() }
            .alert("Delete this copy from your iPhone?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } })) {
                Button("Delete", role: .destructive) { if let u = doomed { try? FileManager.default.removeItem(at: u) }; load() }
                Button("Cancel", role: .cancel) {}
            }
        }
    }
    func load() { files = (try? FileManager.default.contentsOfDirectory(at: downloads, includingPropertiesForKeys: nil)) ?? [] }
}

struct SettingsView: View {
    @EnvironmentObject var model: Model
    @AppStorage("host") private var host = "192.168.1.1"
    @AppStorage("user") private var user = "admin"
    @AppStorage("theme") private var theme = 0
    var body: some View {
        NavigationStack {
            Form {
                TextField("Router IP", text: $host).keyboardType(.decimalPad)
                TextField("Username", text: $user).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $model.password)
                Button("Save and connect") { Keychain.save(model.password); model.run(to: "/") }
                if !model.error.isEmpty { Text(model.error).foregroundColor(.red) }
                Picker("Theme", selection: $theme) { Text("System").tag(0); Text("Light").tag(1); Text("Dark").tag(2) }
                CacheRow()
                Button("Copy FTP log") { UIPasteboard.general.string = model.log.joined(separator: "\n") }
            }
            .scrollContentBackground(.hidden).background(paper)
            .navigationTitle("Settings")
        }
    }
}

@main
struct RouterFilesApp: App {
    @StateObject private var model = Model()
    @AppStorage("theme") private var theme = 0
    var body: some Scene {
        WindowGroup {
            TabView {
                BrowseView().tabItem { Label("Browse", systemImage: "folder") }
                TransfersView().tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }
                OfflineView().tabItem { Label("Offline", systemImage: "iphone") }
                SettingsView().tabItem { Label("Settings", systemImage: "gearshape") }
            }
            .environmentObject(model)
            .tint(sage)
            .preferredColorScheme(theme == 1 ? .light : theme == 2 ? .dark : nil)
        }
    }
}
