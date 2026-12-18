import SwiftUI

// ── App entry point ──────────────────────────────────────────────────────────

@main
struct ObsidianVaultApp: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            if appState.isUnlocked {
                ContentView().environmentObject(appState)
            } else {
                UnlockView().environmentObject(appState)
            }
        }
    }
}

// ── App state ────────────────────────────────────────────────────────────────

@MainActor
final class AppState: ObservableObject {
    @Published var isUnlocked = false
    @Published var notes: [NoteItem] = []
    @Published var selectedNote: NoteItem?

    let store: VaultStore
    let syncEngine: SyncEngine

    private let vaultRoot  = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ObsidianVault")
    private let encStaging = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("VaultStaging")
    private let storePath: String = {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("keystore.json").path
    }()

    init() {
        store = VaultStore(storePath: storePath)
        syncEngine = SyncEngine(
            store: store,
            providers: [ICloudProvider(), GoogleDriveProvider(), DropboxProvider()],
            vaultRoot: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("ObsidianVault"),
            encStaging: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("VaultStaging")
        )
        try? FileManager.default.createDirectory(at: vaultRoot,  withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: encStaging, withIntermediateDirectories: true)
        BackgroundTaskManager.shared.syncEngine = syncEngine
        BackgroundTaskManager.shared.registerTasks()
        BackgroundTaskManager.shared.scheduleAppRefresh()
    }

    func unlock(password: String) {
        isUnlocked = store.unlock(password: password)
        if isUnlocked { loadNotes() }
    }

    func loadNotes() {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: vaultRoot, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        notes = files.filter { $0.pathExtension == "md" }.map {
            NoteItem(url: $0, title: $0.deletingPathExtension().lastPathComponent)
        }
    }
}

struct NoteItem: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
}

// ── Unlock screen ────────────────────────────────────────────────────────────

struct UnlockView: View {
    @EnvironmentObject var appState: AppState
    @State private var password = ""
    @State private var failed   = false

    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "lock.shield").font(.system(size: 64)).foregroundColor(.accentColor)
            Text("Obsidian Vault").font(.title.bold())
            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 300)
            if failed { Text("Incorrect password").foregroundColor(.red).font(.caption) }
            Button("Unlock") {
                appState.unlock(password: password)
                failed = !appState.isUnlocked
            }
            .buttonStyle(.borderedProminent)
            .disabled(password.isEmpty)
        }
        .padding()
        .onAppear {
            // Auto-unlock if password is in Keychain
            if let saved = appState.store.loadPasswordFromKeychain() {
                appState.unlock(password: saved)
            }
        }
    }
}

// ── Main content ─────────────────────────────────────────────────────────────

struct ContentView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        NavigationSplitView {
            NoteListView()
        } detail: {
            if let note = appState.selectedNote {
                NoteDetailView(note: note)
            } else {
                Text("Select a note").foregroundColor(.secondary)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                NavigationLink(destination: SettingsView()) {
                    Image(systemName: "gear")
                }
            }
        }
    }
}

// ── Note list ────────────────────────────────────────────────────────────────

struct NoteListView: View {
    @EnvironmentObject var appState: AppState

    var body: some View {
        List(appState.notes, selection: $appState.selectedNote) { note in
            NavigationLink(value: note) {
                Label(note.title, systemImage: "doc.text")
            }
        }
        .navigationTitle("Notes")
        .refreshable { await appState.syncEngine.runFullSync(); appState.loadNotes() }
    }
}

// ── Note detail (markdown viewer) ────────────────────────────────────────────

struct NoteDetailView: View {
    let note: NoteItem
    @State private var content = ""

    var body: some View {
        ScrollView {
            Text(content).padding().frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(note.title)
        .onAppear { content = (try? String(contentsOf: note.url)) ?? "" }
    }
}

// ── Settings: providers + key management ─────────────────────────────────────

struct SettingsView: View {
    @EnvironmentObject var appState: AppState
    @State private var showKeyExport = false
    @State private var exportPath    = ""

    var body: some View {
        Form {
            Section("Cloud Providers") {
                ForEach(appState.syncEngine.providers, id: \.id.rawValue) { provider in
                    ProviderRow(provider: provider)
                }
            }
            Section("Keys") {
                Button("Export Keys…") { showKeyExport = true }
                Button("Import Keys…") { importKeys() }
                Button("Lock Vault", role: .destructive) { appState.store.lock() }
            }
        }
        .navigationTitle("Settings")
        .sheet(isPresented: $showKeyExport) { KeyExportView() }
    }

    private func importKeys() {
        // Present document picker; on selection call store.importKeys(from:)
    }
}

struct ProviderRow: View {
    let provider: CloudProvider
    @State private var authenticated: Bool = false

    var body: some View {
        HStack {
            Text(provider.id.rawValue.capitalized)
            Spacer()
            if authenticated {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
            } else {
                Button("Connect") {
                    Task {
                        try? await provider.authenticate()
                        authenticated = provider.isAuthenticated
                    }
                }
                .buttonStyle(.bordered)
            }
        }
        .onAppear { authenticated = provider.isAuthenticated }
    }
}

// ── Key export sheet ─────────────────────────────────────────────────────────

struct KeyExportView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) var dismiss
    @State private var exportedPath = ""
    @State private var done = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Image(systemName: "key.fill").font(.system(size: 48)).foregroundColor(.orange)
                Text("Export Encryption Keys")
                    .font(.title2.bold())
                Text("Keys are exported still encrypted under your password.\nAnother app can import them to decrypt your files.")
                    .multilineTextAlignment(.center)
                    .foregroundColor(.secondary)
                if done {
                    Label("Exported to: \(exportedPath)", systemImage: "checkmark.circle.fill")
                        .foregroundColor(.green)
                } else {
                    Button("Export to Documents") {
                        let path = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                            .appendingPathComponent("vault_keys_export.json").path
                        if appState.store.exportKeys(to: path) {
                            exportedPath = path
                            done = true
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
    }
}
