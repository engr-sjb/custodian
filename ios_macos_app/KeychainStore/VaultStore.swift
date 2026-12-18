import Foundation
import Security

// Thin Swift wrapper around the Odin key store.
// All crypto work happens in the Odin static lib; this layer owns lifetime + Keychain.
final class VaultStore {

    private let handle: UnsafeMutableRawPointer
    private let storePath: String

    // MARK: - Init

    init(storePath: String) {
        self.storePath = storePath
        self.handle = vault_load_store(storePath) ?? {
            fatalError("vault_load_store returned nil")
        }()
    }

    deinit {
        vault_free_store(handle)
    }

    // MARK: - Lock / Unlock

    /// Unlock using password from Keychain, or prompt user if not stored yet.
    @discardableResult
    func unlock(password: String) -> Bool {
        let ok = vault_unlock(handle, password)
        if ok { savePasswordToKeychain(password) }
        return ok
    }

    func lock() {
        vault_lock(handle)
    }

    func save() {
        vault_save_store(handle, storePath)
    }

    // MARK: - File ops (called by sync engine)

    func encryptFile(absPath: String, outDir: String) -> Bool {
        vault_encrypt_file(handle, absPath, outDir)
    }

    func decryptFile(fileId: String, encPath: String, outPath: String) -> Bool {
        vault_decrypt_file(handle, fileId, encPath, outPath)
    }

    func resolveConflict(localMtime: Int64, remoteMtime: Int64) -> ConflictAction {
        switch vault_resolve_conflict(localMtime, remoteMtime) {
        case  1: return .uploadLocal
        case -1: return .downloadRemote
        default: return .skip
        }
    }

    func fileId(for absPath: String) -> String {
        String(cString: vault_path_to_id(absPath))
    }

    // MARK: - Key export / import

    func exportKeys(to path: String) -> Bool {
        vault_export_keys(handle, path)
    }

    func importKeys(from path: String) -> Bool {
        vault_import_keys(handle, path)
    }

    // MARK: - Keychain helpers

    func loadPasswordFromKeychain() -> String? {
        let query: [String: Any] = [
            kSecClass as String:            kSecClassGenericPassword,
            kSecAttrService as String:      "com.obsidianvault",
            kSecAttrAccount as String:      "vault_password",
            kSecReturnData as String:       true,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let pw = String(data: data, encoding: .utf8) else { return nil }
        return pw
    }

    private func savePasswordToKeychain(_ password: String) {
        let data = Data(password.utf8)
        let query: [String: Any] = [
            kSecClass as String:        kSecClassGenericPassword,
            kSecAttrService as String:  "com.obsidianvault",
            kSecAttrAccount as String:  "vault_password",
            kSecValueData as String:    data,
        ]
        SecItemDelete(query as CFDictionary)
        SecItemAdd(query as CFDictionary, nil)
    }
}

enum ConflictAction { case uploadLocal, downloadRemote, skip }
