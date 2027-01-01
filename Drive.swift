import SwiftUI
import AuthenticationServices
import CryptoKit
import Security

struct DriveFile: Identifiable, Hashable {
    let id: String
    let name: String
    let mimeType: String
    let size: Int64
    let modifiedTime: String
    var isFolder: Bool { mimeType == "application/vnd.google-apps.folder" }
    var item: Item {
        Item(name: name, isDir: isFolder, isLink: false, size: size, date: modifiedTime, stamp: id)
    }
}

enum DriveKeychain {
    static func save(_ value: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "routerfiles-google-drive",
            kSecAttrAccount as String: account
        ]
        let update: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        if SecItemUpdate(query as CFDictionary, update as CFDictionary) == errSecItemNotFound {
            var add = query
            add.merge(update) { _, new in new }
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func load(_ account: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "routerfiles-google-drive",
            kSecAttrAccount as String: account,
            kSecReturnData as String: true
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "routerfiles-google-drive",
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

@MainActor
final class DriveStore: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = DriveStore()

    @Published var signedIn = !DriveKeychain.load("refreshToken").isEmpty || !DriveKeychain.load("refreshSession").isEmpty
    @Published var email = UserDefaults.standard.string(forKey: "googleDriveEmail") ?? ""
    @Published var busy = false
    @Published var error = ""

    private var authSession: ASWebAuthenticationSession?
    private var verifier = ""

    var clientID: String {
        Self.sanitisedClientID(UserDefaults.standard.string(forKey: "googleClientID") ?? "")
    }

    static func sanitisedClientID(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: "[A-Za-z0-9._-]+\\.apps\\.googleusercontent\\.com", options: .regularExpression) {
            return String(trimmed[range])
        }
        return trimmed
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    }

    /// Seal a pasted raw client secret via folio-auth, like Folio does on save.
    private func ensureSealed(authSite: String) async -> Bool {
        let stored = (UserDefaults.standard.string(forKey: "googleDriveSealedClient") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard stored.hasPrefix("GOCSPX-") else { return true }
        guard let url = URL(string: authSite.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) + "/api/seal-client") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["clientId": clientID, "clientSecret": stored])
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            struct SealResponse: Decodable { let sealedClient: String? }
            if (200..<300).contains(code),
               let sealed = try? JSONDecoder().decode(SealResponse.self, from: data).sealedClient,
               !sealed.isEmpty {
                UserDefaults.standard.set(sealed, forKey: "googleDriveSealedClient")
                return true
            }
            error = "Could not seal client secret — check Client ID and secret match."
            return false
        } catch {
            self.error = "Could not seal client secret — network error."
            return false
        }
    }

    var reversedClientID: String {
        clientID.split(separator: ".").reversed().joined(separator: ".")
    }

    func signIn() {
        error = ""
        guard clientID.hasSuffix(".apps.googleusercontent.com") else {
            error = "Client ID looks wrong — paste only the ID ending .apps.googleusercontent.com, no https://"
            return
        }
        // Persist the cleaned ID so a pasted https:// prefix does not recur.
        UserDefaults.standard.set(clientID, forKey: "googleClientID")
        busy = true
        Task { @MainActor in
            let authSite = UserDefaults.standard.string(forKey: "googleDriveAuthSite") ?? "https://folio-auth.pages.dev"
            guard await ensureSealed(authSite: authSite) else { busy = false; return }
            startSignIn(authSite: authSite)
        }
    }

    private func startSignIn(authSite: String) {
        let sealed = UserDefaults.standard.string(forKey: "googleDriveSealedClient") ?? ""
        let state = Self.randomURLSafe(32)
        UserDefaults.standard.set(state, forKey: "googleDriveAuthState")
        var components = URLComponents(string: authSite)!
        components.queryItems = [
            URLQueryItem(name: "o", value: "https://folio-pwa.pages.dev"),
            URLQueryItem(name: "cid", value: clientID),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "r", value: "routerfiles://auth")
        ]
        if !sealed.isEmpty {
            components.queryItems?.append(URLQueryItem(name: "sc", value: sealed))
        }
        if !email.isEmpty {
            components.queryItems?.append(URLQueryItem(name: "hint", value: email))
        }
        guard let url = components.url else { busy = false; return }
        busy = true
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "routerfiles") { [weak self] callback, authError in
            Task { @MainActor in
                guard let self else { return }
                self.busy = false
                if let callback, await self.handleFolioCallback(callback) {
                    return
                }
                if let authError {
                    self.error = "Folio Auth did not return automatically. Copy the connection code from the auth page and paste it below. (\(authError.localizedDescription))"
                }
            }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = false
        authSession = session
        session.start()
    }

    func applyConnectionCode(_ code: String) {
        error = ""
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = Data(base64Encoded: trimmed),
              let payload = try? JSONDecoder().decode(FolioPayload.self, from: data) else {
            error = "Invalid Folio connection code."
            return
        }
        Task { await saveFolioPayload(payload) }
    }

    private struct FolioPayload: Decodable {
        let type: String?
        let state: String?
        let accessToken: String
        let expiresIn: Double?
        let issuedAt: Double?
        let refreshSession: String?
    }

    private func handleFolioCallback(_ url: URL) async -> Bool {
        let fragment = url.fragment ?? ""
        let query = url.query ?? ""
        for source in [fragment, query] {
            let items = URLComponents(string: "x://x?\(source)")?.queryItems ?? []
            if let raw = items.first(where: { $0.name == "folio_drive" })?.value,
               let data = raw.data(using: .utf8),
               let payload = try? JSONDecoder().decode(FolioPayload.self, from: data) {
                await saveFolioPayload(payload)
                return true
            }
        }
        return false
    }

    private func saveFolioPayload(_ payload: FolioPayload) async {
        if let expected = UserDefaults.standard.string(forKey: "googleDriveAuthState"),
           let state = payload.state, state != expected {
            error = "Folio Auth state mismatch. Start sign-in again."
            return
        }
        DriveKeychain.save(payload.accessToken, account: "accessToken")
        if let refreshSession = payload.refreshSession, !refreshSession.isEmpty {
            DriveKeychain.save(refreshSession, account: "refreshSession")
        }
        let issued = payload.issuedAt.map { $0 / 1000 } ?? Date().timeIntervalSince1970
        UserDefaults.standard.set(issued + (payload.expiresIn ?? 3600), forKey: "googleDriveTokenExpiry")
        signedIn = true
        do { try await loadEmail() } catch { self.error = error.localizedDescription }
    }

    func signOut() {
        DriveKeychain.delete("accessToken")
        DriveKeychain.delete("refreshToken")
        DriveKeychain.delete("refreshSession")
        UserDefaults.standard.removeObject(forKey: "googleDriveEmail")
        UserDefaults.standard.removeObject(forKey: "googleDriveTokenExpiry")
        signedIn = false
        email = ""
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first ?? ASPresentationAnchor()
    }

    private func exchange(code: String) async {
        busy = true
        defer { busy = false }
        do {
            let token = try await tokenRequest([
                "client_id": clientID,
                "code": code,
                "code_verifier": verifier,
                "grant_type": "authorization_code",
                "redirect_uri": "\(reversedClientID):/oauth2redirect"
            ])
            save(token)
            signedIn = true
            try await loadEmail()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private struct TokenResponse: Decodable {
        let access_token: String
        let refresh_token: String?
        let expires_in: Double?
    }

    private func save(_ token: TokenResponse) {
        DriveKeychain.save(token.access_token, account: "accessToken")
        if let refresh = token.refresh_token, !refresh.isEmpty {
            DriveKeychain.save(refresh, account: "refreshToken")
        }
        UserDefaults.standard.set(Date().addingTimeInterval(token.expires_in ?? 3600).timeIntervalSince1970,
                                  forKey: "googleDriveTokenExpiry")
    }

    private func tokenRequest(_ fields: [String: String]) async throws -> TokenResponse {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = fields.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value)"
        }.joined(separator: "&").data(using: .utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "Drive", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: String(data: data, encoding: .utf8) ?? "Google token request failed"])
        }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    func accessToken() async throws -> String {
        let expiry = UserDefaults.standard.double(forKey: "googleDriveTokenExpiry")
        let current = DriveKeychain.load("accessToken")
        if !current.isEmpty && Date().timeIntervalSince1970 < expiry - 60 {
            return current
        }
        let refreshSession = DriveKeychain.load("refreshSession")
        if !refreshSession.isEmpty {
            let authSite = UserDefaults.standard.string(forKey: "googleDriveAuthSite") ?? "https://folio-auth.pages.dev"
            var request = URLRequest(url: URL(string: authSite)!.appendingPathComponent("api/refresh"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["refreshSession": refreshSession])
            let (data, response) = try await URLSession.shared.data(for: request)
            struct Refresh: Decodable {
                let accessToken: String?
                let expiresIn: Double?
                let issuedAt: Double?
                let refreshSession: String?
                let message: String?
            }
            let decoded = try? JSONDecoder().decode(Refresh.self, from: data)
            guard (response as? HTTPURLResponse)?.statusCode == 200, let token = decoded?.accessToken else {
                throw NSError(domain: "Drive", code: 401,
                              userInfo: [NSLocalizedDescriptionKey: decoded?.message ?? "Folio Drive session expired. Sign in again."])
            }
            DriveKeychain.save(token, account: "accessToken")
            if let next = decoded?.refreshSession, !next.isEmpty {
                DriveKeychain.save(next, account: "refreshSession")
            }
            let issued = decoded?.issuedAt.map { $0 / 1000 } ?? Date().timeIntervalSince1970
            UserDefaults.standard.set(issued + (decoded?.expiresIn ?? 3600), forKey: "googleDriveTokenExpiry")
            return token
        }
        let refresh = DriveKeychain.load("refreshToken")
        guard !refresh.isEmpty, !clientID.isEmpty else {
            throw NSError(domain: "Drive", code: 401,
                          userInfo: [NSLocalizedDescriptionKey: "Sign in to Google Drive in Settings."])
        }
        let token = try await tokenRequest([
            "client_id": clientID,
            "refresh_token": refresh,
            "grant_type": "refresh_token"
        ])
        save(token)
        return token.access_token
    }

    private func loadEmail() async throws {
        let token = try await accessToken()
        var request = URLRequest(url: URL(string: "https://www.googleapis.com/oauth2/v3/userinfo")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, _) = try await URLSession.shared.data(for: request)
        struct Info: Decodable { let email: String? }
        email = (try? JSONDecoder().decode(Info.self, from: data))?.email ?? ""
        UserDefaults.standard.set(email, forKey: "googleDriveEmail")
    }

    func list(folderID: String) async throws -> [DriveFile] {
        let token = try await accessToken()
        var all: [DriveFile] = []
        var pageToken: String?
        repeat {
            var components = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            components.queryItems = [
                URLQueryItem(name: "q", value: "'\(folderID)' in parents and trashed = false"),
                URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,mimeType,size,modifiedTime)"),
                URLQueryItem(name: "orderBy", value: "folder,name"),
                URLQueryItem(name: "pageSize", value: "1000"),
                URLQueryItem(name: "supportsAllDrives", value: "true"),
                URLQueryItem(name: "includeItemsFromAllDrives", value: "true")
            ]
            if let pageToken {
                components.queryItems?.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            var request = URLRequest(url: components.url!)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw NSError(domain: "Drive", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: String(data: data, encoding: .utf8) ?? "Drive list failed"])
            }
            struct Page: Decodable {
                struct Entry: Decodable {
                    let id: String
                    let name: String
                    let mimeType: String
                    let size: String?
                    let modifiedTime: String?
                }
                let nextPageToken: String?
                let files: [Entry]
            }
            let page = try JSONDecoder().decode(Page.self, from: data)
            all += page.files.map {
                DriveFile(id: $0.id, name: $0.name, mimeType: $0.mimeType,
                          size: Int64($0.size ?? "0") ?? 0, modifiedTime: $0.modifiedTime ?? "")
            }
            pageToken = page.nextPageToken
        } while pageToken != nil
        return all
    }

    func download(_ file: DriveFile) async throws -> URL {
        let token = try await accessToken()
        var request = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(file.id)?alt=media&supportsAllDrives=true")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (temp, response) = try await URLSession.shared.download(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "Drive", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Drive download failed"])
        }
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("drive-\(file.id)-\(file.name)")
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temp, to: destination)
        return destination
    }

    /// Exact-range Drive fetch used by the local media proxy, same principle as
    /// Folio: never download the whole file and never shorten a 206 range.
    nonisolated static func fetchRange(fileID: String, start: Int64, end: Int64) throws -> Data {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<Data, Error>!
        Task {
            do {
                let token = try await DriveStore.shared.accessToken()
                var request = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(fileID)?alt=media&supportsAllDrives=true")!)
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 206 || status == 200 else {
                    throw NSError(domain: "Drive", code: status,
                                  userInfo: [NSLocalizedDescriptionKey: "Drive range request failed (\(status))"])
                }
                if status == 200 {
                    let from = Int(start)
                    let to = min(data.count, Int(end) + 1)
                    guard from < to else { throw NSError(domain: "Drive", code: 416) }
                    result = .success(data.subdata(in: from..<to))
                } else {
                    result = .success(data)
                }
            } catch {
                result = .failure(error)
            }
            semaphore.signal()
        }
        semaphore.wait()
        return try result.get()
    }

    private static func randomURLSafe(_ count: Int) -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return String((0..<count).map { _ in chars.randomElement()! })
    }
}

