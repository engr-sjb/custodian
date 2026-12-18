import Foundation

// Central sync engine — called by background tasks and foreground triggers
@MainActor
final class SyncEngine: ObservableObject {

    let store: VaultStore
    var providers: [CloudProvider]

    private let vaultRoot:  URL
    private let encStaging: URL

    init(store: VaultStore, providers: [CloudProvider], vaultRoot: URL, encStaging: URL) {
        self.store      = store
        self.providers  = providers
        self.vaultRoot  = vaultRoot
        self.encStaging = encStaging
    }

    // MARK: - Full sync (called by BGAppRefreshTask or on-open)

    func runFullSync() async {
        await uploadChangedFiles()
        await downloadRemoteChanges()
    }

    // MARK: - Upload

    func uploadChangedFiles() async {
        guard let mdFiles = try? FileManager.default.contentsOfDirectory(
            at: vaultRoot, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles
        ) else { return }

        for fileURL in mdFiles where fileURL.pathExtension == "md" {
            let absPath = fileURL.path
            let fileId  = String(cString: vault_path_to_id(absPath))
            let localMtime = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))
                .flatMap { $0.contentModificationDate }
                .map { Int64($0.timeIntervalSince1970 * 1e9) } ?? 0

            let encURL = encStaging.appendingPathComponent("\(fileId).enc")
            guard store.encryptFile(absPath: absPath, outDir: encStaging.path) else { continue }

            for provider in providers where provider.isAuthenticated {
                do {
                    try await provider.upload(localURL: encURL, remoteId: fileId, mtime: localMtime)
                } catch {
                    print("[sync] upload failed \(fileId) via \(provider.id): \(error)")
                }
            }
            try? FileManager.default.removeItem(at: encURL)
        }
        store.save()
    }

    // MARK: - Download

    func downloadRemoteChanges() async {
        for provider in providers where provider.isAuthenticated {
            guard let remoteFiles = try? await provider.listFiles() else { continue }

            for remote in remoteFiles {
                let localMtime = localMtime(for: remote.remoteId)
                let action = store.resolveConflict(localMtime: localMtime, remoteMtime: remote.mtime)
                guard action == .downloadRemote else { continue }

                let encURL = encStaging.appendingPathComponent("\(remote.remoteId).enc")
                do {
                    _ = try await provider.download(remoteId: remote.remoteId, to: encURL)
                    // Reconstruct original filename from key store (file_id → rel_path)
                    // For now: write to vault root with file_id as name; UI maps back
                    let outURL = vaultRoot.appendingPathComponent("\(remote.remoteId).md")
                    _ = store.decryptFile(fileId: remote.remoteId, encPath: encURL.path, outPath: outURL.path)
                    try? FileManager.default.removeItem(at: encURL)
                } catch {
                    print("[sync] download failed \(remote.remoteId) via \(provider.id): \(error)")
                }
            }
        }
    }

    // MARK: - Single file trigger (from FSEvents / file coordinator)

    func syncFile(absPath: String) async {
        let fileId     = String(cString: vault_path_to_id(absPath))
        let fileURL    = URL(fileURLWithPath: absPath)
        let localMtime = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))
            .flatMap { $0.contentModificationDate }
            .map { Int64($0.timeIntervalSince1970 * 1e9) } ?? 0

        let encURL = encStaging.appendingPathComponent("\(fileId).enc")
        guard store.encryptFile(absPath: absPath, outDir: encStaging.path) else { return }

        for provider in providers where provider.isAuthenticated {
            try? await provider.upload(localURL: encURL, remoteId: fileId, mtime: localMtime)
        }
        try? FileManager.default.removeItem(at: encURL)
        store.save()
    }

    // MARK: - Helpers

    private func localMtime(for fileId: String) -> Int64 {
        // Walk vault for a file whose path_to_id matches
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: vaultRoot, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return 0 }
        for url in files {
            if String(cString: vault_path_to_id(url.path)) == fileId {
                return (try? url.resourceValues(forKeys: [.contentModificationDateKey]))
                    .flatMap { $0.contentModificationDate }
                    .map { Int64($0.timeIntervalSince1970 * 1e9) } ?? 0
            }
        }
        return 0
    }
}
