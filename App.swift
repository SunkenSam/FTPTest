import SwiftUI
import UIKit

final class Model: ObservableObject {
    @Published var items: [Item] = []
    @Published var path = ""
    @Published var log = ""
    @Published var error = ""
    @Published var busy = false
    @Published var connected = false

    private let ftp = FTP()
    private let queue = DispatchQueue(label: "ftp")

    init() {
        ftp.log = { line in DispatchQueue.main.async { self.log += line + "\n" } }
    }

    private func run(_ work: @escaping () throws -> Void) {
        busy = true
        error = ""
        queue.async {
            do { try work() } catch {
                let message = error.localizedDescription
                self.ftp.log("ERROR: " + message)
                self.ftp.shut()
                DispatchQueue.main.async { self.error = message; self.connected = false }
            }
            DispatchQueue.main.async { self.busy = false }
        }
    }

    private func refresh() throws {
        let p = try ftp.path()
        let list = try ftp.list()
        DispatchQueue.main.async { self.path = p; self.items = list; self.connected = true }
    }

    func connect(_ host: String, _ user: String, _ password: String) {
        log = ""
        items = []
        run {
            try self.ftp.open(host: host, user: user, password: password)
            try self.refresh()
        }
    }

    func go(_ name: String?) {
        run {
            try self.ftp.change(to: name)
            try self.refresh()
        }
    }

    func check() {
        run {
            for c in ["SYST", "FEAT", "SITE HELP", "AVBL"] { try self.ftp.command(c) }
        }
    }
}

struct ContentView: View {
    @StateObject private var model = Model()
    @AppStorage("host") private var host = "192.168.1.1"
    @AppStorage("user") private var user = "admin"
    @State private var password = ""

    var body: some View {
        NavigationStack {
            List {
                Section("Router") {
                    TextField("IP address", text: $host).keyboardType(.decimalPad)
                    TextField("Username", text: $user).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Password", text: $password)
                    Button("Connect") { model.connect(host, user, password) }
                }
                if !model.error.isEmpty {
                    Text(model.error).foregroundColor(.red)
                }
                if model.connected {
                    Section(model.path) {
                        Button("Back") { model.go(nil) }
                        ForEach(model.items) { item in
                            if item.isDir {
                                Button("📁 " + item.name) { model.go(item.name) }
                            } else {
                                Text("📄 " + item.name)
                            }
                        }
                    }
                    Button("Check storage support") { model.check() }
                }
                Section("Log") {
                    Button("Copy log") { UIPasteboard.general.string = model.log }
                    Text(model.log).font(.system(size: 11, design: .monospaced))
                }
            }
            .disabled(model.busy)
            .navigationTitle(model.busy ? "Working…" : "FTP test 1")
        }
    }
}

@main
struct FTPTestApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}