struct DriveView: View {
    @ObservedObject private var drive = DriveStore.shared
    @State private var stack: [(id: String, name: String)] = [("root", "Google Drive")]
    @State private var files: [DriveFile] = []
    @State private var loading = false
    @State private var error = ""
    @State private var viewing: DriveFile?
    @State private var localURL: URL?
    @State private var preparing = false

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.background.ignoresSafeArea()
                if !drive.signedIn {
                    VStack(spacing: 16) {
                        Image(systemName: "icloud.fill")
                            .font(.system(size: 52))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundColor(.blue)
                        Text("Google Drive")
                            .font(.title2.weight(.bold))
                            .foregroundColor(Theme.text)
                        Text(drive.clientID.isEmpty
                             ? "Add the iOS OAuth Client ID in Settings, then sign in."
                             : "Sign in to browse and stream your Drive files.")
                            .font(.subheadline)
                            .foregroundColor(Theme.softText)
                            .multilineTextAlignment(.center)
                        Button("Sign in with Google") { drive.signIn() }
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.sage)
                        if !drive.error.isEmpty {
                            Text(drive.error).font(.caption).foregroundColor(Theme.rose)
                        }
                    }
                    .padding(28)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            if stack.count > 1 {
                                Button {
                                    stack.removeLast()
                                    Task { await load() }
                                } label: {
                                    Label("Back to \(stack.dropLast().last?.name ?? "Drive")", systemImage: "chevron.left")
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .foregroundColor(Theme.sage)
                            }
                            if loading {
                                ProgressView().tint(Theme.sage).padding(.top, 40)
                            } else if !error.isEmpty {
                                Text(error).font(.subheadline).foregroundColor(Theme.rose)
                            } else {
                                ForEach(files) { file in
                                    HStack(spacing: 12) {
                                        Button { open(file) } label: {
                                            HStack(spacing: 12) {
                                                if file.isFolder {
                                                    FolderIcon(name: file.name, size: 44)
                                                } else {
                                                    FileBadge(name: file.name, size: 44)
                                                }
                                                VStack(alignment: .leading, spacing: 3) {
                                                    Text(file.name)
                                                        .font(.body.weight(.medium))
                                                        .foregroundColor(Theme.text)
                                                        .lineLimit(2)
                                                        .multilineTextAlignment(.leading)
                                                    if !file.isFolder {
                                                        Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                                                            .font(.caption)
                                                            .foregroundColor(Theme.softText)
                                                    }
                                                }
                                                Spacer()
                                            }
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        if !file.isFolder && !file.mimeType.hasPrefix("application/vnd.google-apps.") {
                                            Button {
                                                Theme.haptic(.light)
                                                DriveDownloadManager.shared.enqueue(file)
                                            } label: {
                                                Image(systemName: "arrow.down.circle.fill")
                                                    .font(.title2)
                                                    .foregroundColor(Theme.sage)
                                                    .frame(width: 40, height: 40)
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel("Download \(file.name) in background")
                                        }
                                        Image(systemName: "chevron.right")
                                            .font(.caption.weight(.semibold))
                                            .foregroundColor(Theme.softText)
                                    }
                                    .softCard(padding: 10, cornerRadius: 16)
                                    .contextMenu {
                                        if !file.isFolder && !file.mimeType.hasPrefix("application/vnd.google-apps.") {
                                            Button {
                                                DriveDownloadManager.shared.enqueue(file)
                                            } label: {
                                                Label("Download in background", systemImage: "arrow.down.circle")
                                            }
                                        }
                                        Button { open(file) } label: {
                                            Label(file.isFolder ? "Open folder" : "Open", systemImage: "arrow.up.forward.app")
                                        }
                                    }
                                }
                            }
                        }
                        .padding(Theme.screenPadding)
                    }
                }
                if preparing {
                    ProgressView("Preparing…")
                        .padding(18)
                        .background(Theme.raisedCard, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .navigationTitle(stack.last?.name ?? "Google Drive")
            .task(id: drive.signedIn) {
                if drive.signedIn { await load() }
            }
            .fullScreenCover(item: $viewing) { file in
                if isMediaFile(file.name) {
                    MediaPlayerView(queue: mediaQueue, startIndex: mediaQueue.firstIndex { $0.title == file.name } ?? 0, onMinimize: { MediaController.shared.isExpanded = false; viewing = nil })
                } else if let localURL {
                    ViewerView(folder: "Google Drive", siblings: [file.item], item: file.item, localURL: localURL)
                }
            }
        }
    }

    private var mediaQueue: [MediaQueueItem] {
        let media = files.filter { !$0.isFolder && isMediaFile($0.name) }
        return media.map { file in
            let base = (file.name as NSString).deletingPathExtension.lowercased()
            func sidecars(_ extensions: Set<String>) -> [MediaSubtitleOption] {
                files.filter { candidate in
                    extensions.contains(ext(candidate.name)) &&
                    ((candidate.name as NSString).deletingPathExtension.lowercased() == base ||
                     (candidate.name as NSString).deletingPathExtension.lowercased().hasPrefix(base + "."))
                }.compactMap { candidate in
                    FTPStreamProxy.shared.driveURL(fileID: candidate.id, size: candidate.size, name: candidate.name)
                        .map { MediaSubtitleOption(name: candidate.name, url: $0) }
                }
            }
            return MediaQueueItem(
                title: file.name,
                url: FTPStreamProxy.shared.driveURL(fileID: file.id, size: file.size, name: file.name)
                    ?? URL(fileURLWithPath: "/dev/null"),
                isVideo: isVideoFile(file.name),
                resumeKey: "rf_drive_media_pos_\(file.id)",
                subtitles: sidecars(["srt", "ass", "ssa", "vtt", "sub"]),
                lyrics: sidecars(["ttml", "elrc", "lrc"])
            )
        }
    }

    private func load() async {
        loading = true
        error = ""
        defer { loading = false }
        do {
            files = try await drive.list(folderID: stack.last?.id ?? "root")
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func open(_ file: DriveFile) {
        if file.isFolder {
            stack.append((file.id, file.name))
            Task { await load() }
        } else if isMediaFile(file.name) {
            viewing = file
        } else if canView(file.name) {
            preparing = true
            Task {
                do {
                    localURL = try await drive.download(file)
                    viewing = file
                } catch {
                    self.error = error.localizedDescription
                }
                preparing = false
            }
        }
    }
}
